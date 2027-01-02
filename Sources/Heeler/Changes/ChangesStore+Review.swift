import Foundation

extension ChangesStore {
    func beginReviewComment(onLine lineID: DiffLine.ID) {
        guard let diff = fileDiff.current, let (line, _) = lineAndHunk(lineID),
            let anchor = ChangesReviewAnchor(line: line, file: diff.file.path, checkout: diff.checkout)
        else { return }
        composingReviewComment = ChangesReviewComment(anchor: anchor)
    }

    func beginReviewComment(onHunk hunkID: DiffHunk.ID) {
        guard let diff = fileDiff.current, let hunk = hunk(hunkID) else { return }
        composingReviewComment = ChangesReviewComment(
            anchor: .init(hunk: hunk, file: diff.file.path, checkout: diff.checkout))
    }

    /// The open diff's lines that have a comment of their own.
    var commentedLineIDs: Set<DiffLine.ID> {
        guard !reviewDraft.comments.isEmpty, let diff = fileDiff.current,
            case .loaded(let patch) = diff.phase
        else { return [] }
        let anchors = reviewDraft.comments.map(\.anchor)
            .filter { $0.file == diff.file.path && $0.checkout == diff.checkout }
        guard !anchors.isEmpty else { return [] }
        let lines = patch.files.lazy.flatMap(\.hunks).flatMap(\.lines)
        return Set(lines.filter { line in anchors.contains { $0.marks(line) } }.map(\.id))
    }

    /// The file as the Agent would name it from where it is now.
    func reviewPath(_ anchor: ChangesReviewAnchor) -> String {
        referencePath(file: anchor.file, checkout: anchor.checkout)
            ?? String(decoding: anchor.file, as: UTF8.self)
    }

    /// Hands the comments on as one prompt for the Composer's draft. It spans
    /// lines, so it never goes through `insertReference`, which a live
    /// terminal may take as typing.
    func insertReviewPrompt() {
        guard let prompt = ChangesReviewPrompt.text(of: reviewDraft, path: reviewPath) else { return }
        insertReview?(prompt)
    }
}
