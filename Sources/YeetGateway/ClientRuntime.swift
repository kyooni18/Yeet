import Foundation
import GenericAI
import YeetCore
import YeetService

/// One client's semantic runtime (Rust `RemoteHub` runtime scoped to `(workspace, client_id)`): a harness for the
/// workspace, the `BridgeState` the client mirrors, and the sequenced events that keep it current. The runtime outlives
/// sockets: a client that reconnects with its `client_id` resumes from the events it missed.
public actor ClientRuntime {
    public let clientID: String
    public let workspace: URL
    let configDirectory: URL
    /// What the clients of this runtime may see and do.
    public let access: RemoteAccess
    let harness: Harness
    let store: SessionStore
    let runner: SessionRunner

    /// The client's mirror of `BridgeState`, as one JSON object.
    private(set) var state: JSON
    var application: ApplicationSession
    var fullState: JSON { state }
    private(set) var sequence: UInt64 = 0
    private var revision: UInt64 { UInt64(state["conversation_revision"]?.double ?? 0) }
    /// The last events, for resume: (sequence, revision, wire text).
    private var retained: [(UInt64, UInt64, String)] = []
    private var subscribers: [Int: @Sendable (String) -> Void] = [:]
    /// Run updates arrive here in order and are applied one at a time.
    private let updates: AsyncStream<RunUpdate>.Continuation
    /// The assistant entry being streamed, and its text so far.
    private var streamingID: String?
    private var streamingText = ""
    /// Notes the gateway adds to the shown conversation without saving them (e.g. "Model set to …").
    private var transientEntries: [JSON] = []
    /// When the client last had a socket, so an idle runtime can be dropped after a while.
    private(set) var lastSeen = Date()
    private var followingForeign = false
    private var followedConversation: [JSONValue]?

    /// Keys that never travel in a `state_update`: they have their own events (protocol "Compact state update").
    static let unpatchedKeys: Set<String> = ["conversation", "conversation_revision", "active_assistant_text",
                                             "active_reasoning_text", "active_reasoning_summary"]

    public init(clientID: String, workspace: URL, configDirectory: URL, access: RemoteAccess = .owner) async {
        self.access = access
        self.clientID = clientID
        self.workspace = workspace
        self.configDirectory = configDirectory
        harness = await HarnessSetup.make(configDirectory: configDirectory, workspace: workspace, interactive: true)
        store = SessionStore(configDirectory: configDirectory)
        runner = SessionRunner(harness: harness, store: store, workspace: workspace)
        var initial = BridgeStateBuilder.initial(configDirectory: configDirectory, workspace: workspace)
        Self.limit(&initial, to: access)
        state = initial
        let extensions = await harness.extensionHost
        state["extension_commands"] = .array((extensions?.commands ?? []).map {
            ["extensionId": .string($0.extensionID), "command": .string("/" + $0.name), "description": .string($0.description)]
        })
        application = ApplicationSession(state: state, workspace: workspace)
        let (stream, continuation) = AsyncStream<RunUpdate>.makeStream()
        updates = continuation
        Task { [weak self] in
            for await update in stream { await self?.apply(update) }
        }
        // Follows a session that another process (a detached TUI reply, another client) is running.
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                await self.followForeignRun()
            }
        }
        let permissions = harness.permissions
        permissions.setChangeHandler { [weak self] in Task { await self?.syncPrompts() } }
        harness.questions.setChangeHandler { [weak self] in Task { await self?.syncPrompts() } }
        await refreshSessions(publish: false)
        if let extensions {
            // One stream, so what extensions ask for happens in the order they asked.
            let (actions, sink) = AsyncStream<ExtensionAction>.makeStream()
            extensions.setActionHandler { sink.yield($0) }
            Task { [weak self] in
                for await action in actions { await self?.perform(action) }
            }
        }
    }

    // MARK: Extensions

    private func perform(_ action: ExtensionAction) async {
        switch action {
        case .notice(let text, _): note(text)
        case .cancel: interrupt()
        case .submit(let text, let id):
            do { try await submit(text) } catch { note("Extension \(id) could not submit a prompt: \(error)") }
        }
    }

    func runExtensionCommand(_ command: String, arguments: [String]) async throws {
        let name = String(command.drop { $0 == "/" })
        guard let ran = await harness.extensionHost?.runCommand(name, arguments: arguments) else {
            throw CommandError("No extension has the command /\(name)")
        }
        if let notice = ran { note(notice) }
    }

    // MARK: Connections

    /// Attaches a socket. The answer to `hello`: `welcome`, then either a snapshot or the retained events after the
    /// client's cursor (protocol "Sequencing, revisions, and reconnect").
    func attach(_ connection: Int, lastSequence: UInt64?, lastRevision: UInt64?, sessionID: String?,
                send: @escaping @Sendable (String) -> Void) async {
        lastSeen = Date()
        if let sessionID, sessionID != state["current_session_id"]?.string, !runner.isBusy {
            await loadSession(sessionID)
        }
        var resumed = false
        var replay: [String] = []
        if let lastSequence, let lastRevision, lastSequence <= sequence {
            if lastSequence == sequence, lastRevision == revision {
                resumed = true
            } else if let first = retained.first, lastSequence >= first.0 - 1,
                      let match = retained.first(where: { $0.0 == lastSequence }) ?? (lastSequence == first.0 - 1 ? nil : nil),
                      match.1 == lastRevision {
                resumed = true
                replay = retained.filter { $0.0 > lastSequence }.map(\.2)
            }
        }
        let welcome: JSON = [
            "type": "welcome", "version": .int(RemoteProtocol.version), "client_id": .string(clientID),
            "workspace": .string(workspace.path), "session_id": state["current_session_id"] ?? .null,
            "sequence": .uint(sequence), "revision": .uint(revision), "resumed": .bool(resumed),
        ]
        send(welcome.wireText)
        if resumed {
            replay.forEach(send)
        } else {
            send(snapshotMessage().wireText)
        }
        _ = application.refresh(state)
        for message in application.messages(state, requestID: nil) { send(message.wireText) }
        subscribers[connection] = send
    }

    func detach(_ connection: Int) {
        subscribers[connection] = nil
        lastSeen = Date()
    }

    var hasSubscribers: Bool { !subscribers.isEmpty }
    var isStreaming: Bool { state["is_streaming"]?.bool == true }

    func snapshotMessage() -> JSON {
        var full = state
        full["conversation"] = .array(conversation)
        return ["type": "snapshot", "version": .int(RemoteProtocol.version), "sequence": .uint(sequence),
                "revision": .uint(revision), "state": full]
    }

    /// Sends a message to every socket of this client without sequencing it (acks, errors, UI projections).
    func broadcast(_ message: JSON) {
        let text = message.wireText
        for send in subscribers.values { send(text) }
    }

    /// Sequences an event, retains it for resume, and sends it.
    private func emit(_ fields: JSON) {
        sequence += 1
        var message = fields
        message["version"] = .int(RemoteProtocol.version)
        message["sequence"] = .uint(sequence)
        message["revision"] = .uint(revision)
        let text = message.wireText
        retained.append((sequence, revision, text))
        if retained.count > RemoteProtocol.retainedEvents { retained.removeFirst(retained.count - RemoteProtocol.retainedEvents) }
        for send in subscribers.values { send(text) }
        publishUI()
    }

    /// Sends the seven `ui_*` messages when a state change changed any projection.
    func publishUI() {
        guard application.refresh(state) else { return }
        for message in application.messages(state, requestID: nil) { broadcast(message) }
    }

    // MARK: State

    private var conversation: [JSON] { state["conversation"]?.array ?? [] }

    /// Applies `change` to the state and sends the top-level keys it changed as one `state_update`.
    func update(_ change: (inout JSON) -> Void) {
        let before = state
        change(&state)
        Self.limit(&state, to: access)
        guard case .object(let old) = before, case .object(let new) = state else { return }
        var patch: [String: JSON] = [:]
        for (key, value) in new where !Self.unpatchedKeys.contains(key) && old[key] != value { patch[key] = value }
        guard !patch.isEmpty else { return }
        emit(["type": "state_update", "patch": .object(patch)])
    }

    /// Replaces the conversation, sending each new or changed entry as its own event, or a reset when entries were removed
    /// or reordered.
    func setConversation(_ stored: [JSONValue]) {
        setConversation(entries: stored.map(BridgeStateBuilder.normalizedEntry))
    }

    func setConversation(entries: [JSON]) {
        let next = entries + transientEntries
        let previous = conversation
        guard next != previous else { return }
        let previousIDs = previous.compactMap { $0["id"]?.string }
        let nextIDs = next.compactMap { $0["id"]?.string }
        let keptOrder = nextIDs.filter { previousIDs.contains($0) }
        bumpRevision()
        state["conversation"] = .array(next)
        guard keptOrder == previousIDs else {
            emit(["type": "conversation_reset", "conversation": .array(next)])
            return
        }
        let byID = Dictionary(previous.map { ($0["id"]?.string ?? "", $0) }, uniquingKeysWith: { a, _ in a })
        for entry in next where byID[entry["id"]?.string ?? ""] != entry {
            emit(Self.entryEvent(entry))
        }
    }

    private func bumpRevision() {
        state["conversation_revision"] = .uint(revision + 1)
    }

    static func entryEvent(_ entry: JSON) -> JSON {
        switch entry["kind"]?["type"]?.string {
        case "toolCall":
            return ["type": "tool_update", "entry": entry, "tool_call": entry["kind"]?["toolCall"] ?? .null]
        case "activity":
            return ["type": "activity_update", "entry": entry, "activity": entry["kind"]?["activity"] ?? .null]
        default:
            return ["type": "conversation_entry", "entry": entry]
        }
    }

    /// Adds a gateway note to the shown conversation (not saved), as the Rust service shows "Model set to …".
    func note(_ text: String) {
        let entry: JSON = ["id": .string(UUID().uuidString.lowercased()), "kind": ["type": "system", "content": .string(text)]]
        transientEntries.append(entry)
        bumpRevision()
        state["conversation"] = .array(conversation + [entry])
        emit(["type": "conversation_entry", "entry": entry])
    }

    // MARK: Runs

    private func apply(_ update: RunUpdate) async {
        switch update {
        case .toolProgress:
            break // Only the TUI shows a running call's output.
        case .assistantStarted(let id):
            streamingID = id
            streamingText = ""
            let entry: JSON = ["id": .string(id), "kind": ["type": "assistant", "content": "", "toolCalls": []]]
            bumpRevision()
            state["conversation"] = .array(conversation + [entry])
            emit(["type": "conversation_entry", "entry": entry])
            self.update { $0["active_assistant_entry_id"] = .string(id) }
        case .text(let chunk):
            guard let id = streamingID else { return }
            streamingText += chunk
            state["active_assistant_text"] = .string(streamingText)
            emit(["type": "assistant_delta", "entry_id": .string(id), "delta": .string(chunk), "content": "", "reset": false])
        case .discardText:
            guard let id = streamingID else { return }
            streamingText = ""
            state["active_assistant_text"] = ""
            emit(["type": "assistant_delta", "entry_id": .string(id), "delta": "", "content": "", "reset": true])
        case .transcript(let storedValues):
            let stored = storedValues.map(BridgeStateBuilder.normalizedEntry)
            // A transcript taken mid-stream does not hold the reply being streamed yet: keep it shown. Once the transcript
            // holds that id, the round is sealed.
            var next = stored
            if let id = streamingID, !stored.contains(where: { $0["id"]?.string == id }),
               let live = conversation.first(where: { $0["id"]?.string == id }) {
                next.append(live)
            } else {
                streamingID = nil
                streamingText = ""
                state["active_assistant_text"] = ""
            }
            setConversation(entries: next)
            let activity = stored.last { $0["kind"]?["type"]?.string == "activity" }
            let sealed = streamingID == nil
            self.update { state in
                if let runID = activity?["kind"]?["activity"]?["run_id"]?.string { state["active_run_id"] = .string(runID) }
                state["active_activity_entry_id"] = activity?["id"] ?? .null
                if sealed { state["active_assistant_entry_id"] = .null }
            }
        case .settled(let outcome):
            streamingID = nil
            streamingText = ""
            state["active_assistant_text"] = ""
            if let saved = try? await store.load(outcome.sessionID) { setConversation(saved.conversation) }
            let error: String? = if case .failed(let message) = outcome.status { message } else { nil }
            self.update {
                $0["is_streaming"] = false
                $0["active_run_id"] = .null
                $0["active_assistant_entry_id"] = .null
                $0["active_activity_entry_id"] = .null
                $0["error_message"] = .optional(error)
            }
            await refreshSessions(publish: true)
            if application.refreshHome(state) { for message in application.messages(state, requestID: nil) { broadcast(message) } }
        }
    }

    func submit(_ text: String, images: [Media] = []) async throws {
        let current = state["current_session_id"]?.string
        let sink = updates
        let id = try await runner.start(text, in: current, images: images) { sink.yield($0) }
        transientEntries = []
        if let saved = try? await store.load(id) {
            update {
                $0["current_session_id"] = .string(id)
                $0["is_streaming"] = true
                $0["error_message"] = .null
            }
            setConversation(saved.conversation)
        }
    }

    func interrupt() {
        runner.cancel()
    }

    // MARK: Sessions

    /// Re-reads the current session while a run in another process writes it, and marks it streaming meanwhile.
    func followForeignRun() async {
        guard !runner.isBusy, let id = state["current_session_id"]?.string else { return }
        let running = await store.isRunInProgress(id)
        let wasFollowing = followingForeign
        guard running || wasFollowing else { return }
        followingForeign = running
        if let saved = try? await store.load(id), saved.conversation != followedConversation {
            followedConversation = saved.conversation
            setConversation(saved.conversation)
        }
        if running != wasFollowing { update { $0["is_streaming"] = .bool(running) } }
        if !running { followedConversation = nil; await refreshSessions(publish: true) }
    }

    func loadSession(_ id: String) async {
        guard let saved = try? await store.load(id), access.allows(path: saved.workspaceRoot) else { return }
        transientEntries = []
        update {
            $0["current_session_id"] = .string(id)
            $0["active_model"] = .string(saved.model)
            $0["autonomy_mode"] = .string(saved.autonomyMode.rawValue)
        }
        setConversation(saved.conversation)
    }

    func newSession() {
        transientEntries = []
        update { $0["current_session_id"] = .null }
        setConversation([])
    }

    func refreshSessions(publish: Bool) async {
        // The catalog covers every workspace the store knows, not only this one. Listing just this workspace hid the rest.
        let catalog = try? await store.listWorkspaceCatalog(current: workspace)
        let workspaces = (catalog?.workspaces ?? []).filter { access.allows(path: $0.path) }
        let allowed = Set(workspaces.map(\.id))
        let groups = (catalog?.sessionGroups ?? []).filter { !access.isRestricted || allowed.contains($0.workspaceId) }
        let currentID = workspaces.first { $0.isCurrent }?.id
        let currentSessions = groups.first { $0.workspaceId == currentID }?.sessions ?? []
        let change: (inout JSON) -> Void = {
            $0["saved_sessions"] = .array(currentSessions.map(BridgeStateBuilder.sessionSummary))
            $0["known_workspaces"] = .array(workspaces.map(BridgeStateBuilder.workspaceSummary))
            $0["workspace_session_groups"] = .array(groups.map(BridgeStateBuilder.workspaceSessionGroup))
        }
        if publish { update(change) } else { change(&state); Self.limit(&state, to: access) }
    }

    /// Removes what a scoped key must not read: other folders' tasks, and environment values it cannot edit.
    static func limit(_ state: inout JSON, to access: RemoteAccess) {
        if access.isRestricted, let tasks = state["scheduled_tasks"]?.array {
            state["scheduled_tasks"] = .array(tasks.filter { access.allows(path: $0["draft"]?["folder"]?.string ?? "") })
        }
        if !access.can(.manage), let environment = state["sandbox_settings"]?["environment"]?.array {
            state["sandbox_settings"]?["environment"] = .array(environment.map { ["key": $0["key"] ?? .null, "value": "••••"] })
        }
    }

    // MARK: Prompts

    /// Mirrors the harness's pending permission request and question into the state.
    func syncPrompts() {
        let permission = harness.permissions.pending
        let question = harness.questions.pending
        update {
            $0["pending_shell_permission"] = permission.map {
                ["id": .string($0.id), "kind": .string($0.kind), "command": .string($0.target),
                 "operation": .string($0.operation), "reason": .string($0.reason)]
            } ?? .null
            $0["pending_user_question"] = question.map {
                ["id": .string($0.id), "question": .string($0.question), "options": .array($0.options.map { .string($0) }),
                 "allow_custom": .bool($0.allowCustom)]
            } ?? .null
        }
    }
}
