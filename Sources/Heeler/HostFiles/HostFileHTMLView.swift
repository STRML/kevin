import SwiftUI
import UIKit
import WebKit

/// Full-screen interactive sandboxed preview for a Host HTML file.
///
/// Uses a non-persistent data store (zero cookies or storage persisted across
/// previews), injects a mobile viewport meta tag when the document omits one,
/// blocks arbitrary navigations and `file://` loads, and hands explicit user
/// taps on `http`/`https` links to Safari.
struct HostFileHTMLView: UIViewRepresentable {
    let html: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.userContentController.addUserScript(
            WKUserScript(
                source: Self.viewportScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .systemBackground
        view.scrollView.backgroundColor = .systemBackground
        view.accessibilityIdentifier = "host-files-html"
        context.coordinator.shown = html
        view.loadHTMLString(html, baseURL: nil)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.shown != html else { return }
        context.coordinator.shown = html
        view.loadHTMLString(html, baseURL: nil)
    }

    /// Ensures documents written without a viewport meta tag scale to the phone
    /// width instead of desktop 980 pt. A page's own viewport tag wins.
    static let viewportScript = """
        (() => {
            if (!document.querySelector('meta[name="viewport"]')) {
                const meta = document.createElement('meta');
                meta.name = 'viewport';
                meta.content = 'width=device-width, initial-scale=1';
                (document.head || document.documentElement).appendChild(meta);
            }
        })();
        """

    /// Navigation policy factored out for direct unit testing.
    nonisolated static func navigationDecision(
        url: URL?,
        isMainFrame: Bool,
        isLinkActivated: Bool
    ) -> NavigationDecision {
        guard isMainFrame else { return .allow }
        guard let url else { return .cancel }
        let scheme = url.scheme?.lowercased() ?? ""
        if url.absoluteString == "about:blank" || scheme == "data" {
            return .allow
        }
        if isLinkActivated, scheme == "http" || scheme == "https" {
            return .openExternally(url)
        }
        return .cancel
    }

    enum NavigationDecision: Equatable, Sendable {
        case allow
        case cancel
        case openExternally(URL)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var shown: String?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            let decision = HostFileHTMLView.navigationDecision(
                url: navigationAction.request.url,
                isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true,
                isLinkActivated: navigationAction.navigationType == .linkActivated)
            switch decision {
            case .allow:
                return .allow
            case .cancel:
                return .cancel
            case .openExternally(let url):
                await UIApplication.shared.open(url)
                return .cancel
            }
        }
    }
}
