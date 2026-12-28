import Foundation

/// Resolves and inlines local assets (stylesheets, classic scripts, and local
/// images) referenced by a Host HTML document so the document renders intact
/// inside a sandboxed `WKWebView` on iOS with no local directory access.
enum HostFileHTMLAssets {
    /// Largest HTML document rendered in full-screen preview; larger files
    /// open as syntax-highlighted source.
    static let renderedHTMLLimit = 1 << 20
    /// Largest HTML document auto-loaded inline in the Chat timeline.
    static let inlineCardLimit: UInt64 = 512 << 10
    /// Maximum size of the resulting HTML string after inlining sibling assets.
    static let inlineBudget = 4 << 20
    /// Maximum size of any single sibling CSS, JS, or image asset read from the Host.
    static let assetFileLimit: UInt64 = 2 << 20
    /// Maximum unique inline HTML preview cards attached to one assistant message.
    static let maxInlineCardsPerMessage = 3

    struct Tag: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case stylesheet
            case script
            case image(mimeType: String)
        }

        let range: NSRange
        let kind: Kind
        let ref: String
    }

    struct InlinedResult: Equatable, Sendable {
        let html: String
        let complete: Bool
        let title: String?
    }

    /// True when `path` ends in `.html` or `.htm` (case-insensitive).
    static func isHTMLPath(_ path: String) -> Bool {
        let ext = HostFileKind.pathExtension(of: RemoteHostPath.lastComponent(of: path))
        return ext == "html" || ext == "htm"
    }

    /// Extracts unique `.html`/`.htm` Host file paths referenced via
    /// `ChatFileLink` in an assistant message's Markdown blocks, in reading
    /// order and capped at `limit`.
    static func htmlLinks(in blocks: [ChatMarkdownBlock], limit: Int = maxInlineCardsPerMessage) -> [String] {
        guard limit > 0 else { return [] }
        var seen: Set<String> = []
        var found: [String] = []

        func collect(from content: AttributedString) {
            for run in content.runs {
                guard let path = run[ChatFileLink.self], isHTMLPath(path) else { continue }
                if seen.insert(path).inserted {
                    found.append(path)
                    if found.count >= limit { return }
                }
            }
        }

        for block in blocks {
            if block.hasFileLinks {
                collect(from: block.content)
                if found.count >= limit { return found }
            }
            if let table = block.table, table.hasFileLinks {
                for row in table.rows {
                    for cell in row {
                        collect(from: cell)
                        if found.count >= limit { return found }
                    }
                }
            }
        }
        return found
    }

    /// Reads the document's `<title>...</title>` text, trimmed and decoded,
    /// or nil when none is present or it is empty.
    static func documentTitle(in html: String) -> String? {
        let units = Array(html.utf16)
        var i = 0
        while i < units.count {
            guard units[i] == lt else {
                i += 1
                continue
            }
            if starts(units, i, "<!--") {
                i = commentEnd(units, i + 4)
                continue
            }
            guard i + 1 < units.count, isASCIILetter(units[i + 1]) else {
                i += 1
                continue
            }
            guard let opened = parseOpenTag(units, i) else { break }
            let (name, _, end) = opened
            if name == "title" {
                guard let close = findASCII(units, end, "</title") else { return nil }
                let raw = decodeHTMLReferences(utf16String(units[end..<close]))
                let collapsed = raw
                    .components(separatedBy: .whitespacesAndNewlines)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                return collapsed.isEmpty ? nil : collapsed
            }
            switch name {
            case "script", "style", "textarea", "xmp", "iframe", "noembed", "noframes", "noscript":
                i = findASCII(units, end, "</\(name)").flatMap { findASCII(units, $0, ">") }.map { $0 + 1 } ?? units.count
            default:
                i = end
            }
        }
        return nil
    }

    /// Returns `html` with relative sibling `<link rel="stylesheet">`, plain
    /// empty `<script src>`, and `<img src>` references replaced by `data:`
    /// URLs read through `readData`.
    static func inlined(
        _ html: String,
        at path: String,
        readData: @Sendable (String) async -> Data?
    ) async -> InlinedResult {
        let title = documentTitle(in: html)
        let discovered = tags(in: html)
        guard !discovered.isEmpty else {
            return InlinedResult(html: html, complete: true, title: title)
        }

        let out = NSMutableString(string: html)
        var complete = true
        var cache: [String: Data?] = [:]

        for tag in discovered.reversed() {
            if Task.isCancelled {
                return InlinedResult(html: out as String, complete: false, title: title)
            }
            let file = sibling(tag.ref, of: path)
            guard !file.isEmpty else {
                complete = false
                continue
            }
            let data: Data?
            if let cached = cache[file] {
                data = cached
            } else {
                let fetched = await readData(file)
                cache[file] = .some(fetched)
                data = fetched
            }
            guard let data, UInt64(data.count) <= assetFileLimit else {
                complete = false
                continue
            }
            let replacement = embedded(tag: tag, data: data)
            let newLength = out.length - tag.range.length + (replacement as NSString).length
            guard newLength <= inlineBudget else {
                complete = false
                continue
            }
            out.replaceCharacters(in: tag.range, with: replacement)
        }
        return InlinedResult(html: out as String, complete: complete, title: title)
    }

    /// Encodes a matched tag's replacement as a base64 `data:` URL.
    static func embedded(tag: Tag, data: Data) -> String {
        let b64 = data.base64EncodedString()
        switch tag.kind {
        case .script:
            return #"<script src="data:text/javascript;charset=utf-8;base64,\#(b64)"></script>"#
        case .stylesheet:
            return #"<link rel="stylesheet" href="data:text/css;charset=utf-8;base64,\#(b64)">"#
        case .image(let mimeType):
            return #"data:\#(mimeType);base64,\#(b64)"#
        }
    }

    /// Resolves a relative asset reference `ref` against the directory of `path`.
    static func sibling(_ ref: String, of path: String) -> String {
        let usesWindows = path.contains("\\") && !path.contains("/")
        let normalizedPath = usesWindows ? path.replacingOccurrences(of: "\\", with: "/") : path
        var parts = normalizedPath.split(separator: "/", omittingEmptySubsequences: false).dropLast().map(String.init)
        for part in ref.split(separator: "/").map(String.init) {
            switch part {
            case "", ".":
                continue
            case "..":
                if parts == [""] { continue }
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                } else {
                    parts.append("..")
                }
            default:
                parts.append(part)
            }
        }
        return parts.joined(separator: "/")
    }

    /// Scans `html` for inlineable local asset tags in UTF-16 order, skipping
    /// HTML comments and raw text elements.
    static func tags(in html: String) -> [Tag] {
        let units = Array(html.utf16)
        var found: [Tag] = []
        var i = 0
        while i < units.count {
            guard units[i] == lt else {
                i += 1
                continue
            }
            if starts(units, i, "<!--") {
                i = commentEnd(units, i + 4)
                continue
            }
            guard i + 1 < units.count, isASCIILetter(units[i + 1]) else {
                i += 1
                continue
            }
            guard let opened = parseOpenTag(units, i) else { break }
            let (name, attrs, end) = opened
            switch name {
            case "script":
                guard let close = findASCII(units, end, "</script"),
                      let closed = findASCII(units, close, ">").map({ $0 + 1 })
                else {
                    return found
                }
                let isEmpty = units[end..<close].allSatisfy(isHTMLSpace)
                if isEmpty,
                   let srcAttr = attrs["src"],
                   let decoded = localAssetPath(from: srcAttr.value),
                   attrs.keys.allSatisfy({ $0 == "src" || $0 == "type" }),
                   ["text/javascript", "application/javascript", nil].contains(attrs["type"]?.value.lowercased())
                {
                    found.append(Tag(range: NSRange(location: i, length: closed - i), kind: .script, ref: decoded))
                }
                i = closed
            case "style", "textarea", "title", "xmp", "iframe", "noembed", "noframes", "noscript":
                i = findASCII(units, end, "</\(name)").flatMap { findASCII(units, $0, ">") }.map { $0 + 1 } ?? units.count
            case "link":
                if attrs["rel"]?.value.lowercased() == "stylesheet",
                   let hrefAttr = attrs["href"],
                   let decoded = localAssetPath(from: hrefAttr.value),
                   attrs.keys.allSatisfy({ ["rel", "href", "type", "media"].contains($0) }),
                   ["text/css", nil].contains(attrs["type"]?.value.lowercased()),
                   ["all", nil].contains(attrs["media"]?.value.lowercased())
                {
                    found.append(Tag(range: NSRange(location: i, length: end - i), kind: .stylesheet, ref: decoded))
                }
                i = end
            case "img":
                if let srcAttr = attrs["src"],
                   let valueRange = srcAttr.valueRange,
                   let decoded = localAssetPath(from: srcAttr.value),
                   let mime = imageMimeType(for: decoded)
                {
                    found.append(Tag(range: valueRange, kind: .image(mimeType: mime), ref: decoded))
                }
                i = end
            default:
                i = end
            }
        }
        return found
    }

    // MARK: - HTML Scanner Helpers

    private struct ParsedAttribute {
        let value: String
        /// UTF-16 range of the attribute value inside the source HTML (inside quotes when quoted).
        let valueRange: NSRange?
    }

    private static let lt: UInt16 = 0x3C
    private static let gt: UInt16 = 0x3E
    private static let slash: UInt16 = 0x2F
    private static let eq: UInt16 = 0x3D
    private static let dquote: UInt16 = 0x22
    private static let squote: UInt16 = 0x27

    private static func isHTMLSpace(_ u: UInt16) -> Bool {
        u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0C || u == 0x0D
    }

    private static func isASCIILetter(_ u: UInt16) -> Bool {
        (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A)
    }

    private static func utf16String(_ slice: ArraySlice<UInt16>) -> String {
        String(decoding: slice, as: UTF16.self)
    }

    private static func starts(_ units: [UInt16], _ index: Int, _ ascii: String) -> Bool {
        let needle = Array(ascii.utf16)
        guard index + needle.count <= units.count else { return false }
        for offset in 0..<needle.count {
            let a = units[index + offset]
            let b = needle[offset]
            let lowerA = (a >= 0x41 && a <= 0x5A) ? a + 32 : a
            let lowerB = (b >= 0x41 && b <= 0x5A) ? b + 32 : b
            if lowerA != lowerB { return false }
        }
        return true
    }

    private static func findASCII(_ units: [UInt16], _ from: Int, _ ascii: String) -> Int? {
        let needle = Array(ascii.utf16)
        guard !needle.isEmpty, from + needle.count <= units.count else { return nil }
        for i in from...(units.count - needle.count) where starts(units, i, ascii) {
            return i
        }
        return nil
    }

    private static func commentEnd(_ units: [UInt16], _ i: Int) -> Int {
        if starts(units, i, ">") { return i + 1 }
        if starts(units, i, "->") { return i + 2 }
        var j = i
        while j < units.count {
            if starts(units, j, "-->") { return j + 3 }
            if starts(units, j, "--!>") { return j + 4 }
            j += 1
        }
        return units.count
    }

    private static func parseOpenTag(_ units: [UInt16], _ start: Int) -> (String, [String: ParsedAttribute], Int)? {
        var i = start + 1
        let nameStart = i
        while i < units.count, !isHTMLSpace(units[i]), units[i] != gt, units[i] != slash { i += 1 }
        let name = utf16String(units[nameStart..<i]).lowercased()
        var attrs: [String: ParsedAttribute] = [:]
        while i < units.count {
            if isHTMLSpace(units[i]) || units[i] == slash {
                i += 1
                continue
            }
            if units[i] == gt { return (name, attrs, i + 1) }
            let keyStart = i
            while i < units.count, !isHTMLSpace(units[i]), units[i] != gt, units[i] != slash, units[i] != eq { i += 1 }
            let key = utf16String(units[keyStart..<i]).lowercased()
            while i < units.count, isHTMLSpace(units[i]) { i += 1 }
            var value = ""
            var valueRange: NSRange?
            if i < units.count, units[i] == eq {
                i += 1
                while i < units.count, isHTMLSpace(units[i]) { i += 1 }
                if i < units.count, units[i] == dquote || units[i] == squote {
                    let quote = units[i]
                    guard let close = units[(i + 1)...].firstIndex(of: quote) else { return nil }
                    value = utf16String(units[(i + 1)..<close])
                    valueRange = NSRange(location: i + 1, length: close - (i + 1))
                    i = close + 1
                } else {
                    let valueStart = i
                    while i < units.count, !isHTMLSpace(units[i]), units[i] != gt { i += 1 }
                    value = utf16String(units[valueStart..<i])
                    valueRange = NSRange(location: valueStart, length: i - valueStart)
                }
            }
            if attrs[key] == nil {
                attrs[key] = ParsedAttribute(value: value, valueRange: valueRange)
            }
        }
        return nil
    }

    static func decodeHTMLReferences(_ value: String) -> String {
        var out = ""
        var rest = Substring(value)
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            rest = rest[amp...]
            guard let semi = rest.prefix(12).firstIndex(of: ";") else {
                out += "&"
                rest = rest.dropFirst()
                continue
            }
            let name = rest[rest.index(after: rest.startIndex)..<semi]
            let named: String? = switch name {
            case "amp": "&"
            case "lt": "<"
            case "gt": ">"
            case "quot": "\""
            case "apos": "'"
            case "nbsp": " "
            default: nil
            }
            let code: UInt32? = if name.hasPrefix("#x") || name.hasPrefix("#X") {
                UInt32(name.dropFirst(2), radix: 16)
            } else if name.hasPrefix("#") {
                UInt32(name.dropFirst())
            } else {
                nil
            }
            if let decoded = named ?? code.flatMap(Unicode.Scalar.init).map({ String(Character($0)) }) {
                out += decoded
                rest = rest[rest.index(after: semi)...]
            } else {
                out += "&"
                rest = rest.dropFirst()
            }
        }
        out += rest
        return out
    }

    private static func localAssetPath(from rawValue: String) -> String? {
        let decodedRefs = decodeHTMLReferences(rawValue).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decodedRefs.isEmpty,
              !decodedRefs.hasPrefix("/"),
              !decodedRefs.hasPrefix("#"),
              !decodedRefs.hasPrefix("?"),
              !decodedRefs.contains("?"),
              !decodedRefs.contains("#"),
              !decodedRefs.contains(":"),
              !decodedRefs.contains("\\")
        else {
            return nil
        }
        let unescaped = decodedRefs.removingPercentEncoding ?? decodedRefs
        guard !unescaped.isEmpty,
              unescaped.rangeOfCharacter(from: .controlCharacters) == nil
        else {
            return nil
        }
        return unescaped
    }

    private static func imageMimeType(for path: String) -> String? {
        switch HostFileKind.pathExtension(of: RemoteHostPath.lastComponent(of: path)) {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "svg": "image/svg+xml"
        case "ico": "image/x-icon"
        default: nil
        }
    }
}
