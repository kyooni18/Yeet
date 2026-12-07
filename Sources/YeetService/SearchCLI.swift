import Foundation
import YeetCore

/// `yeet search ...`, a port of Rust `web_search::run_cli`.
extension CLICommands {
    static let searchUsage = "Usage: yeet search [backend [builtin|mcp [SERVER]]|install [all|searxng|agent-reach]|status|test|path|remove [all|searxng|agent-reach]]"

    func search(_ args: [String]) async throws -> [String] {
        let store = { try ProjectSettingsStore(workspaceRoot: self.workspace) }
        do {
            switch args.first ?? "status" {
            case "backend":
                let settings = try store()
                guard args.count > 1 else {
                    let web = try settings.load().web
                    return [web.backend.serialName + (web.backend == .mcp ? " \(web.server)" : "")]
                }
                if args.count > 3 { throw CLIError("Usage: yeet search backend [builtin|mcp [SERVER]]") }
                try settings.saveWebBackend(ServiceBackend.parse(args[1]), server: args.count > 2 ? args[2] : nil)
                let web = try settings.load().web
                return ["web backend=\(web.backend.serialName)" + (web.backend == .mcp ? " server=\(web.server)" : "")]
            case "install":
                if try store().load().web.backend == .mcp {
                    throw CLIError("yeet search install is only available with backend=builtin")
                }
                return [try WebSearchSetup.install(args.count > 1 ? args[1] : "all", configDirectory: config.directory)]
            case "status":
                let web = try store().load().web
                let value = await WebSearchSetup.status(settings: web, configDirectory: config.directory)
                return [String(decoding: value.prettyData(), as: UTF8.self)]
            case "test":
                let web = try store().load().web
                return [try await WebSearchSetup.test(settings: web, configDirectory: config.directory)]
            case "path":
                return [WebSearchPaths(configDirectory: config.directory).root.path]
            case "remove", "uninstall":
                if try store().load().web.backend == .mcp {
                    throw CLIError("yeet search remove is only available with backend=builtin")
                }
                return [try await WebSearchSetup.remove(args.count > 1 ? args[1] : "all", configDirectory: config.directory)]
            default:
                throw CLIError(Self.searchUsage)
            }
        } catch let error as CLIError {
            throw error
        } catch {
            throw CLIError((error as? CustomStringConvertible)?.description ?? error.localizedDescription)
        }
    }
}
