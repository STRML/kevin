import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// The Swarms board's key row and its keyboard, through the production `SwarmBoardScreen` in a
/// window: the row's keys are found and pressed by their accessibility labels, and what they write
/// is read where the attach would send it. The board is the swarm CLI's Textual app, which pushes
/// kitty keyboard flags 25 (`CSI > 25 u`: disambiguate, report every key, report text); Textual
/// 8.2.8's parser reads each expected form below.
@MainActor
@Suite("Swarm board keyboard", .serialized)
struct SwarmBoardKeyboardTests {
    @Test func theRowIsMovementThenEditingKeysThenTheBoardsOwnShortcuts() {
        #expect(SwarmBoardKeys.items == [
            .key(.left), .key(.up), .key(.down), .key(.right),
            .key(.enter), .key(.escape), .key(.tab), .key(.shiftTab),
            .key(.character(" ")), .key(.character("m")), .key(.character("b")),
            .key(.character("/")), .key(.character("?")),
        ])
    }

    @Test func theKittyDecoderReadsOmittedFieldsAndRefusesMalformedOnes() {
        let typed = KittyKey(parsing: "\u{1B}[109;;109u")
        #expect(typed?.code == 109 && typed?.modifiers == 1 && typed?.text == "m")
        #expect(typed?.identifies("m") == true && typed?.identifies("b") == false)
        let shifted = KittyKey(parsing: "\u{1B}[47;2u")
        #expect(shifted?.identifies("?") == true && shifted?.identifies("/") == false)
        #expect(KittyKey(parsing: "\u{1B}[47u")?.identifies("?") == false)
        #expect(KittyKey(parsing: "\u{1B}[;;u") == nil)
        #expect(KittyKey(parsing: "\u{1B}[u") == nil)
        #expect(KittyKey(parsing: "m") == nil)
    }

    @Test func hidingTheKeyboardLeavesNoKeysDockForTheNextBoard() {
        let keyboard = SwarmBoardKeyboard()
        keyboard.toggleExpansion()
        #expect(keyboard.isExpanded)
        keyboard.hide()
        #expect(keyboard.mode == .text)
    }

    @Test func theKeyboardToggleLeavesTheFullKeyboardForTheSystemOne() {
        let keyboard = SwarmBoardKeyboard()
        keyboard.toggleExpansion()
        #expect(keyboard.mode == .controls)
        keyboard.toggleKeyboard()
        #expect(keyboard.mode == .text)
    }

    @Test func theRowIsOnTheBoardWithItsKeysAndItsExpansionButtonPinnedInView() async throws {
        try await Self.withBoard { rig in
            let expansion = try await rig.element("Show full keyboard")
            _ = try await rig.element("Left Arrow")
            try await rig.absence(of: "Hide quick key row")
            try await rig.absence(of: "Toggle Keyboard")
            try await rig.absence(of: Self.dockLabel)
            // The button is pinned beside the scroll, on screen at the row's trailing end whatever the offset.
            let frame = expansion.accessibilityFrame
            #expect(frame.minX >= 0 && frame.maxX <= BoardRig.width, "\(frame)")
            #expect(frame.midX > BoardRig.width / 2, "\(frame)")
        }
    }

    @Test func theExpansionButtonOpensTheRealDockAndAgainClosesIt() async throws {
        try await Self.withBoard { rig in
            try await rig.raiseKeyboard()
            let show = try await rig.element("Show full keyboard")
            #expect(show.accessibilityActivate())
            #expect(rig.keyboard.mode == .controls)
            _ = try await rig.element(Self.dockLabel)
            let hide = try await rig.element("Hide full keyboard")
            #expect(hide.accessibilityActivate())
            #expect(rig.keyboard.mode == .text)
            try await rig.absence(of: Self.dockLabel)
            _ = try await rig.element("Show full keyboard")
        }
    }

    @Test func theRowStaysOnTheBoardWhenQuickKeysAreSavedAtTheRightEdge() async throws {
        try await Self.withBoard(keys: { $0.placement = .rightEdge }) { rig in
            _ = try await rig.element("Left Arrow")
            _ = try await rig.element("Show full keyboard")
        }
    }

    @Test func aRowSavedHiddenStartsHiddenWithItsRestoreButton() async throws {
        try await Self.withBoard(keys: { $0.showsNativeRow = false }) { rig in
            try await rig.absence(of: "Show full keyboard")
            let restore = try await rig.element("Show quick key row")
            #expect(rig.savedKeys.showsNativeRow == false)
            #expect(restore.accessibilityActivate())
            _ = try await rig.element("Show full keyboard")
            #expect(rig.savedKeys.showsNativeRow == true)
        }
    }

    @Test(arguments: [false, true])
    private func everyKeyOnTheRowWritesItsBytes(kitty: Bool) async throws {
        try await Self.withBoard { rig in
            try await rig.negotiateKittyFlags(kitty ? 25 : 0)
            for press in Self.controlPresses {
                let written = try await rig.press(press.label)
                let expected = kitty ? press.kitty : press.legacy
                #expect(written == expected, "\(press.label): \(written.debugDescription)")
            }
            for key in Self.shortcuts {
                let written = try await rig.press(key.label)
                if kitty {
                    let decoded = KittyKey(parsing: written)
                    #expect(decoded?.identifies(key.character) == true, "\(key.label): \(written.debugDescription)")
                } else {
                    #expect(written == String(key.character), "\(key.label): \(written.debugDescription)")
                }
            }
        }
    }

    private static var dockLabel: String { TerminalKeysTab.controls.accessibilityLabel }
    private static let esc = "\u{1B}"

    private static let controlPresses: [(label: String, legacy: String, kitty: String)] = [
        ("Enter", "\r", "\(esc)[13u"),
        ("Escape", esc, "\(esc)[27u"),
        ("Tab", "\t", "\(esc)[9u"),
        ("Shift Tab", "\(esc)[Z", "\(esc)[9;2u"),
        ("Up Arrow", "\(esc)[A", "\(esc)[A"),
        ("Down Arrow", "\(esc)[B", "\(esc)[B"),
        ("Right Arrow", "\(esc)[C", "\(esc)[C"),
        ("Left Arrow", "\(esc)[D", "\(esc)[D"),
    ]

    /// Each types its character: itself on a legacy keyboard, a CSI u that names it under flags 25.
    private static let shortcuts: [(label: String, character: Character)] = [
        ("Space", " "), ("m", "m"), ("b", "b"), ("/", "/"), ("?", "?"),
    ]
}

/// `CSI <code>[;<modifiers>[;<text>]] u`, the shape Textual's extended-key reader takes.
private struct KittyKey {
    let code: Int
    let modifiers: Int
    let text: String?

    init?(parsing sequence: String) {
        guard sequence.hasPrefix("\u{1B}["), sequence.hasSuffix("u") else { return nil }
        let fields = sequence.dropFirst(2).dropLast().split(separator: ";", omittingEmptySubsequences: false)
        guard let code = fields.first?.split(separator: ":").first.flatMap({ Int($0) }) else { return nil }
        self.code = code
        modifiers = fields.dropFirst().first?.split(separator: ":").first.flatMap { Int($0) } ?? 1
        text = fields.count > 2 && !fields[2].isEmpty
            ? String(fields[2].split(separator: ":").compactMap { Int($0).flatMap { Unicode.Scalar($0) }.map { Character($0) } })
            : nil
    }

    /// The key it names, by its text when it carries any, else by its code and Shift.
    func identifies(_ character: Character) -> Bool {
        if let text { return text == String(character) }
        let unshifted: [Character: (code: Int, shift: Bool)] = [
            " ": (32, false), "m": (109, false), "b": (98, false), "/": (47, false), "?": (47, true),
        ]
        guard let key = unshifted[character] else { return false }
        return code == key.code && ((modifiers - 1) & 1 != 0) == key.shift
    }
}

private struct RigTimeout: Error {}

extension SwarmBoardKeyboardTests {
    /// The board's rig for one test, closed whether the test passes, fails or times out.
    fileprivate static func withBoard(
        keys adjust: (inout TerminalKeyConfiguration) -> Void = { _ in },
        _ body: (BoardRig) async throws -> Void
    ) async throws {
        let rig = try BoardRig(keys: adjust)
        do {
            try await body(rig)
        } catch {
            await rig.close()
            throw error
        }
        await rig.close()
    }
}

/// `SwarmBoardScreen` in a phone-width window over a scripted attach, its settings in a suite of its own.
@MainActor
fileprivate final class BoardRig {
    static let width: CGFloat = 390

    let transport = ScriptedTransport()
    let keyboard: SwarmBoardKeyboard
    private let suite = "swarm-keys-" + UUID().uuidString
    private let center = NotificationCenter()
    private let defaults: UserDefaults
    private let window: UIWindow
    private let session: SwarmTerminalStore

    /// The row stays up beside the full keyboard, so the expansion button can close it again.
    init(keys adjust: (inout TerminalKeyConfiguration) -> Void = { _ in }) throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        var keys = TerminalKeyConfiguration()
        keys.showsCustomRow = true
        adjust(&keys)
        defaults.set(keys.rawValue, forKey: TerminalKeyConfiguration.defaultsKey)
        let settings = TerminalSettings(
            themes: .init(defaults: defaults), zoom: .init(defaults: defaults),
            fonts: .init(defaults: defaults), snippets: .init(defaults: defaults))
        let transport = transport
        session = SwarmTerminalStore(
            hostID: UUID(), generation: nil,
            launch: SwarmBoardLaunch(source: .live(room: "room"), mode: .board)!,
            runTerminal: { request, handler in
                let attach = try await transport.attachTerminal(request)
                try await handler.runEndingSession(attach)
            })
        keyboard = SwarmBoardKeyboard(inset: TerminalKeyboardInset(notificationCenter: center) { $0.height })
        let board = SwarmBoardScreen(session: session, terminal: settings, themeAppearance: .light, keyboard: keyboard)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: Self.width, height: 844)
        window.rootViewController = UIHostingController(
            rootView: board.defaultAppStorage(defaults).transaction { $0.animation = nil })
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
    }

    /// A system keyboard's footprint, which the dock then takes over.
    func raiseKeyboard(height: CGFloat = 300) async throws {
        let frame = CGRect(x: 0, y: 844 - height, width: Self.width, height: height)
        center.post(
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: frame, UIResponder.keyboardAnimationDurationUserInfoKey: TimeInterval.zero])
        _ = try await poll("the keyboard inset") { keyboard.inset.height == height ? true : nil }
    }

    func close() async {
        window.isHidden = true
        await session.terminal.stop()
        defaults.removePersistentDomain(forName: suite)
    }

    var savedKeys: TerminalKeyConfiguration {
        TerminalKeyConfiguration(rawValue: defaults.string(forKey: TerminalKeyConfiguration.defaultsKey) ?? "")
    }

    // MARK: Elements

    private func find(_ label: String) -> NSObject? {
        var found: NSObject?
        func visit(_ element: NSObject) {
            guard found == nil else { return }
            if element.isAccessibilityElement, element.accessibilityLabel == label {
                found = element
                return
            }
            for child in element.accessibilityElements ?? [] {
                if let child = child as? NSObject { visit(child) }
            }
            (element as? UIView)?.subviews.forEach(visit)
        }
        visit(window)
        return found
    }

    /// Polls for ten seconds; a miss records what was waited for and ends the test.
    private func poll<T>(_ what: String, _ body: () async -> T?) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            if let value = await body() { return value }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("timed out waiting for \(what)")
        throw RigTimeout()
    }

    func element(_ label: String) async throws -> NSObject {
        try await poll("\"\(label)\"") { find(label) }
    }

    /// A key that may sit on a later page of the row: pages the row on until the key is found.
    func pagedElement(_ label: String) async throws -> NSObject {
        try await poll("\"\(label)\" on some page of the row") {
            if let found = find(label) { return found }
            showNextPageOfRow()
            return nil
        }
    }

    /// The row's scroll view is the one short horizontal scroller in the window.
    private func showNextPageOfRow() {
        var rows: [UIScrollView] = []
        func visit(_ view: UIView) {
            if let scroll = view as? UIScrollView, scroll.bounds.height <= 60,
                scroll.contentSize.width > scroll.bounds.width + 1
            {
                rows.append(scroll)
            }
            view.subviews.forEach(visit)
        }
        visit(window)
        guard let row = rows.first else { return }
        let next = row.contentOffset.x + row.bounds.width
        row.setContentOffset(CGPoint(x: next < row.contentSize.width - 1 ? next : 0, y: 0), animated: false)
    }

    func absence(of label: String) async throws {
        _ = try await poll("\"\(label)\" to go") { find(label) == nil ? true : nil }
    }

    // MARK: Bytes

    private func written() async -> [String] {
        await transport.attachInputs.compactMap {
            if case .keystrokes(let data) = $0 { String(decoding: data, as: UTF8.self) } else { nil }
        }
    }

    /// Sets the board's kitty flags the way its driver does, then asks the terminal for them until it
    /// answers with those flags, so no key is pressed before the terminal encodes by them.
    func negotiateKittyFlags(_ flags: Int) async throws {
        _ = try await poll("the attach to open") { await transport.hasLiveAttachSession ? true : nil }
        if flags > 0 { _ = await transport.emitAttachOutput(Data("\u{1B}[>\(flags)u".utf8)) }
        let reply = "\u{1B}[?\(flags)u"
        _ = try await poll("the terminal to report kitty flags \(flags)") {
            _ = await transport.emitAttachOutput(Data("\u{1B}[?u".utf8))
            try? await Task.sleep(for: .milliseconds(100))
            return await written().joined().contains(reply) ? true : nil
        }
    }

    /// Presses the key once and returns what it wrote.
    func press(_ label: String) async throws -> String {
        let before = await written().count
        let key = try await pagedElement(label)
        #expect(key.accessibilityActivate(), "\(label) did not activate")
        return try await poll("\"\(label)\" to write") {
            let now = await written()
            return now.count > before ? now[before...].joined() : nil
        }
    }
}
