import Foundation
import GenericAI

/// `find_capabilities`, `activate_capability` and the read tool for activated skills, the skill half of Rust
/// `tools/capability_runtime.rs`. MCP servers and workers are not offered here yet.
///
/// Rust allocates a `skill_<name>_read_file` tool per activated skill. Swift offers one `skill_read_file` that takes the
/// skill name, so the tool list stays fixed for the whole run; it refuses skills that were not activated.
public enum SkillCapabilityTools {
    static let maxSearchResults = 8
    static let maxReadBytes = 65_536

    /// `shell` is the harness's `run_shell`, which runs skill scripts under its sandbox and approval rules. Without it
    /// `skill_run_script` is not offered.
    public static func all(registry: SkillRegistry, workspaceRoot: URL, shell: Tool? = nil) -> [Tool] {
        tools(SkillActivations(registry: registry, workspaceRoot: workspaceRoot), shell: shell)
    }

    static func tools(_ state: SkillActivations, shell: Tool?) -> [Tool] {
        [find(state), activate(state), read(state)] + (shell.map { [runScript(state, shell: $0)] } ?? [])
    }

    private static func runScript(_ state: SkillActivations, shell: Tool) -> Tool {
        Tool("skill_run_script",
             "Run a helper from an activated Skill's scripts/ under normal sandbox/approval rules.",
             parameters: schema(#"{"type":"object","properties":{"skill":{"type":"string"},"path":{"type":"string","description":"Relative script path such as scripts/check.py"},"args":{"type":"array","items":{"type":"string"},"maxItems":64},"timeoutSeconds":{"type":"integer","minimum":1,"maximum":900}},"required":["skill","path"],"additionalProperties":false}"#)) { (a: JSON) async throws -> String in
            guard let skill = a["skill"]?.string, let path = a["path"]?.string else {
                throw ArgumentError("skill_run_script requires skill and path")
            }
            var args: [String] = []
            for value in a["args"]?.array ?? [] {
                guard let arg = value.string else { throw ArgumentError("Skill script args must all be strings") }
                args.append(arg)
            }
            var call = try state.scriptCall(skill: skill, path: path, args: args)
            if let timeout = a["timeoutSeconds"] { call["timeoutSeconds"] = timeout }
            let result = await shell(ToolCall(id: "skill-script", name: "run_shell", arguments: .object(call)))
            if result.isError { throw ArgumentError(result.text) }
            return result.text
        }
    }

    private static func find(_ state: SkillActivations) -> Tool {
        Tool("find_capabilities",
             "Find up to 8 Skills matching a query; refine the query if needed. Built-in tools are not listed here.",
             parameters: schema(#"{"type":"object","properties":{"query":{"type":"string"}},"additionalProperties":false}"#)) { (a: JSON) async throws -> String in
            let query = (a["query"]?.string ?? "").lowercased()
            let values = try state.descriptors()
                .filter { query.isEmpty || $0.id.lowercased().contains(query) || $0.description.lowercased().contains(query) }
                .prefix(maxSearchResults)
                .map { ["id": $0.id, "kind": "skill", "description": String($0.description.prefix(320))] }
            return json(Array(values))
        }
    }

    private static func activate(_ state: SkillActivations) -> Tool {
        Tool("activate_capability",
             "Activate one Skill by the exact ID find_capabilities returned. Never invent IDs. Built-in tools are not activated here.",
             parameters: schema(#"{"type":"object","properties":{"capability":{"type":"string"}},"required":["capability"],"additionalProperties":false}"#)) { (a: JSON) async throws -> String in
            guard let id = a["capability"]?.string else { throw ArgumentError("missing string argument capability") }
            guard id.hasPrefix("skill:") else { throw ArgumentError("Unknown capability: \(id)") }
            return try state.activate(String(id.dropFirst("skill:".count)))
        }
    }

    private static func read(_ state: SkillActivations) -> Tool {
        Tool("skill_read_file",
             "Read a supporting file from an activated Skill by its path relative to the skill folder.",
             parameters: schema(#"{"type":"object","properties":{"skill":{"type":"string"},"path":{"type":"string"}},"required":["skill","path"],"additionalProperties":false}"#)) { (a: JSON) async throws -> String in
            guard let skill = a["skill"]?.string, let path = a["path"]?.string else {
                throw ArgumentError("skill_read_file requires skill and path")
            }
            return try state.read(skill: skill, path: path)
        }
    }

    private static func schema(_ text: String) -> Schema { .raw(JSON(parsing: text)!) }

    static func json(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// The skills activated in this harness, and the checks that guard activation.
final class SkillActivations: @unchecked Sendable {
    private let registry: SkillRegistry
    private let workspaceRoot: URL
    private let lock = NSLock()
    private var active: [String: LoadedSkill] = [:]

    init(registry: SkillRegistry, workspaceRoot: URL) {
        self.registry = registry
        self.workspaceRoot = workspaceRoot
    }

    private func disabled() -> [String] {
        (try? ProjectSettingsStore(workspaceRoot: workspaceRoot).load().capabilities.disabled) ?? []
    }

    /// Skills the model may find: not disabled in the project and not explicit-only.
    func descriptors() throws -> [(id: String, description: String)] {
        let disabled = disabled()
        return try registry.list().compactMap { summary in
            let id = "skill:\(summary.name)"
            guard !disabled.contains(id) else { return nil }
            if let loaded = try? registry.load(summary.name), loaded.allowImplicitInvocation == false { return nil }
            return (id, summary.description)
        }
    }

    /// The skill a prompt invokes with a leading `$name` token, as Rust `explicit_skill_name`.
    static func explicitName(_ input: String) -> String? {
        guard let token = input.split(whereSeparator: \.isWhitespace).first, token.hasPrefix("$") else { return nil }
        let name = String(token.dropFirst())
        guard !name.isEmpty, name.count <= 64, !(name.first!.isNumber) else { return nil }
        let valid = name.split(separator: "-", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part.allSatisfy { ($0.isASCII && $0.isLowercase) || ($0.isASCII && $0.isNumber) }
        }
        return valid ? name : nil
    }

    /// Activates a skill the user named, which explicit-only skills allow. Returns its instructions.
    func activateExplicit(_ name: String) throws -> String {
        let id = "skill:\(name)"
        if disabled().contains(id) { throw ArgumentError("Capability \(id) is disabled for this session") }
        let skill = try registry.load(name)
        lock.lock()
        active[name] = skill
        lock.unlock()
        return skill.instructions
    }

    func activate(_ name: String) throws -> String {
        let id = "skill:\(name)"
        if disabled().contains(id) { throw ArgumentError("Capability \(id) is disabled in this project's settings") }
        lock.lock()
        let already = active[name]
        lock.unlock()
        if let already {
            return SkillCapabilityTools.json(["activated": id, "alreadyActive": true, "tools": tools(for: already)])
        }
        let skill = try registry.load(name)
        if skill.allowImplicitInvocation == false {
            throw ArgumentError("Skill \(name) requires explicit user invocation with $\(name)")
        }
        lock.lock()
        active[name] = skill
        lock.unlock()
        return SkillCapabilityTools.json([
            "activated": id, "instructions": skill.instructions, "files": skill.files,
            "readTool": "skill_read_file", "tools": tools(for: skill),
        ])
    }

    private func tools(for skill: LoadedSkill) -> [String] {
        ["skill_read_file"] + (skill.files.contains { $0.hasPrefix("scripts/") } ? ["skill_run_script"] : [])
    }

    /// The `run_shell` arguments for one script of an active skill, built as Rust `run_skill_script` builds them.
    func scriptCall(skill name: String, path: String, args: [String]) throws -> [String: JSON] {
        lock.lock()
        let skill = active[name]
        lock.unlock()
        guard let skill else { throw ArgumentError("Skill \(name) is not active; call activate_capability first") }
        let relative = path.trimmingCharacters(in: .whitespaces)
        guard relative.hasPrefix("scripts/") else { throw ArgumentError("Skill script path must be under scripts/") }
        guard skill.files.contains(relative) else { throw ArgumentError("Unknown script for Skill \(name): \(relative)") }
        guard !relative.split(separator: "/").contains("..") else { throw ArgumentError("Skill script path escapes its root: \(relative)") }
        let script = skill.summary.root.appendingPathComponent(relative).path
        var invoke: [String] = []
        switch (relative as NSString).pathExtension {
        case "py": invoke.append("python3")
        case "sh", "bash": invoke.append("bash")
        case "js", "mjs", "cjs": invoke.append("node")
        default: break
        }
        invoke += [script] + args
        let command = "YEET_WORKSPACE_ROOT=\(Self.quote(workspaceRoot.path)) " + invoke.map(Self.quote).joined(separator: " ")
        return [
            "command": .string(command),
            "workingDirectory": .string(skill.summary.root.path),
            "purpose": .string("Run \(relative) from activated Skill \(name)."),
        ]
    }

    static func quote(_ value: String) -> String {
        value.isEmpty ? "''" : "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func read(skill name: String, path: String) throws -> String {
        lock.lock()
        let skill = active[name]
        lock.unlock()
        guard let skill else { throw ArgumentError("Skill \(name) is not active; call activate_capability first") }
        let root = skill.summary.root.resolvingSymlinksInPath()
        let target = root.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
        guard target.path.hasPrefix(root.path + "/") else { throw ArgumentError("Path escapes Skill \(name): \(path)") }
        let data = try Data(contentsOf: target)
        let truncated = data.count > SkillCapabilityTools.maxReadBytes
        let text = String(decoding: data.prefix(SkillCapabilityTools.maxReadBytes), as: UTF8.self)
        return truncated ? text + "\n... [truncated at \(SkillCapabilityTools.maxReadBytes) bytes]" : text
    }
}

extension Harness {
    /// Adds the skill capability tools, replacing any tool of the same name.
    /// Call after `useBuiltinTools`, so skill scripts run through its `run_shell`.
    public func useSkillCapabilities(_ registry: SkillRegistry, workspaceRoot: URL) {
        let shell = tools.first { $0.name == "run_shell" }
        let state = SkillActivations(registry: registry, workspaceRoot: workspaceRoot)
        skillActivations = state
        let built = SkillCapabilityTools.tools(state, shell: shell)
        let names = Set(built.map(\.name))
        tools = tools.filter { !names.contains($0.name) } + built
    }
}
