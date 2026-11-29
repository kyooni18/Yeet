import Foundation

/// Session title rules ported from `Harness/service/titles.rs` (working tree).
///
/// Pure functions only. The provider call and the session wiring that use them
/// are not in YeetCore yet.
enum SessionTitles {
    static let maxWords = 4
    static let maxChars = 32
    static let inputHeadChars = 1_600
    static let inputTailChars = 800
    static let fallbackLabel = "New chat"

    private static let quoteCharacters: Set<Character> = ["\"", "'", "`"]

    /// Deterministic label from the first user message, used only when generation fails.
    static func fallbackTitle(firstUserMessage: String?) -> String {
        let title = compactTitle(firstUserMessage.map(trimmed) ?? fallbackLabel)
        return title.isEmpty ? fallbackLabel : title
    }

    /// Sanitizes provider output into the persisted title contract.
    ///
    /// Narration is not rejected and generated output is not truncated. The caller
    /// keeps any non-empty result and falls back only when the provider call fails.
    static func normalizeGeneratedTitle(_ value: String) -> String? {
        guard let line = value.components(separatedBy: "\n").map(trimmed).first(where: { !$0.isEmpty }) else {
            return nil
        }
        var title = stripQuotes(line)
        for prefix in ["Title:", "title:"] where title.hasPrefix(prefix) {
            title = stripQuotes(trimmed(String(title.dropFirst(prefix.count))))
        }
        while title.hasSuffix(".") {
            title.removeLast()
            while title.last?.isWhitespace == true {
                title.removeLast()
            }
        }
        let words = title
            .split(whereSeparator: \.isWhitespace)
            .map { word in String(word.filter { !isControl($0) }) }
            .filter { !$0.isEmpty }
        let normalized = words.joined(separator: " ")
        return normalized.isEmpty ? nil : normalized
    }

    /// Keeps both ends of a long user request while bounding title-model context.
    static func titlePromptExcerpt(_ value: String) -> String {
        let scalars = Array(value.unicodeScalars)
        guard scalars.count > inputHeadChars + inputTailChars else { return value }
        let head = String(String.UnicodeScalarView(scalars[..<inputHeadChars]))
        let tail = String(String.UnicodeScalarView(scalars[(scalars.count - inputTailChars)...]))
        return "\(head)\n[... title input omitted ...]\n\(tail)"
    }

    /// Bounds fallback labels: four words, the first word cut to 32 scalars, later
    /// words only while the total stays within 32 scalars.
    static func compactTitle(_ value: String) -> String {
        var title = ""
        var length = 0
        for word in value.split(whereSeparator: \.isWhitespace).prefix(maxWords) {
            let wordLength = word.unicodeScalars.count
            if title.isEmpty {
                title = String(String.UnicodeScalarView(word.unicodeScalars.prefix(maxChars)))
                length = min(wordLength, maxChars)
            } else if length + 1 + wordLength <= maxChars {
                title += " \(word)"
                length += 1 + wordLength
            } else {
                break
            }
        }
        return title
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips quote characters from both ends, then surrounding whitespace.
    private static func stripQuotes(_ value: String) -> String {
        var rest = Substring(value)
        while let first = rest.first, quoteCharacters.contains(first) {
            rest = rest.dropFirst()
        }
        while let last = rest.last, quoteCharacters.contains(last) {
            rest = rest.dropLast()
        }
        return trimmed(String(rest))
    }

    /// Matches Rust's `char::is_control` (general category Cc).
    private static func isControl(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { $0.properties.generalCategory == .control }
    }
}
