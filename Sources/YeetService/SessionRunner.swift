import Foundation
import GenericAI
import YeetCore

/// Live text and tool activity, followed by the run outcome.
public enum RunUpdate: Sendable, Equatable {
    /// The id the assistant entry streaming next will be saved under, sent before its first text chunk.
    case assistantStarted(String)
    case text(String)
    /// What a running tool call shows meanwhile. It is not saved.
    case toolProgress(ToolProgress)
    /// The streamed reply was dropped, so the text shown so far is cleared.
    case discardText
    /// A transcript snapshot after a tool starts or finishes. Any preceding streamed text is now in the snapshot.
    case transcript([JSONValue])
    case settled(RunOutcome)
}

/// How a run ended, and the session it wrote.
public struct RunOutcome: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case completed
        case cancelled
        case failed(String)
    }

    public let sessionID: String
    public let status: Status
    /// Says why the final reply was cut off, when it was.
    public let cutOff: String?

    public init(sessionID: String, status: Status, cutOff: String? = nil) {
        self.sessionID = sessionID
        self.status = status
        self.cutOff = cutOff
    }
}

/// Why a run did not start. Nothing is written when a run is refused.
/// A `/cd` or `/workspace` path that cannot be used. Its message is the notice text.
public struct EnvironmentError: Error, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

public enum SessionRunnerError: Error, CustomStringConvertible {
    case busy
    case emptyPrompt

    public var description: String {
        switch self {
        case .busy: "A run is already in progress"
        case .emptyPrompt: "The prompt is empty"
        }
    }
}

/// Starts a prompt as a new session, or as the next turn of an existing one, and streams its reply. The prompt is saved
/// before the reply starts, and the reply is saved when the run settles, so a session keeps what was said even when the
/// run fails or is cancelled. The tools offered to a run are the harness's own (`Harness.useBuiltinTools`).
public actor SessionRunner {
    private let harness: Harness
    private let store: SessionStore
    private let workspace: URL
    private let runs: RunManager
    private var liveUsage: (id: String, snapshot: SessionUsage)?

    public func usage(for sessionID: String) -> SessionUsage? {
        liveUsage?.id == sessionID ? liveUsage?.snapshot : nil
    }

    public init(harness: Harness, store: SessionStore, workspace: URL, runs: RunManager = RunManager()) {
        self.harness = harness
        self.store = store
        self.workspace = workspace
        self.runs = runs
    }

    /// True while a run holds the slot, including after a cancel and until the run settles.
    public nonisolated var isBusy: Bool { runs.isBusy }

    /// Asks the active run to stop. It settles on its own and reports `.cancelled`.
    public nonisolated func cancel() {
        runs.cancelActive()
    }

    /// Starts a run for `prompt` and returns the id of the session it writes to. With `sessionID`, the prompt is the next turn
    /// of that session, and the model reads its earlier turns first; without it, the prompt starts a new session. Each text
    /// chunk, then the settlement, goes to `onUpdate`. Throws before anything is written when the prompt is empty, another
    /// run holds the slot or the session (possibly from another process), no model is configured, or the session cannot be
    /// loaded.
    /// `goalMode`, when given, sets the session's Goal mode before the run starts, so a new conversation can start as a goal.
    /// `images` go with this prompt to the model. They are not kept in the conversation, so later turns do not resend them.
    public func start(_ prompt: String, in sessionID: String? = nil, goalMode: Bool? = nil, infiniteGoal: Bool = false,
                      images: [Media] = [],
                      onUpdate: @escaping @Sendable (RunUpdate) -> Void) async throws -> String {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SessionRunnerError.emptyPrompt }
        guard let token = runs.admit(UUID().uuidString.lowercased()) else { throw SessionRunnerError.busy }
        do {
            let newID = UUID().uuidString.lowercased()
            // The claim comes before the session is read: while another process holds it, that run is still writing the session.
            let claim = try await store.claimRun(sessionID ?? newID)
            var previous: StoredSession?
            if let sessionID {
                previous = try await store.load(sessionID)
            }
            // A continued session keeps its own model, and a new session takes the configured default.
            var model: String? = await harness.settings.defaultModel
            if let kept = previous?.model, !kept.isEmpty {
                model = kept
            }
            guard let model else { throw Harness.HarnessError.noModel }
            try await store.prepare()
            let now = SessionTimestamp.now()
            var session: StoredSession
            if let previous {
                session = previous
            } else {
                let workspaceId = try SessionWorkspace.ensureId(at: workspace)
                session = StoredSession(
                    id: newID, title: Self.title(for: prompt), createdAt: now, updatedAt: now,
                    workspaceRoot: workspace.path, model: model, workspaceId: workspaceId)
            }
            session.updatedAt = now
            if let goalMode { session.autonomyMode = goalMode ? (infiniteGoal ? .infinite : .goal) : .manual }
            let userID = UUID().uuidString.lowercased()
            let conversationStart = session.conversation.count
            session.conversation.append(Self.entry("user", id: userID, [JSONMember("content", .string(prompt))]))
            // The run record is saved before the reply starts, so a run that never settles is still on disk.
            session.startRun(id: token.id, model: model, conversationStart: conversationStart, userEntryID: userID, now: now)
            try await store.save(session)
            if let goalMode { try await store.setGoalMode(session.id, enabled: goalMode) }
            let saved = session
            token.attach(Task { await self.execute(token, claim: claim, session: saved, images: images, onUpdate: onUpdate) })
            return saved.id
        } catch {
            runs.release(token)
            throw error
        }
    }

    /// Sets a saved session's Goal flag and autonomy mode (`/goal on|off|infinite`). The flag always applies, so `/goal off`
    /// stops a running goal after its current step. The autonomy mode is saved with the session, which a running reply
    /// owns, so while one runs it is left as is and the result is false.
    @discardableResult
    public func setGoal(_ sessionID: String, enabled: Bool, infinite: Bool) async throws -> Bool {
        try await store.setGoalMode(sessionID, enabled: enabled)
        guard let token = runs.admit(UUID().uuidString.lowercased()) else { return false }
        defer { runs.release(token) }
        guard let claim = try? await store.claimRun(sessionID, retrying: false) else { return false }
        defer { claim.release() }
        var session = try await store.load(sessionID)
        let mode: AutonomyMode = enabled ? (infinite ? .infinite : .goal) : .manual
        if session.autonomyMode != mode {
            session.autonomyMode = mode
            try await store.save(session)
        }
        return true
    }

    /// A change `/cd` or `/workspace` makes to a session's environment.
    public enum EnvironmentChange: Sendable {
        case workingDirectory(String)
        case addRoot(String)
        case removeRoot(String)
        case reset
    }

    /// The session's environment as `/workspace` reports it (Rust `session_environment_report`).
    public func environmentReport(_ sessionID: String) async throws -> String {
        let environment = try await environment(sessionID)
        let roots = environment.roots.isEmpty ? "  (none)" : environment.roots.map { "  " + $0 }.joined(separator: "\n")
        return "Primary workspace: \(workspace.path)\nSession cwd: \(environment.workingDirectory)\nContext roots:\n\(roots)"
    }

    /// A saved session's working directory and extra context roots.
    public func environment(_ sessionID: String) async throws -> (workingDirectory: String, roots: [String]) {
        let session = try await store.load(sessionID)
        return (session.workingDirectory ?? workspace.path, session.contextRoots)
    }

    /// Changes a saved session's working directory or context roots, as Rust `set_working_directory` and `add_context_root`
    /// do: a relative path resolves from the session's working directory, and a new working directory outside every root
    /// becomes a root. Refused while a run holds the session. Returns the notice.
    public func changeEnvironment(_ sessionID: String, _ change: EnvironmentChange) async throws -> String {
        guard let token = runs.admit(UUID().uuidString.lowercased()) else { throw SessionRunnerError.busy }
        defer { runs.release(token) }
        let claim = try await store.claimRun(sessionID, retrying: false)
        defer { claim.release() }
        var session = try await store.load(sessionID)
        let base = URL(fileURLWithPath: session.workingDirectory ?? workspace.path)
        func resolve(_ path: String) throws -> URL {
            let expanded = (path as NSString).expandingTildeInPath
            let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : base.appendingPathComponent(expanded)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw EnvironmentError("Not a directory: \(url.path)")
            }
            return url.resolvingSymlinksInPath().standardizedFileURL
        }
        func covered(_ url: URL) -> Bool {
            ([workspace.resolvingSymlinksInPath().path] + session.contextRoots).contains { url.path == $0 || url.path.hasPrefix($0 + "/") }
        }
        let notice: String
        switch change {
        case .workingDirectory(let path):
            let url = try resolve(path)
            if !covered(url) { session.contextRoots.append(url.path) }
            session.workingDirectory = url.path
            notice = "Session cwd: \(url.path)"
        case .addRoot(let path):
            let url = try resolve(path)
            if !session.contextRoots.contains(url.path) { session.contextRoots.append(url.path) }
            notice = "Added context root: \(url.path)"
        case .removeRoot(let path):
            let expanded = (path as NSString).expandingTildeInPath
            let target = expanded.hasPrefix("/") ? expanded : base.appendingPathComponent(expanded).standardizedFileURL.path
            let resolved = URL(fileURLWithPath: target).resolvingSymlinksInPath().path
            guard let index = session.contextRoots.firstIndex(where: { $0 == target || $0 == resolved }) else {
                return "Not a context root: \(path)"
            }
            let removed = session.contextRoots.remove(at: index)
            if let cwd = session.workingDirectory, cwd == removed || cwd.hasPrefix(removed + "/") { session.workingDirectory = nil }
            notice = "Removed context root: \(removed)"
        case .reset:
            session.workingDirectory = nil
            session.contextRoots = []
            notice = "Session cwd: \(workspace.path) (context roots cleared)"
        }
        try await store.save(session)
        return notice
    }

    /// Compacts a saved session now, as `/compact` asks, and returns the notice to show. Refused while a run holds the
    /// session. Nothing is written when there is too little conversation to compact.
    public func compact(_ sessionID: String) async throws -> String {
        guard let token = runs.admit(UUID().uuidString.lowercased()) else { throw SessionRunnerError.busy }
        defer { runs.release(token) }
        let claim = try await store.claimRun(sessionID, retrying: false)
        defer { claim.release() }
        var session = try await store.load(sessionID)
        if ClaudeCode.model(from: session.model) != nil { return "Claude Code compacts its own context." }
        let contextArchive = try store.contextArchive(for: session.id)
        guard let checkpoint = try await harness.compactionCheckpoint(session.messages, model: session.model,
                                                                     archive: contextArchive) else {
            return "Nothing to compact yet."
        }
        session.conversation.append(Self.compactionEntry(checkpoint))
        session.updatedAt = SessionTimestamp.now()
        try await store.save(session)
        return "Compacted earlier conversation (~\(checkpoint.beforeTokens) → ~\(checkpoint.afterTokens) tokens)."
    }

    /// Streams the reply, saves it, and then settles the run. The slot is released before the settlement is reported, so a
    /// caller that starts a run on receiving it finds the slot free. The conversation already ends with the prompt, so its
    /// messages are the whole request.
    private func execute(_ token: RunToken, claim: SessionRunClaim, session start: StoredSession, images: [Media] = [],
                         onUpdate: @escaping @Sendable (RunUpdate) -> Void) async {
        var session = start
        var streamed = ""
        var finalText: String?
        var roundText = ""
        // A continued reply arrives in several turns but is saved and shown as one. `carried` waits for the next turn,
        // and `prefix` is what came before the text of the current one.
        var carried = ""
        var prefix = ""
        // Says that the final reply was cut off; saved after it.
        var cutNotice: String?
        // The streamed reply of each round is saved under this id, announced before its first chunk.
        var roundID = UUID().uuidString.lowercased()
        var toolCalls: [String: ToolActivity] = [:]
        // Rust's per-run activity entry: what the run is doing now, kept in the session (thinking, responding, tool, done).
        let activityID = UUID().uuidString.lowercased()
        var activityIndex: Int?
        func setActivity(_ phase: String, _ title: String, _ detail: String? = nil) {
            let entry = Self.activityEntry(id: activityID, runID: token.id, phase: phase, title: title, detail: detail)
            if let index = activityIndex { session.conversation[index] = entry } else {
                activityIndex = session.conversation.count
                session.conversation.append(entry)
            }
        }
        // The model transcript so far, saved with the session at each step, so a run that crashes keeps its tool work.
        var running: [Message] = []
        // The session is saved at each step, so a client that switches back or reattaches mid-run sees the work so far.
        func persist(_ snapshot: StoredSession) async { try? await store.save(snapshot) }
        setActivity("thinking", "Thinking")
        onUpdate(.transcript(session.conversation))
        var failure: String?
        var lastHistory: [Message]?
        var inputHistory: [Message] = []
        var logFailure: String?
        let contextArchive = (try? store.contextArchive(for: session.id)) ?? ContextWindowArchive(root: nil)
        let sid = session.id
        let sessionStore = store
        var goal: GoalRun? = nil
        do {
            try Task.checkCancellation()
            // A conversation over its budget is compacted before the turn, and the checkpoint is saved with the session,
            // so later turns replay the summary instead of compacting the whole conversation again.
            let model = session.model
            if await harness.needsCompaction(session.messages(excludingEntry: activityID), model: model) {
                do {
                    if let checkpoint = try await harness.compactionCheckpoint(
                        session.messages(excludingEntry: activityID), model: model, archive: contextArchive) {
                        session.conversation.append(Self.compactionEntry(checkpoint))
                        onUpdate(.transcript(session.conversation))
                        await logEvent("agent-compacted", session.id, token.id, [
                            JSONMember("beforeTokens", .integer(Int64(checkpoint.beforeTokens))),
                            JSONMember("afterTokens", .integer(Int64(checkpoint.afterTokens))),
                        ], failure: &logFailure)
                    }
                } catch {
                    // The run's own rollover still bounds the request, so a failed compaction does not fail the turn.
                    await logEvent("agent-compaction-failed", session.id, token.id, [
                        JSONMember("error", .string(String(describing: error))),
                    ], failure: &logFailure)
                }
            }
            // Goal mode (Rust `goal_mode`): each finished reply is a checkpoint. A strict judge reads the run's tool
            // observations; until it accepts, the run goes on with its feedback, and two blocked verdicts pause it.
            // The job resumes across runs: a new prompt to a live goal amends it instead of starting over.
            if (try? await store.goalMode(session.id)) == true {
                let prompt = session.messages(excludingEntry: activityID).last(where: { $0.role == .user })?.text ?? ""
                goal = GoalRun.start(previous: await store.goalJob(session.id), input: prompt)
                try? await store.saveGoalJob(session.id, goal!)
            }
            await harness.setSessionEnvironment(workingDirectory: session.workingDirectory, contextRoots: session.contextRoots)
            let artifacts = try store.artifacts(for: session.id)
            let infinite = session.autonomyMode == .infinite
            var input = session.messages(excludingEntry: activityID)
            inputHistory = input
            if !images.isEmpty, let last = input.indices.last, input[last].role == .user {
                input[last] = Message(.user, parts: input[last].parts + images.map { .media($0) })
            }
            epochs: while true {
                var finished: Harness.Result?
                lastHistory = nil
                running = input
                // The run's tasks inherit the conversation id, which `opencode-go` sends with each request.
                let gate: (@Sendable () async -> Bool)?
                if goal == nil {
                    gate = nil
                } else {
                    let goalStore = sessionStore
                    let goalSession = sid
                    gate = { (try? await goalStore.goalMode(goalSession)) == true }
                }
                let events = await OpenCodeGo.$conversation.withValue("yeet-\(session.id)") {
                    await RunInfo.$currentSessionID.withValue(sid) {
                        await harness.run(input, model: session.model, artifacts: artifacts, context: contextArchive,
                                          retryLimit: infinite ? Int.max : nil, retryGate: gate)
                    }
                }
                for try await event in events {
                    // A cancelled stream can end without throwing, so the flag is checked at every event.
                    if token.isCancelled { break }
                    switch event {
                    case .text(let chunk):
                        if streamed.isEmpty {
                            onUpdate(.assistantStarted(roundID))
                            setActivity("responding", "Responding")
                        }
                        streamed += chunk
                        onUpdate(.text(chunk))
                    case .discardText:
                        // Only the last turn's text goes; the parts it continued stay.
                        streamed = prefix
                        roundText = prefix
                        carried = prefix
                        onUpdate(.discardText)
                        if !prefix.isEmpty { onUpdate(.text(prefix)) }
                        await logEvent("agent-text-discarded", session.id, token.id, [], failure: &logFailure)
                    case .retrying(let attempt, let limit, let delay, let error):
                        if var current = goal {
                            current.markRecovering(error)
                            goal = current
                            try? await store.saveGoalJob(session.id, current)
                        }
                        let seconds = String(format: "%.1fs", delay)
                        let limitText = limit == Int.max ? "" : " of \(limit)"
                        setActivity("retrying", "API · retrying", "Retry \(attempt)\(limitText) · retry in \(seconds) · \(error)")
                        onUpdate(.transcript(session.conversation))
                        await persist(session)
                        await logEvent("agent-goal-retry", session.id, token.id, [
                            JSONMember("attempt", .integer(Int64(attempt))),
                            JSONMember("delayMs", .integer(Int64(delay * 1_000))),
                            JSONMember("error", .string(error)),
                        ], failure: &logFailure)
                    case .toolCall(let call):
                        if !roundText.isEmpty {
                            session.conversation.append(Self.assistantEntry(roundText, id: roundID))
                            roundID = UUID().uuidString.lowercased()
                        }
                        roundText = ""
                        streamed = ""
                        carried = ""
                        prefix = ""
                        let activity = ToolActivity(index: session.conversation.count, callID: call.id, name: call.name,
                                                    arguments: call.arguments.jsonString)
                        let labels = Self.toolLabels(call.name)
                        setActivity("tool", labels.active, Self.toolDetail(call.arguments))
                        toolCalls[call.id] = activity
                        session.conversation.append(activity.entry(status: "running"))
                        onUpdate(.transcript(session.conversation))
                        if !running.isEmpty { session.modelHistory = ModelHistory.encode(running) }
                        await persist(session)
                        let fields = [JSONMember("id", .string(call.id)), JSONMember("name", .string(call.name))]
                        await logEvent("agent-tool-call", session.id, token.id, [JSONMember("call", .object(fields))],
                                       failure: &logFailure)
                    case .toolProgress(let progress):
                        toolCalls[progress.callID]?.outputTail = progress.lines
                        onUpdate(.toolProgress(progress))
                    case .toolRecord(let callID, let record):
                        toolCalls[callID]?.record = record
                    case .toolResult(let result):
                        if !result.isError { goal?.recordProgress() }
                        if let last = running.last, last.role == .tool { running[running.count - 1].parts.append(.toolResult(result)) }
                        else { running.append(.tool(result)) }
                        if let activity = toolCalls.removeValue(forKey: result.callID) {
                            session.conversation[activity.index] = activity.entry(
                                status: result.isError ? "failed" : "completed", output: result.text)
                            setActivity("thinking", "Thinking")
                            onUpdate(.transcript(session.conversation))
                            if !running.isEmpty { session.modelHistory = ModelHistory.encode(running) }
                        await persist(session)
                        }
                        await logEvent("agent-tool-finished", session.id, token.id, [
                            JSONMember("callId", .string(result.callID)), JSONMember("succeeded", .bool(!result.isError)),
                        ], failure: &logFailure)
                    case .turn(let number, let response):
                        let usage = response.usage
                        session.recordTurnUsage(usage)
                        // The last request's input represents the active prompt, never the sum of all requests.
                        let context = usage.inputTokens > 0 ? usage.inputTokens : liveUsage?.snapshot.context
                        liveUsage = (sid, session.usageSnapshot(context: context))
                        prefix = carried
                        carried = ""
                        roundText = prefix + response.message.text
                        if !response.message.parts.isEmpty { running.append(response.message) }
                        await logEvent("agent-model-turn", session.id, token.id, [JSONMember("turn", .integer(Int64(number)))],
                                       failure: &logFailure)
                    case .compacted(let before, let after):
                        liveUsage = (sid, session.usageSnapshot(context: after))
                        await logEvent("agent-compacted", session.id, token.id, [
                            JSONMember("beforeTokens", .integer(Int64(before))), JSONMember("afterTokens", .integer(Int64(after))),
                        ], failure: &logFailure)
                    case .cutOff(let cut, let continuing):
                        if continuing { carried = roundText } else { cutNotice = "\(cut)." }
                        await logEvent("agent-reply-cut-off", session.id, token.id, [
                            JSONMember("reason", .string(cut.description)), JSONMember("continuing", .bool(continuing)),
                        ], failure: &logFailure)
                    case .finished(let result):
                        finalText = result.messages.last(where: { $0.role == .assistant }).map { prefix + $0.text }
                        finished = result
                        lastHistory = result.messages
                    default:
                        break
                    }
                }

                guard let run = goal, let result = finished, !token.isCancelled else { break epochs }
                // The checkpoint's reply is kept before the verdict, so the transcript reads in order.
                let reply = finalText ?? streamed
                if !reply.isEmpty {
                    session.conversation.append(Self.assistantEntry(reply, id: roundID))
                    roundID = UUID().uuidString.lowercased()
                }
                if let notice = cutNotice {
                    session.conversation.append(Self.entry("system", [JSONMember("content", .string(notice))]))
                }
                cutNotice = nil
                finalText = nil
                streamed = ""
                roundText = ""
                carried = ""
                prefix = ""
                let (next, step) = try await harness.goalCheckpoint(run, history: result.messages, model: session.model,
                                                                 infinite: infinite)
                goal = next
                let notice: String
                switch step {
                case .done(let text), .paused(let text): notice = text
                case .proceed(let text, _, _): notice = text
                }
                session.conversation.append(Self.entry("system", [JSONMember("content", .string(notice))]))
                onUpdate(.transcript(session.conversation))
                session.modelHistory = ModelHistory.encode(result.messages)
                await persist(session)
                await logEvent("agent-goal-checkpoint", session.id, token.id, [
                    JSONMember("epoch", .unsignedInteger(next.epoch)), JSONMember("notice", .string(notice)),
                ], failure: &logFailure)
                try? await store.saveGoalJob(session.id, next)
                guard case .proceed(_, let instruction, let recover) = step else {
                    if case .done = step { try? await store.setGoalMode(session.id, enabled: false) }
                    break epochs
                }
                let goalStore = sessionStore
                let goalSession = sid
                let stillOn = try await ModelRecovery.wait(delay: 1, gate: {
                    (try? await goalStore.goalMode(goalSession)) == true
                })
                if token.isCancelled || !stillOn { break epochs }
                var history = result.messages
                // A stalled goal starts over from a compacted window (Rust requests a rollover on recovery).
                if recover, let compacted = try? await harness.compact(history, model: session.model, archive: contextArchive) {
                    history = compacted.messages
                }
                input = history + [.user(instruction)]
            }
        } catch {
            let message = String(describing: error)
            if token.isCancelled {
                if var current = goal {
                    current.cancel("cancelled")
                    goal = current
                    try? await store.saveGoalJob(session.id, current)
                }
            } else {
                failure = message
                if var current = goal {
                    if ModelRecovery.isRetryable(error) {
                        current.pause("API recovery exhausted; resume after resolving: \(message)")
                    } else {
                        current.pause(message)
                    }
                    goal = current
                    try? await store.saveGoalJob(session.id, current)
                }
            }
        }

        for activity in toolCalls.values {
            session.conversation[activity.index] = activity.entry(
                status: token.isCancelled ? "cancelled" : "interrupted",
                output: token.isCancelled ? activity.outputTail.joined(separator: "\n") : nil)
        }
        if token.isCancelled, let assistant = running.lastIndex(where: { $0.role != .tool }) {
            // Providers expect a result for every call in the last tool round when the user sends a follow-up.
            let answered = Set(running[(assistant + 1)...].flatMap(\.toolResults).map(\.callID))
            let cancelled = running[assistant].toolCalls.filter { !answered.contains($0.id) }.map {
                Part.toolResult(ToolResult(call: $0, "Tool call cancelled by the user.", isError: true))
            }
            if !cancelled.isEmpty {
                if running.last?.role == .tool { running[running.count - 1].parts += cancelled }
                else { running.append(Message(.tool, parts: cancelled)) }
            }
        }
        if token.isCancelled && inputHistory.isEmpty {
            inputHistory = session.messages(excludingEntry: activityID)
        }
        let reply = finalText ?? streamed
        if !reply.isEmpty { session.conversation.append(Self.assistantEntry(reply, id: roundID)) }
        if let cutNotice { session.conversation.append(Self.entry("system", [JSONMember("content", .string(cutNotice))])) }
        // The model history keeps every tool call and result for the next turn. A run that did not finish keeps its input
        // and the text it produced, so the prompt is not lost.
        if let lastHistory {
            session.modelHistory = ModelHistory.encode(lastHistory)
        } else if !running.isEmpty {
            // `roundText` is already in `running`.
            let pending = reply.hasPrefix(roundText) ? String(reply.dropFirst(roundText.count)) : reply
            session.modelHistory = ModelHistory.encode(running + (pending.isEmpty ? [] : [.assistant(pending)]))
        } else if !inputHistory.isEmpty {
            session.modelHistory = ModelHistory.encode(inputHistory + (reply.isEmpty ? [] : [.assistant(reply)]))
        }
        contextArchive.updatePersistedActive(ModelHistory.decode(session.modelHistory))
        // The activity entry ends the run's entries, as in Rust, with how the run ended.
        if token.isCancelled { setActivity("interrupted", "Interrupted") }
        else if let failure { setActivity("failed", "Failed", failure) }
        else { setActivity("done", "Done") }
        if let index = activityIndex { session.conversation.append(session.conversation.remove(at: index)) }
        if let failure {
            session.conversation.append(Self.entry("system", [JSONMember("content", .string("Run failed: \(failure)"))]))
        }
        var status: RunOutcome.Status
        if token.isCancelled {
            status = .cancelled
        } else if let failure {
            status = .failed(failure)
        } else {
            status = .completed
        }
        let runStatus: StoredRunStatus
        switch status {
        case .completed: runStatus = .completed
        case .cancelled: runStatus = .interrupted
        case .failed: runStatus = .failed
        }
        session.finishRun(id: token.id, status: runStatus,
                          error: failure ?? logFailure.map { "Event log write failed: \($0)" })
        session.updatedAt = .now()
        do {
            try await store.save(session)
        } catch {
            status = .failed(String(describing: error))
        }
        // The session is saved and this run no longer writes it, so another run may claim it.
        liveUsage = nil
        claim.release()
        runs.release(token)
        onUpdate(.settled(RunOutcome(sessionID: session.id, status: status, cutOff: cutNotice)))
    }

    private struct ToolActivity {
        let index: Int
        let callID: String
        let name: String
        let arguments: String
        let entryID = UUID().uuidString.lowercased()
        let started = ContinuousClock.now
        var record: String?
        var outputTail: [String] = []

        func entry(status: String, output: String? = nil) -> JSONValue {
            var fields = [JSONMember("id", .string(entryID)), JSONMember("index", .integer(0)),
                          JSONMember("callID", .string(callID)), JSONMember("name", .string(name)),
                          JSONMember("arguments", .string(arguments)), JSONMember("status", .string(status))]
            if status != "running" {
                let duration = started.duration(to: .now).components
                let milliseconds = duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000
                fields.append(JSONMember("durationMs", .integer(milliseconds)))
            }
            if let output, !output.isEmpty {
                fields.append(JSONMember(status == "failed" ? "error" : "result", .string(output)))
            }
            if let record { fields.append(JSONMember("rawResult", .string(record))) }
            return SessionRunner.entry("toolCall", id: entryID, [JSONMember("toolCall", .object(fields))])
        }
    }

    private static func assistantEntry(_ text: String, id: String = UUID().uuidString.lowercased()) -> JSONValue {
        entry("assistant", id: id, [JSONMember("content", .string(text)), JSONMember("toolCalls", .array([]))])
    }

    static func activityEntry(id: String, runID: String, phase: String, title: String, detail: String?) -> JSONValue {
        entry("activity", id: id, [JSONMember("activity", .object([
            JSONMember("phase", .string(phase)), JSONMember("title", .string(title)),
            JSONMember("detail", detail.map { .string($0) } ?? .null), JSONMember("run_id", .string(runID)),
        ]))])
    }

    /// The activity title while a tool runs, as Rust's tool labels read.
    static func toolLabels(_ name: String) -> (active: String, done: String) {
        switch name {
        case "read_file", "read_files", "Read": ("Reading file", "Read file")
        case "view_image": ("Viewing image", "Viewed image")
        case "run_shell", "Bash": ("Running command", "Ran command")
        case "shell_job": ("Checking command", "Checked command")
        case "apply_file_edits", "Edit", "Write": ("Editing files", "Edited files")
        case "search_workspace", "Grep", "Glob": ("Searching workspace", "Searched workspace")
        case "outline", "find_symbol": ("Reading symbols", "Read symbols")
        case "web_search", "WebSearch": ("Searching the web", "Searched the web")
        case "web_read", "WebFetch": ("Reading page", "Read page")
        default: ("Running \(name)", "Ran \(name)")
        }
    }

    /// The one-line subject of a tool call: its path, command or query.
    static func toolDetail(_ arguments: JSON) -> String? {
        for key in ["path", "file_path", "command", "pattern", "query", "url", "description", "executable"] {
            if let value = arguments[key]?.string, !value.isEmpty { return value }
        }
        return nil
    }

    /// Appends one event to the session's log. A write failure is kept in `failure`, and the run goes on, as in Rust.
    private func logEvent(_ type: String, _ sessionID: String, _ runID: String, _ fields: [JSONMember],
                          failure: inout String?) async {
        do {
            _ = try await store.appendEvent(sessionId: sessionID, runId: runID,
                                            event: .object([JSONMember("type", .string(type))] + fields))
        } catch {
            failure = failure ?? String(describing: error)
        }
    }

    /// A conversation entry in the layout Rust writes: a random id, and a `kind` object tagged by `type`.
    /// The system entry that holds a compaction checkpoint. `StoredSession.messages` replays from the latest one.
    static func compactionEntry(_ checkpoint: Harness.CompactionCheckpoint) -> JSONValue {
        entry("system", [
            JSONMember("content", .string("Compacted earlier conversation (~\(checkpoint.beforeTokens) → ~\(checkpoint.afterTokens) tokens).")),
            JSONMember("compaction", .object([
                JSONMember("summary", .string(checkpoint.summary)),
                JSONMember("keptMessages", .unsignedInteger(UInt64(checkpoint.keptMessages))),
            ])),
        ])
    }

    private static func entry(_ type: String, id: String = UUID().uuidString.lowercased(), _ fields: [JSONMember]) -> JSONValue {
        .object([
            JSONMember("id", .string(id)),
            JSONMember("kind", .object([JSONMember("type", .string(type))] + fields)),
        ])
    }

    /// The first line of the prompt, cut to 60 characters.
    static func title(for prompt: String) -> String {
        let line = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return String(line.trimmingCharacters(in: .whitespaces).prefix(60))
    }
}
