import Foundation
import GenericAI

// Port of Yeet UI/composer/types.rs. Values serialize to the exact serde shapes the Web and Native clients render
// (frontend/shared/remote/protocol.ts: ComposerView, ComposerAction, EditorSnapshot, ComposerUiEffect).

/// ASCII-only lowercasing, as Rust `to_ascii_lowercase`.
func gatewayASCIILowercased(_ value: String) -> String {
    String(String.UnicodeScalarView(value.unicodeScalars.map { scalar in
        (65...90).contains(scalar.value) ? Unicode.Scalar(scalar.value + 32)! : scalar
    }))
}

public struct ComposerContext: Sendable, Equatable {
    public var workspace: String
    public var sessionID: String?
    public var unsavedGeneration: UInt64

    public init(workspace: String = "", sessionID: String? = nil, unsavedGeneration: UInt64 = 0) {
        self.workspace = workspace
        self.sessionID = sessionID
        self.unsavedGeneration = unsavedGeneration
    }

    init(json: JSON?) {
        workspace = json?["workspace"]?.string ?? ""
        sessionID = json?["session_id"]?.string
        unsavedGeneration = json?["unsaved_generation"]?.double.map { UInt64(max(0, $0)) } ?? 0
    }

    var json: JSON {
        ["workspace": .string(workspace), "session_id": .optional(sessionID), "unsaved_generation": .uint(unsavedGeneration)]
    }
}

public enum ComposerMode: Sendable, Equatable {
    case draft
    case editLast(hasAttachments: Bool)

    init(json: JSON?) {
        if json?["type"]?.string == "edit_last" {
            self = .editLast(hasAttachments: json?["has_attachments"]?.bool ?? false)
        } else {
            self = .draft
        }
    }

    var json: JSON {
        switch self {
        case .draft: return ["type": "draft"]
        case .editLast(let has): return ["type": "edit_last", "has_attachments": .bool(has)]
        }
    }

    var isEditing: Bool { if case .editLast = self { return true }; return false }
}

public struct ComposerAttachment: Sendable, Equatable {
    /// Native stable identity; upload/preview resources never enter UI.
    public var id: String
    public var name: String
    public var attachmentID: String?
    public var ready: Bool
    public var error: String?

    public init(id: String, name: String, attachmentID: String? = nil, ready: Bool = false, error: String? = nil) {
        self.id = id
        self.name = name
        self.attachmentID = attachmentID
        self.ready = ready
        self.error = error
    }

    init(json: JSON) {
        id = json["id"]?.string ?? ""
        name = json["name"]?.string ?? ""
        attachmentID = json["attachment_id"]?.string
        ready = json["ready"]?.bool ?? false
        error = json["error"]?.string
    }

    var json: JSON {
        ["id": .string(id), "name": .string(name), "attachment_id": .optional(attachmentID), "ready": .bool(ready),
         "error": .optional(error)]
    }
}

public struct EditorSnapshot: Sendable, Equatable {
    public var context: ComposerContext
    public var text: String
    public var revision: UInt64
    public var mode: ComposerMode
    public var attachments: [ComposerAttachment]

    public init(context: ComposerContext = ComposerContext(), text: String = "", revision: UInt64 = 0,
                mode: ComposerMode = .draft, attachments: [ComposerAttachment] = []) {
        self.context = context
        self.text = text
        self.revision = revision
        self.mode = mode
        self.attachments = attachments
    }

    public init(json: JSON?) {
        context = ComposerContext(json: json?["context"])
        text = json?["text"]?.string ?? ""
        revision = json?["revision"]?.double.map { UInt64(max(0, $0)) } ?? 0
        mode = ComposerMode(json: json?["mode"])
        attachments = (json?["attachments"]?.array ?? []).map(ComposerAttachment.init(json:))
    }

    public var json: JSON {
        ["context": context.json, "text": .string(text), "revision": .uint(revision), "mode": mode.json,
         "attachments": .array(attachments.map(\.json))]
    }
}

public enum ComposerDestination: String, Sendable, CaseIterable {
    case models, sessions, settings, memories, tasks, reasoning, goal, agents, files, views, capabilities, permissions,
         status, auth, providers, debate, help
}

public struct ComposerEnvironment: Sendable, Equatable {
    public var context: ComposerContext
    public var available: Bool
    public var supportedDestinations: [ComposerDestination]
    /// Inspection shortcuts may remain usable during execution when supported.
    public var allowCommandsWhileStreaming: Bool
    /// Permission shortcuts can capture editor input without platform types.
    public var freezeEditorForPermissions: Bool

    public init(context: ComposerContext = ComposerContext(), available: Bool = true,
                supportedDestinations: [ComposerDestination] = [], allowCommandsWhileStreaming: Bool = false,
                freezeEditorForPermissions: Bool = false) {
        self.context = context
        self.available = available
        self.supportedDestinations = supportedDestinations
        self.allowCommandsWhileStreaming = allowCommandsWhileStreaming
        self.freezeEditorForPermissions = freezeEditorForPermissions
    }

    /// The Remote host configuration (Rust `configure_composer_host` in src/remote/ui_host.rs).
    public static func remoteHost(workspace: String, state: JSON) -> ComposerEnvironment {
        ComposerEnvironment(
            context: ComposerContext(workspace: workspace, sessionID: state["current_session_id"]?.string),
            available: true,
            supportedDestinations: [.models, .sessions, .settings, .permissions, .auth, .providers, .capabilities])
    }
}

public enum PermissionKind: String, Sendable {
    case shell
    case nativeApp = "native_app"
}

public struct PermissionTarget: Sendable, Equatable {
    public var kind: PermissionKind
    public var id: String

    public init(kind: PermissionKind, id: String) {
        self.kind = kind
        self.id = id
    }

    var json: JSON { ["kind": .string(kind.rawValue), "id": .string(id)] }
}

/// Port of Rust `ComposerAction` (serde `{"type": ..., "value": ...}`).
public enum ComposerAction: Sendable, Equatable {
    case updateEditor(EditorSnapshot)
    case submit(EditorSnapshot)
    case selectSuggestion(editor: EditorSnapshot, command: String)
    case cancelEdit(EditorSnapshot)
    case interrupt
    case newSession
    /// With `allow`, `session` keeps the approval for the rest of the session.
    case respondPermission(target: PermissionTarget, allow: Bool, session: Bool)
    /// Answers the displayed agent question; nil dismisses it.
    case answerQuestion(id: String, answer: String?)

    public init?(json: JSON) {
        let value = json["value"]
        switch json["type"]?.string {
        case "update_editor": self = .updateEditor(EditorSnapshot(json: value))
        case "submit": self = .submit(EditorSnapshot(json: value))
        case "select_suggestion":
            guard let command = value?["command"]?.string else { return nil }
            self = .selectSuggestion(editor: EditorSnapshot(json: value?["editor"]), command: command)
        case "cancel_edit": self = .cancelEdit(EditorSnapshot(json: value))
        case "interrupt": self = .interrupt
        case "new_session": self = .newSession
        case "respond_permission":
            guard let target = value?["target"], let kind = target["kind"]?.string.flatMap(PermissionKind.init),
                  let id = target["id"]?.string, let allow = value?["allow"]?.bool else { return nil }
            self = .respondPermission(target: PermissionTarget(kind: kind, id: id), allow: allow,
                                      session: value?["session"]?.bool ?? false)
        case "answer_question":
            guard let id = value?["id"]?.string else { return nil }
            self = .answerQuestion(id: id, answer: value?["answer"]?.string)
        default: return nil
        }
    }

    public var json: JSON {
        switch self {
        case .updateEditor(let e): return ["type": "update_editor", "value": e.json]
        case .submit(let e): return ["type": "submit", "value": e.json]
        case .selectSuggestion(let e, let command):
            return ["type": "select_suggestion", "value": ["editor": e.json, "command": .string(command)]]
        case .cancelEdit(let e): return ["type": "cancel_edit", "value": e.json]
        case .interrupt: return ["type": "interrupt"]
        case .newSession: return ["type": "new_session"]
        case .respondPermission(let target, let allow, let session):
            return ["type": "respond_permission",
                    "value": ["target": target.json, "allow": .bool(allow), "session": .bool(session)]]
        case .answerQuestion(let id, let answer):
            return ["type": "answer_question", "value": ["id": .string(id), "answer": .optional(answer)]]
        }
    }
}

public struct ComposerSuggestion: Sendable, Equatable {
    public var command: String
    public var description: String
    public var arguments: String?
    public var destination: ComposerDestination?

    var json: JSON {
        ["command": .string(command), "description": .string(description), "arguments": .optional(arguments),
         "destination": .optional(destination?.rawValue)]
    }
}

/// Port of Rust `ComposerEffect`: `command` is the FrontendCommand JSON the host must deliver to the backend before
/// committing; `ui` is the `ComposerUiEffect` for the client.
public struct ComposerEffect: Sendable, Equatable {
    public var command: JSON?
    /// Clear only when native context/revision/text/mode/attachments still match.
    public var acceptedEditor: EditorSnapshot?
    public var cancelEdit: EditorSnapshot?
    public var destination: ComposerDestination?
    /// `(editor, text)`: replace the editor text when it still matches `editor`.
    public var replaceEditor: (editor: EditorSnapshot, text: String)?

    public init() {}

    public static func == (lhs: ComposerEffect, rhs: ComposerEffect) -> Bool { lhs.ui == rhs.ui && lhs.command == rhs.command }

    /// The `ComposerUiEffect` JSON.
    public var ui: JSON {
        ["accepted_editor": acceptedEditor?.json ?? .null, "cancel_edit": cancelEdit?.json ?? .null,
         "destination": .optional(destination?.rawValue),
         "replace_editor": replaceEditor.map { ["editor": $0.editor.json, "text": .string($0.text)] } ?? .null]
    }
}
