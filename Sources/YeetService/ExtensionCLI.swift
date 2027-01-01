import Foundation
import GenericAI
import YeetCore

/// The `yeet extension` subcommands. It parses the words after `extension`, calls `ExtensionRegistry`, and returns the
/// lines to print. The extension rules live in the core, so this layer holds none of them.
public struct ExtensionCLI {
    public let config: ConfigStore
    public let registry: ExtensionRegistry

    public init(config: ConfigStore, workspace: URL) {
        self.config = config
        registry = ExtensionRegistry(configDirectory: config.directory, workspace: workspace)
    }

    /// Runs one subcommand. `arguments` are the words after `extension`, as `run_cli` receives them.
    public func run(_ arguments: [String]) throws -> [String] {
        try config.ensure()
        let rest = Array(arguments.dropFirst())
        switch arguments.first ?? "list" {
        case "list":
            return try list()
        case "path":
            return [registry.root(scope: .global).path]
        case "validate":
            guard let source = rest.first else { throw CLIError("Usage: yeet extension validate PATH") }
            let found = try registry.validate(source: URL(fileURLWithPath: source))
            return ["\(found.manifest.name) \(found.manifest.version) (\(found.manifest.id))", found.manifestURL.path]
        case "install":
            return try install(rest)
        case "remove":
            return try remove(rest)
        case "info": return try info(rest)
        case "enable": return try enable(rest, true)
        case "disable": return try enable(rest, false)
        case "trust": return try trust(rest, true)
        case "untrust": return try trust(rest, false)
        case "config": return try configure(rest)
        default:
            throw CLIError(Self.usage)
        }
    }

    static let usage = "Usage: yeet extension [list|path|info ID|validate PATH|install PATH [--project] [--force]"
        + "|remove ID [--project]|enable ID|disable ID|trust ID|untrust ID|config ID [KEY [VALUE|--unset]]|run COMMAND [ARGS]]"

    private var state: ExtensionStateStore { ExtensionStateStore(configDirectory: config.directory) }

    /// Runs a command of an extension outside a session, and prints what it says. Its prompts are printed, not run.
    public func runCommand(_ arguments: [String]) async throws -> [String] {
        try config.ensure()
        guard let name = arguments.first else { throw CLIError(Self.usage) }
        let lines = Lines()
        guard let host = await ExtensionHost.start(configDirectory: config.directory, workspace: registry.workspace) else {
            throw CLIError("No extension has the command /\(name)")
        }
        host.setActionHandler { action in
            switch action {
            case .notice(let text, _): lines.add(text)
            case .submit(let text, _): lines.add("prompt: \(text)")
            case .cancel: break
            }
        }
        let ran = await host.runCommand(String(name.drop { $0 == "/" }), arguments: Array(arguments.dropFirst()))
        await host.stop()
        guard let ran else { throw CLIError("No extension has the command /\(name)") }
        return lines.all + (ran.map { [$0] } ?? [])
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    private func candidates(_ id: String) throws -> [ExtensionHost.Candidate] {
        let (found, problems) = ExtensionHost.candidates(configDirectory: config.directory, workspace: registry.workspace)
        let matching = found.filter { $0.found.manifest.id == id }
        guard !matching.isEmpty else {
            throw CLIError((["extension \(id) is not installed"] + problems).joined(separator: "\n"))
        }
        return matching
    }

    private func oneID(_ args: [String]) throws -> String {
        guard args.count == 1 else { throw CLIError(Self.usage) }
        return args[0]
    }

    private func info(_ args: [String]) throws -> [String] {
        try candidates(oneID(args)).flatMap { candidate -> [String] in
            let manifest = candidate.found.manifest
            return [
                "\(manifest.name) \(manifest.version) (\(manifest.id)) · \(candidate.found.scope.rawValue) · \(candidate.status)",
                "  folder: \(candidate.found.directory.path)",
                "  runs: \(([manifest.entry.command] + manifest.entry.args).joined(separator: " "))",
                "  permissions: \(manifest.permissions.isEmpty ? "none (watches only)" : manifest.permissions.map(\.rawValue).joined(separator: ", "))",
                "  commands: \(manifest.commands.isEmpty ? "none" : manifest.commands.map { "/" + $0.name }.joined(separator: " "))",
            ]
        }
    }

    private func enable(_ args: [String], _ on: Bool) throws -> [String] {
        let id = try oneID(args)
        _ = try candidates(id)
        try state.update {
            $0.disabled.removeAll { $0 == id }
            if !on { $0.disabled.append(id) }
        }
        return ["\(on ? "Enabled" : "Disabled") extension \(id)"]
    }

    private func trust(_ args: [String], _ on: Bool) throws -> [String] {
        let id = try oneID(args)
        guard let project = try candidates(id).first(where: { $0.found.scope == .project }) else {
            throw CLIError("\(id) is a global extension; only project extensions need trust")
        }
        let directory = project.found.directory
        let digest = on ? try ExtensionStateStore.digest(of: directory) : nil
        try state.update { $0.trusted[directory.path] = digest }
        guard on else { return ["Extension \(id) is no longer trusted"] }
        return try info([id]) + ["Trusted \(id) as it is now. A change to its folder needs trust again."]
    }

    /// `config ID` shows the settings, `config ID KEY` one of them, and `config ID KEY VALUE` sets it. A value that is
    /// JSON is stored as that; anything else as a string.
    private func configure(_ args: [String]) throws -> [String] {
        guard let id = args.first, args.count <= 3 else { throw CLIError(Self.usage) }
        let manifest = try candidates(id)[0].found.manifest
        if args.count == 3 {
            let key = args[1]
            let value: JSON? = args[2] == "--unset" ? nil : JSON(parsing: args[2]) ?? .string(args[2])
            try state.update {
                var values = $0.settings[id] ?? [:]
                values[key] = value
                $0.settings[id] = values.isEmpty ? nil : values
            }
        }
        let settings = ExtensionStateStore.settings(for: manifest, in: try state.load())
        if args.count >= 2 { return [settings[args[1]]?.jsonString ?? "\(args[1]) is not set"] }
        guard !settings.isEmpty else { return ["Extension \(id) has no settings."] }
        return settings.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value.jsonString)" }
    }

    /// One line per extension, as the host chooses them: an untrusted or disabled project copy is listed beside the
    /// global one that runs in its place.
    private func list() throws -> [String] {
        let (candidates, problems) = ExtensionHost.candidates(configDirectory: config.directory, workspace: registry.workspace)
        let lines = candidates.map { candidate in
            let manifest = candidate.found.manifest
            let note: [String] = candidate.status == .disabled ? ["disabled"] : candidate.status == .untrusted ? ["untrusted"] : []
            return ([
                manifest.id,
                manifest.version,
                candidate.found.scope.rawValue,
                manifest.autoStart ? "auto" : "manual",
                manifest.supportsCurrentPlatform ? "compatible" : "incompatible",
            ] + note).joined(separator: "\t")
        } + problems
        return lines.isEmpty ? ["No Yeet extensions installed."] : lines
    }

    private func install(_ args: [String]) throws -> [String] {
        guard let source = args.first else {
            throw CLIError("Usage: yeet extension install PATH [--project] [--force]")
        }
        for value in args.dropFirst() where value != "--project" && value != "--force" {
            throw CLIError("unknown extension install option: \(value)")
        }
        let installed = try registry.install(
            source: URL(fileURLWithPath: source),
            scope: scope(project: args.contains("--project")),
            force: args.contains("--force")
        )
        // Installing is the user's own act, so a project copy they made is trusted as installed.
        if args.contains("--project") {
            let directory = registry.root(scope: .project).appendingPathComponent(installed.manifest.id)
            let digest = try ExtensionStateStore.digest(of: directory)
            try state.update { $0.trusted[directory.path] = digest }
        }
        return ["Installed \(installed.manifest.name) \(installed.manifest.version) to \(installed.destination.path)"]
    }

    private func remove(_ args: [String]) throws -> [String] {
        guard let id = args.first else { throw CLIError("Usage: yeet extension remove ID [--project]") }
        for value in args.dropFirst() where value != "--project" {
            throw CLIError("unknown extension remove option: \(value)")
        }
        try registry.remove(id: id, scope: scope(project: args.contains("--project")))
        return ["Removed extension \(id)"]
    }

    private func scope(project: Bool) -> ExtensionScope {
        project ? .project : .global
    }
}
