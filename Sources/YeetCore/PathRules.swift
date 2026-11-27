import Foundation

/// Lexical path rules for containment checks. Pure string functions with an explicit `Style`,
/// so Windows-style inputs can be tested on every OS. Symlinks are not resolved here.
enum PathRules {
    enum Style: Sendable { case posix, windows }

    /// The style of real paths on this build target.
    static var native: Style { Platform.isWindows ? .windows : .posix }

    /// Last component of `path`. Windows also splits on `\`; POSIX keeps `\` as an ordinary filename byte.
    static func leaf(_ path: String, style: Style) -> String {
        let separators: Set<Character> = style == .windows ? ["/", "\\"] : ["/"]
        return path.split(whereSeparator: { separators.contains($0) }).last.map(String.init) ?? String(path.prefix(1))   // bare root keeps its separator, as NSString does
    }

    /// Extension of the last component, without the dot. "" when there is none, or when the name before its last dot is
    /// all dots (`.bashrc`, `..swift`). Matches `NSString.pathExtension` on POSIX.
    static func fileExtension(_ path: String, style: Style) -> String {
        let name = leaf(path, style: style)
        guard let dot = name.lastIndex(of: "."), name[..<dot].contains(where: { $0 != "." }) else { return "" }
        return String(name[name.index(after: dot)...])
    }

    /// Absolute in `style`: `/…` on POSIX; on Windows also `\…`, `//server/…` and drive prefixes such as `C:`.
    static func isAbsolute(_ path: String, style: Style) -> Bool {
        switch style {
        case .posix: return path.hasPrefix("/")
        case .windows:
            let s = path.replacingOccurrences(of: "\\", with: "/")
            return s.hasPrefix("/") || hasDrive(s)
        }
    }

    /// True when `path` is `root` or lies beneath it after lexical normalization, so `..` cannot climb out.
    static func isInside(_ path: String, root: String, style: Style) -> Bool {
        components(below: root, path, style: style) != nil
    }

    /// Components of `path` below `root`, or nil when `path` is outside `root`.
    static func components(below root: String, _ path: String, style: Style) -> [String]? {
        let p = normalize(path, style: style), r = normalize(root, style: style)
        guard p == r || p.hasPrefix(r + "/") else { return nil }
        return p.dropFirst(r.count).split(separator: "/").map(String.init)
    }

    /// Resolves `.` and `..` lexically and unifies separators. Windows also lowercases, since NTFS is case-insensitive by default.
    static func normalize(_ path: String, style: Style) -> String {
        let out = lexicalNormalize(path, style: style)
        return style == .windows ? out.lowercased() : out
    }

    /// `normalize` without case folding, for display keys that keep the case the caller used.
    static func lexicalNormalize(_ path: String, style: Style) -> String {
        var s = path
        var head = ""
        if style == .windows {
            s = path.replacingOccurrences(of: "\\", with: "/")
            if s.hasPrefix("/"), hasDrive(s.dropFirst()) { s.removeFirst() }      // "/C:/x" is how file URLs spell drives
            if s.hasPrefix("//") {                                                // UNC: //server/share/…
                let parts = s.dropFirst(2).split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
                head = "//" + parts.prefix(2).joined(separator: "/")
                s = parts.count > 2 ? "/" + String(parts[2]) : ""
            } else if hasDrive(s) {
                head = String(s.prefix(2))
                s.removeFirst(2)
            }
        }
        let absolute = s.hasPrefix("/")
        var stack: [Substring] = []
        for part in s.split(separator: "/") {
            switch part {
            case ".": continue
            case "..":
                if let last = stack.last, last != ".." { stack.removeLast() }
                else if !absolute { stack.append("..") }                          // above an absolute root: clamp
            default: stack.append(part)
            }
        }
        return head + (absolute ? "/" : "") + stack.joined(separator: "/")
    }

    private static func hasDrive<S: StringProtocol>(_ s: S) -> Bool {
        let c = Array(s.prefix(2))
        return c.count == 2 && c[0].isASCII && c[0].isLetter && c[1] == ":"
    }
}
