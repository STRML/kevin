import AVKit
import QuickLook
import SwiftUI
import UIKit

/// A megabyte of text, laid out only where it is scrolled to. A SwiftUI
/// `Text` would lay all of it out before showing any.
struct HostFileTextView: UIViewRepresentable {
    let text: String
    /// The end of a file opens at its last line.
    let startsAtEnd: Bool
    /// Pre-tokenized syntax highlight spans computed off `@MainActor`.
    var syntaxSpans: [ChatCodeSyntaxHighlighter.Span] = []

    static func defaultFont() -> UIFont {
        UIFontMetrics(forTextStyle: .footnote)
            .scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
    }

    /// Builds the `NSAttributedString` for `UITextView` using direct UTF-16
    /// ranges and adaptive dynamic `UIColor`s so Light/Dark switches and
    /// Dynamic Type updates work without re-tokenizing.
    nonisolated static func attributedText(
        for text: String,
        spans: [ChatCodeSyntaxHighlighter.Span],
        font: UIFont
    ) -> NSAttributedString {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: UIColor.label,
            ])
        guard !spans.isEmpty else { return attributed }
        let length = attributed.length
        attributed.beginEditing()
        for span in spans {
            guard span.lowerUTF16 >= 0, span.upperUTF16 <= length, span.lowerUTF16 < span.upperUTF16 else {
                continue
            }
            attributed.addAttribute(
                .foregroundColor,
                value: ChatCodeSyntaxHighlighter.uiColor(for: span.kind),
                range: NSRange(location: span.lowerUTF16, length: span.upperUTF16 - span.lowerUTF16))
        }
        attributed.endEditing()
        return attributed
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        // TextKit 1, whose noncontiguous layout keeps a long log's scrolling
        // and its scroll indicator steady.
        let view = UITextView(usingTextLayoutManager: false)
        view.layoutManager.allowsNonContiguousLayout = true
        view.isEditable = false
        view.isSelectable = true
        view.alwaysBounceVertical = true
        view.backgroundColor = .clear
        view.textColor = .label
        view.font = Self.defaultFont()
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 24, right: 12)
        view.dataDetectorTypes = []
        view.isFindInteractionEnabled = true
        view.accessibilityIdentifier = "host-files-text"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        guard context.coordinator.shown != text || context.coordinator.shownSpans != syntaxSpans else { return }
        context.coordinator.shown = text
        context.coordinator.shownSpans = syntaxSpans
        let font = Self.defaultFont()
        if syntaxSpans.isEmpty {
            view.font = font
            view.textColor = .label
            view.text = text
        } else {
            view.attributedText = Self.attributedText(for: text, spans: syntaxSpans, font: font)
        }
        if startsAtEnd {
            let end = NSRange(location: (text as NSString).length, length: 0)
            // After the text is in place, so the range has a line to land on.
            DispatchQueue.main.async { view.scrollRangeToVisible(end) }
        } else {
            view.setContentOffset(CGPoint(x: 0, y: -view.adjustedContentInset.top), animated: false)
        }
    }

    @MainActor
    final class Coordinator {
        var shown: String?
        var shownSpans: [ChatCodeSyntaxHighlighter.Span] = []
    }
}

/// An image copied from the Host, in Chat's zoomable viewer.
struct HostFileImageView: UIViewControllerRepresentable {
    let url: URL
    let name: String

    func makeUIViewController(context: Context) -> ChatImagePreviewController {
        ChatImagePreviewController(path: url.path, displayTitle: name) { path in
            try await Task.detached {
                try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
            }.value
        }
    }

    func updateUIViewController(_ controller: ChatImagePreviewController, context: Context) {}
}

/// A document copied from the Host, in the system's viewer. Embedded, so the
/// page keeps its own bar.
struct HostFileDocumentView: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        private let url: URL

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }
}

/// A video or sound copied or streamed from the Host, in the system's player.
struct HostFileMediaView: View {
    private enum Source {
        case url(URL)
        case stream(HostFileMediaStream)
    }

    private let source: Source
    @State private var player: AVPlayer?

    init(url: URL) {
        self.source = .url(url)
    }

    init(stream: HostFileMediaStream) {
        self.source = .stream(stream)
    }

    var body: some View {
        VideoPlayer(player: player)
            .ignoresSafeArea(edges: .bottom)
            .onAppear {
                guard player == nil else { return }
                let player: AVPlayer
                switch source {
                case .url(let url):
                    player = AVPlayer(url: url)
                case .stream(let stream):
                    player = AVPlayer(playerItem: AVPlayerItem(asset: stream.makeAsset()))
                }
                self.player = player
                player.play()
            }
            .onDisappear {
                player?.pause()
                if case .stream(let stream) = source {
                    stream.stop()
                    player?.replaceCurrentItem(with: nil)
                    player = nil
                }
            }
            .accessibilityIdentifier("host-files-player")
    }
}

/// The system's share sheet for one copied file.
struct HostFileShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Save to Files: the system's picker, which keeps a copy of its own.
struct HostFileSavePicker: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
