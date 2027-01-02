import Foundation
import Testing

@testable import Heeler

@Suite("Terminal row store properties")
struct TerminalRowStorePropertyTests {
    private typealias Line = [CmuxGrid.Span]

    private static let styles: [CmuxGrid.Style] = [
        .default,
        CmuxGrid.Style(foreground: .palette(3), flags: .bold),
        CmuxGrid.Style(background: .rgb(.init(15, 18, 22)), flags: [.faint, .inverse]),
    ]

    private static func line(_ text: String, style: CmuxGrid.Style = .default) -> Line {
        text.isEmpty ? [] : [CmuxGrid.Span(row: 0, column: 0, text: text, style: style)]
    }

    private static func randomLine(_ rng: inout SeededSplitMix64, serial: Int) -> Line {
        guard rng.nextBool(probability: 0.9) else { return [] }
        let label = "row \(serial) \(rng.pick(from: PropertyAlphabet.words))"
        var spans = line(label, style: rng.pick(from: styles))
        if rng.nextBool(probability: 0.3) {
            spans.append(
                CmuxGrid.Span(row: 0, column: label.count + 2, text: "tail 漢", style: rng.pick(from: styles)))
        }
        return spans
    }

    private static func placed(_ lines: [Line]) -> [CmuxGrid.Span] {
        lines.enumerated().flatMap { row, spans in
            spans.map { span in
                var moved = span
                moved.row = row
                return moved
            }
        }
    }

    private static func grid(
        _ screen: CmuxGrid.Screen, live: [Line], scrollback: [Line] = [], total: UInt64 = 0, revision: UInt64 = 1,
        columns: Int
    ) -> CmuxGrid {
        CmuxGrid(
            surfaceID: "surface", renderEpoch: "epoch", columns: columns, rows: live.count, isFull: true,
            activeScreen: screen, modes: [], rowSpans: placed(live), scrollbackSpans: placed(scrollback),
            scrollbackRows: scrollback.count, historyRows: total, rowSpaceRevision: revision, anchor: "screen")
    }

    private static func requireBounds(_ store: TerminalRowStore, _ run: PropertyRun) throws {
        let viewport = store.viewportRows
        let lastStart = max(0, store.bodyRows.count - store.visibleBodyRowCount)
        try run.require(
            store.bodyRows.count <= store.maxRows, "body \(store.bodyRows.count) exceeds \(store.maxRows)")
        try run.require(
            (0...lastStart).contains(store.liveWindowStart),
            "live window \(store.liveWindowStart) is outside 0...\(lastStart)")
        try run.require(store.visibleBodyRowCount >= 1, "no visible body row")
        try run.require(store.estimatedScrollableBodyRowCount >= 1, "no scrollable body row")
        try run.require(store.distanceFromLiveBottom >= 0, "negative distance from the live bottom")
        if store.mode == .primary {
            try run.require(store.distanceFromLiveBottom == 0, "a primary screen is always at its live bottom")
        }
        let target = store.preferredRemoteScrollRow
        try run.require(
            target.map { (0..<viewport).contains($0) } ?? (viewport == 0), "scroll row \(target ?? -1) of \(viewport)")
    }

    // MARK: Primary screen

    /// A terminal's scrollback as the remote holds it. `remembered` is the
    /// newest part of it a client that saw every frame so far can know.
    private struct PrimaryTerminal {
        var remembered: [Line] = []
        var live: [Line] = []
        var total: UInt64 = 0
        var revision: UInt64 = 1
        var columns = 40
        var serial = 0

        mutating func push(_ count: Int, _ rng: inout SeededSplitMix64) {
            for _ in 0..<count {
                remembered.append(live.removeFirst())
                live.append(newLine(&rng))
            }
            total += UInt64(count)
        }

        mutating func newLine(_ rng: inout SeededSplitMix64) -> Line {
            serial += 1
            return TerminalRowStorePropertyTests.randomLine(&rng, serial: serial)
        }

        mutating func restyle(row: Int, _ rng: inout SeededSplitMix64) {
            live[row] = live[row].map { span in
                var styled = span
                styled.style = rng.pick(from: styles)
                return styled
            }
        }

        /// Older scrollback the client had not read yet.
        mutating func reveal(_ count: Int, _ rng: inout SeededSplitMix64) {
            let unread = Int(total) - remembered.count
            remembered = (0..<min(count, unread)).map { _ in newLine(&rng) } + remembered
        }

        mutating func resize(rows: Int, columns: Int, _ rng: inout SeededSplitMix64) {
            self.columns = columns
            live = (0..<rows).map { _ in newLine(&rng) }
        }

        func frame(carrying count: Int) -> CmuxGrid {
            grid(
                .primary, live: live, scrollback: Array(remembered.suffix(count)), total: total, revision: revision,
                columns: columns)
        }
    }

    private enum PrimaryChange: CaseIterable {
        case none, push, burst, restyle, reveal, revision, resize, clear

        var carriesAllScrollback: Bool { [.reveal, .revision, .resize, .clear].contains(self) }
    }

    private static func apply(
        _ change: PrimaryChange, to terminal: inout PrimaryTerminal, _ rng: inout SeededSplitMix64
    ) {
        switch change {
        case .none: break
        case .push:
            if rng.nextBool(probability: 0.3) { terminal.restyle(row: 0, &rng) }
            terminal.push(rng.nextInt(in: 1...5), &rng)
        case .burst: terminal.push(rng.nextInt(in: 20...90), &rng)
        case .restyle: terminal.restyle(row: rng.nextInt(in: 0...(terminal.live.count - 1)), &rng)
        case .reveal: terminal.reveal(rng.nextInt(in: 1...40), &rng)
        case .revision:
            terminal.revision += 1
            terminal.live[0] = terminal.newLine(&rng)
        case .resize:
            terminal.revision += 1
            terminal.resize(rows: rng.nextInt(in: 1...30), columns: rng.nextInt(in: 8...60), &rng)
        case .clear:
            terminal.revision += 1
            terminal.remembered = []
            terminal.total = 0
        }
    }

    /// Everything outside the update's dirty range must be what the store
    /// already showed, or a renderer that redraws only that range is stale.
    private static func requireHonestUpdate(
        _ update: TerminalRowStoreUpdate, before: [TerminalStyledRow], after: [TerminalStyledRow], _ run: PropertyRun
    ) throws {
        guard !update.reset else { return }
        try run.require(
            after.count == before.count + update.appendedBottomRows - update.trimmedTopRows,
            "\(before.count) + \(update.appendedBottomRows) - \(update.trimmedTopRows) is not \(after.count)")
        let dirty = update.dirtyRowRange ?? 0..<0
        for index in after.indices where !dirty.contains(index) {
            let source = index + update.trimmedTopRows
            try run.require(
                before.indices.contains(source) && before[source] == after[index],
                "row \(index) changed outside the dirty range \(dirty)")
        }
    }

    @Test("Incremental primary frames equal one full rebuild", arguments: UInt64(1)...24)
    func primaryIngestMatchesFullRebuild(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        let maxRows = rng.pick(from: [64, 100, 400])
        var store = TerminalRowStore(maxRows: maxRows)
        var terminal = PrimaryTerminal()
        terminal.resize(rows: rng.nextInt(in: 2...24), columns: 40, &rng)
        terminal.push(rng.nextInt(in: 0...60), &rng)
        terminal.total += UInt64(rng.nextInt(in: 0...100))
        store.ingest(terminal.frame(carrying: .max))
        var incrementalFrames = 0

        for step in 1...50 {
            run.step = step
            let change = rng.nextBool(probability: 0.6) ? .push : rng.pick(from: PrimaryChange.allCases)
            let previousTotal = terminal.total
            Self.apply(change, to: &terminal, &rng)
            let carried: Int
            let pushed = change.carriesAllScrollback ? 0 : Int(terminal.total - previousTotal)
            if change.carriesAllScrollback {
                carried = terminal.remembered.count
            } else if pushed > 1, rng.nextBool(probability: 0.1) {
                carried = pushed - 1
                terminal.remembered = Array(terminal.remembered.suffix(carried))
            } else {
                carried = min(terminal.remembered.count, pushed + rng.nextInt(in: 0...20))
            }

            let before = store.bodyRows
            let update = store.ingest(terminal.frame(carrying: carried))
            incrementalFrames += update.reset ? 0 : 1
            var oracle = TerminalRowStore(maxRows: maxRows)
            oracle.ingest(terminal.frame(carrying: .max))

            try run.require(
                store.bodyRows == oracle.bodyRows,
                "\(change) diverged: \(store.bodyRows.count) rows, a rebuild has \(oracle.bodyRows.count)")
            try run.require(store.liveWindowStart == oracle.liveWindowStart, "live window diverged after \(change)")
            try run.require(store.historyTotal == terminal.total, "history total diverged after \(change)")
            try Self.requireHonestUpdate(update, before: before, after: store.bodyRows, run)
            try Self.requireBounds(store, run)
        }
        try run.require(incrementalFrames >= 20, "only \(incrementalFrames) frames took the incremental path")
    }

    // MARK: Alternate screen

    /// A full-screen agent CLI over a transcript of unique lines.
    private struct AlternateTUI {
        let bodyHeight: Int
        let hasStickyHeader: Bool
        let topPadding: Int
        let columns = 60
        var lineCount: Int
        var scrolledUp = 0
        var tick = 0

        var visible: Range<Int> { (lineCount - bodyHeight - scrolledUp)..<(lineCount - scrolledUp) }

        static func text(_ line: Int) -> String { "transcript line \(line)" }

        func frame(style: CmuxGrid.Style = .default) -> CmuxGrid {
            let rule = String(repeating: "─", count: columns)
            var body = visible.map(Self.text)
            if scrolledUp > 0 {
                body[bodyHeight - 1] = String(repeating: " ", count: 30) + "↓ \(scrolledUp) lines"
            }
            let header = hasStickyHeader ? ["> pinned question", rule] : []
            let padding = Array(repeating: "", count: topPadding)
            let dock = [rule, "> draft", "status tick \(tick)"]
            return grid(.alternate, live: (padding + header + body + dock).map { line($0, style: style) }, columns: columns)
        }
    }

    /// What `store` gets wrong about the transcript from `oldest` on, if anything.
    private static func stitchingFault(_ store: TerminalRowStore, _ tui: AlternateTUI, oldest: Int) -> String? {
        let text = store.bodyRows.map(\.plainText)
        if let badge = text.first(where: { $0.contains("↓") }) { return "kept the scroll badge \(badge)" }
        let stitched = text.filter { $0.hasPrefix("transcript line ") }
        let expected = (oldest..<tui.lineCount).map(AlternateTUI.text)
        guard stitched != expected else { return nil }
        return "at offset \(tui.scrolledUp) lost \(expected.filter { !stitched.contains($0) }), "
            + "extra \(stitched.filter { !expected.contains($0) }), \(stitched.count) lines for \(expected.count)"
    }

    @Test("Scrolling up and back down stitches each transcript line once", arguments: UInt64(1)...40)
    func alternateScrollRoundTrip(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        var tui = AlternateTUI(
            bodyHeight: rng.nextInt(in: 12...24), hasStickyHeader: rng.nextBool(),
            topPadding: rng.nextBool(probability: 0.3) ? 1 : 0, lineCount: 200)
        var store = TerminalRowStore(maxRows: 400)
        store.ingest(tui.frame())
        let depth = rng.nextInt(in: 1...60)
        var oldest = tui.visible.lowerBound
        var fault: String?

        for direction in [1, -1] {
            let goal = direction > 0 ? depth : 0
            while tui.scrolledUp != goal {
                run.step += 1
                let distance = min(abs(goal - tui.scrolledUp), rng.nextInt(in: 1...(tui.bodyHeight / 3)))
                tui.scrolledUp += direction * distance
                tui.tick += rng.nextInt(in: 0...1)
                oldest = min(oldest, tui.visible.lowerBound)
                let update = store.ingest(tui.frame(), preserveHistoryOnUnmatched: true)
                try run.require(!update.reset && !update.unmatched, "lost the canvas at offset \(tui.scrolledUp)")
                try Self.requireBounds(store, run)
                fault = fault ?? Self.stitchingFault(store, tui, oldest: oldest)
            }
        }
        try run.require(store.distanceFromLiveBottom == 0, "\(store.distanceFromLiveBottom) rows from the live bottom")
        try run.require(fault == nil, fault ?? "")

        let rows = store.bodyRows
        let bands = [store.pinnedTopRows.count, store.pinnedBottomRows.count]
        let restyled = store.ingest(tui.frame(style: Self.styles[1]))
        try run.require(!restyled.reset, "a style-only frame reset the canvas")
        try run.require(store.bodyRows.map(\.plainText) == rows.map(\.plainText), "a style-only frame changed text")
        try run.require(
            [store.pinnedTopRows.count, store.pinnedBottomRows.count] == bands, "a style-only frame moved the bands")
    }

    @Test("Any alternate or primary frame sequence keeps the store in bounds", arguments: UInt64(1)...40)
    func arbitraryFramesStayInBounds(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        var store = TerminalRowStore(maxRows: 64)
        var rows = rng.nextInt(in: 1...30)
        for step in 1...40 {
            run.step = step
            if rng.nextBool(probability: 0.1) { rows = rng.nextInt(in: 1...30) }
            let screen: CmuxGrid.Screen = rng.nextBool(probability: 0.85) ? .alternate : .primary
            let live = (0..<rows).map { _ in Self.line(Self.chromeRow(&rng)) }
            store.ingest(
                Self.grid(screen, live: live, columns: 40), localRows: rng.nextBool(probability: 0.1) ? rows + 2 : nil,
                preserveHistoryOnUnmatched: rng.nextBool())
            try Self.requireBounds(store, run)
            if rng.nextBool(probability: 0.2) {
                store.snapToLiveBottom()
                try Self.requireBounds(store, run)
                try run.require(store.distanceFromLiveBottom == 0, "snapping left the live bottom")
            }
        }
    }

    // MARK: Chrome detection

    private static func chromeRow(_ rng: inout SeededSplitMix64) -> String {
        switch rng.nextInt(in: 0...8) {
        case 0: ""
        case 1: String(repeating: "─", count: 40)
        case 2: "> " + rng.words(0...2)
        case 3: "⠏ 5/6 steps · Running command... \(rng.nextInt(in: 1...9))s"
        case 4: String(repeating: " ", count: 20) + "↓ \(rng.nextInt(in: 1...99)) lines"
        case 5: "status \(rng.nextInt(in: 0...3))"
        default: "transcript line \(rng.nextInt(in: 0...40))"
        }
    }

    @Test("Pinned bands and docks always leave a body", arguments: UInt64(1)...200)
    func chromeDetectionLeavesABody(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        for step in 1...20 {
            run.step = step
            let old = (0..<rng.nextInt(in: 0...30)).map { _ in Self.chromeRow(&rng) }
            var new = rng.nextBool(probability: 0.8) ? old : Array(old.dropLast())
            for index in new.indices where rng.nextBool(probability: 0.2) { new[index] = Self.chromeRow(&rng) }

            let bands = TerminalPinnedBands.between(old: old, new: new)
            let count = min(old.count, new.count)
            try run.require(bands.top >= 0 && bands.bottom >= 0, "negative bands \(bands)")
            try run.require(bands.isEmpty || bands.top + bands.bottom <= count - 2, "\(bands) fill \(count) rows")

            let header = TerminalRowStore.stickyTopHeaderRowCount(in: new)
            try run.require(header == 0 || (1...(new.count - 2)).contains(header), "header of \(header)/\(new.count)")
            guard let dock = TerminalRowStore.bottomInputDock(in: new) else { continue }
            try run.require(
                dock.rowCount >= 2 && dock.rowCount <= new.count - 2, "dock of \(dock.rowCount)/\(new.count)")
        }
    }

    @Test("Primary delta == 0 dirtyRowRange covers only changed live rows", arguments: UInt64(1)...20)
    func primaryDeltaZeroDirtyRowRangeMatchesChangedRows(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        var store = TerminalRowStore(maxRows: 120)
        var terminal = PrimaryTerminal()
        terminal.resize(rows: 16, columns: 40, &rng)
        terminal.push(20, &rng)
        _ = store.ingest(terminal.frame(carrying: 20))
        let historyCount = store.bodyRows.count - terminal.live.count

        for step in 1...15 {
            run.step = step
            let beforeLive = Array(store.bodyRows[historyCount...])
            if rng.nextBool(probability: 0.35) {
                let update = store.ingest(terminal.frame(carrying: 20))
                try run.require(update.dirtyRowRange == nil, "no-op frame dirtied \(String(describing: update.dirtyRowRange))")
            } else {
                let targetRow = rng.nextInt(in: 0...(terminal.live.count - 1))
                terminal.live[targetRow] = terminal.newLine(&rng)
                let update = store.ingest(terminal.frame(carrying: 20))
                let afterLive = Array(store.bodyRows[historyCount...])
                let changed = beforeLive.indices.filter { beforeLive[$0] != afterLive[$0] }
                let expected: Range<Int>? = changed.first.flatMap { first in
                    changed.last.map { (historyCount + first)..<(historyCount + $0 + 1) }
                }
                try run.require(
                    update.dirtyRowRange == expected,
                    "expected dirtyRowRange \(String(describing: expected)), got \(String(describing: update.dirtyRowRange))")
            }
        }
    }

    @Test("Search matches naive case-insensitive oracle with valid cell column bounds", arguments: UInt64(1)...24)
    func searchMatchesOracleCaseInsensitiveAndColumnBounds(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        var store = TerminalRowStore(maxRows: 120)
        let columns = 40
        let tokens = ["Foo", "bar", "Err", "café", "漢a", "ALPHA"]
        let live = (0..<18).map { _ -> Line in
            let text = "\(rng.pick(from: tokens)) \(rng.pick(from: tokens)) \(rng.nextInt(in: 0...9))"
            return Self.line(text)
        }
        store.ingest(Self.grid(.primary, live: live, columns: columns))

        let query = rng.pick(from: ["foo", "ERR", "CAFÉ", "漢A", "alpha", "missing"])
        #expect(store.search(query: "").isEmpty)
        let actual = store.search(query: query)

        var expected: [TerminalSearchMatch] = []
        for (rowIdx, row) in store.bodyRows.enumerated() {
            let text = row.plainText
            var start = text.startIndex
            while start < text.endIndex,
                  let found = text.range(of: query, options: .caseInsensitive, range: start..<text.endIndex)
            {
                let startCol = text[..<found.lowerBound].reduce(0) { $0 + max(1, CmuxCellWidth.of($1)) }
                let width = text[found].reduce(0) { $0 + max(1, CmuxCellWidth.of($1)) }
                expected.append(TerminalSearchMatch(
                    region: .body, row: rowIdx, columnRange: startCol..<(startCol + width)))
                start = found.upperBound
            }
        }

        try run.require(actual == expected, "search(\(query)) diverged: \(actual) vs \(expected)")
        for match in actual {
            try run.require(!match.columnRange.isEmpty, "empty columnRange in \(match)")
            try run.require(match.columnRange.upperBound <= columns, "column out of bounds in \(match)")
        }
    }

    @Test("cellText and wordColumnRange respect wide characters and stay in bounds", arguments: UInt64(1)...24)
    func cellTextRoundTripsPlainTextAndRespectsWideChars(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        let columns = 40
        let sample = "hi \(rng.pick(from: ["word_1", "漢語", "beta", "x_y"])) tail"
        let row = TerminalStyledRow(runs: [TerminalStyledRun(
            column: 0,
            width: sample.reduce(0) { $0 + max(1, CmuxCellWidth.of($1)) },
            text: sample,
            style: .default)])
        try run.require(row.cellText(in: 0..<columns) == sample, "round-trip mismatch for \(sample)")
        for col in 0..<columns {
            let word = row.wordColumnRange(at: col)
            try run.require(!word.isEmpty, "empty word range at col \(col)")
            try run.require(word.contains(col), "word range \(word) does not contain \(col)")
        }
    }
}
