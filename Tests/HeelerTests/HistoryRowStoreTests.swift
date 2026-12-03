import Foundation
import Testing

@testable import Heeler

@Suite("History row store")
struct HistoryRowStoreTests {
    private typealias Store = HistoryRowStore<String>

    private func lines(_ range: Range<Int>, tag: String = "") -> [String] {
        range.map { "row \($0)\(tag)" }
    }

    private func key(_ generation: Int = 1, _ revision: UInt64 = 1) -> HistoryKey {
        HistoryKey(generation: generation, revision: revision)
    }

    @Test("an empty store adopts a bulk reply and answers by absolute index")
    func adoptsBulk() {
        var store = Store(capacity: 100)
        let outcome = store.apply(key: key(), historyRows: 50, rows: lines(30..<50), bulk: true)
        #expect(outcome == .merged(added: 20))
        #expect(store.oldest == 30)
        #expect(store.newest == 50)
        #expect(store.row(at: 30) == "row 30")
        #expect(store.row(at: 49) == "row 49")
        #expect(store.row(at: 29) == nil)
        #expect(store.row(at: 50) == nil)
    }

    @Test("a poll before any load asks for one")
    func pollWithoutBaseline() {
        var store = Store(capacity: 100)
        #expect(store.apply(key: key(), historyRows: 50, rows: lines(30..<50), bulk: false) == .needsReload(.noBaseline))
        #expect(store.newest == 0)
    }

    @Test("a poll appends exactly the rows it gained and a repeated poll adds none")
    func pollAppends() {
        var store = Store(capacity: 100)
        _ = store.apply(key: key(), historyRows: 50, rows: lines(30..<50), bulk: true)
        #expect(store.apply(key: key(), historyRows: 53, rows: lines(33..<53), bulk: false) == .merged(added: 3))
        #expect(store.apply(key: key(), historyRows: 53, rows: lines(33..<53), bulk: false) == .merged(added: 0))
        #expect(store.newest == 53)
        #expect(store.row(at: 52) == "row 52")
        #expect(store.count == 23)
    }

    @Test("a poll more than its own rows past the store leaves a gap and asks for a reload")
    func gap() {
        var store = Store(capacity: 1_000)
        _ = store.apply(key: key(), historyRows: 50, rows: lines(0..<50), bulk: true)
        #expect(store.apply(key: key(), historyRows: 900, rows: lines(660..<900), bulk: false) == .needsReload(.gap))
        #expect(store.newest == 50)
        #expect(store.apply(key: key(), historyRows: 900, rows: lines(0..<900), bulk: true) == .merged(added: 850))
        #expect(store.newest == 900)
    }

    @Test("a stale poll never overwrites a row a newer reply stored")
    func staleNeverOverwrites() {
        var store = Store(capacity: 100)
        _ = store.apply(key: key(), historyRows: 50, rows: lines(30..<50), bulk: true)
        _ = store.apply(key: key(), historyRows: 55, rows: lines(35..<55), bulk: false)
        let outcome = store.apply(key: key(), historyRows: 52, rows: lines(32..<52, tag: " old"), bulk: false)
        #expect(outcome == .merged(added: 0))
        #expect(store.row(at: 40) == "row 40")
        #expect(store.row(at: 51) == "row 51")
        #expect(store.newest == 55)
    }

    @Test("a slow bulk reply adds only the older rows and keeps the newer ones as they were")
    func lateBulkFillsOlder() {
        var store = Store(capacity: 1_000)
        _ = store.apply(key: key(), historyRows: 500, rows: lines(260..<500), bulk: true)
        _ = store.apply(key: key(), historyRows: 510, rows: lines(270..<510), bulk: false)
        let outcome = store.apply(key: key(), historyRows: 505, rows: lines(0..<505, tag: " bulk"), bulk: true)
        #expect(outcome == .merged(added: 260))
        #expect(store.oldest == 0)
        #expect(store.newest == 510)
        #expect(store.row(at: 100) == "row 100 bulk")
        #expect(store.row(at: 300) == "row 300")
        #expect(store.row(at: 509) == "row 509")
    }

    @Test("a reply wholly older than the store and not touching it is ignored")
    func replyBeforeTheStore() {
        var store = Store(capacity: 1_000)
        _ = store.apply(key: key(), historyRows: 500, rows: lines(400..<500), bulk: true)
        #expect(store.apply(key: key(), historyRows: 300, rows: lines(200..<300), bulk: true) == .ignoredStale)
        #expect(store.oldest == 400)
    }

    @Test("a reply that ends where the store begins extends it downward")
    func replyAdjacentBefore() {
        var store = Store(capacity: 1_000)
        _ = store.apply(key: key(), historyRows: 500, rows: lines(400..<500), bulk: true)
        #expect(store.apply(key: key(), historyRows: 400, rows: lines(300..<400), bulk: true) == .merged(added: 100))
        #expect(store.oldest == 300)
    }

    @Test("a reply for an older attach generation is dropped")
    func olderGenerationDropped() {
        var store = Store(capacity: 100)
        _ = store.apply(key: key(2, 1), historyRows: 50, rows: lines(30..<50), bulk: true)
        #expect(store.apply(key: key(1, 1), historyRows: 80, rows: lines(60..<80), bulk: true) == .ignoredOtherKey)
        #expect(store.newest == 50)
    }

    @Test("a newer generation clears the store: a poll asks for a load and a bulk reply adopts")
    func newerGenerationInvalidates() {
        var store = Store(capacity: 100)
        _ = store.apply(key: key(1, 1), historyRows: 50, rows: lines(30..<50), bulk: true)
        #expect(store.apply(key: key(2, 1), historyRows: 51, rows: lines(31..<51), bulk: false) == .needsReload(.otherKey))
        #expect(store.newest == 0)
        #expect(store.apply(key: key(2, 1), historyRows: 51, rows: lines(0..<51), bulk: true) == .merged(added: 51))
        #expect(store.key == key(2, 1))
    }

    @Test("a changed row-space revision clears the store, and a lower one is dropped")
    func revisionChange() {
        var store = Store(capacity: 100)
        _ = store.apply(key: key(1, 3), historyRows: 50, rows: lines(30..<50), bulk: true)
        #expect(store.apply(key: key(1, 2), historyRows: 90, rows: lines(70..<90), bulk: true) == .ignoredOtherKey)
        #expect(store.newest == 50)
        #expect(store.apply(key: key(1, 4), historyRows: 20, rows: lines(0..<20), bulk: false) == .needsReload(.otherKey))
        #expect(store.newest == 0)
        #expect(store.apply(key: key(1, 4), historyRows: 20, rows: lines(0..<20), bulk: true) == .merged(added: 20))
    }

    @Test("capacity drops the oldest rows and indices stay absolute")
    func capacityTrimsOldest() {
        var store = Store(capacity: 30)
        _ = store.apply(key: key(), historyRows: 40, rows: lines(0..<40), bulk: true)
        #expect(store.count == 30)
        #expect(store.oldest == 10)
        #expect(store.row(at: 9) == nil)
        #expect(store.row(at: 10) == "row 10")
        _ = store.apply(key: key(), historyRows: 45, rows: lines(5..<45), bulk: false)
        #expect(store.oldest == 15)
        #expect(store.newest == 45)
        #expect(store.row(at: 44) == "row 44")
    }

    @Test("an older bulk reply cannot push the store past capacity")
    func olderFillRespectsCapacity() {
        var store = Store(capacity: 30)
        _ = store.apply(key: key(), historyRows: 100, rows: lines(80..<100), bulk: true)
        #expect(store.apply(key: key(), historyRows: 100, rows: lines(0..<100), bulk: true) == .merged(added: 10))
        #expect(store.count == 30)
        #expect(store.oldest == 70)
        #expect(store.newest == 100)
    }

    @Test("a reply that holds more rows than its history count is malformed and is ignored")
    func malformedReply() {
        var store = Store(capacity: 100)
        #expect(store.apply(key: key(), historyRows: 10, rows: lines(0..<10), bulk: true) == .merged(added: 10))
        #expect(store.apply(key: key(), historyRows: 5, rows: lines(0..<8), bulk: true) == .ignoredStale)
        #expect(store.count == 10)
    }

    @Test("a bulk reply that no longer touches the store replaces it, capped, and a late older one cannot")
    func disjointBulkReplaces() {
        var store = Store(capacity: 100)
        _ = store.apply(key: key(), historyRows: 50, rows: lines(0..<50), bulk: true)
        #expect(store.apply(key: key(), historyRows: 900, rows: lines(500..<900), bulk: true) == .merged(added: 100))
        #expect(store.oldest == 800)
        #expect(store.newest == 900)
        #expect(store.row(at: 899) == "row 899")
        #expect(store.apply(key: key(), historyRows: 300, rows: lines(100..<300, tag: " late"), bulk: true) == .ignoredStale)
        #expect(store.apply(key: key(), historyRows: 1_500, rows: lines(1_450..<1_500), bulk: false) == .needsReload(.gap))
        #expect(store.newest == 900)
        #expect(store.row(at: 850) == "row 850")
    }

    @Test("a valid empty bulk reply is a baseline, so the first printed row appends without another load")
    func emptyBaseline() {
        var store = Store(capacity: 100)
        #expect(store.apply(key: key(), historyRows: 0, rows: [], bulk: true) == .merged(added: 0))
        #expect(store.hasBaseline)
        #expect(store.apply(key: key(), historyRows: 1, rows: lines(0..<1), bulk: false) == .merged(added: 1))
        #expect(store.row(at: 0) == "row 0")
        var live = Store(capacity: 100)
        _ = live.apply(key: key(), historyRows: 40, rows: [], bulk: true)
        #expect(live.apply(key: key(), historyRows: 42, rows: lines(40..<42), bulk: false) == .merged(added: 2))
        #expect(live.oldest == 40)
        #expect(live.apply(key: key(), historyRows: 400, rows: lines(160..<400), bulk: false) == .needsReload(.gap))
    }

    @Test("a malformed reply for a newer key changes nothing")
    func malformedNewerKeyKeepsStore() {
        var store = Store(capacity: 100)
        _ = store.apply(key: key(1, 1), historyRows: 50, rows: lines(30..<50), bulk: true)
        #expect(store.apply(key: key(2, 1), historyRows: 5, rows: lines(0..<10), bulk: true) == .ignoredStale)
        #expect(store.key == key(1, 1))
        #expect(store.newest == 50)
        #expect(store.row(at: 40) == "row 40")
    }

    @Test("a bulk reload older than a gap a poll already saw cannot replace the store")
    func reloadFencedByObservedPoll() {
        var store = Store(capacity: 2_000)
        _ = store.apply(key: key(), historyRows: 900, rows: lines(0..<900), bulk: true)
        #expect(store.isCurrent)
        #expect(store.apply(key: key(), historyRows: 1_500, rows: lines(1_260..<1_500), bulk: false) == .needsReload(.gap))
        #expect(store.observed == 1_500)
        #expect(!store.isCurrent)
        #expect(store.apply(key: key(), historyRows: 1_200, rows: lines(1_000..<1_200), bulk: true) == .needsReload(.gap))
        #expect(store.newest == 900)
        #expect(store.apply(key: key(), historyRows: 1_500, rows: lines(1_100..<1_500), bulk: true) == .merged(added: 400))
        #expect(store.oldest == 1_100)
        #expect(store.newest == 1_500)
        #expect(store.isCurrent)
    }

    @Test("an overlapping bulk that ends below the observed history merges but leaves the store not current")
    func overlappingBulkBelowObserved() {
        var store = Store(capacity: 2_000)
        _ = store.apply(key: key(), historyRows: 900, rows: lines(0..<900), bulk: true)
        _ = store.apply(key: key(), historyRows: 1_500, rows: lines(1_260..<1_500), bulk: false)
        #expect(store.apply(key: key(), historyRows: 1_200, rows: lines(600..<1_200), bulk: true) == .merged(added: 300))
        #expect(store.newest == 1_200)
        #expect(!store.isCurrent)
    }

    @Test("a poll seen before any load fences an older first load")
    func pollBeforeLoadFencesOlderLoad() {
        var store = Store(capacity: 2_000)
        #expect(store.apply(key: key(), historyRows: 1_500, rows: lines(1_260..<1_500), bulk: false) == .needsReload(.noBaseline))
        #expect(store.apply(key: key(), historyRows: 1_200, rows: lines(1_000..<1_200), bulk: true) == .needsReload(.gap))
        #expect(!store.hasBaseline)
        #expect(store.apply(key: key(), historyRows: 1_500, rows: lines(1_000..<1_500), bulk: true) == .merged(added: 500))
        #expect(store.isCurrent)
    }

    @Test("a new key forgets what the old key observed")
    func newKeyResetsObserved() {
        var store = Store(capacity: 100)
        _ = store.apply(key: key(1, 1), historyRows: 1_500, rows: lines(1_400..<1_500), bulk: true)
        _ = store.apply(key: key(2, 1), historyRows: 20, rows: lines(0..<20), bulk: true)
        #expect(store.observed == 20)
        #expect(store.isCurrent)
    }

    @Test("capacity is capped at maximumCapacity and trim/clear release scrollback rows cleanly")
    func capacityCapTrimAndClear() {
        var store = Store(capacity: 50_000)
        #expect(store.capacity == Store.maximumCapacity)

        let total = Store.maximumCapacity + 500
        _ = store.apply(key: key(), historyRows: UInt64(total), rows: lines(0..<total), bulk: true)
        #expect(store.count == Store.maximumCapacity)
        #expect(store.oldest == 500)
        #expect(store.newest == UInt64(total))
        #expect(store.row(at: 499) == nil)
        #expect(store.row(at: 500) == "row 500")

        store.trim(to: 100)
        #expect(store.count == 100)
        #expect(store.oldest == UInt64(total - 100))
        #expect(store.newest == UInt64(total))
        #expect(store.row(at: UInt64(total - 101)) == nil)
        #expect(store.row(at: UInt64(total - 100)) == "row \(total - 100)")

        store.clear()
        #expect(store.count == 0)
        #expect(store.oldest == UInt64(total))
        #expect(store.newest == UInt64(total))
        #expect(store.isCurrent)

        let nextTotal = total + 2
        #expect(store.apply(key: key(), historyRows: UInt64(nextTotal), rows: lines(total..<nextTotal), bulk: false) == .merged(added: 2))
        #expect(store.count == 2)
        #expect(store.row(at: UInt64(total + 1)) == "row \(total + 1)")
    }
}
