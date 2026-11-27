import Foundation
import YeetCore

/// A failure `yeet` prints as `yeet: <message>`.
public struct CLIError: Error, Equatable, CustomStringConvertible {
    public let message: String

    init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}

/// The subcommands of `src/cli.rs` that work on config and files: `theme`, `model` and `extension`. Each returns the
/// lines `yeet` prints, so the executable and the tests share one path. Other subcommands depend on modules that are
/// not ported yet, so they are refused by name rather than guessed at.
public struct CLICommands {
    /// The crate version from Yeet's Cargo.toml, printed by `help` and `version`.
    public static let version = "0.1.15"

    /// Subcommands `src/cli.rs` dispatches that are not ported yet. They are refused by name, not as unknown.
    private static let unportedCommands: Set<String> = [
        "doctor", "install", "uninstall", "update", "cache", "memory", "memories", "run", "agent", "auth",
        "usage", "provider", "providers", "endpoint", "endpoints", "skill", "skills",
        "mcp", "mcpserver", "search", "sandbox",
    ]

    public let config: ConfigStore
    /// The directory `yeet` was started in. Project extensions and `.yeet` settings are read from here.
    public let workspace: URL

    public init(
        config: ConfigStore,
        workspace: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) {
        self.config = config
        self.workspace = workspace.resolvingSymlinksInPath()
    }

    /// Runs one subcommand. `arguments` are the words after the program name, as `cli::run` receives them.
    public func run(_ arguments: [String]) throws -> [String] {
        let rest = Array(arguments.dropFirst())
        switch arguments.first ?? "help" {
        case "-h", "--help", "help":
            return ["yeet \(Self.version)", ""] + CLIHelp.text.components(separatedBy: "\n")
        case "-v", "--version", "version":
            return [Self.version]
        case "theme": return try theme(rest)
        case "model": return try model(rest)
        case "extension", "extensions":
            return try ExtensionCLI(config: config, workspace: workspace).run(rest)
        case let command where Self.unportedCommands.contains(command):
            throw CLIError("'\(command)' is not ported to the Swift harness yet")
        case let command:
            throw CLIError("Unknown command: \(command)")
        }
    }

    private func theme(_ args: [String]) throws -> [String] {
        switch args.first ?? "get" {
        case "get":
            let settings = try config.themeSettings()
            return [
                "appearance: \(settings.appearance ?? "auto")",
                "dark: \(settings.dark ?? "yeet")",
                "light: \(settings.light ?? "adwaita")",
            ]
        case "list":
            return ThemeResources.catalog.map { "\($0.appearance)\t\($0.id)\t\($0.label)" }
        case "set":
            // `set NAME` applies to both modes. `set MODE NAME` applies to one mode.
            guard args.count == 2 || args.count == 3 else { throw CLIError(Self.themeSetUsage) }
            let mode = args.count == 2 ? "both" : args[1]
            let value = args.count == 2 ? args[1] : args[2]
            if mode != "both" && (value == "dark" || value == "light") {
                throw CLIError(Self.themeSetUsage)
            }
            try config.setTheme(mode: mode, value: value)
            return ["\(mode): \(value)"]
        case "appearance":
            let appearance = args.dropFirst().first ?? "auto"
            try config.setAppearance(appearance)
            return [appearance]
        default:
            throw CLIError(
                "Usage: yeet theme [get|list|set [dark|light|both] NAME_OR_PATH|appearance [auto|dark|light]]"
            )
        }
    }

    private static let themeSetUsage = "Usage: yeet theme set [dark|light|both] NAME_OR_PATH"

    private func model(_ args: [String]) throws -> [String] {
        switch args.first ?? "get" {
        case "get":
            let current = try config.model()
            return [current ?? "<not set>"]
        case "set":
            guard args.count > 1 else { throw CLIError("Usage: yeet model set provider/model") }
            return [try config.setModel(args[1])]
        case "context":
            return try modelContext(Array(args.dropFirst()))
        default:
            throw CLIError("Usage: yeet model [get|set provider/model|context ...]")
        }
    }

    private func modelContext(_ args: [String]) throws -> [String] {
        switch args.first ?? "get" {
        case "get":
            let model = try targetModel(args.dropFirst().first)
            if let length = try config.contextLengthOverride(model: model) {
                return ["\(model)\t\(length)\tmanual"]
            }
            if let length = try config.contextLength(model: model) {
                return ["\(model)\t\(length)\tauto"]
            }
            return ["\(model)\tunknown\tauto"]
        case "set":
            let model: String
            let value: String
            if args.count >= 3 {
                model = try ConfigStore.validateModelID(args[1])
                value = args[2]
            } else if args.count == 2 {
                model = try targetModel(nil)
                value = args[1]
            } else {
                throw CLIError("Usage: yeet model context set [provider/model] length")
            }
            let length = try ConfigStore.parseContextLength(value)
            try config.setContextLengthOverride(model: model, length: length)
            return ["\(model)\t\(length)\tmanual"]
        case "auto", "reset":
            let model = try targetModel(args.dropFirst().first)
            try config.setContextLengthOverride(model: model, length: nil)
            return ["\(model)\tauto"]
        default:
            throw CLIError(
                "Usage: yeet model context [get [provider/model]|set [provider/model] length|auto [provider/model]]"
            )
        }
    }

    /// The model named on the command line, or the configured one when none is named.
    private func targetModel(_ value: String?) throws -> String {
        if let value {
            return try ConfigStore.validateModelID(value)
        }
        guard let model = try config.model() else {
            throw CLIError("No model is configured")
        }
        return model
    }
}
