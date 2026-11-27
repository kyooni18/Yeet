/// Fits text to screen rows. Widths count terminal columns: a Hangul syllable, CJK ideograph or other East Asian wide
/// character takes two columns, and a combining mark takes none.
public enum ScreenText {
    /// `text` clipped to `width` columns. A clipped text ends with an ellipsis.
    public static func fit(_ text: String, _ width: Int) -> String {
        guard width > 0 else { return "" }
        guard columns(of: text) > width else { return text }
        return String(head(Substring(text), columns: width - 1)) + "…"
    }

    /// `text` split into rows of at most `width` columns. A word moves to the next row when it does not fit, and a word
    /// longer than a row is broken across rows. Each newline ends a row, and an empty paragraph keeps a blank row.
    static func wrap(_ text: String, width: Int) -> [String] {
        guard width > 0 else { return [] }
        var rows: [String] = []
        for paragraph in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var row = ""
            for word in paragraph.split(separator: " ") {
                var rest = Substring(word)
                // A word longer than a whole row is cut into full rows. The last piece starts the row being built.
                while columns(of: rest) > width {
                    if !row.isEmpty {
                        rows.append(row)
                        row = ""
                    }
                    // A character wider than a whole row still takes a row of its own, so the loop always advances.
                    var piece = head(rest, columns: width)
                    if piece.isEmpty {
                        piece = rest.prefix(1)
                    }
                    rows.append(String(piece))
                    rest = rest.dropFirst(piece.count)
                }
                if row.isEmpty {
                    row = String(rest)
                } else if columns(of: row) + 1 + columns(of: rest) <= width {
                    row += " " + String(rest)
                } else {
                    rows.append(row)
                    row = String(rest)
                }
            }
            rows.append(row)
        }
        return rows
    }

    /// The width of `text` in terminal columns.
    static func columns<S: Sequence>(of text: S) -> Int where S.Element == Character {
        text.reduce(0) { $0 + columns(of: $1) }
    }

    /// The width of one character in terminal columns: two for an East Asian wide character, none for a combining or
    /// format mark, and one otherwise.
    static func columns(of character: Character) -> Int {
        guard let first = character.unicodeScalars.first else { return 0 }
        switch first.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format: return 0
        default: return wideRanges.contains { $0.contains(first.value) } ? 2 : 1
        }
    }

    /// The longest leading part of `text` that fits in `width` columns.
    static func head(_ text: Substring, columns width: Int) -> Substring {
        var used = 0
        var end = text.startIndex
        for index in text.indices {
            used += columns(of: text[index])
            if used > width { break }
            end = text.index(after: index)
        }
        return text[..<end]
    }

    /// The code points that take two columns: the East Asian wide and fullwidth blocks, with Hangul syllables and the
    /// emoji pictograph blocks.
    private static let wideRanges: [ClosedRange<UInt32>] = [
        0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF,
        0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6,
        0x1F300...0x1F64F, 0x1F900...0x1F9FF, 0x20000...0x3FFFD,
    ]
}
