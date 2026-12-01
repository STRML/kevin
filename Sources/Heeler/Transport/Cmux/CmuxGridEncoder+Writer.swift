import Foundation

/// An append-only buffer of VT output, with the pen and cursor column it has
/// already set, so a paint repeats neither. It writes only what a cmux paint
/// uses: SGR, cursor movement, erase, modes, DECSCUSR and the color OSCs.
struct CmuxVTWriter {
    private(set) var bytes: [UInt8] = []
    private var pen = CmuxGrid.Style.default
    private var sgrCache: [CmuxGrid.Style: [UInt8]] = [:]
    private var trustedColumn: Int?

    var isEmpty: Bool { bytes.isEmpty }

    init(capacity: Int = 0) {
        bytes.reserveCapacity(capacity)
    }

    mutating func raw(_ text: StaticString) {
        text.withUTF8Buffer { bytes.append(contentsOf: $0) }
    }

    mutating func csi(_ parameters: Int..., intermediate: UInt8? = nil, final: UInt8) {
        bytes.append(0x1B)
        bytes.append(0x5B)
        for (index, value) in parameters.enumerated() {
            if index > 0 { bytes.append(0x3B) }
            number(value)
        }
        if let intermediate { bytes.append(intermediate) }
        bytes.append(final)
    }

    mutating func privateMode(_ code: Int, ansi: Bool, on: Bool) {
        bytes.append(0x1B)
        bytes.append(0x5B)
        if !ansi { bytes.append(0x3F) }
        number(code)
        bytes.append(on ? 0x68 : 0x6C)
    }

    mutating func number(_ value: Int) {
        if value >= 10 { number(value / 10) }
        bytes.append(UInt8(0x30 + value % 10))
    }

    // MARK: Cursor

    mutating func moveTo(row: Int, column: Int) {
        csi(row + 1, column + 1, final: 0x48)
        trustedColumn = column
    }

    /// Puts the cursor at `column` unless the last write left it there.
    mutating func ensureColumn(_ column: Int) {
        guard trustedColumn != column else { return }
        csi(column + 1, final: 0x47)
        trustedColumn = column
    }

    mutating func eraseLine() {
        resetPen()
        csi(2, final: 0x4B)
    }

    mutating func lineFeeds(_ count: Int) {
        resetPen()
        bytes.append(contentsOf: repeatElement(0x0A, count: count))
        trustedColumn = nil
    }

    // MARK: Text

    mutating func setPen(_ style: CmuxGrid.Style) {
        guard style != pen else { return }
        if let cached = sgrCache[style] {
            bytes.append(contentsOf: cached)
        } else {
            let encoded = Self.sgr(style)
            sgrCache[style] = encoded
            bytes.append(contentsOf: encoded)
        }
        pen = style
    }

    mutating func resetPen() {
        setPen(.default)
    }

    /// Text on the row at `column`, which advances by its length.
    mutating func plain(_ text: String, at column: Int) {
        ensureColumn(column)
        bytes.append(contentsOf: text.utf8)
        trustedColumn = column + text.utf8.count
    }

    /// One grapheme cluster whose width the terminal may judge differently, so
    /// the next write moves the cursor itself.
    mutating func cluster(_ text: String, at column: Int) {
        ensureColumn(column)
        bytes.append(contentsOf: text.utf8)
        trustedColumn = nil
    }

    /// A zero-width character, which joins the cell before the cursor and so
    /// needs no position of its own.
    mutating func attach(_ text: String) {
        bytes.append(contentsOf: text.utf8)
    }

    /// Text the cursor must not be trusted after.
    mutating func untrusted(_ text: String, at column: Int) {
        ensureColumn(column)
        bytes.append(contentsOf: text.utf8)
        trustedColumn = nil
    }

    private static func sgr(_ style: CmuxGrid.Style) -> [UInt8] {
        var codes = "0"
        let table: [(CmuxGrid.Style.Flags, String)] = [
            (.bold, "1"), (.faint, "2"), (.italic, "3"), (.underline, "4"), (.blink, "5"), (.inverse, "7"),
            (.invisible, "8"), (.strikethrough, "9"), (.overline, "53"),
        ]
        for (flag, code) in table where style.flags.contains(flag) { codes += ";" + code }
        codes += color(style.foreground, base: 38)
        codes += color(style.background, base: 48)
        return Array("\u{1B}[\(codes)m".utf8)
    }

    private static func color(_ color: CmuxGrid.Style.Color, base: Int) -> String {
        switch color {
        case .default: return ""
        case .palette(let index): return ";\(base);5;\(index)"
        case .rgb(let rgb): return ";\(base);2;\(rgb.red);\(rgb.green);\(rgb.blue)"
        }
    }

    // MARK: Colors

    mutating func dynamicColor(_ code: Int, _ color: CmuxGrid.RGB) {
        raw("\u{1B}]")
        number(code)
        bytes.append(0x3B)
        spec(color)
        raw("\u{1B}\\")
    }

    /// Back to the terminal's own foreground (110), background (111) or cursor
    /// color (112).
    mutating func resetDynamicColor(_ code: Int) {
        raw("\u{1B}]")
        number(code)
        raw("\u{1B}\\")
    }

    mutating func resetDynamicColors() {
        raw("\u{1B}]110\u{1B}\\\u{1B}]111\u{1B}\\\u{1B}]112\u{1B}\\\u{1B}]104\u{1B}\\")
    }

    /// Palette entries, in OSC 4 messages of a few entries each: terminals cap
    /// the length of one.
    mutating func palette(_ entries: [(index: Int, color: CmuxGrid.RGB)]) {
        for start in stride(from: 0, to: entries.count, by: 16) {
            raw("\u{1B}]4")
            for entry in entries[start..<min(start + 16, entries.count)] {
                bytes.append(0x3B)
                number(entry.index)
                bytes.append(0x3B)
                spec(entry.color)
            }
            raw("\u{1B}\\")
        }
    }

    /// Entries the terminal goes back to its own color for.
    mutating func resetPalette(_ indices: [Int]) {
        for start in stride(from: 0, to: indices.count, by: 16) {
            raw("\u{1B}]104")
            for index in indices[start..<min(start + 16, indices.count)] {
                bytes.append(0x3B)
                number(index)
            }
            raw("\u{1B}\\")
        }
    }

    private mutating func spec(_ color: CmuxGrid.RGB) {
        raw("rgb:")
        hex(color.red)
        bytes.append(0x2F)
        hex(color.green)
        bytes.append(0x2F)
        hex(color.blue)
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private mutating func hex(_ value: UInt8) {
        bytes.append(Self.hexDigits[Int(value >> 4)])
        bytes.append(Self.hexDigits[Int(value & 0xF)])
    }
}
