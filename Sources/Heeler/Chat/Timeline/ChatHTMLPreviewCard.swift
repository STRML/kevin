import SwiftUI
import UIKit
import WebKit

/// Fixed-height inline HTML preview card inside a Chat assistant reply.
///
/// The card height stays constant across loading, loaded, large, offline, and
/// failed states so scrolling never jumps as pages arrive. The embedded
/// `WKWebView` is non-interactive and non-scrolling so gestures belong to the
/// Chat timeline; tapping the card opens the full interactive preview in
/// `HostFilePreviewView`.
struct ChatHTMLPreviewCard: View {
    @Environment(\.chatFonts) private var chatFonts
    static let headerHeight: CGFloat = 34
    static let bodyHeight: CGFloat = 216
    static let totalHeight: CGFloat = headerHeight + bodyHeight
    static let maximumWidth: CGFloat = 560
    private static let cornerRadius: CGFloat = 10

    let path: String
    let previews: ChatHTMLPreviews?
    let open: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        VStack(spacing: 0) {
            header
                .frame(height: Self.headerHeight)
                .background(ChatVisualStyle.codeHeaderBackground)
            Divider()
                .overlay(ChatVisualStyle.codeBorder)
            previewBody
                .frame(maxWidth: .infinity)
                .frame(height: Self.bodyHeight)
        }
        .frame(maxWidth: Self.maximumWidth, alignment: .leading)
        .background(ChatVisualStyle.codeCardBackground, in: shape)
        .clipShape(shape)
        .overlay(
            shape
                .strokeBorder(ChatVisualStyle.codeBorder, lineWidth: 1)
                .allowsHitTesting(false))
        .contentShape(shape)
        .onTapGesture(perform: open)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { previews?.appear(path) }
        .onDisappear { previews?.disappear(path) }
        .onChange(of: path) { old, new in
            previews?.disappear(old)
            previews?.appear(new)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("HTML preview, \(displayTitle)")
        .accessibilityHint("Opens full-screen interactive preview")
        .accessibilityIdentifier("chat.html-preview")
    }

    private var fileName: String {
        RemoteHostPath.lastComponent(of: path)
    }

    private var displayTitle: String {
        if case .loaded(let page) = previews?.phase(of: path), let title = page.title, !title.isEmpty {
            return title
        }
        return fileName
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "globe")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Text(verbatim: displayTitle)
                .font(chatFonts.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            if displayTitle != fileName {
                Text(verbatim: fileName)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
    }

    @ViewBuilder
    private var previewBody: some View {
        switch previews?.phase(of: path) ?? .offline {
        case .loaded(let page):
            ZStack(alignment: .bottom) {
                ChatInlineHTMLWebView(html: page.html)
                    .background(Color(uiColor: .systemBackground))
                LinearGradient(
                    colors: [.clear, Color(uiColor: .systemBackground).opacity(0.65)],
                    startPoint: .top,
                    endPoint: .bottom)
                    .frame(height: 28)
                    .allowsHitTesting(false)
            }
            .accessibilityIdentifier("chat.html-preview.loaded")
        case .loading:
            placeholder {
                ProgressView()
            }
            .accessibilityIdentifier("chat.html-preview.loading")
        case .large(let bytes):
            let size = HostFileFormat.size(bytes)
            placeholder {
                note(size, action: String(localized: "Tap to Open Preview"), symbol: "globe")
            }
            .accessibilityIdentifier("chat.html-preview.large")
        case .offline:
            placeholder {
                note(String(localized: "Connect to the Host to preview"), symbol: "wifi.slash")
            }
            .accessibilityIdentifier("chat.html-preview.offline")
        case .failed(let message):
            placeholder {
                note(message, action: String(localized: "Tap to Open"), symbol: "exclamationmark.triangle")
            }
            .accessibilityIdentifier("chat.html-preview.failed")
        }
    }

    private func placeholder(@ViewBuilder _ content: () -> some View) -> some View {
        ZStack {
            Color(uiColor: .secondarySystemFill).opacity(0.45)
            content()
                .padding(16)
        }
    }

    private func note(_ text: String, action: String? = nil, symbol: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(chatFonts.title3)
                .foregroundStyle(.secondary)
            Text(verbatim: text)
                .foregroundStyle(.secondary)
            if let action {
                Text(verbatim: action)
                    .foregroundStyle(.tint)
            }
        }
        .font(chatFonts.caption)
        .multilineTextAlignment(.center)
        .lineLimit(3)
        .minimumScaleFactor(0.75)
    }
}

/// Bounded warm reuse pool for inline Chat preview `WKWebView` instances.
/// Avoids paying synchronous cold WebKit process/configuration construction on
/// every card mount while capping idle retained views and clearing on memory warnings.
@MainActor
final class ChatInlineHTMLWebViewPool {
    static let shared = ChatInlineHTMLWebViewPool()
    static let maxPoolSize = 3
    let idleNavigationDelegate = IdleNavigationDelegate()

    @MainActor
    final class IdleNavigationDelegate: NSObject, WKNavigationDelegate {
        nonisolated static func navigationPolicy(url: URL?, isMainFrame: Bool) -> WKNavigationActionPolicy {
            guard isMainFrame, let url else { return .cancel }
            return url.absoluteString == "about:blank" ? .allow : .cancel
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            Self.navigationPolicy(
                url: navigationAction.request.url,
                isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true)
        }
    }

    private lazy var sharedContentController: WKUserContentController = {
        let controller = WKUserContentController()
        HostFileHTMLView.installPreviewScripts(on: controller)
        controller.addUserScript(
            WKUserScript(
                source: "document.documentElement.style.overflow = 'hidden';",
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true))
        return controller
    }()

    private var available: [WKWebView] = []
    private var clearing: [ObjectIdentifier: WKWebView] = [:]
    private var drainGeneration: UInt64 = 0
    private nonisolated(unsafe) var memoryWarningObserver: NSObjectProtocol?

    var availableCount: Int { available.count }

    init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.drain()
            }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func acquire(
        html: String,
        colorScheme: ColorScheme,
        navigationDelegate: any WKNavigationDelegate
    ) -> WKWebView {
        let targetStyle: UIUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        let view: WKWebView
        if let pooled = available.popLast() {
            view = pooled
        } else {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.userContentController = sharedContentController
            let created = WKWebView(frame: .zero, configuration: config)
            created.isOpaque = false
            created.backgroundColor = .systemBackground
            created.scrollView.backgroundColor = .systemBackground
            created.scrollView.isScrollEnabled = false
            created.isUserInteractionEnabled = false
            view = created
        }
        view.navigationDelegate = navigationDelegate
        if view.overrideUserInterfaceStyle != targetStyle {
            view.overrideUserInterfaceStyle = targetStyle
        }
        view.loadHTMLString(html, baseURL: nil)
        return view
    }

    func recycle(_ view: WKWebView) {
        view.removeFromSuperview()
        view.navigationDelegate = idleNavigationDelegate
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
        guard available.count + clearing.count < Self.maxPoolSize else { return }
        let id = ObjectIdentifier(view)
        guard clearing[id] == nil else { return }
        clearing[id] = view
        let generation = drainGeneration
        view.configuration.websiteDataStore.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: .distantPast
        ) { [weak self] in
            let finish: @MainActor () -> Void = {
                guard let self,
                    let recycled = self.clearing.removeValue(forKey: id),
                    self.drainGeneration == generation,
                    self.available.count < Self.maxPoolSize
                else { return }
                recycled.navigationDelegate = self.idleNavigationDelegate
                self.available.append(recycled)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(finish)
            } else {
                Task { @MainActor in finish() }
            }
        }
    }

    func drain() {
        drainGeneration &+= 1
        for view in available {
            view.navigationDelegate = idleNavigationDelegate
            view.stopLoading()
            view.loadHTMLString("", baseURL: nil)
        }
        available.removeAll()
        for view in clearing.values {
            view.navigationDelegate = idleNavigationDelegate
            view.stopLoading()
            view.loadHTMLString("", baseURL: nil)
        }
        clearing.removeAll()
    }
}

/// Non-interactive, non-scrolling sandboxed `WKWebView` used inside inline Chat
/// preview cards so the timeline retains full scroll control.
private struct ChatInlineHTMLWebView: UIViewRepresentable {
    let html: String
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        context.coordinator.shown = html
        return ChatInlineHTMLWebViewPool.shared.acquire(
            html: html,
            colorScheme: colorScheme,
            navigationDelegate: context.coordinator)
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let targetStyle: UIUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        if view.overrideUserInterfaceStyle != targetStyle {
            view.overrideUserInterfaceStyle = targetStyle
        }
        guard context.coordinator.shown != html else { return }
        context.coordinator.shown = html
        view.loadHTMLString(html, baseURL: nil)
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.shown = nil
        ChatInlineHTMLWebViewPool.shared.recycle(view)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var shown: String?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            guard navigationAction.targetFrame?.isMainFrame ?? true,
                  let url = navigationAction.request.url
            else {
                return .allow
            }
            return url.absoluteString == "about:blank" ? .allow : .cancel
        }
    }
}
