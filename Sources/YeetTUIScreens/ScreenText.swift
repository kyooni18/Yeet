/// Fits text to screen rows. Widths count Characters, as the composer does, so a wide East Asian glyph takes one column
/// here. That is a known limit of the row layout.
public enum ScreenText {
    /// `text` clipped to `width` characters. A clipped text ends with an ellipsis.
    public static func fit(_ text: String, _ width: Int) -> String {
        guard width > 0 else { return "" }
        guard text.count > width else { return text }
        return String(text.prefix(width - 1)) + "…"
    }

    /// `text` split into rows of at most `width` characters. A word moves to the next row when it does not fit, and a word
    /// longer than a row is broken across rows. Each newline ends a row, and an empty paragraph keeps a blank row.
    static func wrap(_ text: String, width: Int) -> [String] {
        guard width > 0 else { return [] }
        var rows: [String] = []
        for paragraph in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var row = ""
            for word in paragraph.split(separator: " ") {
                var rest = String(word)
                // A word longer than a whole row is cut into full rows. The last piece starts the row being built.
                while rest.count > width {
                    if !row.isEmpty {
                        rows.append(row)
                        row = ""
                    }
                    rows.append(String(rest.prefix(width)))
                    rest = String(rest.dropFirst(width))
                }
                if row.isEmpty {
                    row = rest
                } else if row.count + 1 + rest.count <= width {
                    row += " " + rest
                } else {
                    rows.append(row)
                    row = rest
                }
            }
            rows.append(row)
        }
        return rows
    }
}
