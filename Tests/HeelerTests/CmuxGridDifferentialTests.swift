import Foundation
import Testing

@testable import Heeler

/// The encoder's bytes, fed to a terminal model, leave it holding what the grid
/// says: cell for cell, for a full paint and for every diff in a sequence.
@Suite("cmux grid differential")
struct CmuxGridDifferentialTests {
    private func follow(
        _ grids: [CmuxGrid], names: [String]? = nil, historyCounts: Bool = true, encoder start: CmuxGridEncoder = CmuxGridEncoder()
    ) {
        var encoder = start
        guard let first = grids.first else { return }
        let model = CmuxVTModel(columns: first.columns, rows: first.rows)
        for (index, grid) in grids.enumerated() {
            let label = names?[index] ?? "step \(index)"
            if model.columns != grid.columns || model.rows != grid.rows {
                model.resize(columns: grid.columns, rows: grid.rows)
            }
            model.feed(encoder.encode(grid).bytes)
            let expectation = CmuxVTExpectation(grid)
            let found = model.differences(from: expectation, historyCount: historyCounts ? grid.scrollbackRows : nil)
            #expect(found == [], "\(label) after the diff sequence")

            var fresh = CmuxGridEncoder()
            let alone = CmuxVTModel(columns: grid.columns, rows: grid.rows)
            alone.feed(fresh.encode(grid).bytes)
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
