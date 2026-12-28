import TesseraTerminal

/// Terminals that speak the kitty keyboard protocol report a shortcut as the character the current layout types, so with
/// the Korean input source on, Ctrl+C arrives as Ctrl+ㅊ. Shortcuts are read by where the key is, so these map back.
public enum KeyboardLayout {
    /// The Korean two-set layout (두벌식), the macOS default: each jamo and the Latin letter on the same key.
    private static let hangul: [Character: Character] = [
        "ㅂ": "q", "ㅈ": "w", "ㄷ": "e", "ㄱ": "r", "ㅅ": "t", "ㅛ": "y", "ㅕ": "u", "ㅑ": "i", "ㅐ": "o", "ㅔ": "p",
        "ㅁ": "a", "ㄴ": "s", "ㅇ": "d", "ㄹ": "f", "ㅎ": "g", "ㅗ": "h", "ㅓ": "j", "ㅏ": "k", "ㅣ": "l",
        "ㅋ": "z", "ㅌ": "x", "ㅊ": "c", "ㅍ": "v", "ㅠ": "b", "ㅜ": "n", "ㅡ": "m",
        "ㅃ": "q", "ㅉ": "w", "ㄸ": "e", "ㄲ": "r", "ㅆ": "t", "ㅒ": "o", "ㅖ": "p",
    ]

    /// The key with its Latin letter when Ctrl or Alt is held. Typed text is left alone.
    public static func shortcut(_ key: KeyEvent) -> KeyEvent {
        guard key.modifiers.contains(.ctrl) || key.modifiers.contains(.alt),
              case .char(let character) = key.code, let latin = hangul[character] else { return key }
        return KeyEvent(.char(latin), key.modifiers)
    }

    /// A key read as a command: a jamo stands for the letter on the same key, so `ㅛ` answers `y`. Only for screens with no
    /// text field under the key; typed text keeps its Hangul.
    public static func command(_ key: ScreenKey) -> ScreenKey {
        guard case .character(let character) = key, let latin = hangul[character] else { return key }
        return .character(latin)
    }
}
