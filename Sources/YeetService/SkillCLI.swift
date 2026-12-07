import Foundation
import YeetCore

extension CLICommands {
    /// `yeet skill show|read|validate|install|remove`, as `skill` in `src/cli.rs`.
    func skillFiles(_ args: [String]) throws -> [String] {
        let registry = SkillRegistry.fromEnvironment(configDirectory: config.directory, projectRoot: workspace)
        func arg(_ index: Int, _ usage: String) throws -> String {
            guard index < args.count else { throw CLIError(usage) }
            return args[index]
        }
        do {
            switch args[0] {
            case "show":
                return [try registry.load(try arg(1, "Usage: yeet skill show name")).instructions]
            case "read":
                guard args.count >= 3 else { throw CLIError("Usage: yeet skill read name path") }
                return [try registry.readFile(skill: args[1], path: args[2])]
            case "validate":
                return try registry.validate(try arg(1, "Usage: yeet skill validate path")).map { "\($0.name)\t\($0.description)" }
            case "install":
                return try registry.install(try arg(1, "Usage: yeet skill install path|git-url|zip")).map { "installed\t\($0)" }
            default:
                return [try registry.remove(try arg(1, "Usage: yeet skill remove name")) ? "removed" : "not found"]
            }
        } catch let error as SkillError {
            throw CLIError("Error: \(error.description)")
        }
    }
}
