import Foundation
import Testing
import UIKit
import WebKit

@testable import Heeler

@Suite("Host File HTML Previews")
struct HostFileHTMLPreviewTests {
    @Test("HostFileKind recognizes html and htm with globe symbol")
    func hostFileKindHTML() {
        #expect(HostFileKind(name: "report.html") == .html)
        #expect(HostFileKind(name: "DASHBOARD.HTM") == .html)
        #expect(HostFileKind(name: "report.html").symbol == "globe")
        #expect(HostFileKind(name: "notes.md") == .markdown)
        #expect(HostFileKind(name: "index.html.bak") == .other)
    }

    @Test("HostFileHTMLAssets inlines local CSS, classic JS, and local images while skipping external and commented tags")
    func inlinesLocalAssetsAndSkipsUnsafeTags() async {
        let html = """
            <!doctype html>
            <html>
            <head>
              <title>  Release &amp; Benchmark   Report </title>
              <link rel="stylesheet" href="./styles/theme.css">
              <link rel="stylesheet" href="https://cdn.example.com/app.css">
              <!-- <script src="commented.js"></script> -->
              <script src="../shared/chart.js"></script>
              <script type="module" src="module.js"></script>
            </head>
            <body>
              <img src="plots/perf.png" alt="Perf">
              <img src="https://cdn.example.com/logo.png">
            </body>
            </html>
            """
        let files: [String: Data] = [
            "/repo/reports/styles/theme.css": Data("body { color: #111; }".utf8),
            "/repo/shared/chart.js": Data("console.log('ok');".utf8),
            "/repo/reports/plots/perf.png": Data([0x89, 0x50, 0x4E, 0x47]),
        ]

        let result = await HostFileHTMLAssets.inlined(html, at: "/repo/reports/summary.html") { path in
            files[path]
        }

        #expect(result.complete)
        #expect(result.title == "Release & Benchmark Report")
        #expect(result.html.contains("data:text/css;charset=utf-8;base64,"))
        #expect(result.html.contains("data:text/javascript;charset=utf-8;base64,"))
        #expect(result.html.contains(#"<img src="data:image/png;base64,iVBORw==" alt="Perf">"#))
        #expect(result.html.contains("https://cdn.example.com/app.css"))
        #expect(result.html.contains(#"<script type="module" src="module.js"></script>"#))
        #expect(result.html.contains("<!-- <script src=\"commented.js\"></script> -->"))
        #expect(result.html.contains("https://cdn.example.com/logo.png"))
    }

    @Test("HostFileHTMLAssets extracts unique html links from assistant Markdown blocks up to limit")
    func extractsHTMLLinksFromMarkdownBlocks() {
        let markdown = """
            Built the report at [report](reports/summary.html) and also wrote `./docs/mock.htm`,
            repeated `reports/summary.html`, plus `Sources/App.swift` and `docs/one.html` and `docs/two.html`.
            """
        let blocks = ChatMarkdown.blocks(from: markdown)
        let links = HostFileHTMLAssets.htmlLinks(in: blocks)

        #expect(links == ["reports/summary.html", "./docs/mock.htm", "docs/one.html"])
    }

    @Test("HostFileHTMLView navigation policy blocks scripts/file URLs and opens user-tapped web links externally")
    func navigationPolicy() {
        #expect(
            HostFileHTMLView.navigationDecision(
                url: URL(string: "about:blank"), isMainFrame: true, isLinkActivated: false) == .allow)
        #expect(
            HostFileHTMLView.navigationDecision(
                url: URL(string: "data:text/html;base64,PGgxPkhpPC9oMT4="), isMainFrame: true, isLinkActivated: false) == .allow)
        let web = URL(string: "https://example.com/docs")
        #expect(
            HostFileHTMLView.navigationDecision(
                url: web, isMainFrame: true, isLinkActivated: true) == .openExternally(web!))
        #expect(
            HostFileHTMLView.navigationDecision(
                url: web, isMainFrame: true, isLinkActivated: false) == .cancel)
        #expect(
            HostFileHTMLView.navigationDecision(
                url: URL(string: "file:///etc/passwd"), isMainFrame: true, isLinkActivated: true) == .cancel)
    }

    @Test("HostFilePreview.document populates renderedHTML with inlined assets and keeps syntax spans for View Source")
    func hostFilePreviewHTMLDocument() async {
        let html = #"<link rel="stylesheet" href="app.css"><h1>Hello</h1>"#
        let doc = await HostFilePreview.document(
            from: Data(html.utf8),
            portion: .whole,
            kind: .html,
            fileName: "index.html",
            filePath: "/work/index.html",
            readAsset: { path in
                path == "/work/app.css" ? Data("h1{color:red}".utf8) : nil
            })

        #expect(doc.markdown == nil)
        #expect(doc.renderedHTML?.contains("data:text/css;charset=utf-8;base64,") == true)
        #expect(doc.text == html)

        // Truncated portions stay source-only.
        let partial = await HostFilePreview.document(
            from: Data(html.utf8),
            portion: .start,
            kind: .html,
            fileName: "index.html")
        #expect(partial.renderedHTML == nil)
    }

    @Test("ChatHTMLPreviews loads inline pages, caches by stamp, respects size limit, and recovers on reconnect")
    @MainActor
    func chatHTMLPreviewsLifecycle() async {
        let htmlBytes = Data("<html><head><title>Perf</title></head><body>Hi</body></html>".utf8)
        let bigSize: UInt64 = HostFileHTMLAssets.inlineCardLimit + 1024

        let hostFiles = ChatHostFiles(
            status: { path in
                switch path {
                case "/repo/report.html":
                    return RemoteFileStatus(kind: .regular, size: UInt64(htmlBytes.count), modificationTime: 100)
                case "/repo/huge.html":
                    return RemoteFileStatus(kind: .regular, size: bigSize, modificationTime: 100)
                default:
                    return nil
                }
            },
            list: { _ in nil },
            read: { range in
                guard range.path == "/repo/report.html" else {
                    return RemoteFileSlice(data: Data(), length: nil)
                }
                let start = Int(range.offset)
                let end = min(htmlBytes.count, start + range.maxBytes)
                let chunk = start < end ? Data(htmlBytes[start..<end]) : Data()
                return RemoteFileSlice(data: chunk, length: UInt64(htmlBytes.count))
            },
            home: { "/var/empty" })

        let store = ChatHTMLPreviews(
            source: .init(resolve: { path in path.hasPrefix("/") ? path : "/repo/\(path)" }, files: hostFiles),
            cache: ChatHTMLPreviewCache())

        store.hostConnectionChanged(false)
        store.appear("report.html")
        #expect(store.phase(of: "report.html") == .offline)

        store.hostConnectionChanged(true)
        await store.settled()
        guard case .loaded(let page) = store.phase(of: "report.html") else {
            Issue.record("expected loaded page, got \(store.phase(of: "report.html"))")
            return
        }
        #expect(page.title == "Perf")
        #expect(page.html.contains("<body>Hi</body>"))

        store.appear("huge.html")
        await store.settled()
        #expect(store.phase(of: "huge.html") == .large(bytes: bigSize))

        store.disappear("report.html")
        store.disappear("huge.html")
    }

    @Test("HostFileHTMLView dark mode renders unstyled and transparent-bg HTML as white on black while preserving explicit light pages")
    @MainActor
    func darkModeHTMLPreviewContrast() async throws {
        final class LoadWaiter: NSObject, WKNavigationDelegate {
            var continuation: CheckedContinuation<Void, Never>?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                continuation?.resume()
                continuation = nil
            }
        }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.overrideUserInterfaceStyle = .dark
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true }

        func render(_ html: String) async throws -> (bg: String, fg: String) {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            HostFileHTMLView.installPreviewScripts(on: config.userContentController)
            let webView = WKWebView(frame: window.bounds, configuration: config)
            webView.overrideUserInterfaceStyle = .dark
            webView.isOpaque = false
            webView.backgroundColor = .systemBackground
            let waiter = LoadWaiter()
            webView.navigationDelegate = waiter
            root.view.addSubview(webView)
            defer { webView.removeFromSuperview() }
            await withCheckedContinuation { continuation in
                waiter.continuation = continuation
                webView.loadHTMLString(html, baseURL: nil)
            }
            let raw = try await webView.evaluateJavaScript(
                "[getComputedStyle(document.body).backgroundColor, getComputedStyle(document.body).color]"
            ) as? [String]
            let values = try #require(raw)
            return (values[0], values[1])
        }

        // 1. Plain email-style HTML with no body colors -> white text on black background.
        let plain = try await render("<p>Hello <code>25210</code></p>")
        #expect(plain.bg == "rgb(0, 0, 0)")
        #expect(plain.fg == "rgb(255, 255, 255)")

        // 2. HTML specifying dark text on transparent body -> lifted to white text on black.
        let darkOnTransparent = try await render(#"<html><body style="color: #111111"><p>Draft</p></body></html>"#)
        #expect(darkOnTransparent.bg == "rgb(0, 0, 0)")
        #expect(darkOnTransparent.fg == "rgb(255, 255, 255)")

        // 3. Explicit white-background document -> preserves author's white paper + dark ink.
        let explicitLight = try await render(#"<html><body style="background-color: #ffffff; color: #111111"><p>Paper</p></body></html>"#)
        #expect(explicitLight.bg == "rgb(255, 255, 255)")
        #expect(explicitLight.fg == "rgb(17, 17, 17)")
    }
}
