import Foundation

/// Turns the bytes a terminal sends into events. It reads UTF-8 text, legacy control bytes, CSI and SS3 key sequences with
/// xterm modifiers, the kitty keyboard protocol (`CSI … u`), SGR mouse reports, bracketed paste, focus reports, and OSC
/// replies. A sequence split across reads is held until the rest arrives. When nothing more arrives in time, `flush()`
/// settles what is held: a lone Esc is the Esc key, and Esc before a character is Alt with that character.
public struct TerminalInputParser: Sendable {
    private var buffer: [UInt8] = []
    /// The text of a bracketed paste while it arrives, until `CSI 201 ~`.
    private var paste: [UInt8]?

    public init() {}

    /// Whether bytes are held for a sequence that has not ended. The reader calls `flush()` when none follow soon.
    public var hasPending: Bool { !buffer.isEmpty }

    private static let esc: UInt8 = 0x1B
    private static let pasteEnd: [UInt8] = Array("\u{1B}[201~".utf8)

    public mutating func feed<S: Sequence>(_ bytes: S) -> [TerminalEvent] where S.Element == UInt8 {
        buffer.append(contentsOf: bytes)
        return drain(final: false)
    }

    /// Settles held bytes as if no more will follow.
    public mutating func flush() -> [TerminalEvent] {
        drain(final: true)
    }

    private enum Step {
        /// The event read, if any, and the bytes it took.
        case event(TerminalEvent?, Int)
        /// The sequence has not ended yet.
        case incomplete
    }

    private mutating func drain(final: Bool) -> [TerminalEvent] {
        var events: [TerminalEvent] = []
        var index = 0
        while index < buffer.count {
            if paste != nil {
                if let end = Self.find(Self.pasteEnd, in: buffer, from: index) {
                    paste?.append(contentsOf: buffer[index..<end])
                    events.append(.paste(Self.pasteText(paste ?? [])))
                    paste = nil
                    index = end + Self.pasteEnd.count
                    continue
                }
                // Keep a tail that may be the start of the end marker; the rest is pasted text.
                let keep = Self.partialSuffix(of: buffer[index...], matching: Self.pasteEnd)
                paste?.append(contentsOf: buffer[index..<(buffer.count - keep)])
                index = buffer.count - keep
                if final && keep > 0 {
                    paste?.append(contentsOf: buffer[index...])
                    index = buffer.count
                }
                break
            }
            switch step(at: index, final: final) {
            case .event(let event, let length):
                if let event { events.append(event) }
                index += length
            case .incomplete:
                buffer.removeFirst(index)
                return events
            }
        }
        buffer.removeFirst(min(index, buffer.count))
        return events
    }

    private mutating func step(at index: Int, final: Bool) -> Step {
        let byte = buffer[index]
        if byte == Self.esc {
            return escape(at: index, final: final)
        }
        if byte < 0x20 || byte == 0x7F {
            return .event(.key(Self.control(byte)), 1)
        }
        return text(at: index, final: final, modifiers: [])
    }

    /// A legacy control byte: Enter, Tab, Backspace, or Ctrl with a letter or symbol.
    private static func control(_ byte: UInt8) -> KeyEvent {
        switch byte {
        case 0x0D: return KeyEvent(.enter)
        case 0x09: return KeyEvent(.tab)
        case 0x7F: return KeyEvent(.backspace)
        case 0x08: return KeyEvent(.backspace, .ctrl)
        case 0x00: return KeyEvent(.char(" "), .ctrl)
        case 0x1B: return KeyEvent(.escape)
        case 0x01...0x1A: return KeyEvent(.char(Character(Unicode.Scalar(byte + 0x60))), .ctrl)
        default: return KeyEvent(.char(Character(Unicode.Scalar(byte + 0x40))), .ctrl) // 0x1C…0x1F: \ ] ^ _
        }
    }

    /// One UTF-8 character as a key.
    private func text(at index: Int, final: Bool, modifiers: KeyModifiers) -> Step {
        let lead = buffer[index]
        let length = lead < 0x80 ? 1 : lead >> 5 == 0b110 ? 2 : lead >> 4 == 0b1110 ? 3 : lead >> 3 == 0b11110 ? 4 : 1
        guard index + length <= buffer.count else {
            return final ? .event(nil, buffer.count - index) : .incomplete
        }
        let string = String(decoding: buffer[index..<(index + length)], as: UTF8.self)
        guard let character = string.first, character != "\u{FFFD}" || length == 3 else {
            return .event(nil, 1)
        }
        return .event(.key(KeyEvent(.char(character), modifiers)), length)
    }

    private mutating func escape(at index: Int, final: Bool) -> Step {
        guard index + 1 < buffer.count else {
            return final ? .event(.key(KeyEvent(.escape)), 1) : .incomplete
        }
        let next = buffer[index + 1]
        switch next {
        case UInt8(ascii: "["):
            if let step = csi(at: index) { return step }
            // `Esc [` with nothing after it in time is Alt+[.
            return final ? .event(.key(KeyEvent(.char("["), .alt)), 2) : .incomplete
        case UInt8(ascii: "O"):
            guard index + 2 < buffer.count else {
                return final ? .event(.key(KeyEvent(.char("O"), [.alt, .shift])), 2) : .incomplete
            }
            return .event(Self.ss3(buffer[index + 2]).map { .key($0) }, 3)
        case UInt8(ascii: "]"):
            return osc(at: index, final: final)
        case Self.esc:
            // Esc Esc: the first is the Esc key.
            return .event(.key(KeyEvent(.escape)), 1)
        default:
            if next < 0x20 || next == 0x7F {
                var key = Self.control(next)
                key.modifiers.insert(.alt)
                return .event(.key(key), 2)
            }
            switch text(at: index + 1, final: final, modifiers: .alt) {
            case .event(let event, let length): return .event(event, length + 1)
            case .incomplete: return .incomplete
            }
        }
    }

    private static func ss3(_ final: UInt8) -> KeyEvent? {
        switch final {
        case UInt8(ascii: "A"): return KeyEvent(.up)
        case UInt8(ascii: "B"): return KeyEvent(.down)
        case UInt8(ascii: "C"): return KeyEvent(.right)
        case UInt8(ascii: "D"): return KeyEvent(.left)
        case UInt8(ascii: "H"): return KeyEvent(.home)
        case UInt8(ascii: "F"): return KeyEvent(.end)
        case UInt8(ascii: "M"): return KeyEvent(.enter)
        case UInt8(ascii: "P"): return KeyEvent(.function(1))
        case UInt8(ascii: "Q"): return KeyEvent(.function(2))
        case UInt8(ascii: "R"): return KeyEvent(.function(3))
        case UInt8(ascii: "S"): return KeyEvent(.function(4))
        default: return nil
        }
    }

    /// A CSI sequence from `index` (the Esc), or nil when it has not ended. Parameters are `;`-separated numbers, each with
    /// `:`-separated sub-parameters; a leading `<`, `?`, `>` or `=` is a private marker.
    private mutating func csi(at index: Int) -> Step? {
        var cursor = index + 2
        var marker: UInt8?
        if cursor < buffer.count, (0x3C...0x3F).contains(buffer[cursor]) {
            marker = buffer[cursor]
            cursor += 1
        }
        let paramsStart = cursor
        while cursor < buffer.count, (0x20...0x3F).contains(buffer[cursor]) {
            cursor += 1
        }
        guard cursor < buffer.count else { return nil }
        let final = buffer[cursor]
        let length = cursor + 1 - index
        guard (0x40...0x7E).contains(final) else {
            // Not a CSI sequence after all: drop the Esc [ and read on.
            return .event(nil, 2)
        }
        let raw = String(decoding: buffer[paramsStart..<cursor], as: UTF8.self)
        let params: [[Int?]] = raw.split(separator: ";", omittingEmptySubsequences: false).map { field in
            field.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        }
        func param(_ position: Int, _ sub: Int = 0, default fallback: Int) -> Int {
            guard position < params.count, sub < params[position].count else { return fallback }
            return params[position][sub] ?? fallback
        }
        let modifiers = KeyModifiers(parameter: param(1, default: 1))

        switch (marker, final) {
        case (UInt8(ascii: "<"), UInt8(ascii: "M")), (UInt8(ascii: "<"), UInt8(ascii: "m")):
            return .event(Self.mouse(params, released: final == UInt8(ascii: "m")).map { .mouse($0) }, length)
        case (UInt8(ascii: "?"), UInt8(ascii: "u")):
            return .event(.keyboardEnhancement(flags: param(0, default: 0)), length)
        case (.some, _):
            // Other private replies (device attributes and the like) are read and dropped.
            return .event(nil, length)
        default:
            break
        }

        let key: KeyEvent?
        switch final {
        case UInt8(ascii: "A"): key = KeyEvent(.up, modifiers)
        case UInt8(ascii: "B"): key = KeyEvent(.down, modifiers)
        case UInt8(ascii: "C"): key = KeyEvent(.right, modifiers)
        case UInt8(ascii: "D"): key = KeyEvent(.left, modifiers)
        case UInt8(ascii: "H"): key = KeyEvent(.home, modifiers)
        case UInt8(ascii: "F"): key = KeyEvent(.end, modifiers)
        case UInt8(ascii: "P"): key = KeyEvent(.function(1), modifiers)
        case UInt8(ascii: "Q"): key = KeyEvent(.function(2), modifiers)
        case UInt8(ascii: "S"): key = KeyEvent(.function(4), modifiers)
        case UInt8(ascii: "Z"): key = KeyEvent(.tab, modifiers.union(.shift))
        case UInt8(ascii: "I"): return .event(.focus(true), length)
        case UInt8(ascii: "O"): return .event(.focus(false), length)
        case UInt8(ascii: "~"):
            let number = param(0, default: 0)
            if number == 200 {
                paste = []
                return .event(nil, length)
            }
            if number == 27 {
                // xterm modifyOtherKeys: CSI 27 ; modifiers ; code ~
                key = Self.codepointKey(param(2, default: 0), modifiers)
            } else {
                key = Self.tilde(number).map { KeyEvent($0, modifiers) }
            }
        case UInt8(ascii: "u"):
            // kitty: CSI code[:shifted[:base]] ; modifiers[:event] ; text u. Releases (event 3) are not keys.
            if param(1, 1, default: 1) == 3 { return .event(nil, length) }
            key = Self.codepointKey(param(0, default: 0), modifiers)
        default:
            key = nil
        }
        return .event(key.map { .key($0) }, length)
    }

    private static func tilde(_ number: Int) -> KeyCode? {
        switch number {
        case 1, 7: return .home
        case 4, 8: return .end
        case 2: return .insert
        case 3: return .delete
        case 5: return .pageUp
        case 6: return .pageDown
        case 11...15: return .function(number - 10)
        case 17...21: return .function(number - 11)
        case 23...26: return .function(number - 12)
        default: return nil
        }
    }

    /// A key reported by its Unicode code point, as kitty and modifyOtherKeys report it.
    private static func codepointKey(_ codepoint: Int, _ modifiers: KeyModifiers) -> KeyEvent? {
        switch codepoint {
        case 13: return KeyEvent(.enter, modifiers)
        case 9: return KeyEvent(.tab, modifiers)
        case 127, 8: return KeyEvent(.backspace, modifiers)
        case 27: return KeyEvent(.escape, modifiers)
        // kitty's private-use codes for keys that also have legacy forms.
        case 57399...57408: return KeyEvent(.char(Character(String(codepoint - 57399))), modifiers) // keypad digits
        case 57414: return KeyEvent(.enter, modifiers) // keypad Enter
        case 57441...57454: return nil // lone modifier keys
        default:
            guard codepoint >= 32, let scalar = Unicode.Scalar(UInt32(codepoint)) else { return nil }
            return KeyEvent(.char(Character(scalar)), modifiers)
        }
    }

    private static func mouse(_ params: [[Int?]], released: Bool) -> MouseEvent? {
        guard params.count >= 3 else { return nil }
        let code = (params[0].first ?? 0) ?? 0
        let column = ((params[1].first ?? 1) ?? 1) - 1
        let row = ((params[2].first ?? 1) ?? 1) - 1
        var modifiers = KeyModifiers()
        if code & 4 != 0 { modifiers.insert(.shift) }
        if code & 8 != 0 { modifiers.insert(.alt) }
        if code & 16 != 0 { modifiers.insert(.ctrl) }
        let motion = code & 32 != 0
        let button: MouseEvent.Button
        if code & 64 != 0 {
            button = [.wheelUp, .wheelDown, .wheelLeft, .wheelRight][code & 3]
        } else {
            button = [.left, .middle, .right, .none][code & 3]
        }
        let kind: MouseEvent.Kind = released ? .release : motion ? (button == .none ? .move : .drag) : .press
        return MouseEvent(button: button, kind: kind, row: row, column: column, modifiers: modifiers)
    }

    /// An OSC reply, ended by BEL or ST. Only the OSC 11 background colour is read.
    private func osc(at index: Int, final: Bool) -> Step {
        var cursor = index + 2
        while cursor < buffer.count {
            if buffer[cursor] == 0x07 {
                return .event(Self.oscEvent(buffer[(index + 2)..<cursor]), cursor + 1 - index)
            }
            if buffer[cursor] == Self.esc, cursor + 1 < buffer.count, buffer[cursor + 1] == UInt8(ascii: "\\") {
                return .event(Self.oscEvent(buffer[(index + 2)..<cursor]), cursor + 2 - index)
            }
            cursor += 1
        }
        return final ? .event(.key(KeyEvent(.char("]"), .alt)), 2) : .incomplete
    }

    private static func oscEvent(_ body: ArraySlice<UInt8>) -> TerminalEvent? {
        let text = String(decoding: body, as: UTF8.self)
        guard text.hasPrefix("11;rgb:") else { return nil }
        let channels = text.dropFirst(7).split(separator: "/").compactMap { field -> UInt8? in
            guard let value = UInt32(field, radix: 16), !field.isEmpty else { return nil }
            // Each channel has 1 to 4 hex digits; scale it to 8 bits.
            let maximum = (UInt32(1) << (4 * UInt32(field.count))) - 1
            return UInt8((value * 255 + maximum / 2) / maximum)
        }
        guard channels.count == 3 else { return nil }
        return .background(RGB(channels[0], channels[1], channels[2]))
    }

    private static func pasteText(_ bytes: [UInt8]) -> String {
        // Terminals send line ends in a paste as CR; the text uses LF.
        String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    private static func find(_ needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
        guard needle.count <= haystack.count - start else { return nil }
        var index = start
        while index + needle.count <= haystack.count {
            if haystack[index] == needle[0], haystack[index..<(index + needle.count)].elementsEqual(needle) { return index }
            index += 1
        }
        return nil
    }

    /// How many bytes at the end of `bytes` are a proper prefix of `marker`.
    private static func partialSuffix(of bytes: ArraySlice<UInt8>, matching marker: [UInt8]) -> Int {
        for length in stride(from: min(marker.count - 1, bytes.count), through: 1, by: -1)
        where bytes.suffix(length).elementsEqual(marker.prefix(length)) {
            return length
        }
        return 0
    }
}
