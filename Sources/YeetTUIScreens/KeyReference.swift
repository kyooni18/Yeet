/// The keys the TUI reads, grouped as `/help` and F1 show them. The bindings live in the terminal backend and the loop; this
/// table is the one place they are written down for people, so a change to a binding comes here too.
public enum KeyReference {
    public struct Binding: Equatable, Sendable {
        public let keys: String
        public let action: String
    }

    public struct Group: Equatable, Sendable {
        public let title: String
        public let bindings: [Binding]
    }

    private static func group(_ title: String, _ pairs: [(String, String)]) -> Group {
        Group(title: title, bindings: pairs.map { Binding(keys: $0.0, action: $0.1) })
    }

    public static let groups: [Group] = [
        group("General", [
            ("Ctrl+P", "command palette: commands, sessions, models, files"),
            ("F1", "this help"),
            ("Ctrl+N", "new conversation"),
            ("Ctrl+C", "copy the selection, else stop the reply or quit"),
            ("Ctrl+D", "detach while a reply runs, else quit"),
            ("Ctrl+Z", "suspend to the shell"),
            ("Esc", "close a dialog, or go back to the session tab"),
        ]),
        group("Composer", [
            ("Enter", "send"),
            ("Shift+Enter  Alt+Enter  Ctrl+J", "new line"),
            ("Ctrl+A  Ctrl+E", "start and end of the line"),
            ("Alt+←/→  Alt+B/F  Ctrl+←/→", "word back and forward"),
            ("Ctrl+W  Alt+Backspace", "delete the word before"),
            ("Alt+D  Ctrl+Delete", "delete the word after"),
            ("Ctrl+K  Ctrl+U", "delete to the end of the line, clear"),
            ("Ctrl+_  Alt+Z", "undo"),
            ("Alt+Shift+Z  Ctrl+Shift+Z", "redo"),
            ("↑  Ctrl+R", "earlier prompts, search them"),
            ("/  @", "slash commands, mention a workspace file"),
        ]),
        group("Transcript", [
            ("↑ ↓  PgUp PgDn  wheel", "scroll"),
            ("Ctrl+End", "jump to the latest"),
            ("i  Tab", "write a follow-up"),
        ]),
        group("Tabs", [
            ("Alt+]  Alt+[  Ctrl+PgDn  Ctrl+PgUp", "next and previous tab"),
            ("Alt+}  Alt+{", "move the diff tab"),
            ("Ctrl+W", "close the tab (the composer must be empty)"),
        ]),
        group("Mouse", [
            ("Click", "focus the composer, open a tool row, pick a tab or row"),
            ("Drag  Double  Triple", "select text, a word, a line"),
            ("Right-click", "copy, paste and message actions"),
            ("Shift+drag", "the terminal's own selection"),
        ]),
    ]

    /// The help text: the key groups with their keys in one column, then the slash commands.
    public static var helpLines: [String] {
        let width = groups.flatMap(\.bindings).map { ScreenText.columns(of: $0.keys) }.max() ?? 0
        var lines: [String] = []
        for group in groups {
            lines.append(group.title)
            for binding in group.bindings {
                let pad = String(repeating: " ", count: max(0, width - ScreenText.columns(of: binding.keys)))
                lines.append("  \(binding.keys)\(pad)  \(binding.action)")
            }
            lines.append("")
        }
        lines.append("Commands")
        lines += CommandSuggestions.helpLines.map { "  " + $0 }
        return lines
    }
}
