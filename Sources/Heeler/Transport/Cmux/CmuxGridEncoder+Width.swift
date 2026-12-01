import Foundation

/// How many terminal columns a grapheme cluster takes, by Unicode's East Asian
/// Width (the generated `CmuxWideTable`) and the standard library's emoji and
/// general-category data. The grid says how wide each span is; this decides
/// where inside a span each cluster starts, and the encoder uses it only when
/// its total agrees with the grid.
enum CmuxCellWidth {
    static func of(_ cluster: Character) -> Int {
        var scalars = cluster.unicodeScalars.makeIterator()
        guard let first = scalars.next() else { return 0 }
        if isZeroWidth(first) { return cluster.unicodeScalars.allSatisfy(isZeroWidth) ? 0 : 1 }
        if isWide(first) { return 2 }
        let properties = first.properties
        if properties.isEmojiPresentation { return 2 }
        guard properties.isEmoji else { return 1 }
        return cluster.unicodeScalars.contains("\u{FE0F}") ? 2 : 1
    }

    static func isZeroWidth(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format: return scalar.value != 0xAD
        default: return scalar.value == 0x200D
        }
    }

    private static func isWide(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x1100 && CmuxWideTable.contains(CmuxWideTable.ranges, scalar.value)
    }
}
