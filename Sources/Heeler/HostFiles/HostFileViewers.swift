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
    enum Source {
        case url(URL)
        case stream(HostFileMediaStream)
    }

    private let source: Source
    private let onFailure: @MainActor @Sendable ((any Error)?) -> Void

    init(url: URL, onFailure: @escaping @MainActor @Sendable ((any Error)?) -> Void = { _ in }) {
        self.source = .url(url)
        self.onFailure = onFailure
    }

    init(stream: HostFileMediaStream, onFailure: @escaping @MainActor @Sendable ((any Error)?) -> Void = { _ in }) {
        self.source = .stream(stream)
        self.onFailure = onFailure
    }

    var body: some View {
        HostFileMediaPlayerRepresentable(source: source, onFailure: onFailure)
            .ignoresSafeArea(edges: .bottom)
            .accessibilityIdentifier("host-files-player")
    }
}

/// Wraps `AVPlayerViewController` so `dismantleUIViewController` tears down
/// playback and streaming immediately on real dismiss without firing during
/// native fullscreen presentation.
struct HostFileMediaPlayerRepresentable: UIViewControllerRepresentable {
    let source: HostFileMediaView.Source
    let onFailure: @MainActor @Sendable ((any Error)?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.view.accessibilityIdentifier = "host-files-player"
        context.coordinator.configure(controller: controller, source: source, onFailure: onFailure)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.teardown(controller: controller)
    }

    @MainActor
    final class Coordinator {
        private(set) var statusObservation: NSKeyValueObservation?
        private(set) var stream: HostFileMediaStream?
        private(set) var onFailure: (@MainActor @Sendable ((any Error)?) -> Void)?
        private let audioSession: AppAudioSessionCoordinator
        private var holdsAudioLease = false

        init(audioSession: AppAudioSessionCoordinator = .shared) {
            self.audioSession = audioSession
        }

        func configure(
            controller: AVPlayerViewController,
            source: HostFileMediaView.Source,
            onFailure: @escaping @MainActor @Sendable ((any Error)?) -> Void
        ) {
            self.onFailure = onFailure
            acquirePlaybackAudioSession()
            switch source {
            case .url(let url):
                let player = AVPlayer(url: url)
                player.isMuted = false
                controller.player = player
                player.play()
            case .stream(let stream):
                self.stream = stream
                guard let asset = stream.makeAsset() else {
                    releasePlaybackAudioSession()
                    onFailure(HostFileCopy.Failure.missing)
                    return
                }
                let item = AVPlayerItem(asset: asset)
                statusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
                    guard observedItem.status == .failed else { return }
                    let error = observedItem.error
                    Task { @MainActor [weak self] in
                        self?.onFailure?(error)
                    }
                }
                let player = AVPlayer(playerItem: item)
                player.isMuted = false
                controller.player = player
                player.play()
            }
        }

        func teardown(controller: AVPlayerViewController) {
            statusObservation?.invalidate()
            statusObservation = nil
            onFailure = nil
            controller.player?.pause()
            controller.player?.replaceCurrentItem(with: nil)
            controller.player = nil
            stream?.stop()
            stream = nil
            releasePlaybackAudioSession()
        }

        private func acquirePlaybackAudioSession() {
            do {
                try audioSession.acquire(
                    owner: .mediaPlayer,
                    configuration: AppAudioLeaseConfiguration(
                        category: .playback,
                        mode: .moviePlayback,
                        options: [],
                        preferBuiltInMicrophone: false,
                        allowHapticsDuringRecording: false,
                        wantsExclusiveCapture: false))
                holdsAudioLease = true
            } catch {
                AppLog.event(
                    .warn, .app, "Failed to activate playback audio session for media player",
                    fields: ["error": "\(error)"])
            }
        }

        private func releasePlaybackAudioSession() {
            guard holdsAudioLease else { return }
            holdsAudioLease = false
            audioSession.release(owner: .mediaPlayer)
        }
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
