import SwiftUI

/// The count of review comments under a Changes screen, opening the review.
struct ChangesReviewPill: ViewModifier {
    let store: ChangesStore
    @State private var isShowingReview = false

    func body(content: Content) -> some View {
        let count = store.reviewDraft.comments.count
        content
            .safeAreaInset(edge: .bottom) {
                if count > 0 {
                    Button { isShowingReview = true } label: {
                        Label(title(count), systemImage: "text.bubble.fill")
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .foregroundStyle(.white)
                            .background(Color.accentColor, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 8)
                    .accessibilityHint("Shows the review comments")
                    .accessibilityIdentifier("changes-review-pill")
                }
            }
            .sheet(isPresented: $isShowingReview) { ChangesReviewSheet(store: store) }
    }

    private func title(_ count: Int) -> String {
        count == 1
            ? String(localized: "1 Review Comment")
            : String(localized: "\(count.formatted()) Review Comments")
    }
}

/// Every queued comment, edited in place, and the button that hands them on.
private struct ChangesReviewSheet: View {
    let store: ChangesStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let comments = store.reviewDraft.comments
        NavigationStack {
            List {
                ForEach(comments) { comment in
                    Section {
                        ChangesReviewExcerpt(anchor: comment.anchor)
                        TextField("Comment", text: text(of: comment), axis: .vertical)
                            .accessibilityIdentifier("changes-review-comment")
                        Button("Delete Comment", role: .destructive) {
                            store.reviewDraft.remove(comment.id)
                        }
                    } header: {
                        Text(verbatim: ChangedFile.displayText(comment.anchor.file))
                            .textCase(nil)
                    }
                }
            }
            .overlay {
                if comments.isEmpty {
                    ContentUnavailableView("No Review Comments", systemImage: "text.bubble")
                }
            }
            .navigationTitle("Review")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Insert Review Prompt", systemImage: "text.insert") {
                        dismiss()
                        store.insertReviewPrompt()
                    }
                    .labelStyle(.titleAndIcon)
                    .disabled(comments.allSatisfy(\.isBlank))
                    .accessibilityIdentifier("changes-review-insert")
                }
            }
        }
    }

    private func text(of comment: ChangesReviewComment) -> Binding<String> {
        Binding(
            get: { store.reviewDraft.comments.first { $0.id == comment.id }?.text ?? "" },
            set: { store.reviewDraft.setText($0, of: comment.id) })
    }
}

/// Writes one comment about the line or hunk it was opened on.
struct ChangesReviewEditor: View {
    @State var comment: ChangesReviewComment
    let add: (ChangesReviewComment) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                ChangesReviewExcerpt(anchor: comment.anchor)
                TextField("Comment", text: $comment.text, axis: .vertical)
                    .lineLimit(3...)
                    .focused($isFocused)
                    .accessibilityIdentifier("changes-review-editor")
            }
            .navigationTitle("Review Comment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        add(comment)
                        dismiss()
                    }
                    .disabled(comment.isBlank)
                }
            }
            .onAppear { isFocused = true }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct ChangesReviewExcerpt: View {
    let anchor: ChangesReviewAnchor

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(anchor.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(verbatim: anchor.excerpt)
                .font(.caption.monospaced())
                .lineLimit(6)
        }
        .accessibilityElement(children: .combine)
    }
}
