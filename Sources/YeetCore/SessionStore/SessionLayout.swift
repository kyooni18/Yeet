import Foundation

/// Fixed names and rules of the session layout (version 4, spec §12.3).
enum SessionLayout {
    static let version: UInt64 = 4
    static let manifestVersion: Int64 = 1
    static let manifestFile = ".current.json"
    static let objectsDirectory = ".objects"
    static let eventSequenceFile = ".event-seq"
    static let storeLockFile = ".store.lock"
    /// Goal mode's on/off flag. It sits beside the committed view, not inside it, as in Rust.
    static let goalStateFile = ".goal.json"
    /// The workspace registry. It sits in the config directory beside the sessions directory, not inside it.
    static let workspaceRegistryFile = "workspaces.json"

    static func sessionLockFile(_ id: String) -> String {
        ".session-\(id).lock"
    }

    /// The file a run claims its session with, so no other process writes the session while the run is in flight.
    static func runLockFile(_ id: String) -> String {
        ".run-\(id).lock"
    }

    /// Identifiers are non-empty and use only ASCII letters, digits, `-`, and `_`, so they are safe as directory names.
    static func validateId(_ id: String) throws {
        guard isValidIdentifier(id) else { throw SessionStoreError.invalidIdentifier }
    }

    /// Whether `id` is a session id a path can be built from: letters, digits, `-` and `_` only.
    static func isValidIdentifier(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
        }
    }
}

/// Every separately stored part of a session. Raw values are the relative paths the manifest records.
enum SessionComponent: String, CaseIterable, Sendable {
    case metadata = "metadata.json"
    case conversation = "conversation.json"
    case modelHistory = "model-history.json"
    case runs = "runs/index.json"
    case retainedKnowledge = "debates/knowledge.json"
    case debateState = "debates/state.json"

    /// A session cannot load without these. The other components may be absent.
    var isRequired: Bool {
        switch self {
        case .metadata, .conversation, .modelHistory: return true
        case .runs, .retainedKnowledge, .debateState: return false
        }
    }
}

/// The commit point of a session generation. Each component maps to the SHA-256 of its stored bytes, or is absent
/// when the component does not exist in this generation.
struct SessionManifest: Equatable {
    var digests: [SessionComponent: String]

    /// Pretty JSON with component keys in UTF-8 order, as serde writes a `BTreeMap`. Absent components are `null`.
    func encoded() -> Data {
        let ordered = SessionComponent.allCases.sorted { utf8Precedes($0.rawValue, $1.rawValue) }
        let entries = ordered.map { component -> JSONMember in
            let digest: JSONValue = digests[component].map { JSONValue.string($0) } ?? .null
            return JSONMember(component.rawValue, digest)
        }
        return JSONValue.object([
            JSONMember("version", .integer(SessionLayout.manifestVersion)),
            JSONMember("components", .object(entries)),
        ]).prettyData()
    }

    init(digests: [SessionComponent: String]) {
        self.digests = digests
    }

    init(data: Data) throws {
        let document = try JSONValue(parsing: data)
        guard document["version"] == .integer(SessionLayout.manifestVersion) else {
            throw SessionStoreError.unsupportedManifestVersion
        }
        guard case .object(let members)? = document["components"] else {
            throw SessionStoreError.invalidField("components")
        }
        var digests: [SessionComponent: String] = [:]
        for component in SessionComponent.allCases {
            let value = members.first { $0.key == component.rawValue }?.value
            switch value {
            case .string(let digest)?:
                digests[component] = digest
            case .null?, nil:
                continue
            default:
                throw SessionStoreError.invalidField(component.rawValue)
            }
        }
        self.digests = digests
    }
}

/// Errors from the session store. Messages match the Rust store where the spec names them.
public enum SessionStoreError: Error, Equatable, CustomStringConvertible {
    case invalidIdentifier
    case sessionNotFound(String)
    /// The session is stored in a pre-version-4 layout. Reading it is not ported yet, so it fails instead of guessing.
    case legacyLayoutUnsupported(String)
    case unsupportedManifestVersion
    case unsupportedSessionVersion(UInt64)
    case manifestMissingComponent(String)
    case invalidObjectDigest(String)
    case objectChecksumMismatch(String)
    case missingObject(String)
    case invalidField(String)
    case sessionNameEmpty
    case sessionNameMultiline
    case workspaceMissing
    case workspaceNotDirectory
    case alreadyInWorkspace
    case symlinkedWorkspace(String)
    case workspaceMarkerUnreadable
    case invalidEventLog(String)
    /// Another run holds the session, such as one detached from its window and still running.
    case sessionRunning(String)
    case activeSessionDeletion(String)
    case exportDestinationExists(String)
    case exportInsideSession
    /// The archive was published, but the source could not be removed. It remains at `source`.
    case exportSourceNotRemoved(destination: String, source: String)
    case archiveInvalid(String)
    case archiveEntryUnsupported(String)
    case archiveNameTooLong(String)
    case archiveVerificationFailed(String)
    case io(path: String, code: Int32)

    public var description: String {
        switch self {
        case .invalidIdentifier: return "invalid session identifier"
        case .sessionNotFound(let id): return "Session does not exist: \(id)"
        case .legacyLayoutUnsupported(let id): return "Session \(id) uses a legacy layout that this build cannot read yet"
        case .unsupportedManifestVersion: return "unsupported session manifest version"
        case .unsupportedSessionVersion(let version): return "unsupported session version \(version)"
        case .manifestMissingComponent(let name): return "session manifest is missing \(name)"
        case .invalidObjectDigest(let name): return "invalid session object hash for \(name)"
        case .objectChecksumMismatch(let name): return "session object checksum mismatch for \(name)"
        case .missingObject(let name): return "missing session object for \(name)"
        case .invalidField(let name): return "invalid session field \(name)"
        case .sessionNameEmpty: return "Session name cannot be empty"
        case .sessionNameMultiline: return "Session name must be a single line"
        case .workspaceMissing: return "Workspace path does not exist"
        case .workspaceNotDirectory: return "Workspace must be a directory"
        case .alreadyInWorkspace: return "Session already belongs to this workspace"
        case .symlinkedWorkspace(let path): return "Refusing to use symlinked workspace directory \(path)"
        case .workspaceMarkerUnreadable: return "workspace marker is unreadable"
        case .invalidEventLog(let path): return "event log is not valid UTF-8: \(path)"
        case .sessionRunning(let id): return "Session \(id) has a run still in progress; wait for it to finish"
        case .activeSessionDeletion(let id): return "Refusing to delete the active session \(id)"
        case .exportDestinationExists(let path): return "Export destination already exists: \(path)"
        case .exportInsideSession: return "Session exports must be written outside the source session directory"
        case .exportSourceNotRemoved(let destination, let source):
            return "Export succeeded at \(destination), but the source session could not be removed; it remains at \(source)"
        case .archiveInvalid(let reason): return "invalid session archive: \(reason)"
        case .archiveEntryUnsupported(let path): return "Refusing to archive non-regular session entry \(path)"
        case .archiveNameTooLong(let name): return "session archive name is too long: \(name)"
        case .archiveVerificationFailed(let reason): return "Session archive verification failed: \(reason)"
        case .io(let path, let code): return "I/O error on \(path) (errno \(code))"
        }
    }
}
