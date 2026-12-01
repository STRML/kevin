import Foundation
import Testing

@testable import Heeler

/// The encoder's bytes, fed to a terminal model, leave it holding what the grid
/// says: cell for cell, for a full paint and for every diff in a sequence.
@Suite("cmux grid differential")
struct CmuxGridDifferentialTests {
    private func follow(
        _ grids: [CmuxGrid], names: [String]? = nil, historyCounts: Bool = true, exactHistory: Bool = false,
        local: CmuxGrid.Size? = nil, encoder start: CmuxGridEncoder = CmuxGridEncoder()
    ) {
        var encoder = start
        guard let first = grids.first else { return }
        let model = CmuxVTModel(columns: local?.columns ?? first.columns, rows: local?.rows ?? first.rows)
        var held: Int?
        var lastTotal: UInt64?
        for (index, grid) in grids.enumerated() {
            let label = names?[index] ?? "step \(index)"
            let size = local ?? CmuxGrid.Size(columns: grid.columns, rows: grid.rows)
            if model.columns != size.columns || model.rows != size.rows {
                model.resize(columns: size.columns, rows: size.rows)
            }
            let paint = encoder.encode(grid, local: local)
            model.feed(paint.bytes)
            if paint.kind == .full {
                held = grid.scrollbackRows
            } else if let before = held, let total = grid.historyRows, let last = lastTotal, total >= last {
                held = before + min(Int(total - last), grid.scrollbackRows)
            }
            lastTotal = grid.historyRows
            let shown = local.map { grid.clipped(columns: $0.columns, rows: $0.rows) } ?? grid
            let expectation = CmuxVTExpectation(shown)
            let wanted = exactHistory ? held : (historyCounts ? grid.scrollbackRows : nil)
            let found = model.differences(from: expectation, historyCount: wanted)
            #expect(found == [], "\(label) after the diff sequence")

            var fresh = CmuxGridEncoder()
            let alone = CmuxVTModel(columns: size.columns, rows: size.rows)
            alone.feed(fresh.encode(grid, local: local).bytes)
            let freshFound = alone.differences(from: expectation, historyCount: historyCounts ? grid.scrollbackRows : nil)
            #expect(freshFound == [], "\(label) as a full paint")
        }
    }

    @Test("the shell capture: a full paint, three diffs and a resize")
    func shellCapture() throws {
        let grids = try CmuxGridFixture.grids("cmux-grid-shell.json")
        #expect(grids.count == 4)
        follow(grids, names: ["q2", "q5", "q7", "q10 at 50x30"])
    }

    @Test("the real cmux 0.65.2 replays: facts the encoder relies on")
    func realReplayFacts() throws {
        let replays = Dictionary(uniqueKeysWithValues: try CmuxGridFixture.dev().map { ($0.name, $0.grid) })
        let window = try #require(replays["scrollback"])
        let screen = try #require(replays["scrollback-screen"])
        let wide = try #require(replays["wide"])
        let alternate = try #require(replays["alternate"])
        #expect((window.columns, window.rows) == (113, 40))
        #expect(window.scrollbackRows == 240 && window.historyRows == 354)
        #expect(screen.scrollbackRows == 354 && screen.historyRows == 354)
        #expect(wide.scrollbackRows == 240 && wide.historyRows == 356)
        #expect(alternate.activeScreen == .alternate && alternate.scrollbackRows == 0)
        #expect(wide.rowSpans.contains { $0.text == "👩\u{200D}💻" && $0.cellWidth == 2 })
        #expect(wide.rowSpans.contains { $0.text == "e\u{301}" && $0.cellWidth == 1 })
    }

    @Test("each real replay painted alone, and in every order")
    func realReplays() throws {
        let replays = try CmuxGridFixture.dev()
        for replay in replays { follow([replay.grid], names: [replay.name]) }
        follow(replays.map(\.grid), names: replays.map(\.name))
        follow(replays.reversed().map(\.grid), names: replays.reversed().map(\.name))
    }

    @Test("two more lines in the real history are two lines pushed, as a diff")
    func realScrollGrowth() throws {
        let replays = Dictionary(uniqueKeysWithValues: try CmuxGridFixture.dev().map { ($0.name, $0.grid) })
        let window = try #require(replays["scrollback"])
        let wide = try #require(replays["wide"])
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 113, rows: 40)
        model.feed(encoder.encode(window).bytes)
        #expect(model.history.count == 240)
        let next = encoder.encode(wide)
        model.feed(next.bytes)
        #expect(next.kind == .diff)
        #expect(model.history.count == 242)
        #expect(model.differences(from: CmuxVTExpectation(wide)).isEmpty)
    }

    @Test("the real replays on a smaller and a larger terminal")
    func realReplaysAtOtherSizes() throws {
        let replays = try CmuxGridFixture.dev()
        for size in [CmuxGrid.Size(columns: 50, rows: 20), .init(columns: 80, rows: 40), .init(columns: 200, rows: 60)] {
            follow(replays.map(\.grid), names: replays.map { "\($0.name) at \(size)" }, local: size)
        }
    }

    @Test("every synthetic case, painted alone and after the one before it")
    func syntheticCases() throws {
        let cases = try CmuxGridFixture.synthetic()
        #expect(cases.count >= 19)
        follow(cases.map(\.grid), names: cases.map(\.name))
    }

    @Test("every synthetic case, in reverse order")
    func syntheticReversed() throws {
        let cases = try CmuxGridFixture.synthetic().reversed()
        follow(cases.map(\.grid), names: cases.map(\.name))
    }

    @Test("random grids and the steps between them, for 80 seeds")
    func randomSequences() {
        for seed in 1...80 {
            var generator = CmuxGridGenerator(seed: UInt64(seed), columns: 12 + seed % 30, rows: 4 + seed % 9)
            generator.randomizeAll()
            var grids = [generator.grid]
            for _ in 0..<24 {
                generator.apply(CmuxGridGenerator.Step.allCases[generator.int(0..<CmuxGridGenerator.Step.allCases.count)])
                grids.append(generator.grid)
            }
            follow(grids, names: (0..<grids.count).map { "seed \(seed) step \($0)" })
        }
    }

    @Test("random sequences where the alternate frame carries the scrollback")
    func randomAlternateWithHistory() {
        for seed in 100...120 {
            var generator = CmuxGridGenerator(seed: UInt64(seed), columns: 16 + seed % 20, rows: 5 + seed % 6)
            generator.alternateKeepsScrollback = true
            generator.randomizeAll()
            var grids = [generator.grid]
            for _ in 0..<20 {
                generator.apply(CmuxGridGenerator.Step.allCases[generator.int(0..<CmuxGridGenerator.Step.allCases.count)])
                grids.append(generator.grid)
            }
            follow(grids, names: (0..<grids.count).map { "seed \(seed) step \($0)" })
        }
    }

    @Test("random sequences that scroll under a scrollback limit")
    func randomWithEviction() {
        for seed in 200...230 {
            var generator = CmuxGridGenerator(seed: UInt64(seed), columns: 14 + seed % 20, rows: 4 + seed % 7)
            generator.scrollbackLimit = 6
            generator.randomizeAll()
            var grids = [generator.grid]
            for _ in 0..<30 {
                generator.apply(generator.chance(60) ? .scroll : .editRows)
                grids.append(generator.grid)
            }
            follow(grids, names: (0..<grids.count).map { "seed \(seed) step \($0)" }, historyCounts: false)
        }
    }

    @Test("repeated and blank lines still grow history by every line pushed, under a scrollback limit")
    func repeatedLines() {
        for seed in 300...330 {
            var generator = CmuxGridGenerator(seed: UInt64(seed), columns: 14 + seed % 12, rows: 4 + seed % 5)
            generator.repeatedLines = true
            generator.scrollbackLimit = 2 + seed % 3
            generator.randomizeAll()
            var grids = [generator.grid]
            for _ in 0..<30 {
                generator.apply(generator.chance(70) ? .scroll : .editRows)
                grids.append(generator.grid)
            }
            follow(grids, names: (0..<grids.count).map { "seed \(seed) step \($0)" }, exactHistory: true)
        }
    }

    @Test("a smaller or larger terminal shows the grid clipped or padded, across random sequences")
    func randomLocalSizes() {
        for seed in 400...440 {
            var generator = CmuxGridGenerator(seed: UInt64(seed), columns: 16 + seed % 24, rows: 5 + seed % 8)
            generator.randomizeAll()
            var grids = [generator.grid]
            for _ in 0..<20 {
                generator.apply(CmuxGridGenerator.Step.allCases[generator.int(0..<CmuxGridGenerator.Step.allCases.count)])
                grids.append(generator.grid)
            }
            let size = CmuxGrid.Size(columns: 4 + (seed * 7) % 40, rows: 2 + (seed * 3) % 14)
            follow(grids, names: (0..<grids.count).map { "seed \(seed) step \($0) local \(size)" }, local: size)
        }
    }

    @Test("frames that list only the modes that differ from a reset, across random sequences")
    func randomOmittedModes() {
        for seed in 500...530 {
            var generator = CmuxGridGenerator(seed: UInt64(seed), columns: 14 + seed % 20, rows: 4 + seed % 7)
            generator.omitsDefaultModes = true
            generator.randomizeAll()
            var grids = [generator.grid]
            for _ in 0..<25 {
                generator.apply(generator.chance(50) ? .toggleMode : CmuxGridGenerator.Step.allCases[generator.int(0..<CmuxGridGenerator.Step.allCases.count)])
                grids.append(generator.grid)
            }
            follow(grids, names: (0..<grids.count).map { "seed \($0) omitted \($0)" })
        }
    }

    @Test("a diff after a diff leaves no stale cell behind")
    func repeatedDiffs() {
        var generator = CmuxGridGenerator(seed: 4242, columns: 40, rows: 10)
        generator.randomizeAll()
        var grids: [CmuxGrid] = []
        for _ in 0..<150 {
            generator.apply(.editRows)
            grids.append(generator.grid)
        }
        follow(grids)
    }
}
