import Foundation

/// The escape sequences that reach past the screen: the window title and a desktop notification. Terminals that do not
/// know a sequence ignore it, so these are safe to send everywhere.
public enum TerminalIntegration {
    /// OSC 2: sets the window (and tab) title.
    public static func title(_ text: String) -> String {
        "\u{1B}]2;\(clean(text))\u{1B}\\"
    }

    /// A desktop notification in the form the terminal speaks, followed by BEL so terminals without notifications still
    /// mark the tab or bounce the dock. kitty takes OSC 99; urxvt, foot and the VTE terminals take OSC 777; iTerm2, WezTerm,
    /// Ghostty, Windows Terminal and the rest take OSC 9.
    public static func notification(title: String, body: String,
                                    environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let title = clean(title), body = clean(body)
        let program = (environment["TERM_PROGRAM"] ?? "").lowercased()
        let term = (environment["TERM"] ?? "").lowercased()
        let sequence: String
        if term.contains("kitty") || environment["KITTY_WINDOW_ID"] != nil {
            sequence = "\u{1B}]99;i=yeet:d=0;\(title)\u{1B}\\\u{1B}]99;i=yeet:d=1:p=body;\(body)\u{1B}\\"
        } else if term.hasPrefix("rxvt") || term.hasPrefix("foot") || environment["VTE_VERSION"] != nil {
            sequence = "\u{1B}]777;notify;\(title.replacingOccurrences(of: ";", with: ","));\(body)\u{1B}\\"
        } else {
            sequence = "\u{1B}]9;\(title): \(body)\u{1B}\\"
        }
        return sequence + "\u{07}"
    }

    /// Text with the control characters taken out, so it cannot end the sequence early, and kept to a sane length.
    static func clean(_ text: String) -> String {
        String(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F && !(0x80...0x9F).contains($0.value) }
            .prefix(200).map(Character.init))
    }
}
