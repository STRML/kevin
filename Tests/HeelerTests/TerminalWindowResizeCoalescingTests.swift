import Foundation
import GhosttyTerminal
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// Stage Manager live resize changes a window's size on consecutive frames.
/// Every grid the Host hears is a full TUI redraw, so a burst must reach the
/// Host as one PTY resize carrying the grid the window settled on.
@Suite("Terminal window resize coalescing")
struct TerminalWindowResizeCoalescingTests {
    @Test func theFirstLayoutOnlyEstablishesTheBaseline() {
        var tracker = TerminalWindowResizeTracker()

        let first = tracker.windowDidLayout(size: CGSize(width: 1024, height: 768))
        let repeated = tracker.windowDidLayout(size: CGSize(width: 1024, height: 768))
        #expect(!first)
        #expect(!repeated)
    }

    @Test func onlyAChangedWindowSizeCounts() {
        var tracker = TerminalWindowResizeTracker()
        _ = tracker.windowDidLayout(size: CGSize(width: 1024, height: 768))

        let narrower = tracker.windowDidLayout(size: CGSize(width: 900, height: 768))
        let smaller = tracker.windowDidLayout(size: CGSize(width: 880, height: 760))
        // A layout pass for any other reason — the keyboard, a split-view
        // column — leaves the window's size alone.
        let unchanged = tracker.windowDidLayout(size: CGSize(width: 880, height: 760))
        #expect(narrower)
        #expect(smaller)
        #expect(!unchanged)
    }

    /// The first software-keyboard raise on a 13-inch iPad shrinks the terminal
    /// from 1630 to 1100 points while its surface is still 3260 pixels tall:
    /// Ghostty derives a 3x layer scale and an idle terminal never renders
    /// the frame that corrects it. Every size change, the first raise
    /// included, must schedule the follow-up passes, and those passes (which
    /// keep the size) must not schedule more.
    @Test func everyTerminalSizeChangeSchedulesOneScaleSettle() {
        var settle = TerminalSurfaceScaleSettle()
        let keyboardDown = CGSize(width: 1032, height: 1630)
        let keyboardUp = CGSize(width: 1032, height: 1100)

        // `boundsDidLayout` is mutating, so each pass runs outside `#expect`.
        let unsized = settle.boundsDidLayout(size: .zero)
        let firstLayout = settle.boundsDidLayout(size: keyboardDown)
        let repeatedLayout = settle.boundsDidLayout(size: keyboardDown)
        let firstRaise = settle.boundsDidLayout(size: keyboardUp)
        var followUps: [Bool] = []
        for _ in TerminalSurfaceScaleSettle.followUpDelays {
            followUps.append(settle.boundsDidLayout(size: keyboardUp))
        }
        let dismissal = settle.boundsDidLayout(size: keyboardDown)
        let secondRaise = settle.boundsDidLayout(size: keyboardUp)

        #expect(!unsized)
        #expect(firstLayout)
        #expect(!repeatedLayout)
        #expect(firstRaise)
        #expect(followUps == Array(repeating: false, count: followUps.count))
        #expect(dismissal)
        #expect(secondRaise)
    }

    @Test func scaleSettleFollowUpsRunInOrderAfterTheChange() {
        let delays = TerminalSurfaceScaleSettle.followUpDelays
        #expect(!delays.isEmpty)
        #expect(delays.allSatisfy { $0 > 0 })
        #expect(delays == delays.sorted())
        #expect(Set(delays).count == delays.count)
    }

    /// The choke point itself: N grid reports inside one freeze leave as one
    /// resize, the last one.
    @MainActor
    @Test func aBurstOfGridReportsForwardsOnlyTheFinalGrid() async throws {
        var reportedGrids: [TerminalGridSize] = []
        let bridge = TerminalSessionCallbackBridge(
            onSizeChanged: { columns, rows in
                reportedGrids.append(TerminalGridSize(columns: columns, rows: rows))
            },
            onViewportTextChanged: nil,
            onSend: nil,
            onScroll: nil,
            onPaste: nil)
        let phases = TerminalGridReportPhaseRecorder(observing: bridge)

        bridge.beginSizeReportDeferral()
        for step in 0..<12 {
            bridge.resize(
                InMemoryTerminalViewport(columns: UInt16(120 - step), rows: UInt16(40 - step)))
        }
        bridge.finishSizeReportDeferral()

        let forwarded = try await phases.thawedGrid()
        #expect(forwarded == TerminalGridSize(columns: 109, rows: 29))
        #expect(reportedGrids == [TerminalGridSize(columns: 109, rows: 29)])
    }

    /// A cancelled freeze throws away the grid it held. The Host has to hear
    /// that grid anyway, and exactly once.
    @MainActor
    @Test func aSettledSizeReportsOnceAndConsumesTheEngineDuplicate() async {
        var reportedGrids: [TerminalGridSize] = []
        let bridge = TerminalSessionCallbackBridge(
            onSizeChanged: { columns, rows in
                reportedGrids.append(TerminalGridSize(columns: columns, rows: rows))
            },
            onViewportTextChanged: nil,
            onSend: nil,
            onScroll: nil,
            onPaste: nil)

        bridge.reportSettledSize(columns: 90, rows: 30)
        #expect(reportedGrids == [TerminalGridSize(columns: 90, rows: 30)])

        // Ghostty's own callback for the same grid, still in its pipeline.
        await withCheckedContinuation { continuation in
            bridge.onViewport = { _ in continuation.resume() }
            bridge.resize(InMemoryTerminalViewport(columns: 90, rows: 30))
        }
        bridge.onViewport = nil

        #expect(reportedGrids == [TerminalGridSize(columns: 90, rows: 30)])
    }

    @MainActor
    @Test func aSettledSizeDuringAFreezeWaitsForTheThaw() async throws {
        var reportedGrids: [TerminalGridSize] = []
        let bridge = TerminalSessionCallbackBridge(
            onSizeChanged: { columns, rows in
                reportedGrids.append(TerminalGridSize(columns: columns, rows: rows))
            },
            onViewportTextChanged: nil,
            onSend: nil,
            onScroll: nil,
            onPaste: nil)
        let phases = TerminalGridReportPhaseRecorder(observing: bridge)

        bridge.beginSizeReportDeferral()
        bridge.reportSettledSize(columns: 90, rows: 30)
        #expect(reportedGrids.isEmpty)
        bridge.finishSizeReportDeferral()

        let forwarded = try await phases.thawedGrid()
        #expect(forwarded == TerminalGridSize(columns: 90, rows: 30))
        #expect(reportedGrids == [TerminalGridSize(columns: 90, rows: 30)])
    }

    @MainActor
    @Test func onReturnedToLiveFiresAfterThawSoLateSidebarResizesReconcile() async throws {
        var reportedGrids: [TerminalGridSize] = []
        var liveGrid = TerminalGridSize(columns: 111, rows: 54)
        let bridge = TerminalSessionCallbackBridge(
            onSizeChanged: { columns, rows in
                reportedGrids.append(TerminalGridSize(columns: columns, rows: rows))
            },
            onViewportTextChanged: nil,
            onSend: nil,
            onScroll: nil,
            onPaste: nil)
        let phases = TerminalGridReportPhaseRecorder(observing: bridge)

        var returnedToLiveCount = 0
        bridge.onReturnedToLive = {
            returnedToLiveCount += 1
            if liveGrid != bridge.lastDeliveredGridSize {
                bridge.reportSettledSize(columns: liveGrid.columns, rows: liveGrid.rows)
            }
        }

        bridge.beginSizeReportDeferral()
        bridge.provideAuthoritativeDeferredSize(columns: 120, rows: 32)
        // Simulate a sidebar layout shrinking the grid to 92x32 just before thaw completes.
        liveGrid = TerminalGridSize(columns: 92, rows: 32)
        bridge.finishSizeReportDeferral()

        _ = try await phases.thawedGrid()
        #expect(returnedToLiveCount == 1)
        #expect(reportedGrids.last == TerminalGridSize(columns: 92, rows: 32))
    }

    /// Keyboard notifications are process-wide. Only the window that owns
    /// the keyboard measures it; another window of the app leaves its
    /// terminal's inset alone (#157).
    @Test func onlyTheKeyWindowOwnsTheKeyboard() {
        #expect(
            TerminalKeyboardInset.windowOwnsKeyboard(
                isKeyWindow: true, isSceneKeyWindow: true, activationState: .foregroundActive))
        #expect(
            !TerminalKeyboardInset.windowOwnsKeyboard(
                isKeyWindow: false, isSceneKeyWindow: true, activationState: .foregroundActive))
        #expect(
            !TerminalKeyboardInset.windowOwnsKeyboard(
                isKeyWindow: false, isSceneKeyWindow: false, activationState: .foregroundActive))
    }

    /// UIKit restores the keyboard while a scene is still foregrounding, and
    /// no window is key yet; the scene's own key window stands in there.
    @Test func aForegroundingSceneMeasuresThroughItsOwnKeyWindow() {
        #expect(
            TerminalKeyboardInset.windowOwnsKeyboard(
                isKeyWindow: false, isSceneKeyWindow: true, activationState: .foregroundInactive))
        #expect(
            !TerminalKeyboardInset.windowOwnsKeyboard(
                isKeyWindow: false, isSceneKeyWindow: false, activationState: .foregroundInactive))
        #expect(
            !TerminalKeyboardInset.windowOwnsKeyboard(
                isKeyWindow: true, isSceneKeyWindow: true, activationState: .background))
    }

    @MainActor
    @Test func keyboardDidHideReconcilesStaleInsetAndConfirmsDismissalImmediately() async {
        let center = NotificationCenter()
        var windowKeyboardHeight: CGFloat? = 300
        let inset = TerminalKeyboardInset(
            notificationCenter: center,
            measure: { frame in frame.height },
            measureWindowKeyboard: { windowKeyboardHeight },
            sleep: { _ in })

        center.post(
            name: UIResponder.keyboardWillShowNotification,
            object: nil,
            userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 500, width: 390, height: 300),
                UIResponder.keyboardAnimationDurationUserInfoKey: TimeInterval(0),
            ])
        await Task.yield()
        await Task.yield()
        #expect(inset.height == 300)

        // Another window hiding (or keyboard still measured up) must not clear this inset.
        windowKeyboardHeight = nil
        center.post(name: UIResponder.keyboardDidHideNotification, object: nil)
        #expect(inset.height == 300)

        // Once our window reports zero keyboard coverage, didHide reconciles immediately
        // even if keyboardWillHideNotification was missed (interactive dismiss).
        windowKeyboardHeight = 0
        center.post(name: UIResponder.keyboardDidHideNotification, object: nil)
        #expect(inset.height == 0)
        #expect(inset.isSoftwareKeyboardDismissed)
    }

    @MainActor
    @Test func reconcileDismissedIfNeededClearsStaleHeightOnlyWhenWindowReportsZero() async {
        let center = NotificationCenter()
        var windowKeyboardHeight: CGFloat? = 280
        let inset = TerminalKeyboardInset(
            notificationCenter: center,
            measure: { frame in frame.height },
            measureWindowKeyboard: { windowKeyboardHeight },
            sleep: { _ in })

        center.post(
            name: UIResponder.keyboardWillShowNotification,
            object: nil,
            userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 520, width: 390, height: 280),
                UIResponder.keyboardAnimationDurationUserInfoKey: TimeInterval(0),
            ])
        await Task.yield()
        await Task.yield()
        #expect(inset.height == 280)

        inset.reconcileDismissedIfNeeded()
        #expect(inset.height == 280)

        windowKeyboardHeight = 0
        inset.reconcileDismissedIfNeeded()
        #expect(inset.height == 0)
    }

    @MainActor
    @Test func windowBecomingKeyReconcilesStaleKeyboardInsetAfterModalDismissal() async {
        let center = NotificationCenter()
        var windowKeyboardHeight: CGFloat? = 300
        let inset = TerminalKeyboardInset(
            notificationCenter: center,
            measure: { frame in frame.height },
            measureWindowKeyboard: { windowKeyboardHeight },
            sleep: { _ in })

        center.post(
            name: UIResponder.keyboardWillShowNotification,
            object: nil,
            userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 500, width: 390, height: 300),
                UIResponder.keyboardAnimationDurationUserInfoKey: TimeInterval(0),
            ])
        await Task.yield()
        await Task.yield()
        #expect(inset.height == 300)
        #expect(inset.keyboardRideCoverage == 300)

        // Keyboard hid while an out-of-window modal/Safari sheet was key, so didHide saw nil.
        windowKeyboardHeight = nil
        center.post(name: UIResponder.keyboardDidHideNotification, object: nil)
        #expect(inset.height == 300)

        // Modal closes and our window becomes key again with no keyboard on screen.
        windowKeyboardHeight = 0
        center.post(name: UIWindow.didBecomeKeyNotification, object: nil)
        #expect(inset.height == 0)
        #expect(inset.keyboardRideTarget == 0)
    }

    @MainActor
    @Test func keyboardWillChangeFrameToZeroDismissesActiveInset() async {
        let center = NotificationCenter()
        let inset = TerminalKeyboardInset(
            notificationCenter: center,
            measure: { frame in frame.minY >= 800 ? 0 : frame.height },
            measureWindowKeyboard: { 0 },
            sleep: { _ in })

        center.post(
            name: UIResponder.keyboardWillShowNotification,
            object: nil,
            userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 500, width: 390, height: 300),
                UIResponder.keyboardAnimationDurationUserInfoKey: TimeInterval(0),
            ])
        await Task.yield()
        await Task.yield()
        #expect(inset.height == 300)

        // Interactive dismissal publishes willChangeFrame moving off-screen without willHide.
        center.post(
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil,
            userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 844, width: 390, height: 300),
                UIResponder.keyboardAnimationDurationUserInfoKey: TimeInterval(0),
            ])
        #expect(inset.height == 0)
        #expect(inset.keyboardRideCoverage == 0)
    }

    @MainActor
    @Test func reconcileDismissedIfNeededCatchesDelayedKeyboardHideAndSnapsRideCoverage() async {
        @MainActor final class ReconcileGate {
            var continuation: CheckedContinuation<Void, Never>?
        }
        let center = NotificationCenter()
        var windowKeyboardHeight: CGFloat? = 290
        let gate = ReconcileGate()
        let reconcileDelay = TerminalKeyboardInset.dismissalConfirmationDelay
        let inset = TerminalKeyboardInset(
            notificationCenter: center,
            measure: { frame in frame.height },
            measureWindowKeyboard: { windowKeyboardHeight },
            sleep: { duration in
                if duration == reconcileDelay {
                    await withCheckedContinuation { continuation in
                        Task { @MainActor in
                            gate.continuation = continuation
                        }
                    }
                }
            })

        center.post(
            name: UIResponder.keyboardWillShowNotification,
            object: nil,
            userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 510, width: 390, height: 290),
                UIResponder.keyboardAnimationDurationUserInfoKey: TimeInterval(0),
            ])
        await Task.yield()
        await Task.yield()
        #expect(inset.height == 290)

        // Composer transitions to .hidden while UIKit's keyboard is still mid-hide.
        inset.reconcileDismissedIfNeeded()
        for _ in 0 ..< 10 where gate.continuation == nil {
            await Task.yield()
        }
        #expect(inset.height == 290)

        // Keyboard finishes hiding without firing a hide notification; post-animation check clears it.
        windowKeyboardHeight = 0
        gate.continuation?.resume()
        gate.continuation = nil
        for _ in 0 ..< 10 where inset.height != 0 {
            await Task.yield()
        }
        #expect(inset.height == 0)
        #expect(inset.keyboardRideCoverage == 0)
    }

    @MainActor
    @Test func pauseOffscreenResourcesDoesNotStrandWindowResizeDeferral() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let appWindow = try #require(scene.keyWindow)
        let originalOrientation: UIInterfaceOrientation = {
            if #available(iOS 26, *) { return scene.effectiveGeometry.interfaceOrientation }
            return scene.interfaceOrientation
        }()

        func rotateScene(to desired: UIInterfaceOrientation) async throws {
            let mask = UIInterfaceOrientationMask(rawValue: 1 << desired.rawValue)
            var refusal: String?
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { refusal = $0.localizedDescription }
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let current: UIInterfaceOrientation = {
                    if #available(iOS 26, *) { return scene.effectiveGeometry.interfaceOrientation }
                    return scene.interfaceOrientation
                }()
                let size = appWindow.bounds.size
                if current == desired, (size.width > size.height) == desired.isLandscape {
                    return
                }
                if refusal != nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        var reports: [(cols: Int, rows: Int)] = []
        let view = TerminalScreenView.makeConfiguredTerminal(
            onSizeChanged: { cols, rows in reports.append((cols, rows)) },
            fontSize: 12)
        let window = UIWindow(windowScene: scene)
        let owner = UIViewController()
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.frame = owner.view.bounds
        owner.view.addSubview(view)
        window.rootViewController = owner
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            appWindow.makeKeyAndVisible()
        }

        do {
            try await rotateScene(to: .portrait)
            let deadline = ContinuousClock.now + .seconds(5)
            while reports.isEmpty, ContinuousClock.now < deadline {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let portrait = try #require(reports.last)

            // Rotate scene so window.bounds changes and HeelerTerminalView enters `.deferring`,
            // then immediately pause offscreen before the 150ms settle timer fires.
            try await rotateScene(to: .landscapeRight)
            view.setNeedsLayout()
            view.layoutIfNeeded()
            view.pauseOffscreenResources()
            #expect(view.gridReportPhase == .live)

            // Wait for Ghostty metrics at landscape bounds, then verify reporting still works.
            let lDeadline = ContinuousClock.now + .seconds(5)
            while (view.measuredGrid?.columns ?? 0) <= portrait.cols, ContinuousClock.now < lDeadline {
                view.setNeedsLayout()
                view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            view.reportCurrentGridIfNeeded()
            let landscape = try #require(reports.last)
            #expect(landscape.cols > portrait.cols)
            #expect(landscape.rows < portrait.rows)
        } catch {
            try? await rotateScene(to: originalOrientation)
            throw error
        }
        try? await rotateScene(to: originalOrientation)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func swiftUIDetailViewportRotationDeliversLandscapeDimensionsToCmuxAttach() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let appWindow = try #require(scene.keyWindow)
        let originalOrientation: UIInterfaceOrientation = {
            if #available(iOS 26, *) { return scene.effectiveGeometry.interfaceOrientation }
            return scene.interfaceOrientation
        }()

        func rotateScene(to desired: UIInterfaceOrientation) async throws {
            let mask = UIInterfaceOrientationMask(rawValue: 1 << desired.rawValue)
            var refusal: String?
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { refusal = $0.localizedDescription }
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let current: UIInterfaceOrientation = {
                    if #available(iOS 26, *) { return scene.effectiveGeometry.interfaceOrientation }
                    return scene.interfaceOrientation
                }()
                let size = appWindow.bounds.size
                if current == desired, (size.width > size.height) == desired.isLandscape,
                   appWindow.rootViewController?.transitionCoordinator == nil
                {
                    return
                }
                if refusal != nil { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            Issue.record("Scene did not rotate to \(desired.rawValue): refusal=\(refusal ?? "none") bounds=\(appWindow.bounds)")
        }

        @MainActor final class ViewportRecorder {
            var viewports: [(cols: Int, rows: Int, take: Bool)] = []
        }
        let recorder = ViewportRecorder()
        let retention = TerminalSurfaceRetention()
        let store = AttachTerminalStore(
            target: .agentPane("surface-swiftui-rot"),
            runTerminal: { request, handler in
                let session = await MainActor.run {
                    let pane = CmuxPaneAttach(
                        surfaceID: "surface-swiftui-rot",
                        sizeSettle: .milliseconds(20),
                        write: { input in
                            if case .viewport(let cols, let rows, let take) = input {
                                recorder.viewports.append((cols, rows, take))
                            }
                        },
                        release: {})
                    let opened = pane.open(
                        columns: request.cols, rows: request.rows, fitting: handler.takesSizeOnOpen())
                    pane.receive(CmuxGrid(
                        surfaceID: "surface-swiftui-rot", columns: request.cols, rows: request.rows,
                        rowSpans: []))
                    return opened
                }
                try await handler.runEndingSession(session)
            })
        store.setViewed(true)

        let window = UIWindow(windowScene: scene)
        var screen = TerminalScreenView(feed: store.feed)
        screen.retention = retention
        screen.onSizeChanged = { cols, rows in store.viewDidResize(cols: cols, rows: rows) }
        screen.canDeliverSizeReport = { true }
        let rootView = NavigationSplitView(preferredCompactColumn: .constant(.detail)) {
            Text("Sidebar")
        } detail: {
            AgentDetailViewport(window: window) {
                screen
            }
        }
        let host = UIHostingController(rootView: rootView)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            retention.clear()
            window.isHidden = true
            appWindow.makeKeyAndVisible()
            Task { @MainActor in await store.stop() }
        }

        do {
            try await rotateScene(to: .portrait)
            let pDeadline = ContinuousClock.now + .seconds(5)
            while recorder.viewports.isEmpty, ContinuousClock.now < pDeadline {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            let portrait = try #require(recorder.viewports.last)
            let afterPortraitCount = recorder.viewports.count

            try await rotateScene(to: .landscapeRight)
            let lDeadline = ContinuousClock.now + .seconds(5)
            while recorder.viewports.count == afterPortraitCount || (recorder.viewports.last?.cols ?? 0) <= portrait.cols,
                  ContinuousClock.now < lDeadline
            {
                try await Task.sleep(for: .milliseconds(25))
            }
            let landscape = try #require(recorder.viewports.last)
            #expect(landscape.cols > portrait.cols, "SwiftUI rotation landscape cols=\(landscape) vs portrait=\(portrait)")
            #expect(landscape.rows < portrait.rows, "SwiftUI rotation landscape rows=\(landscape) vs portrait=\(portrait)")
        } catch {
            try? await rotateScene(to: originalOrientation)
            throw error
        }
        try? await rotateScene(to: originalOrientation)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func realSceneRotationDeliversLandscapeAndPortraitDimensionsToCmuxAttach() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let appWindow = try #require(scene.keyWindow)
        let originalOrientation: UIInterfaceOrientation = {
            if #available(iOS 26, *) { return scene.effectiveGeometry.interfaceOrientation }
            return scene.interfaceOrientation
        }()

        func rotateScene(to desired: UIInterfaceOrientation) async throws {
            let mask = UIInterfaceOrientationMask(rawValue: 1 << desired.rawValue)
            var refusal: String?
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { refusal = $0.localizedDescription }
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let current: UIInterfaceOrientation = {
                    if #available(iOS 26, *) { return scene.effectiveGeometry.interfaceOrientation }
                    return scene.interfaceOrientation
                }()
                let size = appWindow.bounds.size
                if current == desired, (size.width > size.height) == desired.isLandscape,
                   appWindow.rootViewController?.transitionCoordinator == nil
                {
                    return
                }
                if refusal != nil { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            Issue.record("Scene did not rotate to \(desired.rawValue): refusal=\(refusal ?? "none") bounds=\(appWindow.bounds)")
        }

        @MainActor final class ViewportRecorder {
            var viewports: [(cols: Int, rows: Int, take: Bool)] = []
        }
        let recorder = ViewportRecorder()
        let store = AttachTerminalStore(
            target: .agentPane("surface-rot"),
            runTerminal: { request, handler in
                let session = await MainActor.run {
                    let pane = CmuxPaneAttach(
                        surfaceID: "surface-rot",
                        sizeSettle: .milliseconds(20),
                        write: { input in
                            if case .viewport(let cols, let rows, let take) = input {
                                recorder.viewports.append((cols, rows, take))
                            }
                        },
                        release: {})
                    let opened = pane.open(
                        columns: request.cols, rows: request.rows, fitting: handler.takesSizeOnOpen())
                    pane.receive(CmuxGrid(
                        surfaceID: "surface-rot", columns: request.cols, rows: request.rows,
                        rowSpans: []))
                    return opened
                }
                try await handler.runEndingSession(session)
            })
        store.setViewed(true)

        let window = UIWindow(windowScene: scene)
        let rootVC = UIViewController()
        let view = TerminalScreenView.makeConfiguredTerminal(
            onSizeChanged: { cols, rows in store.viewDidResize(cols: cols, rows: rows) },
            fontSize: 12)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.frame = rootVC.view.bounds
        rootVC.view.addSubview(view)
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            appWindow.makeKeyAndVisible()
            Task { @MainActor in await store.stop() }
        }

        do {
            try await rotateScene(to: .portrait)
            let pDeadline = ContinuousClock.now + .seconds(5)
            while recorder.viewports.isEmpty, ContinuousClock.now < pDeadline {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            let portrait = try #require(recorder.viewports.last)
            let afterPortraitCount = recorder.viewports.count

            try await rotateScene(to: .landscapeRight)
            let lDeadline = ContinuousClock.now + .seconds(5)
            while recorder.viewports.count == afterPortraitCount || (recorder.viewports.last?.cols ?? 0) <= portrait.cols,
                  ContinuousClock.now < lDeadline
            {
                try await Task.sleep(for: .milliseconds(25))
            }
            let landscape = try #require(recorder.viewports.last)
            #expect(landscape.cols > portrait.cols, "Expected landscape cols > portrait cols (\(landscape) vs \(portrait))")
            #expect(landscape.rows < portrait.rows, "Expected landscape rows < portrait rows (\(landscape) vs \(portrait))")

            let afterLandscapeCount = recorder.viewports.count
            try await rotateScene(to: .portrait)
            let rDeadline = ContinuousClock.now + .seconds(5)
            while recorder.viewports.count == afterLandscapeCount || (recorder.viewports.last?.cols ?? 999) >= landscape.cols,
                  ContinuousClock.now < rDeadline
            {
                try await Task.sleep(for: .milliseconds(25))
            }
            let returnedPortrait = try #require(recorder.viewports.last)
            #expect(returnedPortrait.cols < landscape.cols)
            #expect(returnedPortrait.rows > landscape.rows)
        } catch {
            try? await rotateScene(to: originalOrientation)
            throw error
        }
        try? await rotateScene(to: originalOrientation)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func duoRegularSplitViewRotationDeliversBothLandscapeAndPortraitToCmuxAttach() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let appWindow = try #require(scene.keyWindow)
        let originalOrientation: UIInterfaceOrientation = {
            if #available(iOS 26, *) { return scene.effectiveGeometry.interfaceOrientation }
            return scene.interfaceOrientation
        }()

        func rotateScene(to desired: UIInterfaceOrientation) async throws {
            let mask = UIInterfaceOrientationMask(rawValue: 1 << desired.rawValue)
            var refusal: String?
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { refusal = $0.localizedDescription }
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let current: UIInterfaceOrientation = {
                    if #available(iOS 26, *) { return scene.effectiveGeometry.interfaceOrientation }
                    return scene.interfaceOrientation
                }()
                let size = appWindow.bounds.size
                if current == desired, (size.width > size.height) == desired.isLandscape,
                   appWindow.rootViewController?.transitionCoordinator == nil
                {
                    return
                }
                if refusal != nil { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            Issue.record("Scene did not rotate to \(desired.rawValue): refusal=\(refusal ?? "none") bounds=\(appWindow.bounds)")
        }

        @MainActor final class Recorder {
            var viewports: [(cols: Int, rows: Int, take: Bool)] = []
            var reportedSizes: [(cols: Int, rows: Int)] = []
            var pane: CmuxPaneAttach?
        }
        let recorder = Recorder()
        let retention = TerminalSurfaceRetention()
        let store = AttachTerminalStore(
            target: .agentPane("surface-duo-rot"),
            runTerminal: { request, handler in
                let session = await MainActor.run {
                    let pane = CmuxPaneAttach(
                        surfaceID: "surface-duo-rot",
                        sizeSettle: .milliseconds(20),
                        write: { input in
                            if case .viewport(let cols, let rows, let take) = input {
                                recorder.viewports.append((cols, rows, take))
                                // Simulate cmux applying the new grid asynchronously
                                Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(15))
                                    recorder.pane?.receive(
                                        CmuxGrid(surfaceID: "surface-duo-rot", columns: cols, rows: rows, rowSpans: []),
                                        sequence: recorder.viewports.count + 1)
                                }
                            }
                        },
                        release: {})
                    recorder.pane = pane
                    let opened = pane.open(
                        columns: request.cols, rows: request.rows,
                        fitting: handler.takesSizeOnOpen(),
                        openingFit: .taken)
                    recorder.viewports.append((request.cols, request.rows, true))
                    pane.receive(
                        CmuxGrid(surfaceID: "surface-duo-rot", columns: request.cols, rows: request.rows, rowSpans: []),
                        sequence: 1)
                    return opened
                }
                try await handler.runEndingSession(session)
            })
        store.setViewed(true)

        let window = UIWindow(windowScene: scene)
        var screen = TerminalScreenView(feed: store.feed)
        screen.retention = retention
        screen.onSizeChanged = { cols, rows in
            recorder.reportedSizes.append((cols, rows))
            store.viewDidResize(cols: cols, rows: rows)
        }
        screen.canDeliverSizeReport = { true }

        let rootView = NavigationSplitView(
            columnVisibility: .constant(.detailOnly),
            preferredCompactColumn: .constant(.detail)
        ) {
            Text("Sidebar")
        } detail: {
            NavigationStack {
                AgentDetailViewport(window: window) {
                    screen
                        .id(store.surfaceID)
                }
                .usesAgentDetailToolbar()
            }
        }
        .navigationSplitViewStyle(.automatic)
        let host = UIHostingController(rootView: rootView)
        host.traitOverrides.horizontalSizeClass = .regular
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            retention.clear()
            window.isHidden = true
            appWindow.makeKeyAndVisible()
            Task { @MainActor in await store.stop() }
        }

        do {
            try await rotateScene(to: .portrait)
            let pDeadline = ContinuousClock.now + .seconds(5)
            while recorder.viewports.isEmpty, ContinuousClock.now < pDeadline {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            let portrait = try #require(recorder.viewports.last)
            let afterPortraitCount = recorder.viewports.count

            try await rotateScene(to: .landscapeRight)
            let lDeadline = ContinuousClock.now + .seconds(5)
            while recorder.viewports.count == afterPortraitCount || (recorder.viewports.last?.cols ?? 0) <= portrait.cols,
                  ContinuousClock.now < lDeadline
            {
                try await Task.sleep(for: .milliseconds(25))
            }
            let landscape = try #require(recorder.viewports.last)
            #expect(
                landscape.cols > portrait.cols,
                "Duo regular split portrait->landscape failed: reported=\(recorder.reportedSizes) viewports=\(recorder.viewports)")

            let afterLandscapeCount = recorder.viewports.count
            try await rotateScene(to: .portrait)
            let rDeadline = ContinuousClock.now + .seconds(5)
            while recorder.viewports.count == afterLandscapeCount || (recorder.viewports.last?.cols ?? 999) >= landscape.cols,
                  ContinuousClock.now < rDeadline
            {
                try await Task.sleep(for: .milliseconds(25))
            }
            let returnedPortrait = try #require(recorder.viewports.last)
            #expect(
                returnedPortrait.cols < landscape.cols,
                "Duo regular split landscape->portrait failed: reported=\(recorder.reportedSizes) viewports=\(recorder.viewports)")
        } catch {
            try? await rotateScene(to: originalOrientation)
            throw error
        }
        try? await rotateScene(to: originalOrientation)
    }

    /// A view bound to a live cmux pane, in a window of its own.
    @MainActor
    private final class CmuxBoundTerminal {
        private(set) var reports: [TerminalGridSize] = []
        let pane = CmuxPaneAttach(surfaceID: "surface-bound", write: { _ in }, release: {})
        let controller = TerminalInputController()
        let session: TerminalAttachSession
        let view: HeelerTerminalView
        private let window: UIWindow
        private let appWindow: UIWindow?

        init(scene: UIWindowScene) {
            appWindow = scene.keyWindow
            let session = pane.open()
            self.session = session
            window = UIWindow(windowScene: scene)
            view = TerminalScreenView.makeConfiguredTerminal(fontSize: 12)
            let generation = controller.beginSession(writer: { session.send($0) }, cmuxPane: pane)
            controller.sessionDidBecomeLive(generation)
            let owner = UIViewController()
            window.rootViewController = owner
            window.makeKeyAndVisible()
            view.frame = CGRect(x: 0, y: 0, width: 360, height: 600)
            owner.view.addSubview(view)
            view.updateCallbacks(
                onSizeChanged: { [weak self] in self?.reports.append(TerminalGridSize(columns: $0, rows: $1)) },
                onViewportTextChanged: nil, onSend: nil, onScroll: nil, onPaste: nil)
            view.inputController = controller
        }

        func paint() {
            pane.receive(
                CmuxGrid(
                    surfaceID: "surface-bound", columns: 40, rows: 12, activeScreen: .alternate,
                    rowSpans: (0..<12).map { .init(row: $0, column: 0, text: "row \($0)") }),
                sequence: 1)
        }

        /// Waits until a grid was reported and none has followed for half a second.
        func settledReports() async throws -> [TerminalGridSize] {
            let deadline = ContinuousClock.now + .seconds(10)
            var seen = -1
            while ContinuousClock.now < deadline, reports.isEmpty || seen != reports.count {
                seen = reports.count
                view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(500))
            }
            return reports
        }

        func close() async {
            window.isHidden = true
            appWindow?.makeKeyAndVisible()
            await session.end()
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func aHeightAnimationOverACmuxPaneReportsOnlyTheGridItSettlesOn() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let terminal = CmuxBoundTerminal(scene: scene)
        let opening = try await terminal.settledReports()
        let tall = try #require(opening.last)

        for height in stride(from: 580, through: 300, by: -20) {
            terminal.view.frame.size.height = CGFloat(height)
            terminal.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
        let animated = try await terminal.settledReports().dropFirst(opening.count)
        let short = try #require(animated.first)
        #expect(short.columns == tall.columns)
        #expect(short.rows < tall.rows)
        #expect(short == terminal.view.measuredGrid)
        #expect(Set(animated.map(\.rows)) == [short.rows], "reported \(animated.map(\.rows))")
        await terminal.close()
    }

    @MainActor
    @Test func ghosttyDrawsOnlyWhereItIsSeen() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let terminal = CmuxBoundTerminal(scene: scene)
        let view = terminal.view
        view.layoutIfNeeded()
        #expect(view.isGhosttyVisible)

        terminal.paint()
        #expect(!view.isGhosttyVisible)

        view.pauseOffscreenResources()
        #expect(!view.isGhosttyVisible)
        view.resumeOnscreenResources()
        #expect(view.isGhosttyVisible)

        // The pane binds again, covers Ghostty again, and uncovers it when it goes.
        view.inputController = nil
        view.inputController = terminal.controller
        #expect(!view.isGhosttyVisible)
        view.inputController = nil
        #expect(view.isGhosttyVisible)
        await terminal.close()
    }

    @MainActor
    @Test func blockedSizeDeliveryClearsLastDeliveredSoReappearingViewDelivers() {
        var delivered: [TerminalGridSize] = []
        var canDeliver = true
        let bridge = TerminalSessionCallbackBridge(
            onSizeChanged: { cols, rows in
                delivered.append(TerminalGridSize(columns: cols, rows: rows))
            },
            onViewportTextChanged: nil,
            onSend: nil,
            onScroll: nil,
            onPaste: nil)
        bridge.canDeliverSizeReport = { canDeliver }

        bridge.reportSettledSize(columns: 114, rows: 52)
        #expect(bridge.lastDeliveredGridSize == TerminalGridSize(columns: 114, rows: 52))

        canDeliver = false
        bridge.reportSettledSize(columns: 160, rows: 38)
        #expect(bridge.lastDeliveredGridSize == nil)
        #expect(delivered == [TerminalGridSize(columns: 114, rows: 52)])

        canDeliver = true
        bridge.reportSettledSize(columns: 160, rows: 38)
        #expect(bridge.lastDeliveredGridSize == TerminalGridSize(columns: 160, rows: 38))
        #expect(delivered == [TerminalGridSize(columns: 114, rows: 52), TerminalGridSize(columns: 160, rows: 38)])
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func multilineComposerHeightStepsCoalesceIntoOneResize() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let terminal = CmuxBoundTerminal(scene: scene)
        let opening = try await terminal.settledReports()
        let tall = try #require(opening.last)

        terminal.view.frame.size.height = 540
        terminal.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(180))
        terminal.view.frame.size.height = 480
        terminal.view.layoutIfNeeded()

        let animated = try await terminal.settledReports().dropFirst(opening.count)
        let short = try #require(animated.first)
        #expect(short.columns == tall.columns)
        #expect(short.rows < tall.rows)
        #expect(Set(animated.map(\.rows)) == [short.rows], "reported \(animated.map(\.rows))")
        await terminal.close()
    }
}
