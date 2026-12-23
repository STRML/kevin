import SwiftUI
import UIKit
import Testing

@testable import Heeler

@Suite("Input shortcut strip presentation")
struct InputShortcutStripPresentationTests {
    @MainActor @Test func selectedKeysRoundTripInOrderAndReset() throws {
        let suite = "quick-keys-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = AppStorage<TerminalKeyConfiguration>(
            wrappedValue: TerminalKeyConfiguration(), TerminalKeyConfiguration.defaultsKey, store: defaults)
        let initial = storage.wrappedValue
        var edited = initial
        edited.remove(.key(.tab))
        edited.add(.key(.function(.f5)))
        edited.add(.key(.function(.f5)))
        edited.move(from: IndexSet(integer: edited.items.count - 1), to: 0)
        storage.wrappedValue = edited
        let restored = AppStorage<TerminalKeyConfiguration>(
            wrappedValue: TerminalKeyConfiguration(), TerminalKeyConfiguration.defaultsKey, store: defaults)
        #expect(restored.wrappedValue.items == [.key(.function(.f5))] + initial.items.filter { $0 != .key(.tab) })
        storage.wrappedValue = TerminalKeyConfiguration()
        let reset = AppStorage<TerminalKeyConfiguration>(
            wrappedValue: TerminalKeyConfiguration(rawValue: ""), TerminalKeyConfiguration.defaultsKey, store: defaults)
        #expect(reset.wrappedValue == initial)
    }

    @Test func unsupportedAndDuplicateIDsAreIgnoredAndAnEmptySelectionIsKept() {
        let loaded = TerminalKeyConfiguration(rawValue: "unknown,tab,option,tab,keyboard,more")
        #expect(loaded.items == [.key(.tab), .modifier(.option)])
        #expect(TerminalKeyConfiguration(rawValue: "").items.isEmpty)
        #expect(InputShortcutStripPresentation(surface: .directInput, keys: loaded).items
            == [.key(.tab), .modifier(.option), .more])
    }

    @MainActor @Test func everyAgentKeyUsesTheSameSquareTouchFrame() {
        let control = TerminalKeyboardControl()
        for percent in [50, 100, 400] {
            let metrics = TerminalKeyMetrics(percent: percent)
            let row = AgentTerminalKeyStrip(
                surface: .directInput, percent: percent, keyboardControl: control,
                sendKey: { _ in }, paste: { _ in }) { Image(systemName: "ellipsis") }
            for item in [.more, .edit] + TerminalKeyConfiguration.available {
                let host = UIHostingController(rootView: row.keyControl(item).fixedSize())
                let size = host.sizeThatFits(in: CGSize(width: 200, height: 200))
                #expect(size == CGSize(width: metrics.target, height: metrics.target))
            }
            for (armed, locked) in [(false, false), (true, false), (true, true)] {
                let host = UIHostingController(rootView: row.face(armed: armed, locked: locked).fixedSize())
                #expect(host.sizeThatFits(in: CGSize(width: 200, height: 200)) == CGSize(width: metrics.face, height: metrics.face))
            }
            #expect(metrics.target >= 44 && metrics.face <= metrics.target)
            if percent == 100 { #expect(metrics.face == 40) }
        }
    }

    @MainActor @Test(arguments: [true, false])
    func hostedStripKeepsBothOuterInsetsAtItsFirstAndLastOffsets(useDefaults: Bool) throws {
        let name = "key-row-insets-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(AgentDisplayDensity.compact.rawValue, forKey: AgentDisplayDensity.key)
        if !useDefaults {
            defaults.set("tab", forKey: TerminalKeyConfiguration.defaultsKey)
        }

        let keys = AgentTerminalKeyStrip(surface: .directInput, percent: 100,
            keyboardControl: TerminalKeyboardControl(), sendKey: { _ in }, paste: { _ in }) {
                Image(systemName: "ellipsis")
            }
        let host = UIHostingController(rootView: keys.defaultAppStorage(defaults).environment(\.layoutDirection, .leftToRight))
        host.safeAreaRegions = []
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let owner = UIViewController()
        window.rootViewController = owner
        window.isHidden = false
        defer { window.isHidden = true }
        owner.addChild(host)
        host.view.frame = CGRect(x: 0, y: 70, width: 390, height: 44)
        owner.view.addSubview(host.view)
        host.didMove(toParent: owner)
        window.layoutIfNeeded()
        let scroll = try #require(horizontalScroller(in: host.view))
        let lastOffset = scroll.contentSize.width - scroll.bounds.width
        #expect(useDefaults ? lastOffset > 0 : abs(lastOffset) <= 1)

        for offset in [CGFloat.zero, lastOffset] {
            scroll.setContentOffset(CGPoint(x: offset, y: 0), animated: false)
            window.layoutIfNeeded()
            #expect(abs(scroll.contentOffset.x - offset) <= 1)
            let edges = try paintedEdges(of: host.view)
            // 4 pt outer inset + 2 pt from the 44 pt target to its 40 pt face. A scrolled row
            // clips a key at the edge it is not at, so each end is read only where the row rests on it.
            if offset <= 1 { #expect(abs(edges.leading - 6) <= 1) }
            if abs(offset - lastOffset) <= 1 { #expect(abs(edges.trailing - 6) <= 1) }
        }
    }

    @MainActor private func mount<Content: View>(_ content: Content, size: CGSize, defaults: UserDefaults) throws
        -> (window: UIWindow, view: UIView) {
        let host = UIHostingController(rootView: content.defaultAppStorage(defaults).environment(\.layoutDirection, .leftToRight))
        host.safeAreaRegions = []
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let owner = UIViewController()
        window.rootViewController = owner
        window.isHidden = false
        owner.addChild(host)
        host.view.frame = CGRect(origin: CGPoint(x: 0, y: 70), size: size)
        owner.view.addSubview(host.view)
        host.didMove(toParent: owner)
        window.layoutIfNeeded()
        return (window, host.view)
    }

    @MainActor private func keyStrip(placement: QuickKeyPlacement, control: TerminalKeyboardControl = TerminalKeyboardControl())
        -> AgentTerminalKeyStrip<Image> {
        AgentTerminalKeyStrip(surface: .directInput, percent: 100, keyboardControl: control,
            sendKey: { _ in }, paste: { _ in }, placement: placement) { Image(systemName: "ellipsis") }
    }

    private func defaults(placement: QuickKeyPlacement) throws -> (store: UserDefaults, name: String) {
        let name = "key-placement-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        var keys = TerminalKeyConfiguration()
        keys.placement = placement
        store.set(keys.rawValue, forKey: TerminalKeyConfiguration.defaultsKey)
        store.set(AgentDisplayDensity.compact.rawValue, forKey: AgentDisplayDensity.key)
        return (store, name)
    }

    @MainActor @Test func theBottomRowScrollsOneForOneWithNoPagesOrSnapping() throws {
        let (store, name) = try defaults(placement: .bottom)
        defer { store.removePersistentDomain(forName: name) }
        let (window, view) = try mount(keyStrip(placement: .bottom), size: CGSize(width: 390, height: 44), defaults: store)
        defer { window.isHidden = true }
        let scroll = try #require(horizontalScroller(in: view))
        let metrics = TerminalKeyMetrics(percent: 100)
        let keys = TerminalKeyConfiguration().items.count + 2
        let natural = CGFloat(keys) * metrics.target + CGFloat(keys - 1) * TerminalKeyMetrics.gap
        #expect(abs(scroll.contentSize.width - natural) <= 2 * TerminalKeyMetrics.gap)
        #expect(!scroll.isPagingEnabled)
        #expect(scroll.decelerationRate == .normal)
        for offset in [CGFloat(37), 101.5, 233] {
            scroll.setContentOffset(CGPoint(x: offset, y: 0), animated: false)
            window.layoutIfNeeded()
            #expect(abs(scroll.contentOffset.x - offset) <= 0.5)
        }
    }

    @MainActor @Test func theRightEdgeStandsOneKeyPerRowScrollsVerticallyAndEmptiesTheBottomRow() throws {
        let (store, name) = try defaults(placement: .rightEdge)
        defer { store.removePersistentDomain(forName: name) }
        let metrics = TerminalKeyMetrics(percent: 100)
        let (edgeWindow, edge) = try mount(
            keyStrip(placement: .rightEdge), size: CGSize(width: metrics.target, height: 400), defaults: store)
        defer { edgeWindow.isHidden = true }
        let column = try #require(scroller(in: edge) { $0.contentSize.height > $0.bounds.height })
        let keys = TerminalKeyConfiguration().items.count + 2
        let natural = CGFloat(keys) * metrics.target + CGFloat(keys - 1) * TerminalKeyMetrics.gap
        #expect(abs(column.contentSize.height - natural) <= 2 * TerminalKeyMetrics.gap)
        #expect(column.contentSize.width <= column.bounds.width + 1)
        #expect(!column.isPagingEnabled)
        for offset in [CGFloat(29), 140.5] {
            column.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            edgeWindow.layoutIfNeeded()
            #expect(abs(column.contentOffset.y - offset) <= 0.5)
        }

        let (rowWindow, row) = try mount(keyStrip(placement: .bottom), size: CGSize(width: 390, height: 44), defaults: store)
        defer { rowWindow.isHidden = true }
        #expect(horizontalScroller(in: row) == nil)
    }

    @Test func placementDecidesWhichKeyViewShowsAndSurvivesTheSavedForm() {
        var keys = TerminalKeyConfiguration()
        #expect(keys.placement == .bottom)
        #expect(keys.showsBottomRow(custom: false) && !keys.showsEdgeColumn(custom: false))
        #expect(!keys.rawValue.contains("placement"))
        keys.placement = .rightEdge
        #expect(!keys.showsBottomRow(custom: false) && keys.showsEdgeColumn(custom: false))
        #expect(TerminalKeyConfiguration(rawValue: keys.rawValue) == keys)
        keys.setKeyRow(false, custom: false)
        #expect(!keys.showsBottomRow(custom: false) && !keys.showsEdgeColumn(custom: false))
        #expect(TerminalKeyConfiguration(rawValue: "tab|placement=sideways").placement == .bottom)
    }

    @MainActor @Test(arguments: [QuickKeyPlacement.bottom, .rightEdge])
    func theFirstKeyInTheScrollingStripArmsItsModifierWhenActivated(placement: QuickKeyPlacement) throws {
        let (store, name) = try defaults(placement: placement)
        defer { store.removePersistentDomain(forName: name) }
        let control = TerminalKeyboardControl()
        let size = placement == .bottom ? CGSize(width: 390, height: 44) : CGSize(width: 44, height: 400)
        let (window, view) = try mount(keyStrip(placement: placement, control: control), size: size, defaults: store)
        defer { window.isHidden = true }
        let key = try #require(accessibilityElement(labeled: "Control", in: view))
        #expect(!control.isModifierArmed(.control))
        #expect(key.accessibilityActivate())
        #expect(control.isModifierArmed(.control))
    }

    @MainActor private func accessibilityElement(labeled label: String, in root: NSObject) -> NSObject? {
        if root.isAccessibilityElement, root.accessibilityLabel == label { return root }
        for case let child as NSObject in root.accessibilityElements ?? [] {
            if let found = accessibilityElement(labeled: label, in: child) { return found }
        }
        for child in (root as? UIView)?.subviews ?? [] {
            if let found = accessibilityElement(labeled: label, in: child) { return found }
        }
        return nil
    }

    @MainActor private func scroller(in view: UIView, where match: (UIScrollView) -> Bool) -> UIScrollView? {
        if let scroll = view as? UIScrollView, match(scroll) { return scroll }
        for child in view.subviews {
            if let scroll = scroller(in: child, where: match) { return scroll }
        }
        return nil
    }

    @MainActor private func horizontalScroller(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews {
            if let scroll = horizontalScroller(in: child) { return scroll }
        }
        return nil
    }

    /// Read the two margins from the actual rendered controls, including the pinned keyboard.
    @MainActor private func paintedEdges(of view: UIView) throws -> (leading: Int, trailing: Int) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let width = Int(view.bounds.width)
        let scan = try #require(CGContext(data: nil, width: width, height: 1, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let bitmap = try #require(image.cgImage)
        scan.draw(bitmap, in: view.bounds.offsetBy(dx: 0, dy: -view.bounds.midY))
        let data = try #require(scan.data)
        let pixels = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt32.self), count: width)
        let leading = try #require(pixels.firstIndex { $0 != pixels[0] })
        let trailing = try #require(pixels.lastIndex { $0 != pixels[0] })
        return (leading, width - 1 - trailing)
    }

    @Test func legacyShortcutsKeepKeyboardDefaultsAndPreferencesRoundTrip() {
        var settings = TerminalKeyConfiguration(rawValue: "tab,escape")
        #expect(settings.showsKeyRow(custom: false))
        #expect(!settings.showsKeyRow(custom: true))
        #expect(settings.navigationAtTopWhileTyping)
        #expect(settings.keyboardHeight == .standard)
        for row in CustomKeyboardRow.allCases { #expect(settings.visibility(of: row) == .shown) }
        settings.setKeyRow(false, custom: false)
        settings.setKeyRow(true, custom: true)
        settings.navigationAtTopWhileTyping = false
        settings.keyboardHeight = .tall
        settings.setVisibility(.toggle, of: .agentNavigation)
        settings.setVisibility(.hidden, of: .numbers)
        let restored = TerminalKeyConfiguration(rawValue: settings.rawValue)
        #expect(restored == settings)
        #expect(restored.items == [.key(.tab), .key(.escape)])
        #expect(!restored.showsKeyRow(custom: false) && restored.showsKeyRow(custom: true))
        #expect(!restored.visibleRows(in: .agent, expanded: false).contains(.agentNavigation))
        #expect(restored.visibleRows(in: .agent, expanded: true).contains(.agentNavigation))
        #expect(!restored.visibleRows(in: .terminal, expanded: true).contains(.numbers))
    }

    @Test func customDockHeightLeavesTheSystemKeyboardFootprintAlone() {
        let heights = CustomKeyboardHeight.allCases.map { height in
            AgentComposerKeyboardLayout(currentHeight: 0, lastPresentedHeight: 300,
                presentation: .tools, keyboardHeight: height).contentInset
        }
        #expect(heights[0] < heights[1] && heights[1] < heights[2])
        #expect(heights[1] == 300)
        let system = AgentComposerKeyboardLayout(currentHeight: 300, lastPresentedHeight: 300,
            presentation: .system, keyboardHeight: .tall)
        #expect(system.contentInset == 300)
    }

    @MainActor @Test func hidingTheQuickKeysReleasesOnlyTheirHeight() {
        func height(shown: Bool) -> CGFloat {
            let chrome = VStack(spacing: 0) {
                TerminalQuickRowSlot(shown: shown) { Color.clear.frame(height: 48) }
                Color.clear.frame(height: 44)
            }
            return UIHostingController(rootView: chrome).sizeThatFits(in: CGSize(width: 390, height: 400)).height
        }
        #expect(height(shown: true) == 92)
        #expect(height(shown: false) == 44)
    }

    @MainActor @Suite(.serialized)
    struct HostedTypingNavigation {
        @Test(arguments: [50, 100, 400], [false, true])
        func pasteHasTheSameRoundedSquareAsItsNeighbor(percent: Int, dark: Bool) throws {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            let previous = scene.keyWindow
            let metrics = TerminalKeyMetrics(percent: percent)
            let row = AgentTerminalKeyStrip(surface: .directInput, percent: percent, keyboardControl: .init(),
                sendKey: { _ in }, paste: { _ in }) { EmptyView() }
            let pair = HStack(spacing: 0) {
                row.keyControl(.paste)
                row.keyControl(.key(.tab))
            }
            .fixedSize()
            .background(Color(uiColor: .secondarySystemBackground))
            .environment(\.layoutDirection, .leftToRight)
            let host = UIHostingController(rootView: pair)
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; previous?.makeKey() }
            window.layoutIfNeeded()
            let slot = try #require(Self.descendant(PinnedPasteView.self, in: host.view))
            let native = try #require(Self.descendant(UIPasteControl.self, in: slot))
            let target = slot.convert(slot.bounds, to: host.view)
            let face = native.convert(native.bounds, to: host.view)
            #expect(slot.bounds.size == CGSize(width: metrics.target, height: metrics.target))
            #expect(abs(face.width - metrics.face) < 0.1 && abs(face.height - metrics.face) < 0.1)
            #expect(native.configuration.cornerStyle == .fixed)
            #expect(abs(native.configuration.cornerRadius * native.transform.a - metrics.radius) < 0.1)
            #expect(native.configuration.baseBackgroundColor == PinnedPasteControl.keyCapFill.resolvedColor(with: slot.traitCollection))

            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let bitmap = try #require(image.cgImage)
            func rgb(at dx: CGFloat, _ dy: CGFloat, neighbor: Bool = false) throws -> [Int] {
                let x = floor(target.midX + dx + (neighbor ? metrics.target : 0))
                let y = floor(target.midY + dy)
                let sample = try #require(bitmap.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
                let pixel = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                    bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                pixel.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let bytes = try #require(pixel.data).assumingMemoryBound(to: UInt8.self)
                return [Int(bytes[0]), Int(bytes[1]), Int(bytes[2])]
            }
            let insetEdge = metrics.face / 2 - 4
            let edge = try rgb(at: insetEdge, 0, neighbor: true)
            let corner = metrics.target / 2 - 1
            let outside = try rgb(at: corner, corner, neighbor: true)
            try #require(edge != outside, "Reference key must show both its face and the row behind its corner")
            for (dx, dy) in [(insetEdge, CGFloat.zero), (insetEdge, insetEdge), (corner, corner)] {
                let paste = try rgb(at: dx, dy)
                let tab = try rgb(at: dx, dy, neighbor: true)
                #expect(zip(paste, tab).allSatisfy { abs($0 - $1) <= 3 },
                        "Paste \(paste), Tab \(tab) at (\(dx), \(dy)), \(percent)%, dark \(dark)")
            }
            // Hit-test the enabled key even when the simulator's clipboard is empty.
            native.isEnabled = true
            for x in [CGFloat(0.5), slot.bounds.midX, slot.bounds.maxX - 0.5] {
                let point = slot.convert(CGPoint(x: x, y: slot.bounds.midY), to: window)
                let receiver = try #require(window.hitTest(point, with: nil))
                #expect(receiver === native || receiver.isDescendant(of: native), "Paste hit \(point) reached \(receiver)")
            }
        }

        @Test(arguments: [false, true])
        func pasteRendersAVisibleGlyphForEmptyAndNonEmptyClipboards(dark: Bool) throws {
            let pasteboard = UIPasteboard.withUniqueName()
            defer { UIPasteboard.remove(withName: pasteboard.name) }
            pasteboard.items = []
            try #require(!pasteboard.hasStrings)

            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previous = scene.keyWindow
            let window = UIWindow(windowScene: scene)
            let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
            window.overrideUserInterfaceStyle = dark ? .dark : .light

            let metrics = TerminalKeyMetrics(percent: 100)
            let slot = PinnedPasteView(
                backgroundColor: PinnedPasteControl.keyCapFill.resolvedColor(with: traits),
                foregroundColor: UIColor.label.resolvedColor(with: traits),
                keyMetrics: metrics,
                hasPasteableText: { pasteboard.hasStrings },
                paste: { _ in })
            let container = UIView(frame: CGRect(x: 0, y: 0, width: metrics.target, height: metrics.target))
            container.backgroundColor = UIColor.secondarySystemBackground.resolvedColor(with: traits)
            slot.frame = container.bounds
            container.addSubview(slot)

            let controller = UIViewController()
            controller.view.addSubview(container)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true; previous?.makeKey() }
            window.layoutIfNeeded()

            let native = try #require(Self.descendant(UIPasteControl.self, in: slot))
            #expect(slot.isShowingFallbackGlyphForTesting)
            #expect(native.isHidden)
            #expect(slot.disabledGlyphImageForTesting != nil)

            func hasVisibleGlyph(in host: UIView) throws -> Bool {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let image = UIGraphicsImageRenderer(bounds: host.bounds, format: format).image { _ in
                    host.drawHierarchy(in: host.bounds, afterScreenUpdates: true)
                }
                let bitmap = try #require(image.cgImage)
                let pixel = try #require(CGContext(
                    data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                let bytes = try #require(pixel.data).assumingMemoryBound(to: UInt8.self)
                func rgb(x: CGFloat, y: CGFloat) -> [Int]? {
                    guard let sample = bitmap.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
                    pixel.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    return [Int(bytes[0]), Int(bytes[1]), Int(bytes[2])]
                }
                let center = CGPoint(x: floor(host.bounds.midX), y: floor(host.bounds.midY))
                let bg = try #require(rgb(x: center.x + 13, y: center.y))
                for dy in -8...8 {
                    for dx in -8...8 {
                        guard let sample = rgb(x: center.x + CGFloat(dx), y: center.y + CGFloat(dy)) else { continue }
                        let delta = max(
                            abs(sample[0] - bg[0]),
                            abs(sample[1] - bg[1]),
                            abs(sample[2] - bg[2]))
                        if delta >= 15 { return true }
                    }
                }
                return false
            }

            #expect(try hasVisibleGlyph(in: container))

            // Non-text pasteboard contents (e.g. an image) still keep the dimmed fallback glyph visible.
            let sampleImage = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { ctx in
                UIColor.systemBlue.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            }
            pasteboard.image = sampleImage
            NotificationCenter.default.post(name: UIPasteboard.changedNotification, object: pasteboard)
            #expect(!pasteboard.hasStrings)
            #expect(slot.isShowingFallbackGlyphForTesting)
            #expect(native.isHidden)

            // Non-empty text on the pasteboard reveals UIPasteControl at full label opacity.
            pasteboard.string = "hello"
            NotificationCenter.default.post(name: UIPasteboard.changedNotification, object: pasteboard)
            #expect(pasteboard.hasStrings)
            #expect(!slot.isShowingFallbackGlyphForTesting)
            #expect(!native.isHidden)
            #expect(native.configuration.displayMode == .iconOnly)
            #expect(native.configuration.baseForegroundColor == UIColor.label.resolvedColor(with: traits))

            // Clearing the pasteboard restores the dimmed fallback glyph immediately.
            pasteboard.items = []
            NotificationCenter.default.post(name: UIPasteboard.removedNotification, object: pasteboard)
            #expect(!pasteboard.hasStrings)
            #expect(slot.isShowingFallbackGlyphForTesting)
            #expect(native.isHidden)

            // Shell Terminal capsule paste button (`keyMetrics == nil`) also keeps a visible glyph when empty.
            let shellBg = UIColor.secondarySystemBackground.resolvedColor(with: traits)
            let shellSlot = PinnedPasteView(
                backgroundColor: shellBg,
                foregroundColor: UIColor.label.resolvedColor(with: traits),
                keyMetrics: nil,
                hasPasteableText: { pasteboard.hasStrings },
                paste: { _ in })
            let shellContainer = UIView(frame: CGRect(
                x: 0, y: 50, width: InputChromeLayout.pasteControlSide, height: InputChromeLayout.pasteControlSide))
            shellContainer.backgroundColor = shellBg
            shellSlot.frame = shellContainer.bounds
            shellContainer.addSubview(shellSlot)
            controller.view.addSubview(shellContainer)
            window.layoutIfNeeded()
            #expect(shellSlot.isShowingFallbackGlyphForTesting)
            #expect(shellSlot.disabledGlyphImageForTesting != nil)
            #expect(try hasVisibleGlyph(in: shellContainer))

            // When image pasting is wired, an image-only clipboard enables the paste control
            // and registers UIImage type identifiers on pasteConfiguration.
            let imageSlot = PinnedPasteView(
                backgroundColor: shellBg,
                foregroundColor: UIColor.label.resolvedColor(with: traits),
                keyMetrics: nil,
                hasPasteableText: { false },
                hasPasteableImage: { true },
                paste: { _ in },
                pasteImage: { _ in })
            imageSlot.refreshPasteAvailability()
            #expect(!imageSlot.isShowingFallbackGlyphForTesting)
            #expect(imageSlot.pasteConfiguration?.acceptableTypeIdentifiers.contains("public.png") == true)
        }

        #if DEBUG && targetEnvironment(simulator) && compiler(>=6.4)
        @available(iOS 27.1, *)
        @Test(.enabled(if: ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4"))
        func foldedDuoTerminalAndBothInputRowsReachTheWindowSafeEdges() async throws {
            try await checkTerminalLayout(onDuoCover: true)
        }

        @available(iOS 27.1, *)
        @Test(.enabled(if: ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] != "iPhone19,4"))
        func narrowNonDuoPhoneKeepsItsVerticalToolbarReservation() async throws {
            try await checkTerminalLayout(onDuoCover: false)
        }

        @available(iOS 27.1, *)
        private func checkTerminalLayout(onDuoCover: Bool) async throws {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previous = scene.keyWindow
            let window = UIWindow(windowScene: scene)
            let panel = scene.screen.nativeBounds.size
            if onDuoCover {
                try #require([panel.width, panel.height].sorted() == [1398, 2034], "Fold the Duo. Active panel \(panel)")
                try #require([window.bounds.width, window.bounds.height].sorted() == [466, 678], "Duo window \(window.bounds)")
            } else {
                try #require([panel.width, panel.height].sorted() != [1398, 2034])
                window.traitOverrides.userInterfaceIdiom = .phone
                window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
            }

            let sample = DemoScreenshotComposition.make()
            let console = sample.console
            console.setHosts(sample.hosts.hosts)
            defer { console.setHosts([]) }
            await console.resume()
            let inventoryDeadline = ContinuousClock.now + .seconds(5)
            while !console.agents.contains(where: { $0.agent.name == "reviewer" }) && ContinuousClock.now < inventoryDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let agent = try #require(console.agents.first { $0.agent.name == "reviewer" })
            let suite = "duo-layout-" + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(AgentDisplayDensity.compact.rawValue, forKey: AgentDisplayDensity.key)
            var keys = TerminalKeyConfiguration()
            keys.showsNativeRow = true
            defaults.set(keys.rawValue, forKey: TerminalKeyConfiguration.defaultsKey)
            sample.inputMode.select(.direct)
            sample.detailSurface.select(.terminal)
            let detail = AgentDetailView(
                agent: agent, console: console, terminal: .init(themes: sample.terminalThemes, zoom: sample.terminalZoom,
                    fonts: sample.terminalFonts, snippets: sample.snippets), inputMode: sample.inputMode,
                detailSurface: sample.detailSurface, hosts: sample.hosts.hosts, activity: sample.activity,
                keyboardHandoff: TerminalKeyboardHandoff(hardwareKeyboard: HardwareKeyboard { false }),
                keyboardInset: TerminalKeyboardInset(), stage: .init(isVisible: { true }, terminalAccess: { .holds }),
                onSwitch: { _ in }, onClosed: {})
                .environment(\.showsDetailBackButton, true)
            let host = UIHostingController(rootView: NavigationStack {
                if onDuoCover {
                    detail.readsVerticalToolbar()
                } else {
                    detail.environment(\.usesVerticalToolbar, true)
                }
            }.defaultAppStorage(defaults).transaction { $0.disablesAnimations = true })
            if !onDuoCover {
                // Match the cover's window size while keeping this phone's native panel and bar.
                host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 24, right: 80)
            }
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                previous?.makeKeyAndVisible()
            }

            var frames: [String: CGRect] = [:]
            var previousFrames: [String: CGRect] = [:]
            let headerLabels = onDuoCover ? ["Back", "Show Chat", "More"] : []
            let labels = headerLabels + ["Control", "Hide quick key row", "Show keyboard"]
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                window.layoutIfNeeded()
                frames.removeAll(keepingCapacity: true)
                let controls = Self.controls(in: window, visibleIn: window)
                for label in labels {
                    let control = label == "More" ? controls["agent.header.more"] ?? controls[label] : controls[label]
                    if let control {
                        frames[label] = window.convert(control.accessibilityFrame, from: window.screen.coordinateSpace)
                    }
                }
                if let grid = Self.descendant(HeelerTerminalView.self, in: host.view),
                   let chips = Self.descendant(TerminalAgentSwitcherBar.self, in: host.view) {
                    frames["Ghostty"] = grid.convert(grid.bounds, to: window)
                    frames["Chips"] = chips.convert(chips.bounds, to: window)
                }
                if frames.count == labels.count + 2 && frames == previousFrames { break }
                previousFrames = frames
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            let safe = window.bounds.inset(by: window.safeAreaInsets)
            let hostSafe = host.view.convert(host.view.safeAreaLayoutGuide.layoutFrame, to: window)
            let evidence = "cover=\(onDuoCover) panel=\(panel) window=\(window.bounds) windowInsets=\(window.safeAreaInsets) hostSafe=\(hostSafe) frames=\(frames)"
            print("AGENT_DETAIL_GEOMETRY \(evidence)")
            let grid = try #require(frames["Ghostty"], "\(evidence)")
            let chips = try #require(frames["Chips"], "\(evidence)")
            let first = try #require(frames["Control"], "\(evidence)")
            let quickToggle = try #require(frames["Hide quick key row"], "\(evidence)")
            let keyboard = try #require(frames["Show keyboard"], "\(evidence)")
            if onDuoCover {
                let back = try #require(frames["Back"], "\(evidence)")
                let chat = try #require(frames["Show Chat"], "\(evidence)")
                let more = try #require(frames["More"], "\(evidence)")
                #expect(abs(back.midY - chat.midY) <= 2 && abs(chat.midY - more.midY) <= 2, "\(evidence)")
                #expect(back.maxX <= chat.minX + 1 && chat.maxX <= more.minX + 1, "\(evidence)")
                #expect(grid.minY >= max(back.maxY, chat.maxY, more.maxY) - 1, "\(evidence)")
                let statusFrame = try #require(scene.statusBarManager?.statusBarFrame)
                let status = window.convert(statusFrame, from: scene.coordinateSpace)
                #expect(status.width > status.height && grid.minY >= status.maxY - 1, "Status \(status). \(evidence)")
                if window.bounds.height > window.bounds.width {
                    #if compiler(>=6.4)
                    if #available(iOS 27.1, *) {
                        let region = UIView.LayoutRegion.bar(onEdge: UIRectEdge.top, extent: 44)
                        let allowed = window.bounds.inset(by: window.edgeInsets(for: region))
                        for control in [back, chat, more] {
                            #expect(allowed.insetBy(dx: -0.5, dy: -0.5).contains(control), "Free status band \(allowed). \(evidence)")
                        }
                        #expect(allowed.maxY <= safe.minY + 1, "Header must share the status band. \(evidence)")
                    }
                    #endif
                    #expect(safe.width > window.bounds.width * 0.9, "\(evidence)")
                }
            } else {
                try #require(hostSafe.maxX <= safe.maxX - 79 && hostSafe.maxY <= safe.maxY - 23, "\(evidence)")
            }
            let expected = onDuoCover ? safe : hostSafe
            #expect(abs(grid.minX - expected.minX) <= 1 && abs(grid.maxX - expected.maxX) <= 1, "\(evidence)")
            let margin = AgentDisplayDensity.compact.horizontalInset
            #expect(abs(first.minX - margin - expected.minX) <= 1, "\(evidence)")
            #expect(abs(quickToggle.minX - expected.minX) <= 1 && abs(chips.minX - quickToggle.maxX) <= 1 && abs(keyboard.maxX + 8 - expected.maxX) <= 1, "\(evidence)")
            #expect(abs(chips.maxY - expected.maxY) <= 1, "\(evidence)")
            for label in labels {
                let frame = try #require(frames[label])
                let center = CGPoint(x: frame.midX, y: frame.midY)
                let receiver = try #require(window.hitTest(center, with: nil))
                if label == "Control" {
                    // SwiftUI handles this key in the row's scroll container.
                    var ancestor: UIView? = receiver
                    while ancestor != nil && !(ancestor is UIScrollView) { ancestor = ancestor?.superview }
                    let scroller = try #require(ancestor as? UIScrollView)
                    let scrollFrame = scroller.convert(scroller.bounds, to: window)
                    #expect(abs(scrollFrame.midY - frame.midY) <= 1 && scrollFrame.width > frame.width)
                    _ = try #require(Self.descendant(PinnedPasteView.self, in: scroller),
                        "The center must route to the quick-key scroller containing the Paste key")
                } else if label == "More" {
                    // SwiftUI labels the AX element. Its UIKit menu button receives touches.
                    let button = try #require(receiver as? UIButton, "More center hit \(type(of: receiver))")
                    let buttonFrame = button.convert(button.bounds, to: window)
                    #expect(frame.insetBy(dx: -0.5, dy: -0.5).contains(buttonFrame))
                    #expect(buttonFrame.insetBy(dx: -0.5, dy: -0.5).contains(frame))
                    try await Self.expectDetailMenu(from: button, in: scene)
                } else {
                    let point = window.convert(center, to: window.screen.coordinateSpace)
                    Self.expectReceiver(receiver, at: point, label: label, frame: frame, in: window)
                }
            }
        }

        private static func expectDetailMenu(from button: UIButton, in scene: UIWindowScene) async throws {
            func hasDetailAction(_ element: UIMenuElement) -> Bool {
                if let menu = element as? UIMenu { return menu.children.contains(where: hasDetailAction) }
                return ["Expand", "Collapse"].contains(element.title)
            }
            try #require(button.isEnabled && button.isUserInteractionEnabled)
            if let menu = button.menu, hasDetailAction(menu) { return }

            // SwiftUI can defer the menu contents until UIKit presents the button.
            func visibleDetailActions() -> Set<ObjectIdentifier> {
                var result: Set<ObjectIdentifier> = []
                for window in scene.windows where !window.isHidden {
                    let controls = Self.controls(in: window, visibleIn: window)
                    for title in ["Expand", "Collapse", "Display"] {
                        if let action = controls[title] { result.insert(ObjectIdentifier(action)) }
                    }
                }
                return result
            }
            let previous = visibleDetailActions()
            button.performPrimaryAction()
            let deadline = ContinuousClock.now + .seconds(4)
            repeat {
                if !visibleDetailActions().subtracting(previous).isEmpty { return }
                try await Task.sleep(for: .milliseconds(30))
            } while ContinuousClock.now < deadline
            Issue.record("The button at the More center did not offer a detail menu. menu=\(String(describing: button.menu)) primary=\(button.showsMenuAsPrimaryAction)")
        }
        #endif

        @Test(arguments: [390, 430, 466, 669, 678, 744, 951])
        func switcherStaysInItsBottomContainerAcrossKeyboardChanges(width: Int) async throws {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            guard width == 678, let appWindow = scene.keyWindow, appWindow.isDuoOuterDisplay else {
                return try await checkMountedDock(width: width, scene: scene, foldedLandscape: false)
            }
            let original = Self.orientation(of: scene)
            do {
                try await Self.rotate(appWindow, in: scene, to: .landscapeRight)
                try await checkMountedDock(width: width, scene: scene, foldedLandscape: true)
            } catch {
                try await Self.rotate(appWindow, in: scene, to: original)
                throw error
            }
            try await Self.rotate(appWindow, in: scene, to: original)
        }

        private static func orientation(of scene: UIWindowScene) -> UIInterfaceOrientation {
            if #available(iOS 26, *) { return scene.effectiveGeometry.interfaceOrientation }
            return scene.interfaceOrientation
        }

        private static func rotate(_ window: UIWindow, in scene: UIWindowScene, to desired: UIInterfaceOrientation) async throws {
            let mask = UIInterfaceOrientationMask(rawValue: 1 << desired.rawValue)
            var refusal: String?
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { refusal = $0.localizedDescription }
            let deadline = ContinuousClock.now + .seconds(5)
            var settledSince: ContinuousClock.Instant?
            repeat {
                let size = window.bounds.size
                if orientation(of: scene) == desired, (size.width > size.height) == desired.isLandscape,
                   window.rootViewController?.transitionCoordinator == nil {
                    if let settledSince, ContinuousClock.now - settledSince >= .milliseconds(350) { return }
                    if settledSince == nil { settledSince = .now }
                } else {
                    settledSince = nil
                }
                guard refusal == nil else { break }
                try await Task.sleep(for: .milliseconds(30))
            } while ContinuousClock.now < deadline
            throw DockRotationError(desired: desired.rawValue, actual: orientation(of: scene).rawValue,
                                    bounds: window.bounds, refusal: refusal)
        }

        private struct DockRotationError: Error {
            let desired: Int
            let actual: Int
            let bounds: CGRect
            let refusal: String?
        }

        private func checkMountedDock(width: Int, scene: UIWindowScene, foldedLandscape: Bool) async throws {
            let suite = "typing-navigation-" + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            var settings = TerminalKeyConfiguration()
            settings.navigationAtTopWhileTyping = true
            defaults.set(settings.rawValue, forKey: TerminalKeyConfiguration.defaultsKey)
            let names = ["Kevin", "MLX", "Swarm", "Sin", "Tests", "Docs", "Shell", "Tasks", "UI", "Agent"]
            let hostID = UUID()
            let items = names.map {
                TerminalAgentSwitcherItem(id: .init(hostID: hostID, paneID: $0), title: $0, status: .idle, isPinned: false)
            }
            let interactions = AgentDirectInputChromeContext.Interactions(
                switcher: .init(items: items, selectedID: items.first?.id, onSelect: { _ in }, onTogglePin: { _ in }),
                actions: .init(canBegin: true, attachLinkCount: 0, addImage: nil, addFile: nil, showAttachLinks: {},
                    openTerminal: nil, isOpeningTerminal: false, showChanges: nil, startAgent: nil, manageSnippets: {},
                    showSkills: nil, showWorktreeDetails: nil, renameAgent: nil, renameWorkspace: nil,
                    closeAgent: nil, backToConsole: {}),
                toggleKeyboard: {}, switchKeyboard: {}, keyboardControl: TerminalKeyboardControl(),
                sendQuickKey: { _ in }, paste: { _ in }, showComposer: {}, restoreComposerThen: { $0() })
            let measurement = BarMeasurement()
            let previous = scene.keyWindow
            let window = UIWindow(windowScene: scene)
            let backingInset: CGFloat = width == 678 && !foldedLandscape ? 100 : 0
            func content(keyboardUp: Bool) -> some View {
                VStack(spacing: 0) {
                    MountedDetail(keyboardUp: keyboardUp, interactions: interactions, measurement: measurement)
                        .environment(\.movesConsoleTabsForTyping, keyboardUp)
                        .environment(\.consoleTabs, ConsoleTabsControl(tabs: [.agents, .settings], selection: .agents, select: { _ in }))
                        .environment(\.horizontalSizeClass, width >= 669 && width != 678 ? .regular : .compact)
                        .transaction { $0.disablesAnimations = true }
                        .dynamicTypeSize(.large)
                        .defaultAppStorage(defaults)
                    KeyboardLayoutProbe(tag: 70303)
                        .frame(height: keyboardUp ? MountedDetail.keyboardHeight : 0)
                }
                .background { KeyboardLayoutProbe(tag: 70302).allowsHitTesting(false) }
                .padding(.bottom, backingInset)
            }

            let host = UIHostingController(rootView: content(keyboardUp: false))
            host.safeAreaRegions = []
            host.traitOverrides.horizontalSizeClass = width >= 669 && width != 678 ? .regular : .compact
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                previous?.makeKeyAndVisible()
            }
            let heights = [390: 844, 430: 932, 466: 678, 669: 951, 678: 466, 744: 1133, 951: 669]
            let height = try #require(heights[width])
            let viewport = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
            if foldedLandscape {
                try #require(Self.orientation(of: scene).isLandscape && window.bounds == viewport)
            } else {
                window.frame = CGRect(origin: .zero, size: CGSize(width: viewport.width, height: viewport.height + backingInset))
            }
            window.layoutIfNeeded()
            let probe = try #require(host.view.viewWithTag(70302))
            let bounds = probe.convert(probe.bounds, to: window)
            try #require(bounds == viewport && window.bounds.contains(bounds), "Viewport \(bounds), window \(window.bounds)")

            func switcher(keyboardUp: Bool, restingTop: CGFloat? = nil) async throws -> TerminalAgentSwitcherBar {
                let deadline = ContinuousClock.now + .seconds(5)
                var actualBand = CGRect.null
                var switcherFrame = CGRect.null
                var keyboardFrame = CGRect.null
                var canvasTop: CGFloat?
                repeat {
                    window.layoutIfNeeded()
                    if let native = Self.descendant(UINavigationBar.self, in: window) {
                        actualBand = native.convert(native.bounds, to: window)
                    }
                    if let bar = Self.descendant(TerminalAgentSwitcherBar.self, in: host.view),
                       let canvas = host.view.viewWithTag(70301) {
                        if keyboardUp, let keyboard = host.view.viewWithTag(70303) {
                            keyboardFrame = keyboard.convert(keyboard.bounds, to: window)
                        } else if !keyboardUp {
                            keyboardFrame = CGRect(x: bounds.minX, y: bounds.maxY, width: bounds.width, height: 0)
                        }
                        switcherFrame = bar.convert(bar.bounds, to: window)
                        let canvasY = canvas.convert(canvas.bounds, to: window).minY
                        canvasTop = canvasY
                        if let measured = measurement.band, actualBand.height >= AgentDetailHeader.controlSize,
                           abs(measured.bottom - actualBand.maxY) <= 1, bar.chips.count == items.count {
                            let keyboardTop = bounds.maxY - (keyboardUp ? MountedDetail.keyboardHeight : 0)
                            if abs(keyboardFrame.minY - keyboardTop) <= 1,
                               abs(keyboardFrame.maxY - bounds.maxY) <= 1,
                               abs(switcherFrame.maxY - keyboardFrame.minY) <= 1,
                               restingTop.map({ abs(canvasY - $0) <= 1 }) ?? true { return bar }
                        }
                    }
                    try await Task.sleep(for: .milliseconds(10))
                } while ContinuousClock.now < deadline
                throw LayoutError(keyboardUp: keyboardUp, measured: measurement.band, native: actualBand,
                    switcher: switcherFrame, keyboard: keyboardFrame, canvasTop: canvasTop)
            }
            func visibleChips(_ bar: TerminalAgentSwitcherBar) -> [TerminalAgentChip] {
                bar.chips.filter { bar.bounds.contains($0.convert($0.bounds, to: bar)) }
            }

            let bottom = try await switcher(keyboardUp: false)
            let restingCanvas = try #require(host.view.viewWithTag(70301))
            let restingCanvasTop = restingCanvas.convert(restingCanvas.bounds, to: window).minY
            func keyboardButtonFrame(_ name: String) throws -> CGRect {
                let control = try #require(Self.controls(in: window, visibleIn: window)[name])
                return window.convert(control.accessibilityFrame, from: window.screen.coordinateSpace)
            }
            let bottomFrame = bottom.convert(bottom.bounds, to: window)
            let bottomKeyboard = try keyboardButtonFrame("Show keyboard")
            let bottomChips = visibleChips(bottom).map(\.id)
            try #require(bottomChips.count >= 2)
            let container = try #require(bottom.superview)
            host.rootView = content(keyboardUp: true)
            let raised = try await switcher(keyboardUp: true)
            #expect(raised === bottom && raised.superview === container)
            let row = raised.convert(raised.bounds, to: window)
            if foldedLandscape {
                let keyboard = try #require(host.view.viewWithTag(70303))
                let keyboardFrame = keyboard.convert(keyboard.bounds, to: window)
                print("BOTTOM_SWITCHER_KEYBOARD orientation=\(Self.orientation(of: scene).rawValue) viewport=\(bounds) keyboard=\(keyboardFrame) switcher=\(row)")
            }
            let nativeBar = try #require(Self.descendant(UINavigationBar.self, in: window))
            let band = nativeBar.convert(nativeBar.bounds, to: window)
            #expect(nativeBar.traitCollection.horizontalSizeClass == (width >= 669 && width != 678 ? .regular : .compact))
            try #require(!nativeBar.isHidden && nativeBar.alpha > 0 && band.height >= AgentDetailHeader.controlSize)
            #expect(row.minY > band.maxY)
            let quickToggle = try keyboardButtonFrame("Hide quick key row")
            #expect(abs(quickToggle.minX) <= 1 && abs(row.minX - quickToggle.maxX) <= 1)
            let raisedKeyboard = try keyboardButtonFrame("Dismiss keyboard")
            #expect(abs(row.minX - bottomFrame.minX) <= 1 && abs(row.height - bottomFrame.height) <= 1)
            #expect(abs(raisedKeyboard.maxX - bottomKeyboard.maxX) <= 1)
            #expect(abs(raisedKeyboard.maxX + 8 - bounds.maxX) <= 1)
            #expect(abs(raisedKeyboard.midY - row.midY) <= 1)
            let chips = visibleChips(raised)
            // The keyboard mode button takes one slot from the scrollable chips.
            // Every agent stays in order and returns to its starting position on dismissal.
            #expect(!chips.isEmpty && bottomChips.starts(with: chips.map(\.id)))
            #expect(raised.chips.map(\.id) == items.map(\.id))
            let canvas = try #require(host.view.viewWithTag(70301))
            #expect(abs(canvas.convert(canvas.bounds, to: window).minY - restingCanvasTop) <= 1)
            #expect(canvas.convert(canvas.bounds, to: window).maxY <= row.minY + 1)

            let headerLabels = ["Show Sidebar", "Show Chat", "More"]
            let switcherLabels = ["Type into terminal", "Show tools keyboard", "Dismiss keyboard"]
            let controls = Self.controls(in: window)
            let nativeControls = Self.controls(in: nativeBar)
            #expect(nativeControls["Tabs"] == nil)
            var frames: [(String, CGRect)] = []
            for label in headerLabels + switcherLabels {
                let isHeaderControl = headerLabels.contains(label)
                let candidates = isHeaderControl ? nativeControls : controls
                let control = try #require(candidates[label], "Missing \(label) among \(candidates.keys.sorted())")
                let frame = window.convert(control.accessibilityFrame, from: window.screen.coordinateSpace)
                if isHeaderControl {
                    #expect(band.contains(CGPoint(x: frame.midX, y: frame.midY)), "\(label) sits outside the native bar")
                    #expect(frame.maxY <= row.minY + 1, "\(label) overlaps the switcher")
                }
                frames.append((label, frame))
            }
            for chip in chips {
                let frame = chip.convert(chip.bounds, to: window)
                let center = CGPoint(x: frame.midX, y: frame.midY)
                let hit = try #require(window.hitTest(center, with: nil))
                #expect(hit.isDescendant(of: chip), "Chip \(chip.accessibilityLabel ?? "?") \(frame) received \(type(of: hit)) at \(center)")
                frames.append((try #require(chip.accessibilityLabel), frame))
            }
            for (index, control) in frames.enumerated() {
                let (label, frame) = control
                #expect(!frame.isEmpty && bounds.contains(frame), "\(label) is clipped")
                let center = CGPoint(x: frame.midX, y: frame.midY)
                let receiver = try #require(window.hitTest(center, with: nil), "\(label) received no touch")
                let screenPoint = window.convert(center, to: window.screen.coordinateSpace)
                Self.expectReceiver(receiver, at: screenPoint, label: label, frame: frame, in: window)
                for (other, otherFrame) in frames.dropFirst(index + 1) {
                    #expect(frame.intersection(otherFrame).isEmpty, "\(label) overlaps \(other)")
                }
            }
            host.rootView = content(keyboardUp: false)
            let restored = try await switcher(keyboardUp: false, restingTop: restingCanvasTop)
            #expect(restored === bottom && restored.superview === container)
            #expect(visibleChips(restored).map(\.id) == bottomChips)
            let finalFrame = restored.convert(restored.bounds, to: window)
            #expect(abs(finalFrame.width - bottomFrame.width) <= 1 && abs(finalFrame.maxY - bottomFrame.maxY) <= 1)
            print("BOTTOM_SWITCHER width=\(width) down=\(bottomFrame) up=\(row) button=\(raisedKeyboard) restored=\(finalFrame)")
        }

        private static func expectReceiver(_ receiver: UIView, at point: CGPoint, label: String, frame: CGRect, in window: UIWindow) {
            let hit = receiver.isAccessibilityElement ? receiver : receiver.accessibilityHitTest(point, event: nil) as? NSObject
            guard hit?.accessibilityLabel != label else { return }
            var path: [String] = []
            var ancestor: UIView? = receiver
            while let view = ancestor {
                path.append("\(type(of: view))[\(view.accessibilityLabel ?? "")] \(view.convert(view.bounds, to: window))")
                ancestor = view.superview
            }
            let evidence = "\(label) \(frame) center \(point), AX \(String(describing: hit)), touch path \(path.joined(separator: " <- "))"
            print("HEADER_CENTER_HIT \(evidence)")
            Issue.record("Wrong receiver: \(evidence)")
        }

        @MainActor @Observable fileprivate final class BarMeasurement {
            var band: NavigationBarBand?
        }

        private struct MountedDetail: View {
            static let keyboardHeight: CGFloat = 110
            let keyboardUp: Bool
            let interactions: AgentDirectInputChromeContext.Interactions
            let measurement: BarMeasurement
            private var bar: NavigationBarBand? { measurement.band }

            private var placement: AgentDetailHeaderControlPlacement {
                AgentDetailHeaderControlPlacement(headerSharesBar: AgentDetailHeader.levelsWithBar(bar), usesVerticalToolbar: false)
            }

            private let surface = AgentDetailSurfaceSwitch(current: .terminal, select: { _ in })
            @ViewBuilder var body: some View {
                #if compiler(>=6.4)
                if #available(iOS 27.1, *) {
                    // This fixture exercises the horizontal native bar at three widths,
                    // including when the host simulator defaults to a vertical toolbar.
                    navigation.toolbarVerticalBehavior(.disabled)
                } else { navigation }
                #else
                navigation
                #endif
            }

            private var navigation: some View {
                NavigationStack {
                    detail
                        .ignoresSafeArea(.container, edges: .vertical)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Show Sidebar", systemImage: "sidebar.left") {}
                            }
                        }
                        .detailHeaderBarControls(placement, palette: .system, isExpanded: .constant(false),
                            actions: [], surfaceSwitch: surface)
                        .background { NavigationBarTopReader { measurement.band = $0 } }
                }
            }

            private var detail: some View {
                let contentTop = bar?.bottom ?? 0
                let headerTop = AgentDetailHeader.top(outputTop: contentTop, barRow: bar)
                return VStack(spacing: 0) {
                    KeyboardLayoutProbe(tag: 70301)
                    AgentDirectInputChrome(context: .init(
                        presentation: .init(textPercent: 100, status: .idle, hostTelemetry: nil, changes: nil,
                            chromeColorScheme: .light, isKeyboardUp: keyboardUp, isToolsKeyboardPresented: false),
                        interactions: interactions))
                }
                .padding(.top, contentTop)
                .overlay(alignment: .top) {
                    AgentDetailHeader(palette: .system, isExpanded: .constant(false), onBack: nil,
                        surfaceSwitch: surface, controlPlacement: placement)
                        .padding(.horizontal, 12)
                        .padding(.top, headerTop)
                }
                .environment(\.detailBarRow, bar)
            }
        }

        private struct LayoutError: Error {
            let keyboardUp: Bool
            let measured: NavigationBarBand?
            let native: CGRect
            let switcher: CGRect
            let keyboard: CGRect
            let canvasTop: CGFloat?
        }

        private static func descendant<V: UIView>(_ type: V.Type, in view: UIView) -> V? {
            if let match = view as? V { return match }
            for child in view.subviews {
                if let match = descendant(type, in: child) { return match }
            }
            return nil
        }

        private static func controls(in root: UIView, visibleIn window: UIWindow? = nil) -> [String: NSObject] {
            var result: [String: NSObject] = [:]
            var visited = Set<ObjectIdentifier>()
            func visit(_ object: NSObject) {
                guard visited.insert(ObjectIdentifier(object)).inserted else { return }
                let frame = object.accessibilityFrame
                let visible = window.map { $0.bounds.intersects($0.convert(frame, from: $0.screen.coordinateSpace)) } ?? true
                if visible {
                    if object.isAccessibilityElement, let label = object.accessibilityLabel { result[label] = object }
                    if let id = (object as? UIAccessibilityIdentification)?.accessibilityIdentifier, !id.isEmpty {
                        result[id] = object
                    }
                }
                if let elements = object.accessibilityElements {
                    for case let child as NSObject in elements { visit(child) }
                } else if window != nil {
                    let count = object.accessibilityElementCount()
                    if count > 0, count != NSNotFound {
                        for index in 0..<count {
                            if let child = object.accessibilityElement(at: index) as? NSObject { visit(child) }
                        }
                    }
                }
                (object as? UIView)?.subviews.forEach(visit)
            }
            visit(root)
            return result
        }
    }

    @MainActor @Test(arguments: [CGFloat.zero, 34])
    func nativeKeyboardAccessoryMeetsTheSimulatedFrameWithAndWithoutABottomBar(home: CGFloat) throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let owner = UIViewController()
        window.rootViewController = owner
        window.isHidden = false
        defer { window.isHidden = true }
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let keyboardTop: CGFloat = 510
        for guideBottom in [bounds.maxY, bounds.maxY - home] {
            let frame = CGRect(x: 0, y: keyboardTop, width: 390, height: guideBottom - keyboardTop)
            for contentBottom in [home + 49, home] {
                let inset = TerminalKeyboardInset.frameCoverage(frame, bounds: bounds, homeIndicator: home,
                    contentBottom: contentBottom, isGuide: true)
                let native = AgentComposerKeyboardLayout(currentHeight: inset, lastPresentedHeight: inset, presentation: .system)
                let view = Color.clear
                    .safeAreaInset(edge: .bottom, spacing: 0) { KeyboardLayoutProbe(tag: 82301).frame(height: 44) }
                    .modifier(AgentTerminalKeyboardInsetModifier(height: native.contentInset))
                    .padding(.bottom, contentBottom)
                let host = UIHostingController(rootView: view)
                host.safeAreaRegions = []
                owner.addChild(host)
                host.view.frame = bounds
                owner.view.addSubview(host.view)
                host.didMove(toParent: owner)
                window.layoutIfNeeded()
                let accessory = try #require(host.view.viewWithTag(82301))
                let edge = accessory.convert(accessory.bounds, to: host.view).maxY
                #expect(abs(edge - keyboardTop) <= 1)
                host.willMove(toParent: nil)
                host.view.removeFromSuperview()
                host.removeFromParent()
            }
        }
    }

    @MainActor @Test func globalTabNavigationFollowsTheNativeKeyboardAndMountedCustomDocks() {
        let visibility = ConsoleKeyboardNavigation()
        let shell = UUID()
        let agent = UUID()
        #expect(!visibility.movesTabs(enabled: true, nativeHeight: 0))
        #expect(visibility.movesTabs(enabled: true, nativeHeight: 314))
        visibility.setDock(shell, visible: true)
        visibility.setDock(agent, visible: true)
        visibility.setDock(shell, visible: false)
        #expect(visibility.movesTabs(enabled: true, nativeHeight: 0))
        #expect(!visibility.movesTabs(enabled: false, nativeHeight: 314))
        visibility.setDock(agent, visible: false)
        #expect(!visibility.movesTabs(enabled: true, nativeHeight: 0))
    }

    @Test func keyRowGesturesAndButtonsChangeOnlyTheCurrentKeyboard() {
        var keys = TerminalKeyConfiguration()
        keys.setKeyRow(false, custom: false)
        #expect(!TerminalKeyConfiguration(rawValue: keys.rawValue).showsNativeRow)
        keys.setKeyRow(true, custom: false)
        keys.hideKeyRow(after: CGSize(width: 48, height: 10), custom: false)
        #expect(keys.showsNativeRow)
        keys.hideKeyRow(after: CGSize(width: 4, height: 20), custom: false)
        #expect(!keys.showsNativeRow)
        keys.setKeyRow(true, custom: true)
        keys.hideKeyRow(after: CGSize(width: 48, height: 10), custom: true)
        #expect(keys.showsCustomRow)
        let restored = TerminalKeyConfiguration(rawValue: keys.rawValue)
        #expect(restored.showsCustomRow && !restored.showsNativeRow)
        keys.hideKeyRow(after: CGSize(width: 3, height: 22), custom: true)
        #expect(!keys.showsCustomRow)
    }

    @MainActor
    @Test("Quick-key row toggle stays visible and dismisses across composer, custom keyboard, and no keyboard")
    func quickKeyToggleIsAccessibleAndDismissesAcrossAllInputStates() async throws {
        let suite = "quick-key-dismiss-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var initial = TerminalKeyConfiguration()
        initial.showsNativeRow = true
        initial.showsCustomRow = true
        defaults.set(initial.rawValue, forKey: TerminalKeyConfiguration.defaultsKey)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }

        let hostID = UUID()
        let interactions = AgentDirectInputChromeContext.Interactions(
            switcher: .init(
                items: [TerminalAgentSwitcherItem(id: .init(hostID: hostID, paneID: "p1"), title: "Agent", status: .idle, isPinned: false)],
                selectedID: .init(hostID: hostID, paneID: "p1"),
                onSelect: { _ in },
                onTogglePin: { _ in }),
            actions: .init(
                canBegin: true, attachLinkCount: 0, addImage: nil, addFile: nil, showAttachLinks: {},
                openTerminal: nil, isOpeningTerminal: false, showChanges: nil, startAgent: nil, manageSnippets: {},
                showSkills: nil, showWorktreeDetails: nil, renameAgent: nil, renameWorkspace: nil,
                closeAgent: nil, backToConsole: {}),
            toggleKeyboard: {},
            switchKeyboard: {},
            keyboardControl: TerminalKeyboardControl(),
            sendQuickKey: { _ in },
            paste: { _ in },
            showComposer: {},
            restoreComposerThen: { $0() })

        func collectElements(in root: NSObject) -> [NSObject] {
            var collected: [NSObject] = []
            var visited = Set<ObjectIdentifier>()
            func visit(_ object: NSObject) {
                guard visited.insert(ObjectIdentifier(object)).inserted else { return }
                collected.append(object)
                if let children = object.accessibilityElements {
                    for case let child as NSObject in children { visit(child) }
                } else {
                    let count = object.accessibilityElementCount()
                    if count > 0, count != NSNotFound {
                        for idx in 0 ..< count {
                            if let child = object.accessibilityElement(at: idx) as? NSObject { visit(child) }
                        }
                    }
                }
                (object as? UIView)?.subviews.forEach(visit)
            }
            visit(root)
            return collected
        }

        func buttons(labeled label: String) -> [NSObject] {
            collectElements(in: window).filter { $0.isAccessibilityElement && $0.accessibilityLabel == label }
        }

        func waitForLabel(_ label: String, custom: Bool, expectedShown: Bool) async throws -> NSObject {
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                window.layoutIfNeeded()
                let matches = buttons(labeled: label)
                let saved = defaults.string(forKey: TerminalKeyConfiguration.defaultsKey)
                    .map(TerminalKeyConfiguration.init(rawValue:))?.showsKeyRow(custom: custom)
                if matches.count == 1, saved == expectedShown {
                    return matches[0]
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("Timed out waiting for \(label) (custom=\(custom), expectedShown=\(expectedShown))")
            return try #require(buttons(labeled: label).first)
        }

        // 1. Composer-style bottom toggle (`custom: false`) stays single and hides cleanly.
        let composerToggle = UIHostingController(
            rootView: TerminalQuickRowButton(custom: false).defaultAppStorage(defaults))
        window.rootViewController = composerToggle
        window.makeKeyAndVisible()
        let composerHide = try await waitForLabel("Hide quick key row", custom: false, expectedShown: true)
        #expect(composerHide.accessibilityActivate())
        _ = try await waitForLabel("Show quick key row", custom: false, expectedShown: false)

        // Reset both rows shown for Direct Input checks.
        defaults.set(initial.rawValue, forKey: TerminalKeyConfiguration.defaultsKey)

        // 2. Direct Input with custom keyboard open (`isToolsKeyboardPresented: true`, composer closed).
        let customKeyboardChrome = AgentDirectInputChrome(context: .init(
            presentation: .init(
                textPercent: 100, status: .idle, hostTelemetry: nil, changes: nil,
                chromeColorScheme: .light, isKeyboardUp: true, isToolsKeyboardPresented: true),
            interactions: interactions))
            .defaultAppStorage(defaults)
        window.rootViewController = UIHostingController(rootView: customKeyboardChrome)
        let customHide = try await waitForLabel("Hide quick key row", custom: true, expectedShown: true)
        #expect(customHide.accessibilityActivate())
        _ = try await waitForLabel("Show quick key row", custom: true, expectedShown: false)

        // 3. Direct Input with no keyboard open (`isToolsKeyboardPresented: false`, composer closed).
        let noKeyboardChrome = AgentDirectInputChrome(context: .init(
            presentation: .init(
                textPercent: 100, status: .idle, hostTelemetry: nil, changes: nil,
                chromeColorScheme: .light, isKeyboardUp: false, isToolsKeyboardPresented: false),
            interactions: interactions))
            .defaultAppStorage(defaults)
        window.rootViewController = UIHostingController(rootView: noKeyboardChrome)
        let nativeHide = try await waitForLabel("Hide quick key row", custom: false, expectedShown: true)
        #expect(nativeHide.accessibilityActivate())
        _ = try await waitForLabel("Show quick key row", custom: false, expectedShown: false)
    }

    @Test func aSwipeAwayFromTheRightEdgeHidesTheColumnAndAScrollAlongItDoesNot() {
        var keys = TerminalKeyConfiguration()
        keys.placement = .rightEdge
        keys.hideKeyColumn(after: CGSize(width: 10, height: 90), custom: false)
        keys.hideKeyColumn(after: CGSize(width: -60, height: 5), custom: false)
        #expect(keys.showsNativeRow)
        keys.hideKeyColumn(after: CGSize(width: 48, height: 10), custom: false)
        #expect(!keys.showsNativeRow)
    }

    @Test func agentTerminalHasOneScrollableRowOfKeys() {
        let items = InputShortcutStripPresentation(surface: .agentComposer).items
        #expect(Array(items.prefix(7)) == [
            .modifier(.control), .modifier(.option), .modifier(.command),
            .modifier(.shift), .paste, .key(.tab), .key(.escape)
        ])
        #expect(Set(items).count == items.count)
        #expect(items.contains(.key(.enter)))
    }

    @Test func directInputScrollsItsMenuAlongWithTheKeys() {
        let strip = InputShortcutStripPresentation()
        let composer = InputShortcutStripPresentation(surface: .agentComposer)
        #expect(strip.leadingItems == composer.leadingItems + [.more])
        #expect(strip.trailingItems.isEmpty)
        #expect(composer.trailingItems.isEmpty)
    }

    @Test func theShellTerminalStripDropsPasteAndMoreAndPinsEnter() {
        let presentation = InputShortcutStripPresentation(surface: .shellTerminal)
        #expect(presentation.leadingItems == [
            .key(.escape), .key(.tab), .key(.shiftTab),
            .key(.up), .key(.down), .key(.left), .key(.right),
            .key(.backspace), .key(.shiftEnter),
        ])
        #expect(presentation.trailingItems == [.key(.enter)])
        #expect(!presentation.items.contains(.paste))
        #expect(!presentation.items.contains(.more))
    }
}

private struct KeyboardLayoutProbe: UIViewRepresentable {
    let tag: Int

    func makeUIView(context: Context) -> UIView { UIView() }

    func updateUIView(_ view: UIView, context: Context) {
        view.tag = tag
    }
}
