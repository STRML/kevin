import Foundation
import GhosttyTerminal
import Testing
import UIKit

@testable import Heeler

/// The Swarms board's key row and its keyboard. The board is the swarm CLI's Textual app, which
/// pushes kitty keyboard flags 25 (`CSI > 25 u`: disambiguate, report every key, report text), so
/// the bytes a key writes are checked on a live Ghostty surface with the flags on and off. Textual
/// reads each of the expected forms (`textual/_xterm_parser.py`, 8.2.8).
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

    @Test func theExpansionButtonOpensTheFullKeyboardAndAgainClosesIt() {
        let keyboard = SwarmBoardKeyboard()
        #expect(keyboard.mode == .text)
        #expect(!keyboard.isExpanded)
        keyboard.toggleExpansion()
        #expect(keyboard.mode == .controls)
        #expect(keyboard.isExpanded)
        keyboard.toggleExpansion()
        #expect(keyboard.mode == .text)
    }

    @Test func theExpansionSuppressesTheLiveTerminalsSystemKeyboard() async throws {
        let rig = try await Rig.make(kittyFlags: false)
        defer { rig.close() }
        #expect(rig.view.keyboardMode == .text)
        rig.keyboard.toggleExpansion()
        #expect(rig.view.keyboardMode == .controls)
        rig.keyboard.toggleExpansion()
        #expect(rig.view.keyboardMode == .text)
    }

    @Test func theKeyboardToggleLeavesTheFullKeyboardForTheSystemOne() {
        let keyboard = SwarmBoardKeyboard()
        keyboard.toggleExpansion()
        keyboard.toggleKeyboard()
        #expect(keyboard.mode == .text)
    }

    @Test func theRowHidesAndShowsByTheSharedSettingOfTheKeyboardInUse() {
        var keys = TerminalKeyConfiguration()
        keys.showsNativeRow = false
        keys.showsCustomRow = true
        let keyboard = SwarmBoardKeyboard()
        #expect(!keys.showsKeyRow(custom: keyboard.isExpanded))
        keyboard.toggleExpansion()
        #expect(keys.showsKeyRow(custom: keyboard.isExpanded))
        keys.setKeyRow(false, custom: keyboard.isExpanded)
        #expect(!keys.showsKeyRow(custom: keyboard.isExpanded))
        keyboard.toggleExpansion()
        #expect(!keys.showsKeyRow(custom: keyboard.isExpanded))
        keys.setKeyRow(true, custom: keyboard.isExpanded)
        #expect(keys.showsKeyRow(custom: keyboard.isExpanded))
    }

    // MARK: Bytes

    private struct Press: Sendable, CustomTestStringConvertible {
        let name: String
        let key: AgentQuickKey
        let legacy: String
        /// Under flags 25.
        let kitty: String

        var testDescription: String { name }
    }

    private static let esc = "\u{1B}"

    private static let controlPresses = [
        Press(name: "Enter", key: .enter, legacy: "\r", kitty: "\(esc)[13u"),
        Press(name: "Esc", key: .escape, legacy: esc, kitty: "\(esc)[27u"),
        Press(name: "Tab", key: .tab, legacy: "\t", kitty: "\(esc)[9u"),
        Press(name: "Shift-Tab", key: .shiftTab, legacy: "\(esc)[Z", kitty: "\(esc)[9;2u"),
        Press(name: "Up", key: .up, legacy: "\(esc)[A", kitty: "\(esc)[A"),
        Press(name: "Down", key: .down, legacy: "\(esc)[B", kitty: "\(esc)[B"),
        Press(name: "Right", key: .right, legacy: "\(esc)[C", kitty: "\(esc)[C"),
        Press(name: "Left", key: .left, legacy: "\(esc)[D", kitty: "\(esc)[D"),
    ]

    @Test(arguments: controlPresses)
    private func aControlKeyWritesItsLegacyBytesWithoutKittyFlags(_ press: Press) async throws {
        let rig = try await Rig.make(kittyFlags: false)
        defer { rig.close() }
        #expect(try await rig.write(press.key, expecting: press.legacy) == press.legacy)
    }

    @Test(arguments: controlPresses)
    private func aControlKeyWritesKittyBytesTextualReadsWithFlags25(_ press: Press) async throws {
        let rig = try await Rig.make(kittyFlags: true)
        defer { rig.close() }
        #expect(try await rig.write(press.key, expecting: press.kitty) == press.kitty)
    }

    /// A shortcut types its character: itself without flags, a CSI u with its code (and text) under 25.
    private static let shortcuts: [(key: Character, codes: Set<Int>)] = [
        (" ", [32]), ("m", [109]), ("b", [98]), ("/", [47]), ("?", [47, 63]),
    ]

    @Test(arguments: shortcuts.map(\.key))
    private func aShortcutTypesItsCharacterWithoutKittyFlags(_ key: Character) async throws {
        let rig = try await Rig.make(kittyFlags: false)
        defer { rig.close() }
        #expect(try await rig.write(.character(key), expecting: String(key)) == String(key))
    }

    @Test(arguments: shortcuts.map(\.key))
    private func aShortcutWritesAKittyKeyWithItsCodeAndTextUnderFlags25(_ key: Character) async throws {
        let rig = try await Rig.make(kittyFlags: true)
        defer { rig.close() }
        let codes = try #require(Self.shortcuts.first { $0.key == key }?.codes)
        let written = try await rig.write(.character(key)) { KittyKey(parsing: $0).map { codes.contains($0.code) } ?? false }
        let kitty = try #require(KittyKey(parsing: written), "not a CSI u sequence: \(written.debugDescription)")
        #expect(codes.contains(kitty.code))
        if let text = kitty.text { #expect(text == String(key)) }
    }

    @Test func theRowsKeysGoThroughTheTerminalsLocalInputGate() async throws {
        let rig = try await Rig.make(kittyFlags: false)
        defer { rig.close() }
        rig.view.isLocalInputEnabled = false
        rig.keyboard.send(.enter)
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.recorder.chunks.isEmpty)
    }
}

/// `CSI <code>[;<modifiers>[;<text>]] u`, the shape Textual's extended-key reader takes.
private struct KittyKey {
    let code: Int
    let text: String?

    init?(parsing sequence: String) {
        guard sequence.hasPrefix("\u{1B}["), sequence.hasSuffix("u") else { return nil }
        let fields = sequence.dropFirst(2).dropLast().split(separator: ";", omittingEmptySubsequences: false)
        guard let first = fields.first, let code = Int(first.split(separator: ":")[0]) else { return nil }
        self.code = code
        text = fields.count > 2 && !fields[2].isEmpty
            ? String(fields[2].split(separator: ":").compactMap { Int($0).flatMap { Unicode.Scalar($0) }.map { Character($0) } })
            : nil
    }
}

@MainActor
private final class Recorder {
    private(set) var chunks: [Data] = []
    func append(_ data: Data) { chunks.append(data) }
    var text: String { String(decoding: chunks.reduce(Data(), +), as: UTF8.self) }
    func clear() { chunks.removeAll() }
}

/// A live Ghostty surface under the board's keyboard model, with what it writes recorded.
@MainActor
private final class Rig {
    let keyboard = SwarmBoardKeyboard()
    let recorder: Recorder
    let view: HeelerTerminalView
    private let window: UIWindow

    private init(recorder: Recorder, view: HeelerTerminalView, window: UIWindow) {
        self.recorder = recorder
        self.view = view
        self.window = window
    }

    static func make(kittyFlags: Bool) async throws -> Rig {
        let recorder = Recorder()
        var size: (columns: Int, rows: Int)?
        let view = TerminalScreenView.makeConfiguredTerminal(
            onSizeChanged: { size = ($0, $1) }, onSend: { recorder.append($0) }, notificationCenter: NotificationCenter())
        let controller = UIViewController()
        controller.view = view
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 520, height: 420)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        view.layoutIfNeeded()
        let deadline = ContinuousClock.now + .seconds(10)
        while view.viewportRows == nil || size?.rows != view.viewportRows, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(view.viewportRows != nil, "the surface never measured a grid")
        let rig = Rig(recorder: recorder, view: view, window: window)
        view.isLocalInputEnabled = true
        rig.keyboard.control.terminal = view
        if kittyFlags { view.receive(Data("\u{1B}[>25u".utf8)) }
        return rig
    }

    func close() { window.isHidden = true }

    /// Presses `key` until what the terminal wrote satisfies `accepts`: Ghostty applies the output
    /// that sets the flags off the main thread, so an early press can still write the legacy bytes.
    func write(_ key: AgentQuickKey, accepts: (String) -> Bool) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(10)
        var last = ""
        while ContinuousClock.now < deadline {
            recorder.clear()
            keyboard.send(key)
            let settle = ContinuousClock.now + .milliseconds(200)
            while recorder.text.isEmpty, ContinuousClock.now < settle { try await Task.sleep(for: .milliseconds(5)) }
            last = recorder.text
            if accepts(last) { return last }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("timed out waiting for \(key) to write an accepted sequence; last wrote \(last.debugDescription)")
        return last
    }

    func write(_ key: AgentQuickKey, expecting expected: String) async throws -> String {
        try await write(key) { $0 == expected }
    }
}
