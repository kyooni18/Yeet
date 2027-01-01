import Foundation
import GenericAI

/// Something an extension asks the interface to do.
public enum ExtensionAction: Sendable, Equatable {
    case notice(String, from: String)
    /// Send `text` as the next prompt.
    case submit(String, from: String)
    case cancel(from: String)
}

/// One running extension and its JSON-lines conversation: `yeet.extension.v2` for a version 2 manifest, which can
/// control runs, and `yeet.extension.v1` for a version 1 manifest, which watches them. See `docs/EXTENSIONS.md`.
public actor ExtensionProcess: EngineExtension {
    public nonisolated let id: String
    public nonisolated let manifest: ExtensionManifest
    private let directory: URL
    private let workspace: URL
    private let settings: [String: JSON]
    private let act: @Sendable (ExtensionAction) -> Void

    private var process: Process?
    private var writer: ExtensionWriter?
    private var pending: [Int: CheckedContinuation<JSON, Error>] = [:]
    private var nextID = 0
    private var hooks: Set<String> = []
    private var tools: [ExtensionTool] = []
    private var dead = false
    private var sequence = 0
    /// The version 1 state projection, sent when it changes.
    private var state: [String: JSON] = [:]
    /// Problems to show the user once: ignored hooks and tools, and failures.
    public private(set) var warnings: [String] = []

    struct Failure: Error, CustomStringConvertible { let description: String }

    public init(found: DiscoveredExtension, workspace: URL, settings: [String: JSON],
                act: @escaping @Sendable (ExtensionAction) -> Void) {
        manifest = found.manifest
        id = found.manifest.id
        directory = found.directory
        self.workspace = workspace
        self.settings = settings
        self.act = act
    }

    // Closing its input tells the extension to exit when the host is dropped without `stop`.
    deinit { writer?.close() }

    private var isControl: Bool { manifest.schemaVersion >= 2 }
    private var protocolName: String { "yeet.extension.v\(isControl ? 2 : 1)" }

    // MARK: Lifecycle

    public func start() async {
        guard process == nil, !dead else { return }
        do {
            try launch()
            if isControl { try await initialize() } else { sendV1("hello", [:]) }
        } catch {
            warn("did not start: \(error)")
            stop()
        }
    }

    private func launch() throws {
        func expand(_ text: String) -> String {
            text.replacingOccurrences(of: "${HOME}", with: NSHomeDirectory())
                .replacingOccurrences(of: "${workspace}", with: workspace.path)
        }
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in manifest.entry.env { environment[key] = expand(value) }
        environment["YEET_EXTENSION_PROTOCOL"] = protocolName
        environment["YEET_EXTENSION_ID"] = id
        environment["YEET_EXTENSION_DIR"] = directory.path
        environment["YEET_WORKSPACE"] = workspace.path

        let command = expand(manifest.entry.command)
        let executable: String
        if command.contains("/") {
            executable = command.hasPrefix("/") ? command : directory.appendingPathComponent(command).path
        } else {
            guard let found = HostCommand.find(command, environment: environment) else {
                throw Failure(description: "\(command) is not on PATH")
            }
            executable = found
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = manifest.entry.args.map(expand)
        process.environment = environment
        process.currentDirectoryURL = directory
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        // A version 1 extension's output was never read; reading it and dropping it would serve nothing.
        process.standardOutput = isControl ? output : FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        BrokenPipe.ignore()
        try process.run()
        self.process = process
        writer = ExtensionWriter(input.fileHandleForWriting)
        if isControl { read(output.fileHandleForReading) }
    }

    private func read(_ handle: FileHandle) {
        let (lines, continuation) = AsyncStream<Data>.makeStream()
        Thread.detachNewThread {
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: 0x0A) {
                    continuation.yield(Data(buffer[buffer.startIndex..<end]))
                    buffer.removeSubrange(buffer.startIndex...end)
                }
                if buffer.count > Self.maxLine { break }
            }
            continuation.finish()
        }
        Task { [weak self] in
            for await line in lines { await self?.receive(line) }
            await self?.closed()
        }
    }

    static let maxLine = 8 * 1024 * 1024

    private func initialize() async throws {
        let result = try await request("initialize", [
            "protocol": .string(protocolName), "workspace": .string(workspace.path), "settings": .object(settings),
            "permissions": .array(manifest.permissions.map { .string($0.rawValue) }),
        ], timeout: manifest.timeoutSeconds)
        for hook in result["hooks"]?.array?.compactMap(\.string) ?? [] {
            let needed: [String: ExtensionPermission] = [
                "prompt": .prompt, "system": .context, "request": .request, "beforeTool": .interceptTools,
                "afterTool": .interceptTools, "stop": .continue, "compact": .compaction,
            ]
            // Answering tool calls is also what `tools.override` allows, so it may subscribe to `beforeTool` alone.
            if hook == "event" || needed[hook].map(allows) == true || (hook == "beforeTool" && allows(.overrideTools)) {
                hooks.insert(hook)
            } else {
                warn("hook \(hook) ignored: \(needed[hook].map { "it needs the \($0.rawValue) permission" } ?? "unknown hook")")
            }
        }
        for tool in result["tools"]?.array ?? [] { register(tool) }
    }

    private func register(_ value: JSON) {
        guard let name = value["name"]?.string, !name.isEmpty,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            return warn("a tool with a missing or invalid name was ignored")
        }
        let replaces = value["replaces"]?.bool ?? false
        guard replaces ? allows(.overrideTools) : allows(.tools) else {
            return warn("tool \(name) ignored: it needs the \(replaces ? "tools.override" : "tools") permission")
        }
        let parameters = value["parameters"] ?? .object(["type": "object", "properties": .object([:])])
        var tool = Tool(name, value["description"]?.string ?? "", parameters: .raw(parameters))
        tool.handler = { [weak self] call in
            guard let self else { throw Failure(description: "the extension is gone") }
            return try await self.runTool(call)
        }
        tools.append(ExtensionTool(tool, replaces: replaces))
    }

    public func stop() {
        dead = true
        writer?.close()
        writer = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        failPending("the extension stopped")
    }

    private func closed() {
        guard !dead else { return }
        warn("exited")
        stop()
    }

    private func warn(_ text: String) {
        let line = "Extension \(id): \(text)"
        guard warnings.count < 20, !warnings.contains(line) else { return }
        warnings.append(line)
        act(.notice(line, from: id))
    }

    private func allows(_ permission: ExtensionPermission) -> Bool { manifest.permissions.contains(permission) }

    // MARK: Messages

    private func send(_ message: [String: JSON]) {
        writer?.write(JSON.object(message).jsonString)
    }

    private func request(_ method: String, _ params: [String: JSON], timeout: Int) async throws -> JSON {
        guard !dead, writer != nil else { throw Failure(description: "the extension is not running") }
        nextID += 1
        let number = nextID
        let timer = Task { [weak self] in
            try await Task.sleep(for: .seconds(timeout))
            await self?.give(up: number, "no answer to \(method) in \(timeout) seconds")
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[number] = continuation
                send(["id": .number(Double(number)), "method": .string(method), "params": .object(params)])
                if Task.isCancelled { give(up: number, "cancelled") }
            }
        } onCancel: {
            Task { [weak self] in await self?.give(up: number, "cancelled") }
        }
    }

    private func give(up number: Int, _ reason: String) {
        guard let continuation = pending.removeValue(forKey: number) else { return }
        send(["method": "cancelRequest", "params": ["id": .number(Double(number))]])
        continuation.resume(throwing: Failure(description: reason))
    }

    private func failPending(_ reason: String) {
        let waiting = pending
        pending = [:]
        for continuation in waiting.values { continuation.resume(throwing: Failure(description: reason)) }
    }

    private func receive(_ line: Data) {
        guard let message = JSON(parsing: String(decoding: line, as: UTF8.self)), message.object != nil else { return }
        if let method = message["method"]?.string {
            let text = message["params"]?["text"]?.string ?? ""
            switch method {
            case "notify" where !text.isEmpty: act(.notice(text, from: id))
            case "submit" where !text.isEmpty:
                if allows(.session) { act(.submit(text, from: id)) } else { warn("submit ignored: it needs the session permission") }
            case "cancel":
                if allows(.session) { act(.cancel(from: id)) } else { warn("cancel ignored: it needs the session permission") }
            default: break
            }
            return
        }
        guard let number = message["id"]?.int, let continuation = pending.removeValue(forKey: number) else { return }
        if let error = message["error"] {
            continuation.resume(throwing: Failure(description: error["message"]?.string ?? error.jsonString))
        } else {
            continuation.resume(returning: message["result"] ?? .null)
        }
    }

    /// Asks a hook the extension subscribed to. nil when it did not, or failed and is not required.
    private func ask(_ hook: String, _ run: RunInfo, _ params: [String: JSON] = [:]) async -> Swift.Result<JSON, Failure>? {
        // A required extension that died, or never started, still refuses what it was permitted to refuse.
        let guarded = hook == "prompt" ? allows(.prompt) : hook == "beforeTool" && (allows(.interceptTools) || allows(.overrideTools))
        guard hooks.contains(hook) || (manifest.required && dead && guarded) else { return nil }
        do {
            return .success(try await request(hook, params.merging(["run": Self.json(run)]) { $1 }, timeout: manifest.timeoutSeconds))
        } catch {
            if !Task.isCancelled { warn("\(hook) failed: \(error)") }
            return manifest.required ? .failure(Failure(description: "the required extension failed: \(error)")) : nil
        }
    }

    private func value(_ hook: String, _ run: RunInfo, _ params: [String: JSON] = [:]) async -> JSON? {
        guard case .success(let value) = await ask(hook, run, params) else { return nil }
        return value
    }

    private static func json(_ run: RunInfo) -> JSON {
        ["model": .string(run.model), "workspace": .string(run.workspace), "turn": .number(Double(run.turn)),
         "sessionId": run.sessionID.map { .string($0) } ?? .null]
    }

    private static func json(_ call: ToolCall) -> JSON {
        ["id": .string(call.id), "name": .string(call.name), "arguments": call.arguments]
    }

    // MARK: EngineExtension

    public func providedTools() async -> [ExtensionTool] { tools }

    private func runTool(_ call: ToolCall) async throws -> String {
        let result = try await request("tool", ["call": Self.json(call)], timeout: manifest.toolTimeoutSeconds)
        let content = result["content"]?.string ?? ""
        if result["isError"]?.bool == true { throw Failure(description: content) }
        return content
    }

    public func prompt(_ text: String, _ run: RunInfo) async -> PromptVerdict {
        switch await ask("prompt", run, ["text": .string(text)]) {
        case .success(let value):
            return PromptVerdict(text: value["text"]?.string, block: value["block"]?.string, context: value["context"]?.string)
        case .failure(let failure): return PromptVerdict(block: failure.description)
        case nil: return PromptVerdict()
        }
    }

    public func systemSections(_ run: RunInfo) async -> [String] {
        await value("system", run)?["sections"]?.array?.compactMap(\.string) ?? []
    }

    public func request(_ run: RunInfo) async -> RequestAdjustment {
        guard let value = await value("request", run) else { return RequestAdjustment() }
        return RequestAdjustment(
            model: value["model"]?.string, reasoning: value["reasoning"]?.string, temperature: value["temperature"]?.double,
            maxTokens: value["maxTokens"]?.int.flatMap { $0 > 0 ? $0 : nil },
            hiddenTools: Set(value["hiddenTools"]?.array?.compactMap(\.string) ?? []), note: value["note"]?.string)
    }

    public func beforeTool(_ call: ToolCall, _ run: RunInfo) async -> ToolVerdict {
        switch await ask("beforeTool", run, ["call": Self.json(call)]) {
        case .success(let value):
            if let reason = value["deny"]?.string, allows(.interceptTools) { return .deny(reason) }
            if let answer = value["result"], allows(.overrideTools) {
                return .respond(ToolResult(call: call, answer["content"]?.string ?? "", isError: answer["isError"]?.bool ?? false))
            }
            if let arguments = value["arguments"], arguments.object != nil, allows(.interceptTools) {
                var changed = call
                changed.arguments = arguments
                return .proceed(changed)
            }
            return .proceed(call)
        case .failure(let failure): return .deny(failure.description)
        case nil: return .proceed(call)
        }
    }

    public func afterTool(_ call: ToolCall, _ result: ToolResult, _ run: RunInfo) async -> ToolResult {
        let params: [String: JSON] = ["call": Self.json(call),
                                      "result": ["content": .string(result.text), "isError": .bool(result.isError)]]
        guard let value = await value("afterTool", run, params), value["content"] != nil || value["isError"] != nil
        else { return result }
        var changed = result
        if let content = value["content"]?.string {
            // Images and other media stay; only the text is replaced.
            changed.content = [.text(content)] + result.content.filter { if case .text = $0 { false } else { true } }
        }
        changed.isError = value["isError"]?.bool ?? result.isError
        return changed
    }

    public func beforeStop(_ reply: String, _ run: RunInfo) async -> String? {
        await value("stop", run, ["reply": .string(reply)])?["continue"]?.string
    }

    public func summarize(_ transcript: String, _ run: RunInfo) async -> String? {
        await value("compact", run, ["transcript": .string(transcript)])?["summary"]?.string
    }

    public func observe(_ observation: RunObservation, _ run: RunInfo) async {
        guard !dead else { return }
        if !isControl { return observeV1(observation, run) }
        guard hooks.contains("event") else { return }
        var params: [String: JSON] = ["run": Self.json(run)]
        switch observation {
        case .started: params["type"] = "runStarted"
        case .toolStarted(let call): params["type"] = "toolStarted"; params["call"] = Self.json(call)
        case .toolFinished(let result):
            params["type"] = "toolFinished"
            params["result"] = ["callId": .string(result.callID), "name": .string(result.name ?? ""),
                                "isError": .bool(result.isError)]
        case .turn(_, let text): params["type"] = "turn"; params["text"] = .string(text)
        case .finished(let error, let cancelled):
            params["type"] = "runFinished"
            params["error"] = error.map { .string($0) } ?? .null
            params["cancelled"] = .bool(cancelled)
        }
        send(["method": "event", "params": .object(params)])
    }

    // MARK: Version 1

    private func observeV1(_ observation: RunObservation, _ run: RunInfo) {
        guard manifest.events.contains("state") else { return }
        var next = state
        next["model"] = .string(run.model)
        next["sessionId"] = run.sessionID.map { .string($0) } ?? .null
        func activity(_ phase: String, _ title: String, _ tool: String? = nil) {
            next["activity"] = ["phase": .string(phase), "title": .string(title), "detail": tool.map { .string($0) } ?? .null]
            next["activeTool"] = tool.map { .string($0) } ?? .null
        }
        switch observation {
        case .started:
            next["isStreaming"] = true
            next["errorMessage"] = .null
            activity("thinking", "Thinking")
        case .toolStarted(let call): activity("tool", "Running \(call.name)", call.name)
        case .toolFinished: activity("thinking", "Thinking")
        case .turn: activity("responding", "Responding")
        case .finished(let error, let cancelled):
            next["isStreaming"] = false
            next["errorMessage"] = error.map { .string($0) } ?? .null
            activity(cancelled ? "interrupted" : error == nil ? "done" : "failed", cancelled ? "Interrupted" : error == nil ? "Done" : "Failed")
        }
        guard next != state else { return }
        state = next
        sendV1("state", next)
    }

    private func sendV1(_ event: String, _ payload: [String: JSON]) {
        sequence += 1
        send(["protocol": .string(protocolName), "sequence": .number(Double(sequence)),
              "timestamp": .string(ISO8601DateFormatter().string(from: Date())), "event": .string(event),
              "workspace": .string(workspace.path), "payload": .object(payload)])
    }

    // MARK: Commands

    /// Runs one of the manifest's commands. Returns the notice to show.
    public func runCommand(_ name: String, arguments: [String]) async -> String? {
        await start()
        guard !dead else { return "Extension \(id) is not running." }
        let params: [String: JSON] = ["name": .string(name), "args": .array(arguments.map { .string($0) })]
        if !isControl {
            sendV1("command", params)
            return "Sent /\(name) to \(manifest.name)."
        }
        do {
            let result = try await request("command", params, timeout: manifest.timeoutSeconds)
            if let text = result["submit"]?.string, !text.isEmpty {
                if allows(.session) { act(.submit(text, from: id)) } else { warn("submit ignored: it needs the session permission") }
            }
            return result["notice"]?.string
        } catch {
            return "Extension \(id): /\(name) failed: \(error)"
        }
    }
}

/// Writes lines to an extension on a queue of its own, so one that stops reading cannot stall a run.
private final class ExtensionWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "yeet.extension.write")

    init(_ handle: FileHandle) { self.handle = handle }

    func write(_ line: String) {
        queue.async { [handle] in try? handle.write(contentsOf: Data((line + "\n").utf8)) }
    }

    func close() {
        queue.async { [handle] in try? handle.close() }
    }
}
