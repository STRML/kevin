import Foundation
import Testing

@testable import Heeler

@MainActor
struct CmuxPaneAttachTests {
    @Test func anAttachPaintsItsSurfaceAndStopsWritingWhenThePaneCloses() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        var releases = 0
        let attach = CmuxPaneAttach(surfaceID: pane, write: { writes.append($0) }, release: { releases += 1 })
        let session = attach.open()
        var output = session.output.makeAsyncIterator()
        attach.receive(nil)
        attach.receive(CmuxGrid(surfaceID: UUID().uuidString, columns: 10, rows: 3,
                                rowSpans: [.init(row: 0, column: 0, text: "wrong")]))
        attach.receive(CmuxGrid(surfaceID: pane, columns: 10, rows: 3,
                                rowSpans: [.init(row: 0, column: 0, text: "right")]))
        let paint = try #require(try await output.next())
        #expect(String(decoding: paint, as: UTF8.self).contains("right"))
        attach.receive(nil)
        try await session.sendAcknowledged(Data("hello\r".utf8))
        #expect(writes == [.text("hello"), .key("enter")])
        attach.finish(throwing: TerminalProgramEnd.finished)
        do {
            _ = try await output.next()
            Issue.record("The closed pane still supplied output")
        } catch TerminalProgramEnd.finished {}
        await #expect(throws: (any Error).self) { try await session.sendAcknowledged(Data("late".utf8)) }
        #expect(writes == [.text("hello"), .key("enter")])
        await session.end()
        await session.end()
        #expect(releases == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aPassiveViewerClipsLocallyAndRepaintsOnRotationWithoutTakingThePane() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let viewer = CmuxPaneAttach(surfaceID: pane, write: { writes.append($0) }, release: {})
        let session = viewer.open(columns: 4, rows: 2)
        var output = session.output.makeAsyncIterator()
        viewer.receive(CmuxGrid(surfaceID: pane, columns: 10, rows: 2,
                                rowSpans: [.init(row: 0, column: 0, text: "abc"),
                                           .init(row: 0, column: 4, text: "hidden")]))
        let first = try #require(try await output.next())
        #expect(!String(decoding: first, as: UTF8.self).contains("hid"))
        let reports = try #require(session.sizeReports)
        var sizes = reports.makeAsyncIterator()
        let initial = try #require(await sizes.next())
        #expect(initial.isSetElsewhere && initial.offersSizeTakeOver)
        session.resize(cols: 12, rows: 2)
        let expanded = try #require(try await output.next())
        #expect(String(decoding: expanded, as: UTF8.self).contains("hid"))
        await session.end()
        #expect(writes.isEmpty)
    }

    @Test func typingAfterAnotherViewerTakesTheSizeReclaimsTheLocalGrid() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: pane, write: { writes.append($0) }, release: {})
        let session = attach.open(columns: 40, rows: 20)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .notSent)
        #expect(await ownership.fit() == .notSent)
        #expect(writes.isEmpty)
        #expect(await ownership.take() == .taken)
        attach.lostSize()
        session.resize(cols: 42, rows: 21)
        try await session.sendAcknowledged(Data("a".utf8))
        #expect(writes == [.viewport(40, 20), .viewport(42, 21), .text("a")])
        await session.end()
        #expect(writes.last == .clearViewport)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["\u{1B}[46;5u", "\u{1B}[44;5u", "\u{1B}[49;5u"])
    func aKeyCmuxCannotPressEndsTheViewWithNothingBehindItSent(bytes: String) async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { writes.append($0) }, release: {})
        let session = attach.open()
        var output = session.output.makeAsyncIterator()
        await #expect(throws: CmuxPaneAttach.unpressableKey) {
            try await session.sendAcknowledged(Data(bytes.utf8))
        }
        await #expect(throws: CmuxPaneAttach.unpressableKey) { _ = try await output.next() }
        await #expect(throws: TerminalAttachInputError.sessionEnded) {
            try await session.sendAcknowledged(Data([0x0D]))
        }
        #expect(writes.isEmpty)
        await session.end()
    }

    /// What came before the key went as typed; nothing after it may run it.
    @Test(.timeLimit(.minutes(1))) func textAheadOfAKeyCmuxCannotPressArrivesAndNothingBehindIt() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { writes.append($0) }, release: {})
        let session = attach.open()
        await #expect(throws: CmuxPaneAttach.unpressableKey) {
            try await session.sendAcknowledged(Data("ab\u{1B}[46;5ucd\r".utf8))
        }
        #expect(writes == [.text("ab")])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        ("\u{1B}b", "alt-b"), ("\u{1B}E", "alt-shift-e"), ("\u{1B}[1;5D", "ctrl-left"), ("\u{1B}[1;2A", "shift-up"),
    ])
    func aModifiedKeyIsPressedByName(sent: String, key: String) async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { writes.append($0) }, release: {})
        let session = attach.open()
        try await session.sendAcknowledged(Data(sent.utf8))
        #expect(writes == [.key(key)])
        await session.end()
    }

    /// cmux names no function key and no modified Home, End or Page key. It
    /// passes their escape sequences on as they are, so they go as text.
    @Test(.timeLimit(.minutes(1)), arguments: [
        ("\u{1B}OP", "\u{1B}OP"), ("\u{1B}OQ", "\u{1B}OQ"), ("\u{1B}OR", "\u{1B}OR"), ("\u{1B}OS", "\u{1B}OS"),
        ("\u{1B}[15~", "\u{1B}[15~"), ("\u{1B}[17~", "\u{1B}[17~"), ("\u{1B}[18~", "\u{1B}[18~"),
        ("\u{1B}[19~", "\u{1B}[19~"), ("\u{1B}[20~", "\u{1B}[20~"), ("\u{1B}[21~", "\u{1B}[21~"),
        ("\u{1B}[23~", "\u{1B}[23~"), ("\u{1B}[24~", "\u{1B}[24~"),
        ("\u{1B}[1;5P", "\u{1B}[1;5P"), ("\u{1B}[15;2~", "\u{1B}[15;2~"), ("\u{1B}[13;2~", "\u{1B}[13;2~"),
        ("\u{1B}[1;5H", "\u{1B}[1;5H"), ("\u{1B}[1;2F", "\u{1B}[1;2F"),
        ("\u{1B}[5;5~", "\u{1B}[5;5~"), ("\u{1B}[6;3~", "\u{1B}[6;3~"),
    ])
    func aKeyCmuxHasNoNameForGoesAsItsSequence(sent: String, typed: String) async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { writes.append($0) }, release: {})
        let session = attach.open()
        try await session.sendAcknowledged(Data(sent.utf8))
        #expect(writes == [.text(typed)])
        await session.end()
    }

    /// Editing keys a shell reads: Ctrl+/ and Ctrl+_ undo, Ctrl+^, Alt+. and
    /// Alt with a digit. cmux names none, so their bytes go as typed.
    @Test(.timeLimit(.minutes(1)), arguments: [
        ("\u{1F}", "\u{1F}"), ("\u{1B}[47;5u", "\u{1F}"), ("\u{1E}", "\u{1E}"), ("\u{1B}\u{1F}", "\u{1B}\u{1F}"),
        ("\u{1B}.", "\u{1B}."), ("\u{1B}1", "\u{1B}1"), ("\u{1B}-", "\u{1B}-"), ("\u{1B}+", "\u{1B}+"),
        ("\u{1B}>", "\u{1B}>"), ("\u{1B}[2~", "\u{1B}[2~"),
    ])
    func anEditingKeyCmuxHasNoNameForGoesAsItsBytes(sent: String, typed: String) async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { writes.append($0) }, release: {})
        let session = attach.open()
        try await session.sendAcknowledged(Data(sent.utf8))
        #expect(writes == [.text(typed)])
        await session.end()
    }

    /// cmux presses these two as kitty sequences even to a legacy program, so
    /// they go as the bytes themselves.
    @Test(.timeLimit(.minutes(1)), arguments: [("\u{1B}[105;5u", "\t"), ("\u{1B}[109;5u", "\r")])
    func controlIAndControlMArriveAsTheirBytes(sent: String, typed: String) async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { writes.append($0) }, release: {})
        let session = attach.open()
        try await session.sendAcknowledged(Data(sent.utf8))
        #expect(writes == [.text(typed)])
        await session.end()
    }

    /// Waits for what the input queue and its retries write on their own.
    private func settles(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test(.timeLimit(.minutes(1))) func aSizeHeldFromBeforeARefusedResizeIsStillGivenBack() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        var refusesSizes = false
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { input in
            writes.append(input)
            if refusesSizes, case .viewport = input { throw TerminalAttachInputError.notSent }
        }, release: {})
        let session = attach.open(columns: 40, rows: 20)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.take() == .taken)
        refusesSizes = true
        session.resize(cols: 50, rows: 20)
        try await settles { writes.last == .viewport(50, 20) }
        ownership.viewerLeft()
        try await settles { writes.last == .clearViewport }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedClearIsAskedAgainUntilItIsAnswered() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        var refusals = 2
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { input in
            writes.append(input)
            if input == .clearViewport, refusals > 0 {
                refusals -= 1
                throw TerminalAttachInputError.notSent
            }
        }, release: {})
        let session = attach.open(columns: 40, rows: 20)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.take() == .taken)
        ownership.viewerLeft()
        try await settles { writes.filter { $0 == .clearViewport }.count == 3 }
        try await Task.sleep(for: .milliseconds(500))
        await session.end()
        #expect(writes.filter { $0 == .clearViewport }.count == 3)
    }

    @Test(.timeLimit(.minutes(1))) func takingTheSizeAgainStopsAskingForAClear() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        var refusesClears = true
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { input in
            writes.append(input)
            if refusesClears, input == .clearViewport { throw TerminalAttachInputError.notSent }
        }, release: {})
        let session = attach.open(columns: 40, rows: 20)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.take() == .taken)
        ownership.viewerLeft()
        try await settles { writes.contains(.clearViewport) }
        #expect(await ownership.take() == .taken)
        let asked = writes.count
        try await Task.sleep(for: .milliseconds(500))
        #expect(writes.count == asked)
        refusesClears = false
        await session.end()
        #expect(writes.last == .clearViewport)
    }

    @Test func viewportsAndInputStayWithTheirOwnAttach() async throws {
        let pane = UUID().uuidString
        var first: [CmuxPaneAttach.Input] = []
        var second: [CmuxPaneAttach.Input] = []
        let a = CmuxPaneAttach(surfaceID: pane, write: { first.append($0) }, release: {})
        let b = CmuxPaneAttach(surfaceID: pane, write: { second.append($0) }, release: {})
        let one = a.open()
        let two = b.open()
        let grid = CmuxGrid(surfaceID: pane, columns: 80, rows: 24, rowSpans: [.init(row: 0, column: 0, text: "shared")])
        a.receive(grid)
        b.receive(grid)
        var screenOne = one.output.makeAsyncIterator()
        var screenTwo = two.output.makeAsyncIterator()
        #expect(try await screenOne.next() == screenTwo.next())
        one.resize(cols: 40, rows: 20)
        try await one.sendAcknowledged(Data([0x03]))
        two.resize(cols: 90, rows: 40)
        try await two.sendAcknowledged(Data("界".utf8))
        await one.end()
        #expect(first == [.viewport(40, 20), .key("ctrl-c"), .clearViewport])
        #expect(second == [.viewport(90, 40), .text("界")])
        await two.end()
        #expect(second.last == .clearViewport)
    }
}
