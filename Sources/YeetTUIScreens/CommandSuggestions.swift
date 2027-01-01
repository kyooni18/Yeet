/// Slash commands offered by both composers and listed in /help.
public struct CommandSuggestions: Equatable, Sendable {
    private struct Command: Sendable {
        let usage: String
        let description: String
        var name: String { String(usage.prefix { !$0.isWhitespace }) }

        init(_ usage: String, _ description: String) {
            self.usage = usage
            self.description = description
        }
    }

    /// The commands of the running extensions, set once by the host before the screens are shown. A built-in command of
    /// the same name wins.
    @MainActor public static func register(_ added: [(name: String, description: String)]) {
        extensionCommands = added.map { Command("/" + $0.name, $0.description) }
            .filter { command in !builtinCommands.contains { $0.name == command.name } }
    }

    nonisolated(unsafe) private static var extensionCommands: [Command] = []
    private static var commands: [Command] { builtinCommands + extensionCommands }

    private static let builtinCommands = [
        Command("/model [provider/model]", "Choose or set the active model"),
        Command("/new", "Start a new conversation"),
        Command("/sessions", "open the session picker"),
        Command("/settings", "open settings"),
        Command("/memories", "saved memories for this workspace"),
        Command("/login", "sign in, set API keys, sign out"),
        Command("/provider", "custom providers in config.json"),
        Command("/providers", "custom providers in config.json"),
        Command("/permissions", "sandbox preset"),
        Command("/permission [allow|deny]", "answer the waiting permission request"),
        Command("/allow", "allow the waiting permission request once"),
        Command("/deny", "deny the waiting permission request"),
        Command("/tasks", "scheduled agent runs"),
        Command("/keys", "create and revoke Remote access keys"),
        Command("/capabilities", "built-in capabilities and skills for this project"),
        Command("/attach ID", "turn a built-in capability on for this project"),
        Command("/detach ID", "turn a built-in capability off for this project"),
        Command("/reasoning [auto|low|medium|high|xhigh|max]", "reasoning level for the model"),
        Command("/effort [auto|low|medium|high|xhigh|max]", "reasoning level (alias of /reasoning)"),
        Command("/image PATH|clear", "attach an image to the next prompt"),
        Command("/compact", "summarize earlier conversation to free context"),
        Command("/goal [on|off|infinite|toggle|status]", "keep working until a strict judge accepts the result"),
        Command("/context [LENGTH|auto]", "context window for the model"),
        Command("/status", "model, reasoning, context, permission and workspace"),
        Command("/workspace [show|cd|add|remove|reset] PATH", "session working directory and context roots"),
        Command("/cd PATH", "change the session working directory"),
        Command("/files", "changed files"),
        Command("/diff [PATH]", "diff of a file or the workspace"),
        Command("/clear", "dismiss the notice"),
        Command("/help", "this list"),
    ]

    /// Every command as the palette lists it: its name, its usage line, and what it does.
    public static var all: [(name: String, usage: String, description: String)] {
        commands.map { ($0.name, $0.usage, $0.description) }
    }

    /// The first word of `text` when it is shaped like a command (a slash and a name, no further slash, so a path is not one)
    /// that no command answers; nil otherwise. The TUI says so rather than sending a typo to the model.
    public static func unknownCommand(_ text: String) -> String? {
        let first = text.split(maxSplits: 1, whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard first.count > 1, first.hasPrefix("/"),
              first.dropFirst().allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        return commands.contains { $0.name == first } ? nil : first
    }

    /// Each command's usage and what it does, for the help window.
    static var helpRows: [(usage: String, description: String)] { commands.map { ($0.usage, $0.description) } }

    // The first match is highlighted until the user moves the selection.
    private var selected: Int?
    private var dismissed = false

    func isShowing(_ draft: TextBuffer) -> Bool { !matches(draft).isEmpty }

    private func matches(_ draft: TextBuffer) -> [Command] {
        guard !dismissed, draft.text.hasPrefix("/"), !draft.text.contains(where: \.isWhitespace) else { return [] }
        // Commands that start with the typed text come first, then those that hold its letters in order (`/pm` finds
        // `/permissions`).
        var matches = Self.commands.filter { $0.name.hasPrefix(draft.text) }
        let typed = draft.text.dropFirst().lowercased()
        matches += Self.commands.filter { command in
            !command.name.hasPrefix(draft.text) && Self.isSubsequence(typed, of: command.name.dropFirst().lowercased())
        }
        if let exact = matches.firstIndex(where: { $0.name == draft.text }), exact > 0 {
            let command = matches.remove(at: exact)
            matches.insert(command, at: 0)
        }
        return matches
    }

    private static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var remaining = needle[...]
        for character in haystack where remaining.first == character { remaining = remaining.dropFirst() }
        return remaining.isEmpty
    }

    /// Returns true when completion consumed the key. Otherwise the composer edits or submits the draft normally.
    mutating func handle(_ key: ScreenKey, draft: inout TextBuffer) -> Bool {
        let matches = matches(draft)
        if !matches.isEmpty {
            switch key {
            case .up, .down:
                let next = selected.map { $0 + (key == .up ? -1 : 1) } ?? (key == .up ? matches.count - 1 : 0)
                selected = min(max(0, next), matches.count - 1)
                return true
            case .tab, .enter:
                let command = matches[selected ?? 0]
                draft.replace(with: key == .tab && command.usage != command.name ? command.name + " " : command.name)
                selected = nil
                dismissed = key == .tab
                return key == .tab
            case .escape:
                dismissed = true
                selected = nil
                return true
            default: break
            }
        }
        if case .character = key { self = Self() }
        if key == .backspace { self = Self() }
        return false
    }

    func draw(into canvas: inout ScreenCanvas, above row: Int, column: Int, width: Int, draft: TextBuffer) {
        let matches = matches(draft)
        let count = SuggestionPopup.rows(above: row, count: matches.count)
        guard count > 0, width > 0 else { return }
        let active = min(selected ?? 0, matches.count - 1)
        let start = max(0, active - count + 1)
        for (offset, command) in matches[start..<(start + count)].enumerated() {
            let y = row - count - 1 + offset
            let highlighted = start + offset == active
            let style: ScreenLine.Style = highlighted ? .selected : .plain
            canvas.fill(row: y, column: column, width: width, style: style)
            let marker = highlighted ? "▸ " : "  "
            canvas.write(ScreenText.fit(marker + command.usage + "  —  " + command.description, width),
                         row: y, column: column, style: style, maxWidth: width)
        }
        canvas.fill(row: row - 1, column: column, width: width, style: .plain)
        let hint = SuggestionPopup.hint(position: "\(active + 1) of \(matches.count)",
                                        keys: ["↑/↓ browse", "Tab complete", "Enter run", "Esc hide"], width: width)
        canvas.write(hint, row: row - 1, column: column, style: .muted, maxWidth: width)
    }
}

/// The popups above the composer, the slash commands and the `@` files, share their size and their hint line.
enum SuggestionPopup {
    /// Rows for `count` suggestions above the composer at `row`: up to 8, a third of the screen above the composer at least
    /// 4, and always the composer's own rows and the hint row left clear.
    static func rows(above row: Int, count: Int) -> Int {
        min(count, 8, max(4, row / 3), max(0, row - 2))
    }

    /// The hint row: the position in the list first, then as many keys as fit. The last key listed goes first when the row
    /// is narrow, so the keys that run and browse outlast the ones that hide.
    static func hint(position: String, keys: [String], width: Int) -> String {
        for kept in stride(from: keys.count, through: 0, by: -1) {
            let text = ([position] + keys.prefix(kept)).joined(separator: " · ")
            if ScreenText.columns(of: text) <= width { return text }
        }
        return ScreenText.fit(position, width)
    }
}
