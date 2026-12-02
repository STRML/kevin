import Foundation
import Testing
import UIKit

@testable import Heeler

/// The Chat timeline controller on a window, with long conversations: the first apply, the first edit to the
/// last answer, the apply that follows each further streamed edit, a resize and a scroll from the top of the
/// content to its end. Each step runs on the main thread, so none may pass 250 ms at 2,000 entries, and the
/// cost of a streamed edit per entry must not climb with the length. Prints `TIMING` lines.
@MainActor
@Suite("Chat timeline controller cost", .serialized)
struct ChatTimelineControllerPerfTests {
    private static let counts = [500, 2_000, 4_000]
    private static let streamedEdits = 20
    private static let scrollSteps = 20

    private static func elapsed(_ start: ContinuousClock.Instant) -> Double {
        let duration = ContinuousClock.now - start
        return Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1000
    }

    /// Every third entry is a user prompt and the rest are 3 KB answers, with an answer last at every length.
    private static func entries(_ count: Int) -> [ChatEntry] {
        (0..<count).map { index in
            let isPrompt = index % 3 == 0 && index != count - 1
            let content: ChatEntry.Content =
                isPrompt
                ? .user(ChatUserMessage(text: "Question \(index): what changed in this part?"))
                : .assistant(ChatAssistantMessage(text: SwarmPerfFixture.body(bytes: 3_000, seed: index, citing: nil)))
            return ChatEntry(id: ChatEntryID("e\(index)"), sourceOffset: UInt64(index) * 100, content: content)
        }
    }

    private func mounted() throws -> (ChatTimelineController, UIWindow) {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        return (controller, window)
    }

    @Test func applyingEditsResizingAndScrollingALongConversationFitsTheMainThreadStep() async throws {
        var perEntryEdit: [Int: Double] = [:]
        for count in Self.counts {
            let (controller, window) = try mounted()
            defer { window.isHidden = true }
            let timeline = controller.timeline
            var all = Self.entries(count)
            let builder = ChatRowBuilder()
            var revision = 1
            var rows = await builder.rows(for: ChatTimelineInput(entries: all, entriesRevision: revision))

            var start = ContinuousClock.now
            controller.apply(ChatTimelineState(generation: 1, revision: revision, rows: rows, isReady: true))
            window.layoutIfNeeded()
            let firstApply = Self.elapsed(start)
            #expect(timeline.bounds.width > 0 && timeline.bounds.height > 0, "the mounted list has no size")
            #expect(!timeline.visibleCells.isEmpty, "the mounted list shows no cells at \(count) entries")

            let last = all.count - 1
            var text = SwarmPerfFixture.body(bytes: 3_000, seed: 90_001, citing: nil)
            var firstEdit = 0.0
            var worstEdit = 0.0
            var mostChanged = 0
            for edit in 0...Self.streamedEdits {
                text += "\n\nAnother streamed paragraph, number \(edit), with a few words in it."
                all[last] = ChatEntry(
                    id: all[last].id, sourceOffset: all[last].sourceOffset,
                    content: .assistant(ChatAssistantMessage(text: text)))
                revision += 1
                rows = await builder.rows(for: ChatTimelineInput(entries: all, entriesRevision: revision))
                var changedRows: [Int] = []
                PerfTrace.testCountObserver = { name, amount in
                    if name.description == "chat.apply.changed-rows" { changedRows.append(amount) }
                }
                start = ContinuousClock.now
                controller.apply(ChatTimelineState(generation: 1, revision: revision, rows: rows, isReady: true))
                PerfTrace.testCountObserver = nil
                window.layoutIfNeeded()
                let milliseconds = Self.elapsed(start)
                #expect(changedRows.count == 1, "edit \(edit) at \(count) entries reported \(changedRows.count) change counts")
                #expect(
                    changedRows.allSatisfy { (1...3).contains($0) },
                    "edit \(edit) at \(count) entries changed \(changedRows) rows")
                mostChanged = max(mostChanged, changedRows.max() ?? 0)
                if edit == 0 { firstEdit = milliseconds } else { worstEdit = max(worstEdit, milliseconds) }
            }
            perEntryEdit[count] = worstEdit / Double(count)

            let widthBefore = timeline.bounds.width
            start = ContinuousClock.now
            window.frame = CGRect(x: 0, y: 0, width: widthBefore - 70, height: window.frame.height)
            window.layoutIfNeeded()
            let resize = Self.elapsed(start)
            #expect(timeline.bounds.width < widthBefore, "the resize left the list at \(timeline.bounds.width) pt")
            #expect(!timeline.visibleCells.isEmpty, "the resized list shows no cells")

            let travel = max(0, timeline.contentSize.height - timeline.bounds.height)
            #expect(travel > timeline.bounds.height * 10, "the content is only \(travel) pt long at \(count) entries")
            var worstScroll = 0.0
            var cellsSeen = 0
            for step in 0...Self.scrollSteps {
                start = ContinuousClock.now
                timeline.setContentOffset(CGPoint(x: 0, y: travel * Double(step) / Double(Self.scrollSteps)), animated: false)
                window.layoutIfNeeded()
                worstScroll = max(worstScroll, Self.elapsed(start))
                cellsSeen += timeline.visibleCells.count
            }
            #expect(cellsSeen > 0, "no cell appeared while scrolling \(count) entries")

            timeline.setContentOffset(.zero, animated: false)
            window.layoutIfNeeded()
            let heightBefore = timeline.contentSize.height
            var worstTextSizeStep = 0.0
            let settleBy = ContinuousClock.now + .seconds(3)
            start = ContinuousClock.now
            controller.setTypography(size: .accessibility2, font: .system)
            repeat {
                window.updateTraitsIfNeeded()
                window.layoutIfNeeded()
                worstTextSizeStep = max(worstTextSizeStep, Self.elapsed(start))
                if timeline.contentSize.height > heightBefore { break }
                try await Task.sleep(for: .milliseconds(10))
                start = ContinuousClock.now
            } while ContinuousClock.now < settleBy
            #expect(timeline.contentSize.height > heightBefore, "a larger text size left the content at \(timeline.contentSize.height) pt")

            print(
                "TIMING chat.controller entries=\(count) contentPt=\(Int(timeline.contentSize.height)) "
                    + "firstApplyMs=\(firstApply) firstEditApplyMs=\(firstEdit) worstStreamedEditApplyMs=\(worstEdit) "
                    + "mostChangedRowsPerEdit=\(mostChanged) resizeMs=\(resize) worstScrollStepMs=\(worstScroll) "
                    + "worstTextSizeStepMs=\(worstTextSizeStep)")
            if count == 2_000 {
                #expect(firstApply < 250, "first apply \(firstApply) ms")
                #expect(firstEdit < 250, "first edit apply \(firstEdit) ms")
                #expect(worstEdit < 250, "worst streamed edit apply \(worstEdit) ms")
                #expect(resize < 250, "resize \(resize) ms")
                #expect(worstScroll < 250, "worst scroll step \(worstScroll) ms")
                #expect(worstTextSizeStep < 250, "worst text size step \(worstTextSizeStep) ms")
            }
        }
        let low = perEntryEdit[500] ?? 0
        let high = perEntryEdit[4_000] ?? 0
        #expect(high <= low * 1.6 + 0.005, "per entry: \(high) ms at 4,000 against \(low) ms at 500")
    }
}
