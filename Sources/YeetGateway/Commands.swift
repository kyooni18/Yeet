import Foundation
import GenericAI
import YeetCore
import YeetService

/// A command the Swift harness does not support yet. Its message reaches the client as `backend_command_failed`.
struct UnsupportedCommand: Error, CustomStringConvertible {
    let name: String
    var description: String { "\(name) is not supported by the Swift harness yet" }
}

struct CommandError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

extension ClientRuntime {
    /// Runs one `FrontendCommand` (protocol "Client commands"). Results show as later state events.
    func handle(_ command: JSON, requestID: String?) async throws {
        let name = command["type"]?.string ?? ""
        func string(_ key: String) throws -> String {
            guard let value = command[key]?.string else { throw CommandError("\(name) requires \(key)") }
            return value
        }
        try await authorize(name, command)
        switch name {
        case "submit":
            let text = try string("text")
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CommandError("The prompt is empty") }
            let attached = try takeAttachments(command["attachment_ids"]?.array?.compactMap(\.string) ?? [])
            try await submit(text + attached.inlineText, images: attached.images)
        case "extension_command":
            try await runExtensionCommand(string("command"), arguments: command["args"]?.array?.compactMap(\.string) ?? [])
        case "interrupt":
            interrupt()
        case "regenerate_last", "edit_last":
            try await resubmitLast(edited: name == "edit_last" ? try string("text") : nil)
        case "allow_shell", "deny_shell":
            if let pending = harness.permissions.pending {
                _ = harness.permissions.resolve(pending.id, name == "allow_shell" ? .once : .deny)
            }
        case "resolve_permission":
            let granted = command["granted"]?.bool ?? false
            let decision: PermissionDecision = granted ? (command["session"]?.bool == true ? .session : .once) : .deny
            _ = harness.permissions.resolve(try string("request_id"), decision)
        case "answer_question":
            _ = harness.questions.resolve(try string("request_id"), command["answer"]?.string)
        case "allow_native_app", "deny_native_app":
            break
        case "request_models":
            await requestModels()
        case "select_model":
            try await selectModel(try string("model"))
        case "select_reasoning":
            let level = try string("level")
            let config = ConfigStore(directory: configDirectory)
            if level == "auto" { try config.clearReasoningLevel() } else { _ = try config.setReasoningLevel(level) }
            try await harness.reload()
            update { $0["active_reasoning_level"] = .string(level) }
        case "set_goal":
            try await setGoal(command["enabled"]?.bool ?? false, infinite: false)
        case "set_autonomy_mode":
            let mode = try string("mode")
            try await setGoal(mode == "goal" || mode == "infinite", infinite: mode == "infinite")
        case "request_sessions":
            await refreshSessions(publish: true)
        case "load_session":
            guard !runner.isBusy else { throw SessionRunnerError.busy }
            await loadSession(try string("session_id"))
        case "new_session":
            guard !runner.isBusy else { throw SessionRunnerError.busy }
            newSession()
        case "rename_session":
            try await store.rename(try string("session_id"), title: try string("title"))
            await refreshSessions(publish: true)
        case "delete_session":
            let id = try string("session_id")
            _ = try await store.exportSession(id, deleteSource: true)
            if state["current_session_id"]?.string == id { newSession() }
            await refreshSessions(publish: true)
        case "move_session":
            try await store.moveToWorkspace(try string("session_id"), to: URL(fileURLWithPath: try string("workspace_path")))
            await refreshSessions(publish: true)
        case "request_capabilities":
            let items = await capabilityItems()
            update { $0["available_capabilities"] = items }
        case "toggle_capability":
            try toggleCapability(try string("id"))
            let items = await capabilityItems()
            update { $0["available_capabilities"] = items }
        case "request_settings", "request_auth", "request_providers", "request_tasks", "request_sandbox", "request_web_search_status":
            refreshSettings()
            let servers = await webSearchMCPServers()
            update { $0["web_mcp_servers"] = .array(servers.map { .string($0) }) }
        case "set_open_ai_flex":
            let enabled = command["enabled"]?.bool ?? true
            try ProjectSettingsStore(workspaceRoot: workspace).saveOpenAIFlex(enabled)
            update { $0["openai_flex"] = .bool(enabled) }
        case "set_context_length":
            guard let model = state["active_model"]?.string, !model.isEmpty else { throw CommandError("No model is selected") }
            let length = command["length"]?.exactUInt
            if length == nil, let sent = command["length"], !sent.isNull { throw CommandError("The context length must be a whole number") }
            try ConfigStore(directory: configDirectory).setContextLengthOverride(model: model, length: length)
            refreshSettings()
        case "set_appearance":
            try ConfigStore(directory: configDirectory).setAppearance(try string("appearance"))
            refreshSettings()
        case "set_theme":
            try ConfigStore(directory: configDirectory).setTheme(mode: try string("mode"), value: try string("value"))
            refreshSettings()
        case "save_provider":
            let provider = ProviderConfiguration(id: try string("id"), baseUrl: try string("base_url"),
                                                 requireApiKey: command["require_api_key"]?.bool)
            _ = try ConfigStore(directory: configDirectory).setProviderConfiguration(provider)
            try await harness.reload()
            refreshSettings()
        case "remove_provider":
            _ = try ConfigStore(directory: configDirectory).removeProviderConfiguration(id: try string("id"))
            try await harness.reload()
            refreshSettings()
        case "update_sandbox":
            try updateSandbox(command["action"] ?? .null)
            refreshSettings()
        case "manage_task":
            try manageTask(command["action"] ?? .null, requestID: command["request_id"]?.string ?? requestID)
        default:
            throw UnsupportedCommand(name: name)
        }
    }

    /// Refuses what this client's access key does not allow. An unknown command needs `manage`.
    func authorize(_ name: String, _ command: JSON) async throws {
        guard access != .owner else { return }
        let needed: RemotePermission?
        switch name {
        case "request_models", "request_sessions", "request_capabilities", "request_settings", "request_auth",
             "request_providers", "request_tasks", "request_sandbox", "request_web_search_status", "load_session", "new_session":
            needed = nil
        case "submit", "interrupt", "regenerate_last", "edit_last", "answer_question", "set_goal", "set_autonomy_mode",
             "rename_session", "deny_shell", "deny_native_app":
            needed = .prompt
        case "resolve_permission":
            needed = command["granted"]?.bool == true ? .approve : .prompt
        case "allow_shell", "allow_native_app":
            needed = .approve
        default:
            needed = .manage
        }
        if let needed, !access.can(needed) { throw CommandError("This access key may not \(needed.title.lowercased())") }
        guard access.isRestricted else { return }
        if ["save_provider", "remove_provider", "set_theme", "set_appearance", "set_context_length", "manage_task"].contains(name) {
            throw CommandError("\(name) changes every workspace; this access key is limited to some")
        }
        if ["load_session", "rename_session", "delete_session", "move_session"].contains(name),
           let id = command["session_id"]?.string {
            guard let saved = try? await store.load(id), access.allows(path: saved.workspaceRoot) else {
                throw CommandError("This access key cannot open that session")
            }
        }
        if name == "move_session", !access.allows(path: command["workspace_path"]?.string ?? "") {
            throw CommandError("This access key cannot move a session there")
        }
    }

    /// Workspace views and UI actions that answer only the asking socket. Nil when nothing is answered directly.
    func handleRequest(_ type: String, _ message: JSON, requestID: String?) async throws -> JSON? {
        switch type {
        case "workspace_files_request":
            let view = try WorkspaceViews.files(workspace: workspace, path: message["path"]?.string ?? "",
                                                selected: message["selected"]?.string)
            return ["type": "workspace_files", "version": .int(RemoteProtocol.version), "request_id": .optional(requestID), "view": view]
        case "workspace_changes_request":
            let view = WorkspaceViews.changes(workspace: workspace, file: message["file"]?.string, full: message["full"]?.bool ?? false)
            return ["type": "workspace_changes", "version": .int(RemoteProtocol.version), "request_id": .optional(requestID), "view": view]
        default:
            return try await handleUIAction(type, message, requestID: requestID)
        }
    }

    // MARK: Models

    func requestModels() async {
        let config = ConfigStore(directory: configDirectory)
        let cached = await harness.availableModels((try? config.modelCatalogCache()) ?? [])
        update {
            $0["is_loading_models"] = true
            Self.setModels(&$0, cached)
        }
        let discovered = await harness.discoverModels()
        var merged = Dictionary(cached.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for model in discovered where model.contextLength != nil || merged[model.id] == nil { merged[model.id] = model }
        let catalog = merged.values.sorted { $0.id < $1.id }
        if !discovered.isEmpty { try? config.setModelCatalogCache(catalog) }
        let available = await harness.availableModels(catalog)
        update {
            $0["is_loading_models"] = false
            Self.setModels(&$0, available)
        }
    }

    static func setModels(_ state: inout JSON, _ models: [ModelCatalogItem]) {
        state["available_models"] = .array(models.map { .string($0.id) })
        state["model_catalog"] = .array(models.map {
            ["id": .string($0.id), "provider": .string($0.provider), "model": .string($0.model),
             "context_length": .optional($0.contextLength)]
        })
    }

    func selectModel(_ model: String) async throws {
        guard !runner.isBusy else { throw SessionRunnerError.busy }
        let id = try ConfigStore.validateModelID(model)
        let config = ConfigStore(directory: configDirectory)
        _ = try config.setModel(id)
        try await harness.reload()
        if let session = state["current_session_id"]?.string, var saved = try? await store.load(session), saved.model != id {
            saved.model = id
            try await store.save(saved)
        }
        note("Model set to \(id)")
        update {
            $0["active_model"] = .string(id)
            $0["active_model_context_length"] = .optional((try? config.contextLength(model: id)) ?? nil)
        }
    }

    // MARK: Runs

    /// Regenerates the last reply, or replaces the last prompt with `edited`, by sending that prompt again.
    func resubmitLast(edited: String?) async throws {
        guard !runner.isBusy else { throw SessionRunnerError.busy }
        guard let id = state["current_session_id"]?.string, var saved = try? await store.load(id),
              let last = saved.conversation.lastIndex(where: { $0["kind"]?["type"] == .string("user") }),
              case .string(let prompt)? = saved.conversation[last]["kind"]?["content"] else {
            throw CommandError("There is no prompt to send again")
        }
        saved.conversation.removeSubrange(last...)
        try await store.save(saved)
        setConversation(saved.conversation)
        try await submit(edited ?? prompt)
    }

    func setGoal(_ enabled: Bool, infinite: Bool) async throws {
        if let id = state["current_session_id"]?.string {
            try await runner.setGoal(id, enabled: enabled, infinite: infinite)
        }
        update {
            $0["goal_mode"] = .bool(enabled)
            $0["autonomy_mode"] = .string(enabled ? (infinite ? "infinite" : "goal") : "manual")
        }
    }

    /// Attachments the client uploaded for this prompt. Images go to the model as media; UTF-8 text files are inlined
    /// into the prompt. Anything else, or an ID that is unknown or already used, fails the submit instead of being
    /// dropped silently.
    func takeAttachments(_ ids: [String]) throws -> (images: [Media], inlineText: String) {
        try Self.resolveAttachments(ids.map { ($0, AttachmentStore.shared.take($0)) })
    }

    static func resolveAttachments(_ items: [(id: String, media: Media?)]) throws -> (images: [Media], inlineText: String) {
        var images: [Media] = []
        var inline = ""
        for (id, media) in items {
            guard let media else { throw CommandError("Attachment \(id) is no longer available; attach it again") }
            if media.isImage { images.append(media); continue }
            let name = media.filename ?? "attachment"
            guard case .data(let data) = media.source, let body = String(data: data, encoding: .utf8), !body.contains("\0")
            else { throw CommandError("\(name) can't be sent: only images and UTF-8 text files are supported") }
            inline += "\n\n<attachment name=\"\(name)\">\n\(body)\n</attachment>"
        }
        return (images, inline)
    }

    // MARK: Capabilities

    func capabilityItems() async -> JSON {
        let disabled = (try? ProjectSettingsStore(workspaceRoot: workspace).load().capabilities.disabled) ?? []
        let attached = (try? ProjectSettingsStore(workspaceRoot: workspace).load().capabilities.attached) ?? nil
        var items: [JSON] = BuiltinCapabilities.catalog.map { entry in
            ["id": .string(entry.id), "kind": "builtin", "name": .string(entry.name), "description": .string(entry.detail),
             "enabled": .bool(!disabled.contains(entry.id))]
        }
        let skills = (try? SkillRegistry.fromEnvironment(configDirectory: configDirectory, projectRoot: workspace).list()) ?? []
        items += skills.map { skill in
            let id = "skill:\(skill.name)"
            return ["id": .string(id), "kind": "skill", "name": .string(skill.name), "description": .string(skill.description),
                    "enabled": .bool(attached?.contains(id) ?? false)]
        }
        // External MCP servers from mcp.json. They connect in the background, so a server not yet in the statuses reads as connecting.
        let statuses = await harness.mcp.statuses
        items += MCPConfigStore(configDirectory: configDirectory).load().map { server in
            let id = "mcp:\(server.name)"
            let status = statuses.first { $0.name == server.name }
            let description: String
            if let status, status.connected {
                description = "Connected, \(status.toolCount) tools"
            } else if let error = status?.error {
                description = "Not connected: \(error)"
            } else {
                description = "Connecting"
            }
            return ["id": .string(id), "kind": "mcp", "name": .string(server.name), "description": .string(description),
                    "enabled": .bool(!disabled.contains(id))]
        }
        return .array(items)
    }

    /// MCP servers that offer both `web_search` and `web_read`, read from the connected servers' tools.
    func webSearchMCPServers() async -> [String] {
        var toolsByServer: [String: Set<String>] = [:]
        for entry in await harness.mcp.toolServers.values {
            toolsByServer[entry.server, default: []].insert(entry.tool)
        }
        return toolsByServer.compactMap { server, names in
            names.contains("web_search") && names.contains("web_read") ? server : nil
        }.sorted()
    }


    func toggleCapability(_ id: String) throws {
        let store = try ProjectSettingsStore(workspaceRoot: workspace)
        let saved = try store.load().capabilities
        if id.hasPrefix("skill:") {
            var attached = saved.attached ?? []
            if attached.contains(id) { attached.removeAll { $0 == id } } else { attached.append(id) }
            try store.saveCapabilities(attached: attached, disabled: saved.disabled)
        } else {
            var disabled = saved.disabled
            if disabled.contains(id) { disabled.removeAll { $0 == id } } else { disabled.append(id) }
            try store.saveCapabilities(attached: saved.attached, disabled: disabled)
        }
    }

    // MARK: Settings

    /// Re-reads the settings-backed state: providers, auth, sandbox, tasks, runtime settings.
    func refreshSettings() {
        let config = ConfigStore(directory: configDirectory)
        let providers = (try? config.providerConfigurations()) ?? []
        let tasks = (try? TaskStore(directory: configDirectory).list()) ?? []
        let tasksJSON: [JSON] = tasks.compactMap { try? JSON(encoding: $0) }
        update {
            $0["provider_configurations"] = .array(providers.map {
                ["id": .string($0.id), "base_url": .string($0.baseUrl), "require_api_key": .bool($0.requireApiKey ?? true),
                 "header_count": .int($0.headers?.count ?? 0)]
            })
            $0["auth_providers"] = .array(AuthStatus.providers())
            $0["sandbox_settings"] = BridgeStateBuilder.sandboxSettings(self.workspace)
            $0["runtime_settings"] = BridgeStateBuilder.runtimeSettings(config)
            $0["scheduled_tasks"] = .array(tasksJSON)
            if let model = $0["active_model"]?.string {
                $0["runtime_settings"]?["contextLengthOverride"] = .optional((try? config.contextLengthOverride(model: model)) ?? nil)
            }
        }
    }

    func updateSandbox(_ action: JSON) throws {
        let store = try SandboxPolicyStore(workspaceRoot: workspace)
        var policy = try store.load()
        switch action["type"]?.string {
        case "apply_preset":
            guard let preset = action["preset"]?.string.flatMap(SandboxPolicy.Preset.init(rawValue:)) else {
                throw CommandError("Unknown sandbox preset")
            }
            policy = preset.policy
        case "set_auto_approve": policy.autoApprove = action["enabled"]?.bool ?? false
        case "set_execution_mode":
            guard let mode = action["mode"]?.string.flatMap(SandboxPolicy.Mode.init(rawValue:)) else { throw CommandError("Unknown mode") }
            policy.mode = mode
        case "set_scratch_writable": policy.scratchWritable = action["enabled"]?.bool ?? true
        case "set_environment":
            guard let key = action["key"]?.string else { throw CommandError("set_environment requires key") }
            policy.environment[key] = action["value"]?.string ?? ""
        case "remove_environment":
            policy.environment[action["key"]?.string ?? ""] = nil
        case "reset":
            try store.reset()
            return
        case let other:
            throw CommandError("Sandbox action \(other ?? "?") is not supported by the Swift harness yet")
        }
        try store.save(policy)
    }

    func manageTask(_ action: JSON, requestID: String?) throws {
        let store = try TaskStore(directory: configDirectory)
        var notice = "Task updated"
        do {
            switch action["action"]?.string {
            case "save":
                guard let draft = action["draft"], let decoded: TaskDraft = try? draft.decode() else { throw CommandError("Invalid task") }
                try store.apply(.save(id: action["id"]?.string, draft: decoded))
            case "set_enabled":
                try store.apply(.setEnabled(id: action["id"]?.string ?? "", enabled: action["enabled"]?.bool ?? false))
            case "delete":
                try store.apply(.delete(id: action["id"]?.string ?? ""))
            default:
                throw CommandError("Unknown task action")
            }
        } catch {
            notice = String(describing: error)
        }
        let tasks: [JSON] = ((try? store.list()) ?? []).compactMap { try? JSON(encoding: $0) }
        update {
            $0["scheduled_tasks"] = .array(tasks)
            $0["tasks_notice"] = .string(notice)
            $0["tasks_response_id"] = .optional(requestID)
        }
    }
}

/// The built-in capability catalog, as the Rust catalog lists it.
enum BuiltinCapabilities {
    static let catalog: [(id: String, name: String, detail: String)] = [
        ("builtin:file-read", "File Read", "read UTF-8 files"),
        ("builtin:file-write", "File Write", "create, edit, move, or delete files"),
        ("builtin:workspace-search", "Workspace Search", "search workspace source"),
        ("builtin:code-symbols", "Code Symbols", "find declarations and references"),
        ("builtin:shell", "Shell", "run commands in the sandbox"),
        ("builtin:memory", "Memory", "save and recall workspace knowledge"),
        ("builtin:computer-use", "Computer Use", "control native desktop apps"),
        ("builtin:document-read", "Document Read", "extract PDF, DOCX, and sheet text"),
        ("builtin:data-analysis", "Data Analysis", "summaries and aggregates for local data"),
    ]
}

/// Provider credentials as Rust `AuthProviderItem`: whether an API key is set in the environment. `codex-cli` and
/// `grok-cli` are signed in with `yeet auth login`, and `opencode-go` can be.
enum AuthStatus {
    static func providers() -> [JSON] {
        let environment = ProcessInfo.processInfo.environment
        let signIns: [JSON] = [("codex-cli", CodexCLI.isSignedIn), (GrokCLI.providerID, GrokCLI.isSignedIn)].map { provider, ok in
            ["provider": .string(provider), "authenticated": .bool(ok), "method": .string(ok ? "oauth" : "none"),
             "error": .null, "expires_at": .null, "usage": .null]
        }
        let go = OpenCodeGo.isSignedIn
        return signIns + [("anthropic", "ANTHROPIC_API_KEY"), ("openai", "OPENAI_API_KEY"), ("gemini", "GEMINI_API_KEY"),
                ("openrouter", "OPENROUTER_API_KEY"),
                ("opencode-go", "OPENCODE_API_KEY")].map { provider, variable in
            let set = !(environment[variable] ?? "").isEmpty
            let account = provider == OpenCodeGo.providerID && go
            return ["provider": .string(provider), "authenticated": .bool(set || account),
                    "method": .string(account ? "oauth" : set ? "api_key" : "none"),
                    "error": .null, "expires_at": .null, "usage": .null]
        }
    }
}

/// Uploaded attachments, held until a prompt uses them (Rust `RemoteHub::store_attachment`).
public final class AttachmentStore: @unchecked Sendable {
    public static let shared = AttachmentStore()
    public static let maxBytes = 20 * 1024 * 1024
    private let lock = NSLock()
    private var items: [String: Media] = [:]

    public func store(mediaType: String, bytes: Data, name: String?) throws -> JSON {
        guard !bytes.isEmpty else { throw CommandError("attachment body is empty") }
        guard bytes.count <= Self.maxBytes else { throw CommandError("attachment is larger than 20 MiB") }
        let id = UUID().uuidString.lowercased()
        lock.withLock { items[id] = Media(.data(bytes), mimeType: mediaType, filename: name) }
        return ["id": .string(id), "name": .optional(name), "media_type": .string(mediaType), "size": .int(bytes.count)]
    }

    public func remove(_ id: String) -> Bool {
        lock.withLock { items.removeValue(forKey: id) != nil }
    }

    func take(_ id: String) -> Media? {
        lock.withLock { items.removeValue(forKey: id) }
    }
}
