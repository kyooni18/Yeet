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
            ("Ctrl+C", "copy, stop, close, clear; twice quits"),
            ("Ctrl+D", "detach while a reply runs, else quit"),
            ("Ctrl+Z", "suspend to the shell"),
            ("Esc", "close a dialog, or go back to the session tab"),
        ]),
        group("Composer", [
            ("Enter", "send"),
            ("Esc", "dismiss editor suggestions or search, then focus the transcript"),
            ("Shift+Enter  Alt+Enter  Ctrl+J", "new line"),
            ("Ctrl+A  Ctrl+E", "start and end of the line"),
            ("Alt+←/→  Alt+B/F  Ctrl+←/→", "word back and forward"),
            ("Ctrl+W  Alt+Backspace", "delete the word before"),
            ("Alt+D  Ctrl+Delete", "delete the word after"),
            ("Ctrl+K  Ctrl+U", "delete to the end of the line, clear"),
            ("Ctrl+_  Alt+Z", "undo"),
            ("Alt+Shift+Z  Ctrl+Shift+Z", "redo"),
            ("↑/↓", "move the caret, browse history from empty"),
            ("Ctrl+R", "search history from any draft"),
            ("/  @", "slash commands, mention a workspace file"),
        ]),
        group("Transcript", [
            ("↑ ↓  PgUp PgDn  wheel", "scroll"),
            ("j/k", "select a tool row or scroll if there are none"),
            ("Enter", "open or close the selected tool row, including raw input and output"),
            ("Esc", "clear tool selection and keep your place"),
            ("y", "pick a message to copy: ↑/↓ select, Enter copy, Esc cancel"),
            ("Ctrl+End", "jump to the latest"),
            ("i  Tab", "write a follow-up"),
            ("q", "quit (asks first during a run)"),
        ]),
        group("Tabs", [
            ("Alt+]  Alt+[  Ctrl+PgDn  Ctrl+PgUp", "next and previous tab"),
            ("Alt+}  Alt+{", "move the diff tab"),
            ("Ctrl+W", "close the tab (the composer must be empty)"),
        ]),
        group("Mouse", [
            ("Click", "open a tool row, tab, session, model or list entry; → send, ■ stop"),
            ("Trail", "click a ● beside the transcript for that prompt, drag to scrub"),
            ("Drag  Double  Triple", "select text, a word, a line"),
            ("Right-click", "copy, paste and message actions"),
            ("Shift+drag", "the terminal's own selection"),
        ]),
    ]

    /// The key groups and the slash commands as sections for the help window.
    public static var helpSections: [SectionDialog.Section] {
        groups.map { group in
            SectionDialog.Section(group.title, group.bindings.map { SectionDialog.Row($0.keys, $0.action) })
        } + [SectionDialog.Section("Commands", CommandSuggestions.helpRows.map { SectionDialog.Row($0.usage, $0.description) })]
    }
}
