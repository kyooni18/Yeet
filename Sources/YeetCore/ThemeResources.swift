import Foundation

// Theme references and theme files. Port of Harness/theme_resources.rs, without the app palette rules.
// Lua palettes are scanned as text, as in Rust. They are never evaluated.

/// An RGB color from `#RRGGBB`. The alpha byte of `#RRGGBBAA` is ignored, as in Rust.
public struct ResourceColor: Equatable, Sendable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }
}

/// A named color from a theme file: a JSON path, `token.<scope>`, a Lua assignment key or a neovim alias.
public struct ThemeColor: Equatable, Sendable {
    public let key: String
    public let color: ResourceColor
}

/// A theme that cannot be used. The text matches the Rust messages, except for the OS error text.
public struct ThemeError: Error, Equatable, CustomStringConvertible {
    public let message: String

    init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}

/// Port of `ThemeFile` in `theme_resources.rs`. A file or directory of `.json` and `.lua` files.
public struct ThemeFile: Equatable, Sendable {
    public let colors: [ThemeColor]

    /// Loads a theme file, or every `.json` and `.lua` file under a directory. `~` expands to `HOME`.
    public static func load(path: String) throws -> ThemeFile {
        let resolved = expandHome(path)
        if isDirectory(resolved) {
            return try loadDirectory(resolved)
        }
        return ThemeFile(colors: try parse(try readSource(resolved)))
    }

    private static func loadDirectory(_ directory: String) throws -> ThemeFile {
        var files: [String] = []
        do {
            try collectThemeFiles(directory, into: &files)
        } catch {
            throw ThemeError("Could not scan theme directory \(directory): \(OSErrorText.describe(error))")
        }
        files.sort { componentsPrecede($0, $1) }

        var colors: [ThemeColor] = []
        for file in files {
            // An unreadable file is an error. A file with no readable colors is skipped, as in Rust.
            let source = try readSource(file)
            if let theme = try? parse(source) {
                colors += theme
            }
        }
        guard !colors.isEmpty else {
            throw ThemeError("Theme directory \(directory) does not contain readable JSON or Lua colors")
        }
        return ThemeFile(colors: colors)
    }

    private static func readSource(_ path: String) throws -> String {
        do {
            return try String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8)
        } catch {
            throw ThemeError("Could not read theme \(path): \(OSErrorText.describe(error))")
        }
    }

    private static func collectThemeFiles(_ directory: String, into files: inout [String]) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: directory) {
            let path = join(directory, name)
            if isDirectory(path) {
                try collectThemeFiles(path, into: &files)
            } else if ["json", "lua"].contains(themeFileExtension(path) ?? "") {
                files.append(path)
            }
        }
    }

    /// Rust `Path::extension` on the last component. A name whose only dot is the first character has no extension.
    private static func themeFileExtension(_ path: String) -> String? {
        let name = path.split(separator: "/").last.map(String.init) ?? ""
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        return String(name[name.index(after: dot)...])
    }

    /// JSON first. Text that is not JSON is scanned as a Lua palette, and it must yield at least one color.
    static func parse(_ source: String) throws -> [ThemeColor] {
        if let json = try? JSONValue(parsing: Data(source.utf8)) {
            let colors = jsonColors(json)
            guard !colors.isEmpty else { throw ThemeError("JSON theme does not contain readable colors") }
            return colors
        }
        let colors = luaColors(source)
        guard !colors.isEmpty else {
            throw ThemeError("Theme is neither supported JSON nor a Lua palette with hex colors")
        }
        return colors
    }

    private static func jsonColors(_ root: JSONValue) -> [ThemeColor] {
        var colors: [ThemeColor] = []
        collectJSONColors(root, prefix: "", into: &colors)
        if case .array(let tokens)? = member(root, "tokenColors") {
            for token in tokens {
                let scopes: [String]
                switch member(token, "scope") {
                case .string(let scope)?:
                    scopes = [scope]
                case .array(let items)?:
                    scopes = items.compactMap { item -> String? in
                        guard case .string(let scope) = item else { return nil }
                        return scope
                    }
                default:
                    scopes = []
                }
                let foreground = member(token, "settings").flatMap { member($0, "foreground") }
                guard case .string(let text)? = foreground, let color = ThemeResources.parseColor(text) else { continue }
                for scope in scopes {
                    colors.append(ThemeColor(key: "token.\(scope)", color: color))
                }
            }
        }
        return colors
    }

    private static func collectJSONColors(_ value: JSONValue, prefix: String, into colors: inout [ThemeColor]) {
        switch value {
        case .object(let members):
            for member in uniqueMembers(members) {
                let path = prefix.isEmpty ? member.key : "\(prefix).\(member.key)"
                if case .string(let text) = member.value, let color = ThemeResources.parseColor(text) {
                    colors.append(ThemeColor(key: path, color: color))
                } else {
                    collectJSONColors(member.value, prefix: path, into: &colors)
                }
            }
        case .array(let items):
            for item in items {
                collectJSONColors(item, prefix: prefix, into: &colors)
            }
        default:
            break
        }
    }

    /// The value under `key`. A repeated key takes its last value, as serde_json's `Value` does.
    private static func member(_ value: JSONValue, _ key: String) -> JSONValue? {
        guard case .object(let members) = value else { return nil }
        return members.last { $0.key == key }?.value
    }

    /// Members with repeated keys merged: the first position is kept and the last value wins, as serde_json's `Value` does.
    private static func uniqueMembers(_ members: [JSONMember]) -> [JSONMember] {
        var result: [JSONMember] = []
        for member in members {
            if let index = result.firstIndex(where: { $0.key == member.key }) {
                result[index] = member
            } else {
                result.append(member)
            }
        }
        return result
    }

    /// Each line is scanned for `#RRGGBB`, and each match is named by the text before it.
    /// Lines split on `\n` and drop one `\r` before each `\n`, as Rust `str::lines` does.
    private static func luaColors(_ source: String) -> [ThemeColor] {
        let pieces = Array(source.utf8).split(separator: 0x0A, omittingEmptySubsequences: false)
        var colors: [ThemeColor] = []
        for (index, piece) in pieces.enumerated() {
            if index == pieces.count - 1 && piece.isEmpty { break }
            var line = Array(piece)
            if index < pieces.count - 1, line.last == 0x0D { line.removeLast() }
            scanLuaLine(line, into: &colors)
        }
        addNeovimPaletteAliases(&colors)
        return colors
    }

    private static func scanLuaLine(_ bytes: [UInt8], into colors: inout [ThemeColor]) {
        guard bytes.count >= 7 else { return }
        for index in 0..<(bytes.count - 6) where bytes[index] == UInt8(ascii: "#") {
            guard let text = String(bytes: bytes[index..<index + 7], encoding: .utf8),
                  let color = ThemeResources.parseColor(text) else { continue }
            let key = luaColorKey(String(decoding: bytes[..<index], as: UTF8.self))
            if !key.isEmpty {
                colors.append(ThemeColor(key: key, color: color))
            }
        }
    }

    /// The assignment name before the color, or the quoted group name when the assignment name is a generic
    /// highlight field such as `fg` or `bg`.
    private static func luaColorKey(_ before: String) -> String {
        let assignmentHead: String
        if let index = before.firstIndex(of: "=") {
            assignmentHead = String(before[..<index])
        } else if let index = before.firstIndex(of: ":") {
            assignmentHead = String(before[..<index])
        } else {
            assignmentHead = before
        }
        let assignmentKey = trailingIdentifier(assignmentHead)
        if !assignmentKey.isEmpty, !["gui", "fg", "bg", "sp"].contains(assignmentKey) {
            return assignmentKey
        }
        let quoted = quotedGroup(before)
        return quoted.isEmpty ? assignmentKey : quoted
    }

    private static func trailingIdentifier(_ source: String) -> String {
        let separators: (Character) -> Bool = { $0.isWhitespace || "=:{},()".contains($0) }
        guard let last = trimmed(source).split(whereSeparator: separators).last else { return "" }
        return String(last).trimmingCharacters(in: quoteCharacters)
    }

    /// Text between the last quote and the quote before it. Empty when there are fewer than two quotes.
    private static func quotedGroup(_ before: String) -> String {
        let scalars = Array(before.unicodeScalars)
        let isQuote: (Unicode.Scalar) -> Bool = { $0 == "\"" || $0 == "'" }
        guard let end = scalars.lastIndex(where: isQuote),
              let start = scalars[..<end].lastIndex(where: isQuote) else { return "" }
        return String(String.UnicodeScalarView(scalars[(start + 1)..<end]))
    }

    /// Neovim palette names such as `bg` and `fg` map onto the app's role names. Each alias uses the last match.
    private static func addNeovimPaletteAliases(_ colors: inout [ThemeColor]) {
        let snapshot = colors
        func find(_ name: String) -> ResourceColor? {
            snapshot.last { asciiLowercased($0.key) == name }?.color
        }
        let roles: [(String, ResourceColor?)] = [
            ("background", find("bg")), ("surface", find("bg_cursor")), ("surfaceRaised", find("bg_visual")),
            ("codeBackground", find("bg_float")), ("selected", find("bg_visual")), ("border", find("bg_visual")),
            ("borderDim", find("bg_cursor")), ("muted", find("comment")), ("textDim", find("ui")),
            ("text", find("fg")), ("accent", find("blue")), ("accentHot", find("cyan")),
            ("accentWarm", find("orange")), ("warning", find("yellow")), ("success", find("green")),
            ("user", find("cyan") ?? find("blue")), ("userSurface", find("bg_visual")), ("error", find("red")),
        ]
        colors += roles.compactMap { entry in entry.1.map { ThemeColor(key: entry.0, color: $0) } }
    }

    private static func expandHome(_ path: String) -> String {
        let home = Optional(FileManager.default.homeDirectoryForCurrentUser.path)
        if path == "~" { return home ?? path }
        if path.hasPrefix("~/"), let home { return join(home, String(path.dropFirst(2))) }
        return path
    }

    /// Path components compare by UTF-8 bytes, as Rust `PathBuf` ordering does.
    private static func componentsPrecede(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.split(separator: "/").map(String.init)
        let right = rhs.split(separator: "/").map(String.init)
        return left.lexicographicallyPrecedes(right) { utf8Precedes($0, $1) }
    }

    private static func isDirectory(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    private static func join(_ base: String, _ name: String) -> String {
        base.hasSuffix("/") ? base + name : base + "/" + name
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let quoteCharacters = CharacterSet(charactersIn: "\"'")
}

/// One built-in theme as `yeet theme list` shows it. Palette colors belong to the UI port, not here.
public struct ThemeCatalogItem: Equatable, Sendable {
    public let id: String
    public let label: String
    public let appearance: String
}

/// Theme names and color parsing, plus `validate_reference` for `set_theme`.
public enum ThemeResources {
    /// Built-in themes in the order of Rust's `UI/theme.rs` `catalog()`.
    public static let catalog: [ThemeCatalogItem] = [
        ThemeCatalogItem(id: "quiet-night", label: "Quiet Night", appearance: "dark"),
        ThemeCatalogItem(id: "yeet", label: "Yeet", appearance: "dark"),
        ThemeCatalogItem(id: "nord", label: "Nord", appearance: "dark"),
        ThemeCatalogItem(id: "catppuccin-mocha", label: "Catppuccin Mocha", appearance: "dark"),
        ThemeCatalogItem(id: "rose-pine", label: "Rosé Pine", appearance: "dark"),
        ThemeCatalogItem(id: "adwaita", label: "Adwaita", appearance: "light"),
        ThemeCatalogItem(id: "solarized-light", label: "Solarized Light", appearance: "light"),
        ThemeCatalogItem(id: "high-contrast", label: "High Contrast", appearance: "dark"),
    ]

    /// The canonical name of a built-in theme, or nil for anything else. Case and surrounding space are ignored.
    public static func builtinID(_ value: String) -> String? {
        switch asciiLowercased(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
        case "quiet-night", "quietnight", "quiet_night": return "quiet-night"
        case "yeet", "ember", "yeet-ember": return "yeet"
        case "nord": return "nord"
        case "catppuccin", "catppuccin-mocha", "mocha": return "catppuccin-mocha"
        case "rose-pine", "rosepine": return "rose-pine"
        case "adwaita": return "adwaita"
        case "solarized-light", "solarized": return "solarized-light"
        case "high-contrast", "highcontrast", "contrast": return "high-contrast"
        default: return nil
        }
    }

    /// `#RRGGBB` or `#RRGGBBAA`, after trimming whitespace and then quotes. Only the first six hex digits are read.
    public static func parseColor(_ value: String) -> ResourceColor? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        let bytes = Array(text.utf8)
        guard bytes.first == UInt8(ascii: "#") else { return nil }
        let hex = bytes.dropFirst()
        guard hex.count == 6 || hex.count == 8 else { return nil }
        let digits = Array(hex.prefix(6))
        guard let red = hexByte(digits[0], digits[1]),
              let green = hexByte(digits[2], digits[3]),
              let blue = hexByte(digits[4], digits[5]) else { return nil }
        return ResourceColor(red: red, green: green, blue: blue)
    }

    /// A built-in name, or a path that loads as a theme. Empty input is refused, as in Rust.
    public static func validateReference(_ value: String) throws {
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ThemeError("Theme name or path cannot be empty")
        }
        if builtinID(value) != nil { return }
        _ = try ThemeFile.load(path: value)
    }

    /// `u8::from_str_radix` on two bytes. A leading `+` is accepted, as Rust accepts it.
    private static func hexByte(_ high: UInt8, _ low: UInt8) -> UInt8? {
        if high == UInt8(ascii: "+") { return hexDigit(low) }
        guard let upper = hexDigit(high), let lower = hexDigit(low) else { return nil }
        return upper * 16 + lower
    }

    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}
