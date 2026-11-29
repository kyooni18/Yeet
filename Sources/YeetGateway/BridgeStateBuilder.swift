import Foundation
import GenericAI
import YeetCore

/// Builds the Rust `BridgeState` (Harness/model.rs) that Remote clients mirror, from the Swift harness's stores. Fields
/// the Swift harness does not have yet (debates, agent groups, extension commands, web setup) keep Rust's idle values.
enum BridgeStateBuilder {
    /// The state a new client runtime starts from, before sessions and requests fill it in.
    static func initial(configDirectory: URL, workspace: URL) -> JSON {
        let config = ConfigStore(directory: configDirectory)
        let project = try? ProjectSettingsStore(workspaceRoot: workspace).load()
        var state: [String: JSON] = [
            "debate": .null, "conversation_revision": 0, "conversation": [],
            "active_assistant_entry_id": .null, "active_assistant_text": "", "active_activity_entry_id": .null,
            "active_reasoning_entry_id": .null, "active_reasoning_text": "", "active_reasoning_summary": "",
            "is_streaming": false, "goal_mode": false, "agent_mode": "single", "agent_tasks": [],
            "agent_group": idleAgentGroup, "autonomy_mode": "manual", "error_message": .null,
            "active_model": .string(((try? config.model()) ?? nil) ?? ""),
            "active_reasoning_level": .string(((try? config.reasoningLevel()) ?? nil) ?? "auto"),
            "active_model_context_length": .null, "current_context_tokens": .null, "token_usage": emptyUsage,
            "credit_usage": 0, "pending_shell_permission": .null, "pending_native_app_permission": .null,
            "pending_user_question": .null, "extension_commands": [], "available_models": [], "model_catalog": [],
            "is_loading_models": false, "saved_sessions": [], "scheduled_tasks": [], "tasks_notice": .null,
            "tasks_response_id": .null, "tasks_scheduler_running": false, "session_activity": [:],
            "known_workspaces": [], "workspace_session_groups": [], "current_session_id": .null, "active_run_id": .null,
            "available_capabilities": [], "is_loading_capabilities": false, "auth_providers": [], "auth_notice": .null,
            "auth_working": false, "provider_configurations": [], "providers_notice": .null, "providers_working": false,
            "openai_flex": .bool(project?.openaiFlex ?? true), "web_backend": .string(project?.web.backend.serialName ?? "auto"),
            "web_server": .string(project?.web.server ?? "web"), "web_searxng_url": .optional(project?.web.searxngURL),
            "web_status": .null, "web_search_working": false, "web_test_result": .null, "web_setup_plan": .null,
            "web_mcp_servers": [], "web_mcp_error": .null, "settings_notice": .null, "settings_working": false,
            "runtime_settings": runtimeSettings(config), "sandbox_settings": sandboxSettings(workspace),
            "sandbox_notice": .null, "sandbox_working": false,
        ]
        if let model = state["active_model"]?.string, let length = try? config.contextLength(model: model) {
            state["active_model_context_length"] = .uint(length)
        }
        return .object(state)
    }

    static let idleAgentGroup: JSON = [
        "groupId": .string(UUID().uuidString.lowercased()), "objective": .null, "status": "idle", "finalResult": .null,
        "checkpointSummary": .null, "members": [], "activity": [], "startedAt": .null, "events": [], "sharedFindings": [],
    ]

    static let emptyUsage: JSON = .object(Dictionary(uniqueKeysWithValues: [
        "inputTokens", "outputTokens", "totalTokens", "cachedInputTokens", "cacheMeasuredInputTokens",
        "cacheUnreportedInputTokens", "cacheWriteInputTokens", "costEquivalentInputTokens", "reasoningTokens", "modelCalls",
        "transportAttempts", "estimatedCostUsd", "providerCacheDiagnosticType", "providerCacheMissReason",
        "providerCacheMissedTokens", "providerComparisonReusableTokens",
    ].map { ($0, JSON.null) }))

    /// The sandbox policy as Rust `SandboxSettingsState`.
    static func sandboxSettings(_ workspace: URL) -> JSON {
        guard let policy = try? SandboxPolicyStore(workspaceRoot: workspace).load() else { return .null }
        let workspaceMode: String
        var paths: [String] = []
        switch policy.workspaceRead {
        case .none: workspaceMode = "none"
        case .all: workspaceMode = "all"
        case .paths(let set): workspaceMode = "paths"; paths = set.sorted()
        }
        return [
            "preset": .optional(policy.preset?.rawValue), "execution_mode": .string(policy.mode.rawValue),
            "auto_approve": .bool(policy.autoApprove), "workspace_mode": .string(workspaceMode),
            "workspace_paths": .array(paths.map { .string($0) }), "scratch_writable": .bool(policy.scratchWritable),
            "network_allow": .array(policy.networkAllow.sorted { $0.host < $1.host }.map { endpoint in
                ["host": .string(endpoint.host), "port": endpoint.port.map { .int(Int($0)) } ?? .null]
            }),
            "environment": .array(policy.environment.keys.sorted().map { ["key": .string($0), "value": .string(policy.environment[$0]!)] }),
            "secret_ids": .array(policy.secretIDs.sorted().map { .string($0) }),
            "limits": [
                "wall_time_seconds": .uint(policy.limits.wallTimeSeconds), "max_stdout_bytes": .uint(policy.limits.maxStdoutBytes),
                "max_stderr_bytes": .uint(policy.limits.maxStderrBytes), "max_memory_bytes": .uint(policy.limits.maxMemoryBytes),
                "max_processes": .uint(policy.limits.maxProcesses),
            ],
        ]
    }

    /// Rust `RuntimeSettingsState`: appearance, theme choices and their palettes, the context-length override and the
    /// agent-group settings. The theme palettes and catalog are Rust's built-in themes.
    static func runtimeSettings(_ config: ConfigStore) -> JSON {
        var settings = defaultRuntimeSettings
        if let themes = try? config.themeSettings() {
            if let appearance = themes.appearance { settings["appearance"] = .string(appearance) }
            if let dark = themes.dark ?? themes.theme { settings["themeDark"] = .string(dark); settings["themeDarkResolved"] = .string(dark) }
            if let light = themes.light { settings["themeLight"] = .string(light); settings["themeLightResolved"] = .string(light) }
        }
        return settings
    }

    /// The runtime settings Rust sends for a default config (captured from the Rust gateway).
    static let defaultRuntimeSettings: JSON = JSON(parsing: #"""
    {"appearance":"auto","themeDark":"yeet","themeLight":"adwaita","themeDarkResolved":"yeet","themeLightResolved":"adwaita","themeDarkPalette":{"background":"#101010","surface":"#181818","surfaceRaised":"#222222","codeBackground":"#0c0c0c","selected":"#2c2c2c","muted":"#868686","border":"#363636","borderDim":"#222222","accent":"#529cff","accentHot":"#7ab6ff","accentWarm":"#ffb05c","warning":"#fac452","success":"#6cd28c","text":"#f2f2f2","textDim":"#bcbcbc","user":"#dcdcdc","userSurface":"#1e1e1e","error":"#ff6666"},"themeLightPalette":{"background":"#fafafa","surface":"#ffffff","surfaceRaised":"#f6f5f4","codeBackground":"#f2f2f2","selected":"#cce8ff","muted":"#5e5c64","border":"#c0bfbc","borderDim":"#dad8d5","accent":"#1a5fb4","accentHot":"#1c71d8","accentWarm":"#9141ac","warning":"#7d5300","success":"#186735","text":"#2e3436","textDim":"#5e5c64","user":"#186735","userSurface":"#d3f4e3","error":"#c01c28"},"themeCatalog":[{"id":"quiet-night","label":"Quiet Night","appearance":"dark","background":"#111113","surface":"#1a1a1d","accent":"#7ca7df","text":"#cac9d3"},{"id":"yeet","label":"Yeet","appearance":"dark","background":"#101010","surface":"#181818","accent":"#529cff","text":"#f2f2f2"},{"id":"nord","label":"Nord","appearance":"dark","background":"#2e3440","surface":"#3b4252","accent":"#88c0d0","text":"#eceff4"},{"id":"catppuccin-mocha","label":"Catppuccin Mocha","appearance":"dark","background":"#1e1e2e","surface":"#313244","accent":"#89b4fa","text":"#cdd6f4"},{"id":"rose-pine","label":"Rosé Pine","appearance":"dark","background":"#191724","surface":"#1f1d2e","accent":"#c4a7e7","text":"#e0def4"},{"id":"adwaita","label":"Adwaita","appearance":"light","background":"#fafafa","surface":"#ffffff","accent":"#1a5fb4","text":"#2e3436"},{"id":"solarized-light","label":"Solarized Light","appearance":"light","background":"#fdf6e3","surface":"#eee8d5","accent":"#268bd2","text":"#586e75"}],"themeDarkWarning":null,"themeLightWarning":null,"contextLengthOverride":null,"agentGroup":{"autoDeploy":false,"writePolicy":"single_writer"}}
    """#)!

    static func sessionSummary(_ summary: SessionSummary) -> JSON {
        ["id": .string(summary.id), "title": .string(summary.title), "updated_at": .string(summary.updatedAt.rfc3339Text),
         "model": .string(summary.model), "message_count": .int(summary.messageCount)]
    }

    /// Rust `WorkspaceSummary`: one known workspace, as the catalog reports it.
    static func workspaceSummary(_ summary: WorkspaceSummary) -> JSON {
        ["id": .string(summary.id), "path": .string(summary.path), "display_name": .string(summary.displayName),
         "updated_at": summary.updatedAt.map { JSON.string($0.rfc3339Text) } ?? .null,
         "session_count": .int(summary.sessionCount), "is_current": .bool(summary.isCurrent)]
    }

    /// Rust `WorkspaceSessionGroup`: one workspace's sessions, newest first.
    static func workspaceSessionGroup(_ group: WorkspaceSessionGroup) -> JSON {
        ["workspace_id": .string(group.workspaceId), "sessions": .array(group.sessions.map(sessionSummary))]
    }

    /// A stored conversation entry as Rust `ConversationEntry`: tool calls carry `index` and `callID`, and assistant turns
    /// `toolCalls`, as Rust writes them.
    static func normalizedEntry(_ value: JSONValue) -> JSON {
        var entry = json(value)
        switch entry["kind"]?["type"]?.string {
        case "assistant":
            if entry["kind"]?["toolCalls"] == nil { entry["kind"]?["toolCalls"] = [] }
        case "toolCall":
            if entry["kind"]?["toolCall"]?["index"] == nil { entry["kind"]?["toolCall"]?["index"] = 0 }
            let callID = entry["kind"]?["toolCall"]?["id"]
            if entry["kind"]?["toolCall"]?["callID"] == nil { entry["kind"]?["toolCall"]?["callID"] = callID }
        default:
            break
        }
        return entry
    }

    /// YeetCore's ordered `JSONValue` as GenericAI `JSON`.
    static func json(_ value: JSONValue) -> JSON {
        switch value {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .integer(let n): return .number(Double(n))
        case .unsignedInteger(let n): return .number(Double(n))
        case .double(let n): return .number(n)
        case .string(let s): return .string(s)
        case .array(let a): return .array(a.map(json))
        case .object(let members): return .object(Dictionary(members.map { ($0.key, json($0.value)) }, uniquingKeysWith: { _, b in b }))
        }
    }

    /// GenericAI `JSON` as YeetCore's `JSONValue`.
    static func jsonValue(_ value: JSON) -> JSONValue {
        switch value {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .number(let n): return n.rounded() == n && abs(n) < 1e15 ? .integer(Int64(n)) : .double(n)
        case .string(let s): return .string(s)
        case .array(let a): return .array(a.map(jsonValue))
        case .object(let o): return .object(o.keys.sorted().map { JSONMember($0, jsonValue(o[$0]!)) })
        }
    }
}
