import Foundation
import Testing
import UIKit

@testable import Heeler

/// The Chat timeline controller on a window, with long conversations: the first apply, the apply that follows
/// each streamed edit to the last answer, a resize and a scroll. Each step runs on the main thread, so none may
/// pass 250 ms at 2,000 entries, and the cost of an edit per entry must not climb with the length. Prints `TIMING`
/// lines.
@MainActor
@Suite("Chat timeline controller cost", .serialized)
struct ChatTimelineControllerPerfTests {
    private static let counts = [500, 2_000, 4_000]
    private static let edits = 20

    private static func elapsed(_ start: ContinuousClock.Instant) -> Double {
        let duration = ContinuousClock.now - start
        return Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1000
    }

    private static func entries(_ count: Int) -> [ChatEntry] {
        (0..<count).map { index in
            let content: ChatEntry.Content =
                index % 3 == 0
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
            var all = Self.entries(count)
            let builder = ChatRowBuilder()
            var rows = await builder.rows(for: ChatTimelineInput(entries: all, entriesRevision: 1))

            var start = ContinuousClock.now
            controller.apply(ChatTimelineState(generation: 1, revision: 1, rows: rows, isReady: true))
            window.layoutIfNeeded()
            let firstApply = Self.elapsed(start)

            var worstEdit = 0.0
            let last = all.count - 1
            var text = SwarmPerfFixture.body(bytes: 3_000, seed: 90_001, citing: nil)
            for edit in 0..<Self.edits {
                text += "\n\nAnother streamed paragraph, number \(edit), with a few words in it."
                all[last] = ChatEntry(
                    id: all[last].id, sourceOffset: all[last].sourceOffset,
                    content: .assistant(ChatAssistantMessage(text: text)))
                rows = await builder.rows(for: ChatTimelineInput(entries: all, entriesRevision: 2 + edit))
                start = ContinuousClock.now
                controller.apply(ChatTimelineState(generation: 1, revision: 2 + edit, rows: rows, isReady: true))
                window.layoutIfNeeded()
                worstEdit = max(worstEdit, Self.elapsed(start))
            }
            perEntryEdit[count] = worstEdit / Double(count)

            start = ContinuousClock.now
            window.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
            window.layoutIfNeeded()
            let resize = Self.elapsed(start)

            var worstScroll = 0.0
            let timeline = controller.timeline
            for step in 0..<20 {
                start = ContinuousClock.now
                timeline.setContentOffset(CGPoint(x: 0, y: CGFloat(step) * 1_500), animated: false)
                window.layoutIfNeeded()
                worstScroll = max(worstScroll, Self.elapsed(start))
            }

            print(
                "TIMING chat.controller entries=\(count) firstApplyMs=\(firstApply) worstEditApplyMs=\(worstEdit) "
                    + "resizeMs=\(resize) worstScrollStepMs=\(worstScroll)")
            if count == 2_000 {
                #expect(firstApply < 250, "first apply \(firstApply) ms")
                #expect(worstEdit < 250, "worst edit apply \(worstEdit) ms")
                #expect(resize < 250, "resize \(resize) ms")
                #expect(worstScroll < 250, "worst scroll step \(worstScroll) ms")
            }
        }
        let low = perEntryEdit[500] ?? 0
        let high = perEntryEdit[4_000] ?? 0
        #expect(high <= low * 1.6 + 0.005, "per entry: \(high) ms at 4,000 against \(low) ms at 500")
    }
}
