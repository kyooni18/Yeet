import Foundation
import YeetCore

/// What a run reports while it streams: a chunk of the reply, then how the run ended.
public enum RunUpdate: Sendable, Equatable {
    case text(String)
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

    public init(sessionID: String, status: Status) {
        self.sessionID = sessionID
        self.status = status
    }
}

/// Why a run did not start. Nothing is written when a run is refused.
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

/// Starts a prompt as a new session and streams its reply. The prompt is saved before the reply starts, and the reply is
/// saved when the run settles, so a session keeps what was said even when the run fails or is cancelled. Only top-level
/// runs with no tools are ported, and a run always starts a session: continuing one is not ported yet.
public actor SessionRunner {
    private let harness: Harness
    private let store: SessionStore
    private let workspace: URL
    private let runs: RunManager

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

    /// Starts a new session for `prompt` and returns its id. Each text chunk, then the settlement, goes to `onUpdate`.
    /// Throws before anything is written when the prompt is empty, no model is configured, or another run holds the slot.
    public func start(_ prompt: String, onUpdate: @escaping @Sendable (RunUpdate) -> Void) async throws -> String {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SessionRunnerError.emptyPrompt }
        guard let model = await harness.settings.defaultModel else { throw Harness.HarnessError.noModel }
        guard let token = runs.admit(UUID().uuidString.lowercased()) else { throw SessionRunnerError.busy }
        do {
            try await store.prepare()
            let workspaceId = try SessionWorkspace.ensureId(at: workspace)
            let now = SessionTimestamp.now()
            var session = StoredSession(
                id: UUID().uuidString.lowercased(), title: Self.title(for: prompt), createdAt: now, updatedAt: now,
                workspaceRoot: workspace.path, model: model, workspaceId: workspaceId)
            session.conversation = [Self.entry("user", [JSONMember("content", .string(prompt))])]
            try await store.save(session)
            let saved = session
            Task { await self.execute(token, session: saved, prompt: prompt, onUpdate: onUpdate) }
            return saved.id
        } catch {
            runs.release(token)
            throw error
        }
    }

    /// Streams the reply, saves it, and then settles the run. The slot is released before the settlement is reported, so a
    /// caller that starts a run on receiving it finds the slot free.
    private func execute(_ token: RunToken, session start: StoredSession, prompt: String,
                         onUpdate: @escaping @Sendable (RunUpdate) -> Void) async {
        var session = start
        var streamed = ""
        var finalText: String?
        var failure: String?
        do {
            let events = await harness.run([.user(prompt)], model: session.model)
            for try await event in events {
                // A cancelled stream can end without throwing, so the flag is checked at every event.
                if token.isCancelled { break }
                switch event {
                case .text(let chunk):
                    streamed += chunk
                    onUpdate(.text(chunk))
                case .finished(let result):
                    finalText = result.messages.last(where: { $0.role == .assistant })?.text
                default:
                    break
                }
            }
        } catch {
            failure = String(describing: error)
        }

        let reply = finalText ?? streamed
        if !reply.isEmpty {
            session.conversation.append(Self.entry("assistant", [
                JSONMember("content", .string(reply)), JSONMember("toolCalls", .array([])),
            ]))
        }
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
        session.updatedAt = .now()
        do {
            try await store.save(session)
        } catch {
            status = .failed(String(describing: error))
        }
        runs.release(token)
        onUpdate(.settled(RunOutcome(sessionID: session.id, status: status)))
    }

    /// A conversation entry in the layout Rust writes: a random id, and a `kind` object tagged by `type`.
    private static func entry(_ type: String, _ fields: [JSONMember]) -> JSONValue {
        .object([
            JSONMember("id", .string(UUID().uuidString.lowercased())),
            JSONMember("kind", .object([JSONMember("type", .string(type))] + fields)),
        ])
    }

    /// The first line of the prompt, cut to 60 characters.
    static func title(for prompt: String) -> String {
        let line = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return String(line.trimmingCharacters(in: .whitespaces).prefix(60))
    }
}
