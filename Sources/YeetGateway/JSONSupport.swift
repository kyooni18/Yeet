import Foundation
import GenericAI

/// Helpers for building protocol and projection JSON. Key order never matters to the clients.
extension JSON {
    /// An optional string as JSON: `null` when nil.
    static func optional(_ value: String?) -> JSON { value.map { .string($0) } ?? .null }
    static func optional(_ value: Int?) -> JSON { value.map { .number(Double($0)) } ?? .null }
    static func optional(_ value: UInt64?) -> JSON { value.map { .number(Double($0)) } ?? .null }
    static func optional(_ value: Bool?) -> JSON { value.map { .bool($0) } ?? .null }
    public static func int(_ value: Int) -> JSON { .number(Double(value)) }
    public static func uint(_ value: UInt64) -> JSON { .number(Double(value)) }

    public var int: Int? { exactInt }

    /// The number as an `Int` when it is finite, whole and in range; `nil` otherwise. Named apart from GenericAI's
    /// `JSON.int` (which traps) so tests can reach this one unambiguously.
    var exactInt: Int? {
        guard case .number(let v) = self, v.isFinite, v.rounded() == v,
              v >= Double(Int.min), v < -Double(Int.min) else { return nil }
        return Int(v)
    }

    /// The number as a `UInt64` when it is finite, whole, not negative and in range; `nil` otherwise. For numbers a client sent:
    /// `UInt64(_:)` on a `Double` stops the process when the value does not fit.
    public var exactUInt: UInt64? {
        guard case .number(let v) = self else { return nil }
        return UInt64(exactly: v)
    }
    public var isNull: Bool { if case .null = self { return true }; return false }

    /// How deep `text` nests arrays and objects. Decoding recurses, and a few hundred levels overflow a task's stack.
    static func nesting(_ text: String) -> Int {
        var depth = 0, deepest = 0, inString = false, escaped = false
        for byte in text.utf8 {
            if inString {
                if escaped { escaped = false } else if byte == UInt8(ascii: "\\") { escaped = true } else if byte == UInt8(ascii: "\"") { inString = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "["), UInt8(ascii: "{"): depth += 1; deepest = max(deepest, depth)
            case UInt8(ascii: "]"), UInt8(ascii: "}"): depth -= 1
            default: break
            }
        }
        return deepest
    }

    /// Compact JSON text for the wire.
    public var wireText: String { jsonString }
}

/// The first difference between two JSON values, as a path and both sides, or nil when they are equal. Tests use it to
/// compare Swift projections with the Rust captures.
public func firstJSONDifference(_ lhs: JSON, _ rhs: JSON, path: String = "$") -> String? {
    switch (lhs, rhs) {
    case (.object(let a), .object(let b)):
        for key in Set(a.keys).union(b.keys).sorted() {
            guard let x = a[key] else { return "\(path).\(key): missing on the left, right = \(b[key]!.jsonString.prefix(200))" }
            guard let y = b[key] else { return "\(path).\(key): missing on the right, left = \(x.jsonString.prefix(200))" }
            if let difference = firstJSONDifference(x, y, path: "\(path).\(key)") { return difference }
        }
        return nil
    case (.array(let a), .array(let b)):
        for index in 0..<min(a.count, b.count) {
            if let difference = firstJSONDifference(a[index], b[index], path: "\(path)[\(index)]") { return difference }
        }
        return a.count == b.count ? nil : "\(path): \(a.count) items on the left, \(b.count) on the right"
    default:
        return lhs == rhs ? nil : "\(path): left = \(lhs.jsonString.prefix(300)), right = \(rhs.jsonString.prefix(300))"
    }
}
