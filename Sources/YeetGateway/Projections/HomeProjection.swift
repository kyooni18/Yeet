import Foundation
import GenericAI

// Port of Yeet/UI/home/ (content.rs, mod.rs, recent.rs, types.rs). Git status and the recent-views history are
// host inputs (`GitSnapshot`, `RecentView`); everything here is pure. `now` is injected for age labels.

/// `ResourceTarget` wire value, `{"type": "session", "value": "id"}` (serde `tag/content`).
public typealias ResourceTarget = JSON

public enum ResourceTargets {
    public static let currentSession: JSON = ["type": "current_session"]
    public static let status: JSON = ["type": "status"]
    public static func session(_ id: String) -> JSON { ["type": "session", "value": .string(id)] }
    public static func files(_ path: String) -> JSON { ["type": "files", "value": .string(path)] }
    public static func file(_ path: String) -> JSON { ["type": "file", "value": .string(path)] }
    public static func diff(_ path: String) -> JSON { ["type": "diff", "value": .string(path)] }
    public static func task(_ id: String) -> JSON { ["type": "task", "value": .string(id)] }
}

/// `harness::resources::ChangeStats`/`GitChange`/`GitSnapshot`: collected by the host (I/O), passed in here.
public struct GitChange: Sendable, Equatable {
    public var path: String
    public var previousPath: String?
    public var status: String
    public var stats: (added: Int, removed: Int)?
    public init(path: String, previousPath: String? = nil, status: String, stats: (added: Int, removed: Int)?) {
        self.path = path; self.previousPath = previousPath; self.status = status; self.stats = stats
    }
    public static func == (a: Self, b: Self) -> Bool {
        a.path == b.path && a.previousPath == b.previousPath && a.status == b.status
            && a.stats?.added == b.stats?.added && a.stats?.removed == b.stats?.removed
    }
}

public struct GitSnapshot: Sendable, Equatable {
    public var workspace: String
    public var root: String
    public var branch: String
    public var changes: [GitChange]
    public var message: String?
    public init(workspace: String = "", root: String = "", branch: String = "", changes: [GitChange] = [], message: String? = nil) {
        self.workspace = workspace; self.root = root; self.branch = branch; self.changes = changes; self.message = message
    }
}

/// One entry of the host's bounded most-recent-first history (`RecentView`).
public struct RecentView: Sendable, Equatable {
    public var target: ResourceTarget
    public var title: String
    public var visitedAt: Date
    public init(target: ResourceTarget, title: String, visitedAt: Date) {
        self.target = target; self.title = title; self.visitedAt = visitedAt
    }
}

/// `RecentViews::visit`: most recent first, deduplicated by target, at most 20.
public func visitRecent(_ entries: inout [RecentView], target: ResourceTarget, title: String, at date: Date = Date()) {
    entries.removeAll { $0.target == target }
    entries.insert(RecentView(target: target, title: title, visitedAt: date), at: 0)
    if entries.count > 20 { entries.removeLast(entries.count - 20) }
}

struct ResourceItem: Equatable {
    var target: ResourceTarget
    var kind: String
    var title: String
    var context = ""
    var age = ""
    var detail = ""
    var changes: JSON = .null

    init(_ target: ResourceTarget, _ kind: String, _ title: String) {
        self.target = target
        self.kind = kind
        self.title = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    var json: JSON {
        ["target": target, "kind": .string(kind), "title": .string(title), "context": .string(context),
         "age": .string(age), "detail": .string(detail), "changes": changes]
    }
}

/// `WorkspaceContent`: the Home inventory.
public struct WorkspaceContent: Equatable {
    var workspace = ""
    var sessions: [ResourceItem] = []
    var recentViews: [ResourceItem] = []
    var tasks: [ResourceItem] = []
    var diffs: [ResourceItem] = []
    var providers: [JSON] = []
    var branch = ""
    var gitMessage: String?

    public init() {}

    var items: [ResourceItem] { sessions + recentViews + tasks + diffs }
    func find(_ target: ResourceTarget) -> ResourceItem? { items.first { $0.target == target } }
    func title(for target: ResourceTarget) -> String? { find(target)?.title }

    /// `WorkspaceContent::collect`.
    public static func collect(state: JSON, recent: [RecentView], git: GitSnapshot, now: Date = Date()) -> WorkspaceContent {
        var content = WorkspaceContent()
        content.workspace = git.workspace
        content.branch = git.branch
        content.gitMessage = git.message
        let currentWorkspace = state["known_workspaces"]?.array?.first { $0["is_current"]?.bool == true }
        let group = currentWorkspace.flatMap { workspace in
            state["workspace_session_groups"]?.array?.first { $0["workspace_id"] == workspace["id"] }
        }
        let sessions = group?["sessions"]?.array ?? state["saved_sessions"]?.array ?? []
        // Stable sort by updated_at descending; unparseable dates (None) sort last like Rust's Option ordering.
        let sorted = sessions.enumerated().sorted { a, b in
            let da = parseRFC3339(a.element["updated_at"]?.string), db = parseRFC3339(b.element["updated_at"]?.string)
            if da != db {
                switch (da, db) {
                case let (x?, y?): return x > y
                case (_?, nil): return true
                default: return false
                }
            }
            return a.offset < b.offset
        }.map(\.element)
        let currentID = state["current_session_id"]?.string
        let streaming = state["is_streaming"]?.bool ?? false
        let activityLabels = ["running": "running", "waiting_for_permission": "permission"]
        var ids = Set<String>()
        for session in sorted {
            let id = session["id"]?.string ?? ""
            guard ids.insert(id).inserted else { continue }
            let rawTitle = (session["title"]?.string ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            var item = ResourceItem(ResourceTargets.session(id), "session", rawTitle.isEmpty ? "Untitled session" : rawTitle)
            item.context = state["session_activity"]?[id]?.string.flatMap { activityLabels[$0] } ?? ""
            if currentID == id && item.context.isEmpty {
                if !isNull(state["pending_shell_permission"]) || !isNull(state["pending_native_app_permission"])
                    || !isNull(state["pending_user_question"]) {
                    item.context = "permission"
                } else if streaming {
                    item.context = "running"
                }
            }
            let updatedAt = session["updated_at"]?.string ?? ""
            item.age = updatedLabel(updatedAt, now: now)
            item.detail = "\(session["message_count"]?.int ?? 0) messages\nModel: \(session["model"]?.string ?? "")\nUpdated: \(updatedAt)\nSession: \(id)"
            content.sessions.append(item)
        }
        if let id = currentID, !content.sessions.contains(where: { $0.target == ResourceTargets.session(id) }) {
            var item = ResourceItem(ResourceTargets.session(id), "session", "Current session")
            item.context = streaming ? "running" : "current"
            item.detail = "Model: \(state["active_model"]?.string ?? "")\nSession: \(id)"
            content.sessions.insert(item, at: 0)
        }
        for view in recent {
            let type = view.target["type"]?.string ?? ""
            let value = view.target["value"]?.string ?? ""
            if type == "session", !content.sessions.contains(where: { $0.target == view.target }), currentID != value { continue }
            let kind = switch type {
            case "file": "file"
            case "diff": "diff"
            case "session", "current_session": "session"
            default: "view"
            }
            var item = ResourceItem(view.target, kind, view.title)
            item.age = elapsedLabel(view.visitedAt, now: now)
            item.context = "visited"
            item.detail = switch type {
            case "file", "diff", "files": value
            case "session": content.sessions.first { $0.target == view.target }?.detail ?? ""
            default: view.title
            }
            content.recentViews.append(item)
        }
        for task in state["agent_tasks"]?.array ?? [] {
            let objective = task["objective"]?.string ?? ""
            var item = ResourceItem(ResourceTargets.task(task["id"]?.string ?? ""), "task", objective)
            item.context = "\(task["role"]?.string ?? "") · \(task["status"]?.string ?? "")"
            item.detail = "\(objective)\n\n\(task["summary"]?.string ?? "No summary yet.")"
            content.tasks.append(item)
        }
        for change in git.changes {
            let full = joinPath(git.root, change.path)
            var item = ResourceItem(ResourceTargets.diff(full), "diff", change.path)
            item.context = change.status
            if let stats = change.stats { item.changes = ["added": .int(stats.added), "removed": .int(stats.removed)] }
            let counts = change.stats.map { "\($0.added) added · \($0.removed) removed" } ?? "Binary file or line counts unavailable"
            item.detail = "\(full)\n\nIndex / working tree: \(change.status)\n\(counts)"
            if let old = change.previousPath { item.detail += "\nRenamed from: \(old)" }
            content.diffs.append(item)
        }
        content.providers = (state["auth_providers"]?.array ?? []).compactMap { provider in
            shellNonNull(provider["usage"])
        }
        return content
    }
}

/// `HomeState`: content plus the selected target.
public struct HomeState: Equatable {
    public internal(set) var content = WorkspaceContent()
    public var selected: ResourceTarget?

    public init() {}

    var selectedItem: ResourceItem? { selected.flatMap(content.find) }

    public mutating func replace(content new: WorkspaceContent) {
        content = new
        if selectedItem == nil { selected = content.items.first?.target }
    }

    public mutating func selectNext(_ delta: Int) {
        var seen = Set<JSON>()
        let targets = content.items.map(\.target).filter { seen.insert($0).inserted }
        let current = targets.firstIndex { $0 == selected } ?? 0
        let next = max(0, min(current + delta, targets.count - 1))
        selected = targets.indices.contains(next) ? targets[next] : nil
    }

    /// `HomeState::project` → `HomeView` JSON.
    public func project(includeSessions: Bool = true) -> JSON {
        let c = content
        var activity: [JSON] = []
        let groups: [(String, [ResourceItem], String)] = [
            ("Sessions", c.sessions, "No saved sessions"), ("Recent views", c.recentViews, "No views opened yet"),
            ("Agent tasks", c.tasks, "No agent tasks"), ("Changed files", c.diffs, "Working tree clean"),
        ]
        for (index, (heading, items, empty)) in groups.enumerated() {
            if index == 0 && !includeSessions { continue }
            activity.append(["type": "heading", "value": .string(heading)])
            activity += items.map { ["type": "item", "value": $0.json] }
            if index == 3, let message = c.gitMessage {
                activity.append(["type": "message", "value": .string(message)])
            } else if items.isEmpty {
                activity.append(["type": "message", "value": .string(empty)])
            }
            if index != 3 { activity.append(["type": "gap"]) }
        }
        var seen = Set<JSON>()
        let recent = (c.recentViews + c.tasks + c.diffs + c.sessions).filter { seen.insert($0.target).inserted }
        let name = (c.workspace as NSString).lastPathComponent
        let workspace = !name.isEmpty && name != "/" ? name : (c.workspace.isEmpty ? "Workspace" : c.workspace)
        let branch = c.branch.isEmpty ? "local" : c.branch
        let status = c.gitMessage != nil ? "Git status unavailable" : (c.diffs.isEmpty ? "working tree clean" : "\(c.diffs.count) changed")
        let inspector = selectedItem
        let openLabel = switch inspector?.kind {
        case "session": "Open session →"
        case "task": "Open agents →"
        case "diff": "Review diff →"
        case "file": "Open file →"
        default: "Open view →"
        }
        return [
            "workspace": .string(c.workspace),
            "overview_label": "Overview",
            "summary": .string("\(workspace)  ·  \(branch)  ·  \(status)"),
            "providers": .array(c.providers.map { provider in
                ["provider": provider["provider"] ?? "", "available": provider["available"] ?? false,
                 "windows": .array((provider["windows"]?.array ?? []).map { ["label": $0["label"] ?? "", "used_percent": $0["usedPercent"] ?? 0] }),
                 "message": provider["message"] ?? .null]
            }),
            "recent": .array(recent.map(\.json)),
            "activity": .array(activity),
            "selected": selected ?? .null,
            "inspector": inspector?.json ?? .null,
            "open_label": .string(openLabel),
            "new_session_label": "+  New session",
            "recent_empty": "No recent objects",
            "inspector_empty": "Select a session, recent view, task or changed file.",
            "usage_empty_label": "Provider usage not reported",
            "usage_label": "Usage details →",
        ]
    }

    /// `HomeState::validate_action`: rejects stale targets. Action JSON is `HomeAction` (`tag/content`).
    public func validate(action: JSON) -> JSON? {
        switch action["type"]?.string {
        case "new_session", "move_selection": return action
        case "open", "select":
            guard let target = action["value"] else { return nil }
            if target["type"]?.string == "status" { return action["type"]?.string == "open" ? action : nil }
            return content.find(target) != nil ? action : nil
        default: return nil
        }
    }
}

private func isNull(_ value: JSON?) -> Bool { value?.isNull ?? true }

private func joinPath(_ root: String, _ path: String) -> String {
    if path.hasPrefix("/") || root.isEmpty { return path }
    return root.hasSuffix("/") ? root + path : root + "/" + path
}

func parseRFC3339(_ text: String?) -> Date? {
    guard let text else { return nil }
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: text) { return date }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return plain.date(from: text)
}

/// `SessionSummary::updated_label_at`.
func updatedLabel(_ updatedAt: String, now: Date) -> String {
    guard let updated = parseRFC3339(updatedAt) else { return "unknown date" }
    let seconds = Int(now.timeIntervalSince(updated).rounded(.towardZero))
    if now < updated || seconds >= 7 * 86_400 {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        // chrono formats in the timestamp's own offset; keep that offset.
        let offset = updatedAt.range(of: #"([+-]\d\d:\d\d|Z)$"#, options: .regularExpression).map { String(updatedAt[$0]) } ?? "Z"
        formatter.timeZone = offset == "Z" ? TimeZone(identifier: "UTC") : TimeZone(iso8601Offset: offset)
        return formatter.string(from: updated)
    }
    if seconds < 60 { return "\(seconds)s" }
    if seconds < 3600 { return "\(seconds / 60)m ago" }
    if seconds < 86_400 { return "\(seconds / 3600)h ago" }
    return "\(seconds / 86_400)d ago"
}

private extension TimeZone {
    init?(iso8601Offset offset: String) {
        let sign = offset.hasPrefix("-") ? -1 : 1
        let parts = offset.dropFirst().split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        self.init(secondsFromGMT: sign * (parts[0] * 3600 + parts[1] * 60))
    }
}

/// `elapsed_label` for recent views.
func elapsedLabel(_ date: Date, now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date).rounded(.towardZero)))
    if seconds < 60 { return "\(seconds)s" }
    if seconds < 3600 { return "\(seconds / 60)m" }
    return "\(seconds / 3600)h"
}
