/// The modifier keys held with a key or a mouse event.
public struct KeyModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = KeyModifiers(rawValue: 1)
    public static let alt = KeyModifiers(rawValue: 2)
    public static let ctrl = KeyModifiers(rawValue: 4)
    public static let meta = KeyModifiers(rawValue: 8)

    /// The modifiers of an xterm or kitty modifier parameter, which is one more than the bit mask.
    init(parameter: Int) {
        let mask = max(0, parameter - 1)
        var modifiers = KeyModifiers()
        if mask & 1 != 0 { modifiers.insert(.shift) }
        if mask & 2 != 0 { modifiers.insert(.alt) }
        if mask & 4 != 0 { modifiers.insert(.ctrl) }
        if mask & 8 != 0 { modifiers.insert(.meta) }
        self = modifiers
    }
}

/// Which key was pressed. A control letter arrives as its letter with `.ctrl`, so Ctrl+C is `.char("c")` with `.ctrl`.
public enum KeyCode: Hashable, Sendable {
    case char(Character)
    case enter, tab, backspace, escape
    case up, down, left, right
    case home, end, pageUp, pageDown, insert, delete
    case function(Int)
}

public struct KeyEvent: Hashable, Sendable {
    public var code: KeyCode
    public var modifiers: KeyModifiers

    public init(_ code: KeyCode, _ modifiers: KeyModifiers = []) {
        self.code = code
        self.modifiers = modifiers
    }

    /// The text the key types, when it types any: a character with at most Shift held.
    public var text: String? {
        guard case .char(let character) = code, modifiers.isSubset(of: .shift) else { return nil }
        return String(character)
    }
}

public struct MouseEvent: Hashable, Sendable {
    public enum Button: Hashable, Sendable {
        case left, middle, right, none
        case wheelUp, wheelDown, wheelLeft, wheelRight
    }

    public enum Kind: Hashable, Sendable {
        case press, release, drag, move
    }

    public var button: Button
    public var kind: Kind
    /// Zero-based cell coordinates.
    public var row: Int
    public var column: Int
    public var modifiers: KeyModifiers

    public init(button: Button, kind: Kind, row: Int, column: Int, modifiers: KeyModifiers = []) {
        self.button = button
        self.kind = kind
        self.row = row
        self.column = column
        self.modifiers = modifiers
    }
}

public struct RGB: Hashable, Sendable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8

    public init(_ red: UInt8, _ green: UInt8, _ blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// Relative luminance from 0 to 1, enough to tell a light background from a dark one.
    public var luminance: Double {
        (0.2126 * Double(red) + 0.7152 * Double(green) + 0.0722 * Double(blue)) / 255
    }
}

/// What the terminal reports: keys, pasted text, the mouse, focus, size, and replies to queries.
public enum TerminalEvent: Hashable, Sendable {
    case key(KeyEvent)
    case paste(String)
    case mouse(MouseEvent)
    case focus(Bool)
    case resize(columns: Int, rows: Int)
    /// The reply to an OSC 11 query: the terminal's background colour.
    case background(RGB)
    /// The reply to a kitty keyboard flags query: the terminal speaks the kitty keyboard protocol.
    case keyboardEnhancement(flags: Int)
}
