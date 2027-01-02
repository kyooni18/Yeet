import Foundation
import YeetCore

/// `/keys`: the scoped Remote access keys. `n` creates one, `x` revokes, Esc closes. The dialog writes nothing itself:
/// each action comes back as an `Outcome` for the caller to run.
public struct RemoteKeysDialog: Equatable, Sendable {
    public struct Draft: Equatable, Sendable {
        public var name = ""
        public var permissions: Set<RemotePermission> = [.prompt]
        public var scope: Scope = .current
        public var folder = ""
        public var expiry = 0
        public enum Scope: Int, CaseIterable, Equatable, Sendable { case current, folder, everywhere }
    }

    public enum Outcome: Equatable, Sendable {
        case keep, close
        case create(name: String, permissions: Set<RemotePermission>, workspaces: [String], expiresInDays: Int?)
        case revoke(String)
        case copy(String)
    }

    enum Stage: Equatable, Sendable {
        case browse, form, revoke
        case created(secret: String, owner: String?)
    }

    static let expiries: [(label: String, days: Int?)] = [("never", nil), ("1 day", 1), ("7 days", 7), ("30 days", 30), ("90 days", 90)]
    /// Form rows: name, one per permission, scope, folder, expiry, create.
    static var rowCount: Int { RemotePermission.allCases.count + 5 }

    public private(set) var keys: [RemoteAccessKey]
    public private(set) var selected = 0
    public private(set) var notice: String?
    public let workspace: String
    public let hasOwnerKey: Bool
    private(set) var stage = Stage.browse
    private(set) var draft = Draft()
    private(set) var row = 0

    public init(keys: [RemoteAccessKey], workspace: String, hasOwnerKey: Bool) {
        self.keys = keys
        self.workspace = workspace
        self.hasOwnerKey = hasOwnerKey
    }

    public mutating func reload(_ keys: [RemoteAccessKey], notice: String? = nil) {
        self.keys = keys
        selected = min(selected, max(keys.count - 1, 0))
        self.notice = notice
        if case .created = stage { return }
        stage = .browse
    }

    public mutating func created(_ keys: [RemoteAccessKey], secret: String, owner: String?) {
        self.keys = keys
        selected = max(keys.count - 1, 0)
        notice = nil
        stage = .created(secret: secret, owner: owner)
    }

    public mutating func fail(_ message: String) { notice = message }

    private var folderRow: Int { RemotePermission.allCases.count + 2 }
    private var isTextRow: Bool { row == 0 || (row == folderRow && draft.scope == .folder) }

    private mutating func type(_ text: String) {
        let text = text.filter { !$0.isNewline }
        if row == 0 { draft.name = String((draft.name + text).prefix(64)) } else { draft.folder += text }
    }

    private mutating func erase(all: Bool) {
        if row == 0 {
            draft.name = all ? "" : String(draft.name.dropLast())
        } else {
            draft.folder = all ? "" : String(draft.folder.dropLast())
        }
    }

    private mutating func change(by step: Int) {
        let permissionCount = RemotePermission.allCases.count
        if row >= 1 && row <= permissionCount {
            let permission = RemotePermission.allCases[row - 1]
            if draft.permissions.contains(permission) {
                draft.permissions.remove(permission)
            } else {
                draft.permissions.insert(permission)
                if permission == .admin { draft.scope = .everywhere } // A key that manages keys cannot be limited.
            }
        } else if row == permissionCount + 1 {
            let count = Draft.Scope.allCases.count
            draft.scope = Draft.Scope(rawValue: (draft.scope.rawValue + step + count) % count) ?? .current
            if draft.scope != .everywhere { draft.permissions.remove(.admin) }
        } else if row == permissionCount + 3 {
            draft.expiry = (draft.expiry + step + Self.expiries.count) % Self.expiries.count
        }
    }

    private func submit() -> Outcome {
        let folders: [String] = switch draft.scope {
        case .current: [workspace]
        case .folder: [draft.folder]
        case .everywhere: []
        }
        return .create(name: draft.name, permissions: draft.permissions, workspaces: folders,
                       expiresInDays: Self.expiries[draft.expiry].days)
    }

    public mutating func handle(_ key: ScreenKey) -> Outcome {
        switch stage {
        case .browse:
            switch KeyboardLayout.command(key) {
            case .escape: return .close
            case .up, .wheelUp: selected = max(selected - 1, 0)
            case .down, .wheelDown: selected = min(selected + 1, max(keys.count - 1, 0))
            case .character("n"): draft = Draft(); row = 0; notice = nil; stage = .form
            case .character("x"): if keys.indices.contains(selected) { notice = nil; stage = .revoke }
            default: break
            }
        case .revoke:
            switch KeyboardLayout.command(key) {
            case .character("y"), .enter:
                stage = .browse
                if keys.indices.contains(selected) { return .revoke(keys[selected].id) }
            case .character("n"), .escape: stage = .browse
            default: break
            }
        case .form:
            switch key {
            case .escape: stage = .browse; notice = nil
            case .up: row = max(row - 1, 0)
            case .down: row = min(row + 1, Self.rowCount - 1)
            case .enter:
                if row == Self.rowCount - 1 { return submit() }
                row += 1
            case .backspace: if isTextRow { erase(all: false) }
            case .clearLine: if isTextRow { erase(all: true) }
            case .left: change(by: -1)
            case .right: change(by: 1)
            case .character(" ") where !isTextRow: change(by: 1)
            case .character(let c): if isTextRow { type(String(c)) }
            case .paste(let text): if isTextRow { type(text) }
            default: break
            }
        case .created(let secret, let owner):
            switch KeyboardLayout.command(key) {
            case .character("c"): notice = "Access key copied"; return .copy(secret)
            case .character("o"): if let owner { notice = "Owner key copied"; return .copy(owner) }
            case .escape, .enter: stage = .browse; notice = nil
            default: break
            }
        }
        return .keep
    }

    /// `path` with the home folder shown as `~`. Foundation on Linux has no `abbreviatingWithTildeInPath`.
    static func tilde(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    static func summary(_ key: RemoteAccessKey) -> String {
        let allowed = RemotePermission.allCases.filter(key.granted.contains).map(\.rawValue)
        var text = allowed.isEmpty ? "read only" : allowed.joined(separator: ", ")
        text += " · " + (key.workspaces.isEmpty ? "every workspace" : key.workspaces.map { tilde($0) }.joined(separator: ", "))
        if let expiresAt = key.expiresAt {
            let days = (Int(expiresAt) - Int(RemoteAccessKeyStore.now) + 86_399) / 86_400
            text += key.isExpired() ? " · expired" : " · \(days)d left"
        }
        return text
    }

    public func draw(into canvas: inout ScreenCanvas) {
        let probe = SessionsDialog.Box.modal(width: canvas.width, height: canvas.height, percentX: 90, percentY: 80, minimumWidth: 60)
        let width = max(probe.width - 4, 1)
        var lines: [(String, ScreenLine.Style)] = []
        var focused = 0
        let heading: String
        let actions: [String]
        let close: String
        switch stage {
        case .browse, .revoke:
            heading = " Remote access keys "
            actions = ["n new key", "x revoke"]
            close = "Esc close"
            if hasOwnerKey { lines.append(("Owner key is set (yeet remote --set-key)", .muted)) }
            if keys.isEmpty { lines.append(("No scoped keys. Press n to create one.", .muted)) }
            for (index, key) in keys.enumerated() {
                let isSelected = index == selected
                if isSelected { focused = lines.count }
                lines.append(((isSelected ? "▸ " : "  ") + "\(key.name)  \(key.hint)…", isSelected ? .selected : .plain))
                lines.append(("    " + Self.summary(key), .muted))
            }
            if stage == .revoke, keys.indices.contains(selected) {
                lines = [("Revoke \(keys[selected].name)?", ScreenLine.Style(.accent, bold: true)),
                         ("Its signed-in clients disconnect. y revoke · n keep", .plain)]
                focused = 0
            }
        case .form:
            heading = " New access key "
            actions = ["↑/↓ field", "←/→ or Space change", "Enter next"]
            close = "Esc back"
            func field(_ index: Int, _ text: String) {
                if row == index { focused = lines.count }
                lines.append(((row == index ? "▸ " : "  ") + text, row == index ? .selected : .plain))
            }
            field(0, "Name       " + draft.name + (row == 0 ? "▏" : ""))
            for (offset, permission) in RemotePermission.allCases.enumerated() {
                field(offset + 1, (draft.permissions.contains(permission) ? "[x] " : "[ ] ") + permission.title)
            }
            let count = RemotePermission.allCases.count
            let scope = switch draft.scope {
            case .current: "this workspace"
            case .folder: "another folder"
            case .everywhere: "every workspace"
            }
            field(count + 1, "Workspace  ‹ \(scope) ›")
            let folder = draft.scope == .folder ? draft.folder + (row == count + 2 ? "▏" : "")
                : draft.scope == .current ? Self.tilde(workspace) : "—"
            field(count + 2, "Folder     " + folder)
            field(count + 3, "Expires    ‹ \(Self.expiries[draft.expiry].label) ›")
            field(count + 4, "[ Create key ]")
            lines.append(("Reading is always allowed. Runs follow the workspace sandbox, not the key.", .muted))
        case .created(let secret, let owner):
            heading = " Key created "
            actions = owner == nil ? ["c copy"] : ["c copy", "o copy owner key"]
            close = "Enter done"
            lines.append(("Shown only once. Copy it now.", ScreenLine.Style(.accent, bold: true)))
            for part in ScreenText.wrap(secret, width: width) { lines.append((part, .plain)) }
            if let owner {
                lines.append(("", .plain))
                lines.append(("Owner key (full access, also shown once):", ScreenLine.Style(.accent, bold: true)))
                for part in ScreenText.wrap(owner, width: width) { lines.append((part, .plain)) }
            }
        }
        let message = notice.map { ScreenText.wrap($0, width: width) } ?? []
        let footer = max(message.count, 1)
        let box = SessionsDialog.Box.modal(
            width: canvas.width, height: canvas.height, percentX: 90, percentY: 80,
            rows: lines.count + footer + 2, minimumWidth: 60)
        guard box.width >= 6, box.height >= 6 else { return }
        let top = box.y, bottom = box.y + box.height - 1
        for line in top...bottom { canvas.fill(row: line, column: box.x, width: box.width, style: SessionsDialog.modalSurface) }
        SessionsDialog.drawFrame(into: &canvas, box: box, heading: heading,
                                 hint: SessionsDialog.hint(actions, close: close, width: box.width - 3))
        let footerTop = bottom - footer
        let visible = max(footerTop - top - 1, 1)
        let first = max(0, min(focused - visible + 2, lines.count - visible))
        for (offset, line) in lines.dropFirst(first).prefix(visible).enumerated() {
            let y = top + 1 + offset
            if line.1 == .selected { canvas.fill(row: y, column: box.x + 2, width: width, style: .selected) }
            canvas.write(ScreenText.fit(line.0, width), row: y, column: box.x + 2, style: line.1, maxWidth: width)
        }
        for (offset, line) in message.enumerated() where footerTop + offset < bottom {
            canvas.write(ScreenText.fit(line, width), row: footerTop + offset, column: box.x + 2, style: .bold, maxWidth: width)
        }
    }
}
