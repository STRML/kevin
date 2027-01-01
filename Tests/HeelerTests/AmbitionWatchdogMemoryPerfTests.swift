import AVFoundation
import Foundation
import Observation
import SwiftUI
import Synchronization
import Testing
import UIKit
import WebKit

@testable import Heeler

@MainActor
@Observable
fileprivate final class BridgeHostModel {
    var tick = 0
    let hidesBar = true
    let request = ConsoleTabBarBridge.Request()
}

@MainActor
@Suite("Ambition watchdog and memory perf", .serialized)
struct AmbitionWatchdogMemoryPerfTests {
    private static func elapsedMs(_ start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000
    }

    private static func makePCMChunk(byteCount: Int, amplitude: Int16 = 8_000) -> Data {
        let sampleCount = byteCount / MemoryLayout<Int16>.size
        var samples = [Int16](repeating: 0, count: sampleCount)
        for index in 0..<sampleCount {
            samples[index] = (index % 32 < 16) ? amplitude : -amplitude
        }
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    // MARK: - 1. ConsoleTabBarBridge

    private final class CountingTabBarController: UITabBarController {
        var setTabBarHiddenCalls = 0
        var setTabBarHiddenDuringLayoutCalls = 0
        var isInsideLayout = false

        override func setTabBarHidden(_ hidden: Bool, animated: Bool) {
            setTabBarHiddenCalls += 1
            if isInsideLayout {
                setTabBarHiddenDuringLayoutCalls += 1
            }
            super.setTabBarHidden(hidden, animated: animated)
        }
    }

    private struct BridgeHostView: View {
        let model: BridgeHostModel
        var body: some View {
            Text(verbatim: "\(model.tick)")
                .background(
                    ConsoleTabBarBridge(
                        chromeScheme: .dark,
                        hidesBar: model.hidesBar,
                        request: model.request))
        }
    }

    private static func findBridgeView(in root: UIView) -> ConsoleTabBarBridge.BridgeView? {
        if let bridge = root as? ConsoleTabBarBridge.BridgeView { return bridge }
        for subview in root.subviews {
            if let found = findBridgeView(in: subview) { return found }
        }
        return nil
    }

    @Test func consoleTabBarBridgeRedundantUpdatesRatchet() async throws {
        let model = BridgeHostModel()
        let controller = CountingTabBarController()
        let hosting = UIHostingController(rootView: BridgeHostView(model: model))
        controller.viewControllers = [hosting]

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))

        let bridge = try #require(Self.findBridgeView(in: controller.view))
        controller.setTabBarHiddenCalls = 0
        controller.setTabBarHiddenDuringLayoutCalls = 0
        let mutationsBefore = bridge.visibilityMutationCount
        let deferredBefore = bridge.deferredVisibilityScheduleCount

        let start = ContinuousClock.now
        for i in 1...200 {
            model.tick = i
            hosting.view.setNeedsLayout()
            hosting.view.layoutIfNeeded()
            bridge.applyRequest()
            bridge.layoutSubviews()
        }
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))
        let updateMs = Self.elapsedMs(start)
        let redundantSetHidden = controller.setTabBarHiddenCalls
        let redundantMutations = bridge.visibilityMutationCount - mutationsBefore
        let redundantDeferred = bridge.deferredVisibilityScheduleCount - deferredBefore

        #expect(redundantSetHidden == 0)
        #expect(redundantMutations == 0)
        #expect(redundantDeferred == 0)

        // Simulate UIKit flipping isTabBarHidden back to false right before layoutSubviews.
        controller.setTabBarHidden(false, animated: false)
        controller.setTabBarHiddenCalls = 0
        controller.setTabBarHiddenDuringLayoutCalls = 0
        let deferredBeforeLayoutFlip = bridge.deferredVisibilityScheduleCount
        controller.isInsideLayout = true
        bridge.layoutSubviews()
        bridge.layoutSubviews()
        controller.isInsideLayout = false
        let syncInLayoutCalls = controller.setTabBarHiddenDuringLayoutCalls
        let coalescedDeferred = bridge.deferredVisibilityScheduleCount - deferredBeforeLayoutFlip

        #expect(syncInLayoutCalls == 0)
        #expect(coalescedDeferred == 1)

        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))
        #expect(controller.isTabBarHidden)

        print(
            "METRIC after.tabBarBridge redundantSetHidden=\(redundantSetHidden) redundantMutations=\(redundantMutations) redundantDeferred=\(redundantDeferred) syncInLayout=\(syncInLayoutCalls) coalescedDeferred=\(coalescedDeferred) ms=\(String(format: "%.3f", updateMs))"
        )
    }

    @Test func consoleTabBarBridgeTwoBridgeChromeOwnershipAndWindowReturn() async throws {
        let controller = CountingTabBarController()
        let agentsTab = UIViewController()
        let terminalsTab = UIViewController()
        let chromeView = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 64))
        controller.viewControllers = [agentsTab, terminalsTab]
        controller.view.addSubview(chromeView)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let agentsModel = BridgeHostModel()
        let agentsHost = UIHostingController(
            rootView: ConsoleTabBarBridge(chromeScheme: .dark, hidesBar: true, request: agentsModel.request))
        agentsTab.addChild(agentsHost)
        agentsTab.view.addSubview(agentsHost.view)
        agentsHost.view.frame = agentsTab.view.bounds
        agentsHost.didMove(toParent: agentsTab)

        let terminalsRequest = ConsoleTabBarBridge.Request()
        let terminalsHost = UIHostingController(
            rootView: ConsoleTabBarBridge(chromeScheme: .light, hidesBar: false, request: terminalsRequest))
        controller.view.layoutIfNeeded()
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        #expect(chromeView.overrideUserInterfaceStyle == .dark)

        // Second bridge attaches before first detaches.
        terminalsTab.addChild(terminalsHost)
        terminalsTab.view.addSubview(terminalsHost.view)
        terminalsHost.view.frame = terminalsTab.view.bounds
        terminalsHost.didMove(toParent: terminalsTab)
        controller.selectedIndex = 1
        controller.view.layoutIfNeeded()
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        #expect(chromeView.overrideUserInterfaceStyle == .light)

        // Agents detaches while Terminals owns chrome: style stays light.
        agentsHost.willMove(toParent: nil)
        agentsHost.view.removeFromSuperview()
        agentsHost.removeFromParent()
        await Task.yield()
        #expect(chromeView.overrideUserInterfaceStyle == .light)

        // Terminals detaches: resets to unspecified.
        terminalsHost.willMove(toParent: nil)
        terminalsHost.view.removeFromSuperview()
        terminalsHost.removeFromParent()
        await Task.yield()
        #expect(chromeView.overrideUserInterfaceStyle == .unspecified)

        // Agents returns: must re-apply dark scheme and schedule next-turn re-hide safety.
        let agentsBridge = try #require(Self.findBridgeView(in: agentsHost.view))
        let deferredBeforeReturn = agentsBridge.deferredVisibilityScheduleCount
        controller.selectedIndex = 0
        agentsTab.addChild(agentsHost)
        agentsTab.view.addSubview(agentsHost.view)
        agentsHost.view.frame = agentsTab.view.bounds
        agentsHost.didMove(toParent: agentsTab)
        controller.view.layoutIfNeeded()
        #expect(agentsBridge.deferredVisibilityScheduleCount == deferredBeforeReturn + 1)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        #expect(chromeView.overrideUserInterfaceStyle == .dark)

        chromeView.removeFromSuperview()
        let rebuiltChrome = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 64))
        controller.view.addSubview(rebuiltChrome)
        agentsBridge.layoutSubviews()
        #expect(rebuiltChrome.overrideUserInterfaceStyle == .dark)
        rebuiltChrome.overrideUserInterfaceStyle = .unspecified
        agentsBridge.layoutSubviews()
        #expect(rebuiltChrome.overrideUserInterfaceStyle == .dark)
    }

    // MARK: - 2. ChatHTMLPreviewCard

    private final class NoopNavigationDelegate: NSObject, WKNavigationDelegate {}

    private func waitForPoolCount(_ pool: ChatInlineHTMLWebViewPool, target: Int) async -> Bool {
        for _ in 0..<200 {
            if pool.availableCount == target { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return pool.availableCount == target
    }

    @Test func chatHTMLPreviewCardPoolReuseRatchet() async throws {
        let pool = ChatInlineHTMLWebViewPool.shared
        pool.drain()
        let delegate = NoopNavigationDelegate()
        let html = "<html><head><title>Card</title></head><body><p>Preview body</p></body></html>"

        var simultaneous: [WKWebView] = []
        for i in 0..<5 {
            simultaneous.append(pool.acquire(html: "\(html)<!--cap-\(i)-->", colorScheme: .dark, navigationDelegate: delegate))
        }
        let retainedIDs = Set(simultaneous.prefix(ChatInlineHTMLWebViewPool.maxPoolSize).map(ObjectIdentifier.init))
        for view in simultaneous {
            pool.recycle(view)
            #expect(view.navigationDelegate === pool.idleNavigationDelegate)
        }
        simultaneous.removeAll()
        #expect(await waitForPoolCount(pool, target: ChatInlineHTMLWebViewPool.maxPoolSize))

        #expect(
            ChatInlineHTMLWebViewPool.IdleNavigationDelegate.navigationPolicy(
                url: URL(string: "about:blank"), isMainFrame: true) == .allow)
        #expect(
            ChatInlineHTMLWebViewPool.IdleNavigationDelegate.navigationPolicy(
                url: URL(string: "https://example.com"), isMainFrame: true) == .cancel)
        #expect(
            ChatInlineHTMLWebViewPool.IdleNavigationDelegate.navigationPolicy(
                url: URL(string: "file:///etc/passwd"), isMainFrame: true) == .cancel)
        #expect(
            ChatInlineHTMLWebViewPool.IdleNavigationDelegate.navigationPolicy(
                url: URL(string: "about:blank"), isMainFrame: false) == .cancel)

        var acquireMs = 0.0
        var reused = 0
        let totalStart = ContinuousClock.now
        for index in 0..<10 {
            let acquireStart = ContinuousClock.now
            let view = pool.acquire(
                html: "\(html)<!--reuse-\(index)-->",
                colorScheme: index.isMultiple(of: 2) ? .dark : .light,
                navigationDelegate: delegate)
            acquireMs += Self.elapsedMs(acquireStart)
            if retainedIDs.contains(ObjectIdentifier(view)) {
                reused += 1
            }
            #expect(view.overrideUserInterfaceStyle == (index.isMultiple(of: 2) ? .dark : .light))
            #expect(!view.isUserInteractionEnabled)
            #expect(!view.scrollView.isScrollEnabled)
            pool.recycle(view)
            #expect(await waitForPoolCount(pool, target: ChatInlineHTMLWebViewPool.maxPoolSize))
        }
        let totalMs = Self.elapsedMs(totalStart)
        let perCardMs = acquireMs / 10.0

        #expect(reused == 10)
        #expect(pool.availableCount == ChatInlineHTMLWebViewPool.maxPoolSize)
        #expect(perCardMs < 8.3, "Warm inline HTML card acquire averaged \(perCardMs) ms (budget < 8.3 ms)")

        // Cross-session storage isolation across pooled reuse.
        pool.drain()
        let first = pool.acquire(html: html, colorScheme: .dark, navigationDelegate: delegate)
        let cookie = try #require(
            HTTPCookie(properties: [
                .domain: "example.invalid",
                .path: "/",
                .name: "session",
                .value: "host-a-secret",
            ]))
        await first.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        #expect(await first.configuration.websiteDataStore.httpCookieStore.allCookies().count == 1)
        pool.recycle(first)
        #expect(await waitForPoolCount(pool, target: 1))
        let second = pool.acquire(html: html, colorScheme: .light, navigationDelegate: delegate)
        #expect(second === first)
        #expect(await second.configuration.websiteDataStore.httpCookieStore.allCookies().isEmpty)
        pool.recycle(second)
        #expect(await waitForPoolCount(pool, target: 1))

        pool.drain()
        #expect(pool.availableCount == 0)

        print(
            "METRIC after.htmlPreview10Cards acquireTotalMs=\(String(format: "%.3f", acquireMs)) cycleTotalMs=\(String(format: "%.3f", totalMs)) perCardMs=\(String(format: "%.3f", perCardMs)) reused=\(reused) maxPool=\(ChatInlineHTMLWebViewPool.maxPoolSize)"
        )
    }

    // MARK: - 3. FileChatTranscriptCache

    @Test func fileChatTranscriptCacheLockedDataRatchet() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "AmbitionCacheAfter-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        final class LockBox: @unchecked Sendable { var available = true }
        let lock = LockBox()
        let errorLogs = Mutex(0)
        let cache = FileChatTranscriptCache(
            root: root,
            knownHosts: InMemoryKnownHostsStore(),
            protectedDataAvailable: { lock.available },
            onErrorLog: { _, _ in errorLogs.withLock { $0 += 1 } })

        let hostID = UUID(uuidString: "6F1D5C2A-0000-4000-8000-00000000000A")!
        let key = ChatCacheKey(hostID: hostID, herdrSession: "", program: .claude, conversationID: "ambition-lock-test")
        let writeOnlyKey = ChatCacheKey(hostID: hostID, herdrSession: "", program: .claude, conversationID: "ambition-locked-write")
        let initial = ChatCacheDocument(
            key: key,
            adapterRevision: 1,
            transcriptPath: "/var/empty/s.jsonl",
            head: Data("{}".utf8),
            coverageStart: 0,
            coverageEnd: 100,
            reachedStart: true,
            title: "Lock test",
            entries: [
                ChatEntry(
                    id: ChatEntryID("e0"),
                    sourceOffset: 0,
                    content: .assistant(ChatAssistantMessage(text: "Initial")))
            ],
            savedAt: Date(timeIntervalSince1970: 1_791_266_400))
        await cache.save(initial)

        let baseURL = root.appending(path: "v1/\(hostID.uuidString.lowercased())/\(key.storageName).json")
        let writeOnlyURL = root.appending(path: "v1/\(hostID.uuidString.lowercased())/\(writeOnlyKey.storageName).json")
        let sidecarURL = root.appending(path: "v1/\(hostID.uuidString.lowercased())/\(key.storageName).delta.ndjson")
        let initialData = try Data(contentsOf: baseURL)

        lock.available = false
        var unavailableCount = 0
        for _ in 0..<50 {
            if await cache.load(key) == .unavailable { unavailableCount += 1 }
        }
        for i in 1...50 {
            var newDoc = initial
            newDoc.key = writeOnlyKey
            newDoc.coverageEnd = UInt64(i * 100)
            await cache.save(newDoc)

            var updated = initial
            updated.entries.append(
                ChatEntry(
                    id: ChatEntryID("e\(i)"),
                    sourceOffset: UInt64(i * 100),
                    content: .assistant(ChatAssistantMessage(text: "Locked \(i)"))))
            updated.coverageEnd = UInt64((i + 1) * 100)
            await cache.save(updated)
        }
        let host = Host(id: hostID, address: "host.example", username: "dev")
        await cache.saveAgentDirectory(ChatAgentDirectory.Contents(), for: host)
        await cache.prune()

        let sidecarExistsWhileLocked = FileManager.default.fileExists(atPath: sidecarURL.path)
        let newWriteExistsWhileLocked = FileManager.default.fileExists(atPath: writeOnlyURL.path)
        let intactAfterLocked = (try? Data(contentsOf: baseURL)) == initialData
        let lockedErrorLogs = errorLogs.withLock { $0 }

        #expect(unavailableCount == 50)
        #expect(!sidecarExistsWhileLocked)
        #expect(!newWriteExistsWhileLocked)
        #expect(intactAfterLocked)
        #expect(lockedErrorLogs == 0)

        lock.available = true
        #expect(await cache.load(key) == .hit(initial))

        let center = NotificationCenter()
        let raceErrorLogs = Mutex(0)
        let raceCache = FileChatTranscriptCache(
            root: root,
            knownHosts: InMemoryKnownHostsStore(),
            onErrorLog: { _, _ in raceErrorLogs.withLock { $0 += 1 } },
            notificationCenter: center)
        await raceCache.save(initial)

        let hostBID = UUID(uuidString: "6F1D5C2A-0000-4000-8000-00000000000B")!
        var hostBDoc = initial
        hostBDoc.key = ChatCacheKey(hostID: hostBID, herdrSession: "", program: .claude, conversationID: "host-b")
        await raceCache.save(hostBDoc)

        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        #expect(await raceCache.load(key) == .unavailable)
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        #expect(await raceCache.load(key) == .hit(initial))

        // Distinguish lock EPERM from non-lock EACCES permission errors.
        let epermErr = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileWriteNoPermission.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.EPERM.rawValue))])
        let eaccesErr = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileWriteNoPermission.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.EACCES.rawValue))])
        #expect(FileChatTranscriptCache.isProtectedDataError(epermErr))
        #expect(FileChatTranscriptCache.isProtectedDataError(NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.EPERM.rawValue))))
        #expect(!FileChatTranscriptCache.isProtectedDataError(eaccesErr))

        // One 0o555 host directory must log an error, keep its file intact, and NOT freeze Host B.
        let hostDir = baseURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: hostDir.path)
        var replaced = initial
        replaced.adapterRevision = 2
        await raceCache.save(replaced)
        let hostAIntact = FileManager.default.fileExists(atPath: baseURL.path)
        let hostBStillReadable = await raceCache.load(hostBDoc.key) == .hit(hostBDoc)
        let eaccesLogged = raceErrorLogs.withLock { $0 }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hostDir.path)

        #expect(hostAIntact)
        #expect(hostBStillReadable)
        #expect(eaccesLogged >= 1)

        // Explicit erasure works even while protectedDataAvailable is false.
        lock.available = false
        await cache.remove(key)
        #expect(!FileManager.default.fileExists(atPath: baseURL.path))
        let hostCID = UUID(uuidString: "6F1D5C2A-0000-4000-8000-00000000000C")!
        var hostCDoc = initial
        hostCDoc.key = ChatCacheKey(hostID: hostCID, herdrSession: "", program: .claude, conversationID: "host-c")
        lock.available = true
        await cache.save(hostCDoc)
        await cache.save(hostBDoc)
        lock.available = false
        await cache.retainHosts([hostCID])
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "v1/\(hostBID.uuidString.lowercased())").path))
        await cache.removeHost(hostCID)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "v1/\(hostCID.uuidString.lowercased())").path))

        lock.available = true
        await raceCache.save(hostBDoc)
        let immutableHostID = UUID(uuidString: "6F1D5C2A-0000-4000-8000-00000000000D")!
        var immutableDoc = initial
        immutableDoc.key = ChatCacheKey(hostID: immutableHostID, herdrSession: "", program: .claude, conversationID: "uchg")
        await raceCache.save(immutableDoc)
        let immutableURL = root.appending(path: "v1/\(immutableHostID.uuidString.lowercased())/\(immutableDoc.key.storageName).json")
        if chflags(immutableURL.path, UInt32(UF_IMMUTABLE)) == 0 {
            await raceCache.remove(immutableDoc.key)
            _ = chflags(immutableURL.path, 0)
            #expect(await raceCache.load(hostBDoc.key) == .hit(hostBDoc))
        }

        let eraseParent = FileManager.default.temporaryDirectory
            .appending(path: "AmbitionEraseParent-\(UUID().uuidString)", directoryHint: .isDirectory)
        let eraseRoot = eraseParent.appending(path: "cache", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: eraseRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: eraseParent.path)
            try? FileManager.default.removeItem(at: eraseParent)
        }
        let eraseCache = FileChatTranscriptCache(
            root: eraseRoot,
            knownHosts: InMemoryKnownHostsStore(),
            notificationCenter: NotificationCenter())
        await eraseCache.save(hostBDoc)
        let eraseHostDir = eraseRoot.appending(path: "v1/\(hostBID.uuidString.lowercased())", directoryHint: .isDirectory)
        let eraseDocURL = eraseHostDir.appending(path: "\(hostBDoc.key.storageName).json")
        let sizeBefore = await eraseCache.diskUsage()
        #expect(sizeBefore > 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: eraseHostDir.path)
        await eraseCache.removeAll()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: eraseHostDir.path)
        let docSurvivedFailedErase = FileManager.default.fileExists(atPath: eraseDocURL.path)
        let sizeAfterFailedErase = await eraseCache.diskUsage()
        #expect(docSurvivedFailedErase)
        #expect(sizeAfterFailedErase > 0)

        print(
            "METRIC after.cacheLocked unavailable=\(unavailableCount)/50 errorLogs=\(lockedErrorLogs) eaccesLogged=\(eaccesLogged) hostBStillReadable=\(hostBStillReadable) hostAIntact=\(hostAIntact)"
        )
    }

    // MARK: - 4. BlockedCardStore

    private actor CountingScreenPane {
        let screen: ANSIScreen
        var reads = 0

        init(screen: ANSIScreen) {
            self.screen = screen
        }

        func read() -> ANSIScreen {
            reads += 1
            return screen
        }

        func countOnly() {
            reads += 1
        }
    }

    private final class FailToggle: @unchecked Sendable {
        var shouldFail = false
    }

    @Test func blockedCardStoreAdaptiveBackoffRatchet() async throws {
        let prompt = try ScreenFixture.screen("claude-02-c1-bash-blocked")
        let cleared = ScreenFixture.synthetic(["Ready", "> "])

        let unchangedClock = ManualClock()
        let unchangedPane = CountingScreenPane(screen: prompt)
        let unchangedStore = BlockedCardStore(
            program: .claude,
            io: BlockedScreenIO(
                readScreen: { await unchangedPane.read() },
                sendKeys: { _ in },
                paste: { _ in }),
            timing: BlockedCardStore.Timing(
                pollInterval: .milliseconds(60),
                confirmationWindow: .seconds(3),
                grace: .zero),
            clock: unchangedClock.clock)
        unchangedStore.update(activity: .blocked)
        await unchangedStore.refresh()
        let unchangedStart = await unchangedPane.reads
        await unchangedStore.perform(.choose(ordinal: 1))
        let unchangedPollReads = await unchangedPane.reads - unchangedStart - 1

        let failPane = CountingScreenPane(screen: prompt)
        let errorClock = ManualClock()
        let errorFlag = FailToggle()
        let errorStore = BlockedCardStore(
            program: .claude,
            io: BlockedScreenIO(
                readScreen: {
                    if errorFlag.shouldFail {
                        await failPane.countOnly()
                        throw TransportError.hostFeatureUnavailable(feature: "screen")
                    }
                    return await failPane.read()
                },
                sendKeys: { _ in errorFlag.shouldFail = true },
                paste: { _ in }),
            timing: BlockedCardStore.Timing(
                pollInterval: .milliseconds(60),
                confirmationWindow: .seconds(3),
                grace: .zero),
            clock: errorClock.clock)
        errorStore.update(activity: .blocked)
        await errorStore.refresh()
        let errStart = await failPane.reads
        await errorStore.perform(.choose(ordinal: 1))
        let errorPollReads = await failPane.reads - errStart - 1

        let resetClock = ManualClock()
        let resetCounter = Mutex(0)
        let resetStore = BlockedCardStore(
            program: .claude,
            io: BlockedScreenIO(
                readScreen: {
                    let count = resetCounter.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    if (3...5).contains(count) {
                        throw TransportError.hostFeatureUnavailable(feature: "screen")
                    }
                    return prompt
                },
                sendKeys: { _ in },
                paste: { _ in }),
            timing: BlockedCardStore.Timing(
                pollInterval: .milliseconds(60),
                confirmationWindow: .seconds(3),
                grace: .zero),
            clock: resetClock.clock)
        resetStore.update(activity: .blocked)
        await resetStore.refresh()
        await resetStore.perform(.choose(ordinal: 1))

        #expect(errorPollReads <= 10, "Expected >=5x error poll reduction vs 51 baseline, got \(errorPollReads)")
        #expect(errorClock.sleeps.prefix(4) == [.milliseconds(60), .milliseconds(120), .milliseconds(240), .milliseconds(480)])
        #expect(unchangedClock.sleeps.prefix(4) == [.milliseconds(60), .milliseconds(60), .milliseconds(60), .milliseconds(60)])
        #expect(resetClock.sleeps.prefix(5) == [
            .milliseconds(60),
            .milliseconds(120),
            .milliseconds(240),
            .milliseconds(60),
            .milliseconds(60),
        ])

        for gapStartMs in [480, 900, 1_500, 2_400] {
            let gapClock = ManualClock()
            let gapStart = gapClock.clock.now()
            let gapStore = BlockedCardStore(
                program: .claude,
                io: BlockedScreenIO(
                    readScreen: {
                        let elapsed = gapClock.clock.now() - gapStart
                        if elapsed >= .milliseconds(gapStartMs) && elapsed < .milliseconds(gapStartMs + 100) {
                            return cleared
                        }
                        return prompt
                    },
                    sendKeys: { _ in },
                    paste: { _ in }),
                timing: BlockedCardStore.Timing(
                    pollInterval: .milliseconds(60),
                    confirmationWindow: .seconds(3),
                    grace: .zero),
                clock: gapClock.clock)
            gapStore.update(activity: .blocked)
            await gapStore.refresh()
            await gapStore.perform(.choose(ordinal: 1))
            #expect(gapStore.progress == .ready, "Missed 100 ms gap at \(gapStartMs) ms")
        }

        #expect(BlockedCardStore.screenContentMatches(prompt, prompt))
        var frameScreen = prompt
        frameScreen.cmuxFrame = CmuxAnswerFence(connection: UUID(), pane: "p", attachment: 1, sequence: 99)
        #expect(!BlockedCardStore.screenContentMatches(prompt, frameScreen))
        var runScreen = prompt
        runScreen.claudeRun = UUID()
        #expect(!BlockedCardStore.screenContentMatches(prompt, runScreen))
        var dialogReadScreen = prompt
        dialogReadScreen.cmuxDialogRead = CmuxDialogRead(
            holder: .init(surfaceID: "p", connectionID: UUID(), pid: 1, program: .claude, start: "b"),
            showsLiveRows: true,
            localWrites: 1)
        #expect(!BlockedCardStore.screenContentMatches(prompt, dialogReadScreen))

        print(
            "METRIC after.blockedPoll unchangedPollReads=\(unchangedPollReads) unchangedSleeps=\(unchangedClock.sleeps.count) errorPollReads=\(errorPollReads) errorSleeps=\(errorClock.sleeps.count) resetSequence=\(resetClock.sleeps.prefix(5))"
        )
    }

    // MARK: - 5. CoordinatorAudioPipeline & CoordinatorStore

    private final class FakeAudioBackend: AppAudioSessionBackend {
        func applyConfiguration(_ config: AppAudioLeaseConfiguration) throws {}
        func setActive(_ active: Bool, notifyOthers: Bool) throws {}
    }

    private final class FakeEngine: CoordinatorAudioEngineProtocol {
        var isRunning = false
        var outputFormat: AVAudioFormat? = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)
        var tapHandler: (@Sendable (Data, Double) -> Void)?

        func startInputTap(onPCM: @escaping @Sendable (Data, Double) -> Void) throws {
            tapHandler = onPCM
            isRunning = true
        }
        func stopInputTap() {
            tapHandler = nil
            isRunning = false
        }
        func scheduleBuffer(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) throws {
            completion()
        }
        func stopPlayback() {}
        func shutdown() {
            tapHandler = nil
            isRunning = false
        }
    }

    private final class FakeSynthesizer: CoordinatorSpeechSynthesizerProtocol {
        func synthesizeBuffers(for text: String) async throws -> [AVAudioPCMBuffer] { [] }
        func cancel() {}
    }

    @MainActor
    private final class GatedTranscriber: VoiceStreamRecognizer {
        func start(onText: @escaping @MainActor (VoiceHeard) -> Void) async throws -> VoiceAudioSink {
            try await Task.sleep(for: .seconds(60))
            return { _ in }
        }
        func finish() async throws -> String { "" }
        func cancel() {}
    }

    @MainActor
    private final class StubBridge: CoordinatorConsoleBridge {
        var hosts: [Host] = []
        var connectedHostIDs: Set<Host.ID> = []
        var agents: [ConsoleAgent] = []
        var savedAgentIDs: Set<ConsoleAgent.ID> = []
        var workspacesByHost: [Host.ID: [ConsoleWorkspace]] = [:]
        var actionQueueItems: [ActionQueueItem] = []

        func capabilities(for hostID: Host.ID) -> HostCapabilities { HostCapabilities(serverKind: .herdrTUI) }
        func offersPortPreview(for hostID: Host.ID) -> Bool { false }
        func portPreviewLink(for hostID: Host.ID) -> PortPreviewLink? { nil }
        func refreshActionQueue() {}
        func enrichActionQueue(agentID: ConsoleAgent.ID, force: Bool) async {}
        func isActionQueueHostReady(for hostID: Host.ID) -> Bool { true }
        func canAnswerInline(agent: ConsoleAgent) -> Bool { true }
        func performActionQueueChoice(agentID: ConsoleAgent.ID, choice: ActionQueueChoice) async -> Bool { true }
        func isLocallyDismissedInActionQueue(_ agentID: ConsoleAgent.ID) -> Bool { false }
        func recentChatTail(for agentID: ConsoleAgent.ID, maxEntries: Int, maxBytes: Int) -> [CoordinatorTranscriptSnippet]? { nil }
        func readAgentScreen(for agent: ConsoleAgent) async throws -> ANSIScreen { ANSIScreen(rows: []) }
        func deliverAgentPrompt(_ prompt: String, to agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome { .sent(agentID) }
        func launchAgentSession(on hostID: Host.ID, workspace: ConsoleWorkspace, kind: SupportedAgentKind, suppressAutoTrust: Bool) async throws -> ConsoleAgent.ID {
            ConsoleAgent.ID(hostID: hostID, paneID: "p")
        }
        func stopAgent(_ agentID: ConsoleAgent.ID) async -> AgentStopOutcome { .stopped }
        func focusAgent(_ agentID: ConsoleAgent.ID, surface: AgentDetailSurface?) {}
    }

    @MainActor
    private final class StubSettings: CoordinatorSettingsReading {
        var snapshot: CoordinatorSettingsSnapshot = {
            var s = CoordinatorSettingsSnapshot.default
            s.sttMode = .studioASR
            s.sttModelID = "test-stt"
            s.directBaseURL = "https://example.com/v1"
            s.endpointMode = .directHTTPS
            s.ttsMode = .onDeviceSpeech
            return s
        }()
        func apiKey(for destinationID: String) -> String? { nil }
        func hasConsent(for destinationID: String) -> Bool { true }
    }

    private final class StubTransport: StudioTransport, @unchecked Sendable {
        func listModels() async throws -> [StudioModelInfo] { [] }
        func streamChat(
            messages: [StudioChatMessage],
            tools: [StudioToolDefinition],
            model: String,
            disableReasoning: Bool,
            onEvent: @escaping @Sendable (StudioChatStreamEvent) async -> Void
        ) async throws {
            await onEvent(.finished(finishReason: "stop"))
        }
        func transcribeAudio(wavData: Data, model: String, prompt: String?) async throws -> String { "" }
        func synthesizeSpeech(text: String, model: String, voice: String, speed: Double) async throws -> Data { Data() }
        func cancelInFlightRequests() async {}
    }

    @MainActor
    private final class StubAudioIO: CoordinatorAudioIO {
        var onEvent: (@MainActor (CoordinatorAudioEvent) -> Void)?
        var isListening = false
        var isSpeaking = false
        func requestPermission() async -> Bool { true }
        func startListening(settings: CoordinatorSettingsSnapshot) async throws { isListening = true }
        func stopListening() async { isListening = false }
        func enqueueSpeechSentence(_ text: String, wavData: Data?) async {}
        func finishSpeechQueue() async {}
        func playEarcon(_ kind: CoordinatorEarconKind) {}
        func cancelAllAudio() async { isListening = false; isSpeaking = false }
        func teardownForBackground() async { isListening = false; isSpeaking = false }
    }

    @MainActor
    private final class StubBackend: CoordinatorBackend {
        var sentencesPerTurn = 0
        func resetConversation() {}
        func runTurn(
            userText: String,
            onSentence: @escaping @MainActor (String) -> Void,
            onToolActivity: @escaping @MainActor (String) -> Void
        ) async -> CoordinatorTurnResult {
            for i in 0..<sentencesPerTurn {
                onSentence("Sentence number \(i).")
            }
            return .completed(assistantText: "Reply to \(userText)")
        }
        func cancelCurrentTurn() async {}
    }

    private final class NoopRemoteBackend: CoordinatorRemoteCommandBackend {
        func setNowPlayingInfo(_ info: [String: Any]?) {}
        func setHandler(
            for command: CoordinatorRemoteCommand,
            handler: (@MainActor (CoordinatorRemoteCommand) -> Void)?
        ) {}
    }

    @Test func coordinatorAudioAndStoreMemoryRatchet() async throws {
        let totalStreamBytes = 1_800 * 16_000 * MemoryLayout<Int16>.size
        let chunkBytes = 32_000
        let chunk = Self.makePCMChunk(byteCount: chunkBytes)

        let studioEngine = FakeEngine()
        let studioPipeline = CoordinatorAudioPipeline(
            audioSession: AppAudioSessionCoordinator(backend: FakeAudioBackend()),
            engineFactory: { studioEngine },
            synthesizer: FakeSynthesizer(),
            remoteCommands: CoordinatorRemoteCommands(backend: NoopRemoteBackend()),
            clock: { 10.0 },
            modelStatus: { _ in .notInstalled },
            makeTranscriber: { nil },
            requestPermission: { true })
        var studioSettings = CoordinatorSettingsSnapshot.default
        studioSettings.sttMode = .studioASR
        studioSettings.sttModelID = "test-stt"
        studioSettings.endpointMode = .directHTTPS
        studioSettings.directBaseURL = "https://example.com/v1"
        try await studioPipeline.startListening(settings: studioSettings)
        let studioTap = try #require(studioEngine.tapHandler)
        var peakUtteranceBytes = 0
        var sent = 0
        while sent < totalStreamBytes {
            studioTap(chunk, 0)
            peakUtteranceBytes = max(peakUtteranceBytes, studioPipeline.utterancePCMByteCount)
            sent += chunkBytes
        }
        let finalUtteranceBytes = studioPipeline.utterancePCMByteCount
        // CoordinatorVAD ends speech at maxSpeechDuration = 180s (5,760,000 B at 16 kHz Int16 mono).
        let vadMaxSpeechBytes = 180 * 16_000 * MemoryLayout<Int16>.size
        #expect(peakUtteranceBytes > 0)
        #expect(peakUtteranceBytes <= vadMaxSpeechBytes)
        #expect(finalUtteranceBytes <= vadMaxSpeechBytes)
        #expect(finalUtteranceBytes.isMultiple(of: MemoryLayout<Int16>.size))
        await studioPipeline.teardownForBackground()

        let onDeviceEngine = FakeEngine()
        let onDevicePipeline = CoordinatorAudioPipeline(
            audioSession: AppAudioSessionCoordinator(backend: FakeAudioBackend()),
            engineFactory: { onDeviceEngine },
            synthesizer: FakeSynthesizer(),
            remoteCommands: CoordinatorRemoteCommands(backend: NoopRemoteBackend()),
            clock: { 10.0 },
            modelStatus: { _ in .installed },
            makeTranscriber: { GatedTranscriber() },
            requestPermission: { true })
        var onDeviceSettings = CoordinatorSettingsSnapshot.default
        onDeviceSettings.sttMode = .onDevicePreferred
        try await onDevicePipeline.startListening(settings: onDeviceSettings)
        let onDeviceTap = try #require(onDeviceEngine.tapHandler)
        var peakPendingBytes = 0
        sent = 0
        while sent < totalStreamBytes {
            onDeviceTap(chunk, 0)
            peakPendingBytes = max(peakPendingBytes, onDevicePipeline.recognizerPendingPCMByteCount)
            sent += chunkBytes
        }
        let finalPendingBytes = onDevicePipeline.recognizerPendingPCMByteCount
        #expect(peakPendingBytes <= CoordinatorAudioPipeline.maxRecognizerPendingPCMBytes)
        #expect(finalPendingBytes == CoordinatorAudioPipeline.maxRecognizerPendingPCMBytes)
        #expect(finalPendingBytes.isMultiple(of: MemoryLayout<Int16>.size))
        let oddChunk = Data(repeating: 0x11, count: 32_001)
        onDeviceTap(oddChunk, 0)
        #expect(onDevicePipeline.recognizerPendingPCMByteCount <= CoordinatorAudioPipeline.maxRecognizerPendingPCMBytes)
        #expect(onDevicePipeline.recognizerPendingPCMByteCount.isMultiple(of: MemoryLayout<Int16>.size))
        await onDevicePipeline.teardownForBackground()

        let bridge = StubBridge()
        let backend = StubBackend()
        let store = CoordinatorStore(
            bridge: bridge,
            settings: StubSettings(),
            audio: StubAudioIO(),
            transport: StubTransport(),
            gate: CoordinatorSafetyGate(bridge: bridge),
            backend: backend)
        backend.sentencesPerTurn = 1
        await store.sendUserText("<untrusted_tool>secret opening", fromVoice: true)
        for turn in 1..<500 {
            await store.sendUserText("Turn \(turn)", fromVoice: true)
        }
        let messagesCount = store.messages.count
        #expect(messagesCount == CoordinatorStore.maxMessages)
        #expect(store.messages.last?.text == "Sentence number 0.")
        let redacted = store.renderRedactedMarkdown()
        #expect(!redacted.contains("Turn 499"))
        #expect(redacted.contains(CoordinatorSafetyGate.redactedUntrustedOutput))
        backend.sentencesPerTurn = 500
        await store.sendUserText("Many sentences", fromVoice: true)
        let spokenSegmentsCount = store.spokenSegments.count
        #expect(spokenSegmentsCount == CoordinatorStore.maxSpokenSegments)
        #expect(store.spokenSegments.last?.id == 499)

        print(
            "METRIC after.coordinatorMemory peakUtterancePCMBytes=\(peakUtteranceBytes) peakRecognizerPendingPCMBytes=\(peakPendingBytes) messages=\(messagesCount) spokenSegments=\(spokenSegmentsCount)"
        )
    }
}
