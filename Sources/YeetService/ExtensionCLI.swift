import Foundation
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
        default:
            throw CLIError(
                "Usage: yeet extension [list|path|validate PATH|install PATH [--project] [--force]|remove ID [--project]]"
            )
        }
    }

    private func list() throws -> [String] {
        let extensions = try registry.discover()
        guard !extensions.isEmpty else { return ["No Yeet extensions installed."] }
        // Byte order, as the Rust BTreeMap iterates.
        return extensions.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.map { entry in
            let manifest = entry.value.manifest
            return [
                manifest.id,
                manifest.version,
                entry.value.scope.rawValue,
                manifest.autoStart ? "auto" : "manual",
                manifest.supportsCurrentPlatform ? "compatible" : "incompatible",
            ].joined(separator: "\t")
        }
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
