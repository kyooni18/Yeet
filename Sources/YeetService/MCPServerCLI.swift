import Foundation
import YeetCore

extension CLICommands {
    /// `yeet mcpserver ...` (Rust `mcp_server::daemon::run_cli`).
    func mcpserver(_ args: [String]) async throws -> [String] {
        guard let subcommand = args.first else { return try mcpServerStart([]) }
        let rest = Array(args.dropFirst())
        switch subcommand {
        case "help", "-h", "--help": return MCPDaemon.help.components(separatedBy: "\n")
        case "stdio":
            try await mcpServerStdio(rest)
            return []
        case "stdio-config": return try mcpServerStdioConfig(rest)
        case "start": return try mcpServerStart(rest)
        case "run": return try await mcpServerRun(rest)
        case "restart": return try mcpServerRestart(rest)
        case "status": return try mcpServerStatus(rest)
        case "stop": return try mcpServerStop(rest)
        case "list": return try mcpServerList(rest)
        case "config": return try mcpServerConfig(rest)
        case "attach": return try mcpServerAttach(rest)
        case "detach": return try mcpServerDetach(rest)
        case "attachments", "external": return try mcpServerAttachments(rest)
        case "import": return try mcpServerImport(rest)
        case "auth": return try mcpServerAuth(rest)
        case "__supervisor", "__daemon":
            try await MCPDaemon(config: config).runDaemon(port: try MCPDaemon.parsePortOnly(rest))
            return []
        default:
            throw CLIError("unknown mcpserver command: \(subcommand)\n\n\(MCPDaemon.help)")
        }
    }

    func mcpServerStdio(_ args: [String]) async throws {
        let launch = try MCPDaemon.currentWorkspace()
        let (workspace, restrict) = try YeetMCPServer.parseWorkspaceOptions(args, base: launch)
        let server = YeetMCPServer(defaultWorkspace: workspace ?? launch, restrictWorkspace: restrict, configDirectory: config.directory)
        BrokenPipe.ignore()
        let launchParent = getppid()
        let started = Date()
        let input = MCPStdioReader()
        while true {
            switch await input.next(timeout: 1) {
            case .line(let line):
                input.sawInput = true
                if let response = await server.handleText(line) {
                    var data = response.compactData()
                    data.append(0x0A)
                    do { try FileHandle.standardOutput.write(contentsOf: data) } catch { return }
                }
            case .eof: return
            case .timeout:
                let parent = getppid()
                if (launchParent > 1 && parent != launchParent)
                    || (launchParent == 1 && !input.sawInput && Date().timeIntervalSince(started) >= 3) { return }
            }
        }
    }

    func mcpServerStdioConfig(_ args: [String]) throws -> [String] {
        let launch = try MCPDaemon.currentWorkspace()
        let (workspace, restrict) = try YeetMCPServer.parseWorkspaceOptions(args, base: launch)
        let executable = MCPDaemon.executablePath()
        var commandArgs: [JSONValue] = [.string("mcpserver"), .string("stdio")]
        if let workspace { commandArgs += [.string("--workspace"), .string(workspace.path)] }
        if restrict { commandArgs.append(.string("--restrict-workspace")) }
        let value = obj(("command", .string(executable)), ("args", .array(commandArgs)))
        return [String(decoding: value.prettyData(), as: UTF8.self)]
    }
}

/// Reads stdin lines on a background thread, so the server can notice an orphaned parent while waiting.
final class MCPStdioReader: @unchecked Sendable {
    enum Event { case line(String), eof, timeout }
    private let lock = NSCondition()
    private var queue: [String] = []
    private var finished = false
    var sawInput = false

    init() {
        let thread = Thread { [self] in
            while let line = readLine(strippingNewline: true) {
                lock.lock(); queue.append(line); lock.signal(); lock.unlock()
            }
            lock.lock(); finished = true; lock.signal(); lock.unlock()
        }
        thread.start()
    }

    func next(timeout: TimeInterval) async -> Event {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [self] in
                lock.lock(); defer { lock.unlock() }
                let deadline = Date().addingTimeInterval(timeout)
                while queue.isEmpty && !finished {
                    if !lock.wait(until: deadline) { break }
                }
                if !queue.isEmpty { continuation.resume(returning: .line(queue.removeFirst())) }
                else if finished { continuation.resume(returning: .eof) }
                else { continuation.resume(returning: .timeout) }
            }
        }
    }
}
