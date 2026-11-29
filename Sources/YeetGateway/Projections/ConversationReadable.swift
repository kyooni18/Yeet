import Foundation

// Port of UI/conversation/readable.rs: readable fallback for structured tools without a specialized rich projection.
// Recorded values are preserved literally; JSON syntax belongs in raw inspection.

enum ConversationReadable {
    private static func label(_ key: String) -> String {
        var out = ""
        for (i, ch) in key.unicodeScalars.enumerated() {
            if ch == "_" || ch == "-" {
                out += " "
            } else {
                if ch.properties.isUppercase && i > 0 { out += " " }
                if i == 0 { out += ch.properties.uppercaseMapping } else { out.unicodeScalars.append(ch) }
            }
        }
        return out
    }

    private static func encoded(_ value: ConversationRawValue) -> ConversationRawValue? {
        guard let text = value.asString.map(conversationTrim), text.hasPrefix("{") || text.hasPrefix("[") else {
            return nil
        }
        guard let decoded = ConversationRawValue.parse(text), decoded.isObject || decoded.isArray else { return nil }
        return decoded
    }

    private static func scalar(_ value: ConversationRawValue) -> String? {
        if encoded(value) != nil { return nil }
        switch value {
        case .string(let text): return text
        case .bool(let flag): return flag ? "Yes" : "No"
        case .int, .uint, .float: return value.numberText
        case .null: return "Not reported"
        default: return nil
        }
    }

    private static func push(_ out: inout [ConversationDetailSection], _ title: String, _ content: String) {
        if !content.isEmpty && out.count < 80 { out.append(ConversationDetailSection(title: title, content: content)) }
    }

    private static func walk(_ value: ConversationRawValue, _ title: String, _ depth: Int,
                             _ out: inout [ConversationDetailSection]) {
        if out.count >= 79 || depth >= 8 {
            push(&out, "Preview limit", "More structured content is available in raw input and output.")
            return
        }
        if let decoded = encoded(value) {
            walk(decoded, title, depth + 1, &out)
            return
        }
        switch value {
        case .object(let fields):
            let body = fields.compactMap { key, value in scalar(value).map { "\(label(key)): \($0)" } }
                .joined(separator: "\n")
            push(&out, title, body)
            for (key, value) in fields where value.isObject || value.isArray || encoded(value) != nil {
                walk(value, "\(title) · \(label(key))", depth + 1, &out)
                if out.count >= 80 { break }
            }
        case .array(let items):
            if items.isEmpty { push(&out, title, "No items") }
            for (i, item) in items.enumerated() {
                walk(item, "\(title) · \(i + 1)", depth + 1, &out)
                if out.count >= 80 { break }
            }
        default:
            push(&out, title, scalar(value) ?? "")
        }
    }

    static func sections(_ title: String, _ content: String) -> [ConversationDetailSection] {
        var out: [ConversationDetailSection] = []
        if let value = ConversationRawValue.parse(content) {
            walk(value, title, 0, &out)
        } else {
            push(&out, title, conversationTrim(content))
        }
        return out
    }
}
