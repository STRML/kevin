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
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        Self.installPreviewScripts(on: config.userContentController)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        view.isOpaque = false
        view.backgroundColor = .systemBackground
        view.scrollView.backgroundColor = .systemBackground
        view.accessibilityIdentifier = "host-files-html"
        context.coordinator.shown = html
        view.loadHTMLString(html, baseURL: nil)
        return view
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

    /// Installs the shared viewport and adaptive light/dark appearance scripts
    /// on a preview `WKUserContentController` (used by both full-screen
    /// `HostFileHTMLView` and inline `ChatHTMLPreviewCard`).
    @MainActor
    static func installPreviewScripts(on controller: WKUserContentController) {
        controller.addUserScript(
            WKUserScript(
                source: viewportScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        controller.addUserScript(
            WKUserScript(
                source: appearanceScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        controller.addUserScript(
            WKUserScript(
                source: darkContrastScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true))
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

    /// Opts unstyled HTML documents (email drafts, fragments, plain reports)
    /// into dark mode with zero-specificity `:where(...)` rules so any page's
    /// own explicit stylesheet or background color still wins.
    static let appearanceScript = """
        (() => {
            const install = () => {
                const container = document.head || document.documentElement;
                if (!container) return;
                if (!document.querySelector('meta[name="color-scheme"]')) {
                    const meta = document.createElement('meta');
                    meta.name = 'color-scheme';
                    meta.content = 'light dark';
                    container.insertBefore(meta, container.firstChild);
                }
                if (!document.getElementById('heeler-default-appearance')) {
                    const style = document.createElement('style');
                    style.id = 'heeler-default-appearance';
                    style.textContent = `
                        :where(html) { color-scheme: light dark; }
                        @media (prefers-color-scheme: dark) {
                            :where(html, body) {
                                background-color: #000000;
                                color: #ffffff;
                            }
                            :where(a:link) { color: #64b5ff; }
                            :where(a:visited) { color: #c084fc; }
                        }
                    `;
                    container.insertBefore(style, container.firstChild);
                }
            };
            install();
        })();
        """

    /// Guards against HTML documents that hardcode dark text (`color: #111` or
    /// inline `style="color:..."`) while leaving their background transparent
    /// (assuming a white browser canvas), which would otherwise render dark on
    /// black in dark mode. Explicit light-background pages are left untouched.
    static let darkContrastScript = """
        (() => {
            const parseRGBA = (value) => {
                if (!value || value === 'transparent') return null;
                const m = value.match(/rgba?\\((\\d+(?:\\.\\d+)?),\\s*(\\d+(?:\\.\\d+)?),\\s*(\\d+(?:\\.\\d+)?)(?:,\\s*(\\d+(?:\\.\\d+)?))?\\)/);
                if (!m) return null;
                const a = m[4] === undefined ? 1 : parseFloat(m[4]);
                return { r: parseFloat(m[1]), g: parseFloat(m[2]), b: parseFloat(m[3]), a };
            };
            const luminance = (c) => (0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b) / 255;
            const effectiveBg = (el) => {
                let cur = el;
                while (cur && cur.nodeType === 1) {
                    const bg = parseRGBA(getComputedStyle(cur).backgroundColor);
                    if (bg && bg.a > 0.15) return bg;
                    cur = cur.parentElement;
                }
                return { r: 0, g: 0, b: 0, a: 1 };
            };
            const ensureBaseStyle = () => {
                const container = document.head || document.documentElement;
                if (!container) return;
                if (!document.querySelector('meta[name="color-scheme"]')) {
                    const meta = document.createElement('meta');
                    meta.name = 'color-scheme';
                    meta.content = 'light dark';
                    container.insertBefore(meta, container.firstChild);
                }
                const existing = document.getElementById('heeler-default-appearance');
                if (existing && document.head && existing.parentElement !== document.head) {
                    document.head.insertBefore(existing, document.head.firstChild);
                }
            };
            const applyContrast = () => {
                ensureBaseStyle();
                const isDark = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
                const body = document.body;
                if (!body) return;
                if (!isDark) {
                    if (body.dataset.heelerContrastFixed) {
                        body.style.color = body.dataset.heelerOrigColor || '';
                        delete body.dataset.heelerContrastFixed;
                        delete body.dataset.heelerOrigColor;
                    }
                    document.querySelectorAll('[data-heeler-contrast-fixed]').forEach((el) => {
                        el.style.color = el.dataset.heelerOrigColor || '';
                        delete el.dataset.heelerContrastFixed;
                        delete el.dataset.heelerOrigColor;
                    });
                    return;
                }
                const bodyBg = effectiveBg(body);
                if (luminance(bodyBg) < 0.25) {
                    const bodyFg = parseRGBA(getComputedStyle(body).color);
                    if (bodyFg && luminance(bodyFg) < 0.35) {
                        if (!body.dataset.heelerContrastFixed) {
                            body.dataset.heelerOrigColor = body.style.color || '';
                            body.dataset.heelerContrastFixed = '1';
                        }
                        body.style.color = '#ffffff';
                    }
                }
                const styled = document.querySelectorAll('[style*="color"]');
                const limit = Math.min(styled.length, 500);
                for (let i = 0; i < limit; i++) {
                    const el = styled[i];
                    if (el === body || el.tagName === 'A') continue;
                    const bg = effectiveBg(el);
                    if (luminance(bg) >= 0.25) continue;
                    const fg = parseRGBA(getComputedStyle(el).color);
                    if (fg && luminance(fg) < 0.35) {
                        if (!el.dataset.heelerContrastFixed) {
                            el.dataset.heelerOrigColor = el.style.color || '';
                            el.dataset.heelerContrastFixed = '1';
                        }
                        el.style.color = '#ffffff';
                    }
                }
            };
            applyContrast();
            if (window.matchMedia) {
                const mq = window.matchMedia('(prefers-color-scheme: dark)');
                if (mq.addEventListener) mq.addEventListener('change', applyContrast);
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
