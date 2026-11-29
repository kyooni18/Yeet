import GenericAI

// Port of Yeet/UI/diff.rs. Git collection stays in the host; it reports `DiffContent` per open Diff surface.

/// Host-supplied resource inventory for one Diff surface (`DiffContent`).
public struct DiffContent: Sendable, Equatable {
    public var id: UInt64
    public var root: String
    public var files: [String]
    public var selected: String?
    public init(id: UInt64, root: String, files: [String], selected: String?) {
        self.id = id; self.root = root; self.files = files; self.selected = selected
    }
}

/// Shared state for one open Diff surface (`DiffView`).
public struct DiffView: Sendable, Equatable {
    public var id: UInt64
    public var root: String
    public var files: [String]
    public var selected: String?
    public var full: Bool

    public var json: JSON {
        ["id": .uint(id), "root": .string(root), "files": .array(files.map { .string($0) }),
         "selected": .optional(selected), "full": .bool(full)]
    }
}

/// `DiffAction` (serde `tag = "type", content = "value"`).
public enum DiffAction: Sendable, Equatable {
    case selectFile(view: UInt64, target: String)
    case setFull(view: UInt64, full: Bool)

    public var view: UInt64 {
        switch self { case .selectFile(let view, _), .setFull(let view, _): view }
    }

    public init?(json: JSON) {
        let value = json["value"]
        guard let view = value?["view"]?.double.map({ UInt64($0) }) else { return nil }
        switch json["type"]?.string {
        case "select_file": guard let target = value?["target"]?.string else { return nil }; self = .selectFile(view: view, target: target)
        case "set_full": guard let full = value?["full"]?.bool else { return nil }; self = .setFull(view: view, full: full)
        default: return nil
        }
    }

    /// The view after this action, or nil when the action is stale for `current`.
    func applied(to current: DiffView) -> DiffView? {
        guard current.id == view else { return nil }
        var updated = current
        switch self {
        case .selectFile(_, let target):
            guard updated.files.contains(target) else { return nil }
            updated.selected = target
        case .setFull(_, let full): updated.full = full
        }
        return updated
    }
}
