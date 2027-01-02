import Foundation

/// The Authentication dialog `/login` opens, as the Rust TUI's auth popup. It lists the providers with their sign-in state.
/// ↑/↓ move, Enter or `l` signs in, `k` enters an API key, `x` signs out, `r` refreshes, Esc closes. It writes nothing
/// itself: each action comes back as an `Outcome` for the caller to run.
public struct AuthDialog: Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        public let provider: String
        public let authenticated: Bool
        public let method: String
        public init(provider: String, authenticated: Bool, method: String) {
            self.provider = provider
            self.authenticated = authenticated
            self.method = method
        }
    }

    public enum Outcome: Equatable, Sendable {
        case keep, close, refresh
        case login(String)
        case logout(String)
        case setKey(String, String)
    }

    public private(set) var rows: [Row]
    public private(set) var selected = 0
    /// The provider whose API key is being typed, or nil when the list has the keys.
    public private(set) var keyProvider: String?
    public private(set) var keyText = ""
    /// A sign-in in progress: the list refuses actions until it ends.
    public var working = false
    public private(set) var notice: String?

    public init(rows: [Row]) { self.rows = rows }

    public mutating func reload(_ rows: [Row], notice: String? = nil) {
        self.rows = rows
        selected = min(selected, max(rows.count - 1, 0))
        working = false
        self.notice = notice
    }

    public mutating func fail(_ message: String) {
        working = false
        notice = message
    }

    public mutating func handle(_ key: ScreenKey) -> Outcome {
        if let provider = keyProvider {
            switch key {
            case .escape: keyProvider = nil; keyText = ""
            case .enter:
                let key = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { notice = "API key cannot be empty"; return .keep }
                keyProvider = nil; keyText = ""
                return .setKey(provider, key)
            case .backspace: if !keyText.isEmpty { keyText.removeLast() }
            case .clearLine: keyText = ""
            case .character(let c): keyText.append(c)
            case .paste(let text): keyText += text.trimmingCharacters(in: .newlines)
            default: break
            }
            return .keep
        }
        let current = rows.indices.contains(selected) ? rows[selected].provider : nil
        // No API-key field is open: a jamo reads as the letter on its key (`ㅏ` is `k`, the API key action). While
        // the field is open (above) the same jamo is typed into it.
        switch KeyboardLayout.command(key) {
        case .escape: return .close
        case .up, .wheelUp: selected = max(selected - 1, 0)
        case .down, .wheelDown: selected = min(selected + 1, max(rows.count - 1, 0))
        case .character("r"): return working ? .keep : .refresh
        case .enter, .character("l"):
            if !working, let current { working = true; notice = "Signing in to \(current)…"; return .login(current) }
        case .character("x"):
            if !working, let current { return .logout(current) }
        case .character("k"):
            if !working, let current { keyProvider = current; keyText = ""; notice = nil }
        default: break
        }
        return .keep
    }

    /// The screen cells of the provider row under the pointer.
    private func hit(row: Int, column: Int, width: Int, height: Int) -> (index: Int, columns: Range<Int>)? {
        guard keyProvider == nil, !rows.isEmpty else { return nil }
        let widthBox = SessionsDialog.Box.modal(
            width: width, height: height, percentX: 90, percentY: 80, minimumWidth: 60)
        let contentWidth = max(widthBox.width - 4, 1)
        let message = notice.map { ScreenText.wrap($0, width: contentWidth) } ?? []
        let footerRows = max(message.count, 1)
        let box = SessionsDialog.Box.modal(
            width: width, height: height, percentX: 90, percentY: 80,
            rows: max(rows.count, 1) + footerRows + 2, minimumWidth: 60)
        guard box.width >= 6, box.height >= 6 else { return nil }
        let x = box.x + 2
        guard column >= x, column < x + contentWidth else { return nil }
        let top = box.y
        let footerTop = box.y + box.height - 1 - footerRows
        let visible = max(footerTop - top - 1, 1)
        let first = max(0, selected - visible + 1)
        let index = first + row - (top + 1)
        guard row > top, row < footerTop, index >= 0, index < rows.count, index - first < visible else { return nil }
        return (index, x..<(x + contentWidth))
    }

    /// A click on a listed provider selects it.
    public mutating func click(row: Int, column: Int, width: Int, height: Int) -> Bool {
        guard let hit = hit(row: row, column: column, width: width, height: height) else { return false }
        selected = hit.index
        return true
    }

    /// The cells of the provider row under the pointer.
    public func hoverColumns(row: Int, column: Int, width: Int, height: Int) -> Range<Int>? {
        hit(row: row, column: column, width: width, height: height)?.columns
    }

    public func draw(into canvas: inout ScreenCanvas) {
        let widthBox = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 90, percentY: 80, minimumWidth: 60)
        let width = max(widthBox.width - 4, 1)
        let hint: String
        if keyProvider != nil {
            hint = SessionsDialog.hint(["Enter save"], close: "Esc cancel", width: widthBox.width - 3)
        } else if working {
            hint = SessionsDialog.hint(["signing in…"], close: "Esc close", width: widthBox.width - 3)
        } else {
            let actions = ["Enter/l sign in", "k API key", "x sign out", "r refresh"]
            let keys = actions + ["Esc close"]
            let full = " ↑/↓ navigate · " + keys.joined(separator: " · ") + " "
            let primary = " " + keys.joined(separator: " · ") + " "
            let compact = " " + keys.joined(separator: "·")
            let hintWidth = widthBox.width - 3
            if ScreenText.columns(of: full) <= hintWidth {
                hint = full
            } else if ScreenText.columns(of: primary) <= hintWidth {
                hint = primary
            } else if ScreenText.columns(of: compact) <= hintWidth {
                hint = compact
            } else {
                hint = SessionsDialog.hint(actions, close: "Esc close", width: hintWidth)
            }
        }
        let message = notice.map { ScreenText.wrap($0, width: width) } ?? []
        let footerRows = max(message.count, 1)
        let bodyRows = keyProvider != nil ? 4 : max(rows.count, 1)
        let box = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 90, percentY: 80,
            rows: bodyRows + footerRows + 2, minimumWidth: 60)
        guard box.width >= 6, box.height >= 6 else { return }
        let top = box.y, bottom = box.y + box.height - 1
        for row in top...bottom { canvas.fill(row: row, column: box.x, width: box.width, style: SessionsDialog.modalSurface) }
        let footerTop = bottom - footerRows
        let visible = max(footerTop - top - 1, 1)
        let position = keyProvider == nil && rows.count > visible ? "\(selected + 1) of \(rows.count) " : ""
        SessionsDialog.drawFrame(into: &canvas, box: box, heading: " Authentication \(position)", hint: hint)
        let x = box.x + 2
        func write(_ text: String, _ row: Int, _ style: ScreenLine.Style) {
            guard row > top, row < bottom else { return }
            canvas.write(ScreenText.fit(text, width), row: row, column: x, style: style, maxWidth: width)
        }
        if let provider = keyProvider {
            write("API key · \(provider)", top + 1, ScreenLine.Style(.accent, bold: true))
            write("Paste or type the provider API key.", top + 2, .muted)
            write("> " + String(repeating: "•", count: keyText.count), top + 4, .plain)
        } else if rows.isEmpty {
            write("No providers are available.", top + 1, .muted)
        } else {
            // Narrow boxes trim the columns so the sign-in method still shows.
            let narrow = width < 60
            let nameWidth = narrow ? 14 : 18
            let first = max(0, selected - visible + 1)
            for (index, item) in rows.enumerated() where index >= first && index - first < visible {
                let row = top + 1 + index - first
                let isSelected = index == selected
                if isSelected { canvas.fill(row: row, column: x, width: width, style: .selected) }
                let selection = isSelected ? "▸ " : "  "
                let statusMarker = item.authenticated ? "●" : "○"
                let status = item.authenticated ? "authenticated" : narrow ? "signed out" : "not authenticated"
                let name = ScreenText.fit(item.provider, nameWidth)
                let line = selection + "\(statusMarker) " + name
                    + String(repeating: " ", count: max(nameWidth + 1 - ScreenText.columns(of: name), 1))
                    + status.padding(toLength: narrow ? 15 : 19, withPad: " ", startingAt: 0) + item.method
                write(line, row, isSelected ? .selected : .plain)
            }
        }
        for (offset, line) in message.enumerated() { write(line, footerTop + offset, .bold) }
    }
}
