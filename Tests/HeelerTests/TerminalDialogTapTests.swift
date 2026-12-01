import Foundation
import Testing
@testable import Heeler

@MainActor
struct TerminalDialogTapTests {
    private func question() throws -> ANSIScreen {
        try ScreenFixture.screen("claude-39-c8-phone-question-titled-rule")
    }

    @Test func onlyParserOwnedRowsBecomeTargetsOnTheDisplayedGrid() throws {
        let screen = try question()
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        let viewport = screen.rows.map(\.text)
        func target(_ row: Int, _ col: Int = 5, columns: Int = 80, scroll: Bool = false) -> TerminalDialogChoice? {
            TerminalDialogLayout(dialog: dialog, screen: screen, viewport: viewport,
                                 columns: columns, firstRow: 0, live: !scroll).choice(row: row, column: col)
        }
        #expect(target(31) == .option(1))
        #expect(target(32) == .option(1))
        #expect(target(34) == .option(2))
        #expect(target(35) == .option(3))
        #expect(target(37) == .option(4))
        #expect(target(29) == nil)
        #expect(target(36) == nil)
        #expect(target(31, 74) == nil)
        #expect(target(31, scroll: true) == nil)

        let clipped = Array(viewport.dropFirst(30).prefix(7))
        let partial = TerminalDialogLayout(dialog: dialog, screen: screen, viewport: clipped,
                                           columns: 60, firstRow: 30, live: true)
        #expect(partial.choice(row: 3, column: 5) == .option(2))
        var stale = clipped
        stale[3] = "  2. Delete everything"
        let changed = TerminalDialogLayout(dialog: dialog, screen: screen, viewport: stale,
                                           columns: 60, firstRow: 30, live: true)
        #expect(changed.choice(row: 3, column: 5) == nil)
    }

    @Test func armExpiresAndConfirmationConsumesIt() {
        var arm = TerminalDialogArm()
        let now = ContinuousClock.now
        #expect(!arm.tap(.option(1), now: now))
        #expect(!arm.tap(.option(2), now: now))
        #expect(!arm.tap(.option(2), now: now + .seconds(5)))
        #expect(arm.tap(.option(2), now: now + .seconds(6)))
        #expect(!arm.tap(.option(2), now: now + .seconds(6)))
        arm.clear()
        #expect(!arm.tap(.option(2), now: now + .seconds(6)))
    }

    @Test func guardedWriterChecksTheScreenAtDelivery() async throws {
        let screen = try question()
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        let moved = try ScreenFixture.screen("claude-11-c4-q2")
        let keys = KeyLog()
        func run(with final: ANSIScreen, connected: Bool) async throws {
            var io = BlockedScreenIO.unavailable
            io.readScreen = { screen }
            io.typeWhileShowing = { input, check in
                guard await check(final), connected else { throw TransportError.cancelled }
                if case .keys(let batch) = input { await keys.append(batch) }
            }
            try await TerminalDialogAnswer.send(.option(2), on: dialog, io: io, current: { true })
        }
        await #expect(throws: (any Error).self) { try await run(with: moved, connected: true) }
        await #expect(throws: (any Error).self) { try await run(with: screen, connected: false) }
        #expect(keys.values.isEmpty)
        try await run(with: screen, connected: true)
        #expect(keys.values == ["2"])
    }

    @MainActor private final class KeyLog {
        var values: [String] = []
        func append(_ batch: [String]) { values += batch }
    }
}
