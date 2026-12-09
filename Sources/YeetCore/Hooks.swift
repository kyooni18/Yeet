import Foundation

/// User-configured command hooks (`<config dir>/hooks.json`), matching Rust `Harness/agent/hooks.rs`.
/// Only the global config directory is read, so a repository can never make Yeet run its commands.
public struct HookEngine: Sendable {
    public enum Event: String, Sendable, CaseIterable {
        case userPromptSubmit = "UserPromptSubmit"
        case postToolRound = "PostToolRound"
        case stop = "Stop"
    }

    public struct Definition: Sendable, Codable, Equatable {
        public var command: String
        public var timeoutSecs: Int?
        public var minIntervalSecs: Int?

        public init(command: String, timeoutSecs: Int? = nil, minIntervalSecs: Int? = nil) {
            self.command = command
            self.timeoutSecs = timeoutSecs
            self.minIntervalSecs = minIntervalSecs
        }
    }

    private struct HookFile: Codable {
        var hooks: [String: [Definition]] = [:]
    }

    private struct Entry: Sendable {
        let def: Definition
        var lastRun: Date?
        var lastOutput: String?
    }

    public static let defaultTimeoutSeconds: Int = 5
    public static let maxOutputBytes: Int = 8 * 1024
    public static let stopContinuationLimit: Int = 3

    private var entries: [Event: [Entry]] = [:]

    public init() {}

    /// Loads `hooks.json` from `configDirectory`. A missing or invalid file means no hooks.
    public static func load(from configDirectory: URL) -> HookEngine {
        let url = configDirectory.appendingPathComponent("hooks.json")
        guard let data = try? Data(contentsOf: url) else { return HookEngine() }
        return (try? parse(data)) ?? HookEngine()
    }

    public static func parse(_ data: Data) throws -> HookEngine {
        let file = try JSONDecoder().decode(HookFile.self, from: data)
        var engine = HookEngine()
        for event in Event.allCases {
            if let defs = file.hooks[event.rawValue] {
                engine.entries[event] = defs
                    .filter { !$0.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .map { Entry(def: $0, lastRun: nil, lastOutput: nil) }
            }
        }
        return engine
    }

    /// Runs the event's hooks and returns their combined new output, if any.
    public mutating func run(_ event: Event, cwd: String, sessionId: String? = nil) -> String? {
        guard var list = entries[event], !list.isEmpty else { return nil }
        var payload: [String: Any] = ["event": event.rawValue, "cwd": cwd]
        if let sessionId { payload["sessionId"] = sessionId }
        else { payload["sessionId"] = NSNull() }
        let inputData = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        var outputs: [String] = []
        for index in list.indices {
            let now = Date()
            if let last = list[index].lastRun, let minSecs = list[index].def.minIntervalSecs,
               now.timeIntervalSince(last) < TimeInterval(minSecs) {
                continue
            }
            list[index].lastRun = now
            let timeout = max(1, list[index].def.timeoutSecs ?? Self.defaultTimeoutSeconds)
            guard let output = Self.runCommand(list[index].def.command, cwd: cwd, input: inputData, timeoutSeconds: timeout) else {
                continue
            }
            if output.isEmpty {
                list[index].lastOutput = nil
            } else if list[index].lastOutput != output {
                list[index].lastOutput = output
                outputs.append(output)
            }
        }
        entries[event] = list
        return outputs.isEmpty ? nil : outputs.joined(separator: "\n")
    }

    private static func runCommand(_ command: String, cwd: String, input: Data, timeoutSeconds: Int) -> String? {
        let process = Process()
        #if os(Windows)
        // Git for Windows' bash keeps POSIX hook scripts working; PowerShell otherwise.
        if let bash = ShellJobs.gitBash {
            process.executableURL = URL(fileURLWithPath: bash)
            process.arguments = ["--noprofile", "--norc", "-c", command]
        } else if let ps = HostCommand.find("pwsh.exe") ?? HostCommand.find("powershell.exe") {
            process.executableURL = URL(fileURLWithPath: ps)
            process.arguments = ["-NoLogo", "-NonInteractive", "-NoProfile", "-Command", command]
        } else {
            return nil
        }
        #else
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        #endif
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        BrokenPipe.ignore()
        // A hook may exit without reading stdin; the non-throwing write traps on EPIPE.
        try? stdinPipe.fileHandleForWriting.write(contentsOf: input)
        try? stdinPipe.fileHandleForWriting.close()

        let box = OutputBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let handle = stdoutPipe.fileHandleForReading
            var collected = Data()
            while collected.count < maxOutputBytes {
                let chunk = handle.readData(ofLength: min(4096, maxOutputBytes - collected.count))
                if chunk.isEmpty { break }
                collected.append(chunk)
            }
            try? handle.close()
            box.set(collected)
            group.leave()
        }

        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        if process.isRunning {
            #if os(Windows)
            ShellJobs.taskkill(process.processIdentifier)
            #else
            process.terminate()
            Thread.sleep(forTimeInterval: 0.05)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            #endif
            process.waitUntilExit()
            return nil
        }
        process.waitUntilExit()
        _ = group.wait(timeout: .now() + .seconds(1))
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: box.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        var data: Data { lock.withLock { storage } }
        func set(_ d: Data) { lock.withLock { storage = d } }
    }
}
