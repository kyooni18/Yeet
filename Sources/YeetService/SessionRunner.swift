import Foundation
import YeetCore

/// What a run reports while it streams: a chunk of the reply, then how the run ended.
public enum RunUpdate: Sendable, Equatable {
    case text(String)
    /// The streamed reply was dropped, so the text shown so far is cleared.
    case discardText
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

/// Starts a prompt as a new session, or as the next turn of an existing one, and streams its reply. The prompt is saved
/// before the reply starts, and the reply is saved when the run settles, so a session keeps what was said even when the
/// run fails or is cancelled. The tools offered to a run are the harness's own (`Harness.useBuiltinTools`).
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

    /// Starts a run for `prompt` and returns the id of the session it writes to. With `sessionID`, the prompt is the next turn
    /// of that session, and the model reads its earlier turns first; without it, the prompt starts a new session. Each text
    /// chunk, then the settlement, goes to `onUpdate`. Throws before anything is written when the prompt is empty, another
    /// run holds the slot, no model is configured, or the session cannot be loaded.
    public func start(_ prompt: String, in sessionID: String? = nil,
                      onUpdate: @escaping @Sendable (RunUpdate) -> Void) async throws -> String {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SessionRunnerError.emptyPrompt }
        guard let token = runs.admit(UUID().uuidString.lowercased()) else { throw SessionRunnerError.busy }
        do {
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
                    id: UUID().uuidString.lowercased(), title: Self.title(for: prompt), createdAt: now, updatedAt: now,
                    workspaceRoot: workspace.path, model: model, workspaceId: workspaceId)
            }
            session.updatedAt = now
            session.conversation.append(Self.entry("user", [JSONMember("content", .string(prompt))]))
            try await store.save(session)
            let saved = session
            Task { await self.execute(token, session: saved, onUpdate: onUpdate) }
            return saved.id
        } catch {
            runs.release(token)
            throw error
        }
    }

    /// Streams the reply, saves it, and then settles the run. The slot is released before the settlement is reported, so a
    /// caller that starts a run on receiving it finds the slot free. The conversation already ends with the prompt, so its
    /// messages are the whole request.
    private func execute(_ token: RunToken, session start: StoredSession,
                         onUpdate: @escaping @Sendable (RunUpdate) -> Void) async {
        var session = start
        var streamed = ""
        var finalText: String?
        var failure: String?
        do {
            let events = await harness.run(session.messages, model: session.model)
            for try await event in events {
                // A cancelled stream can end without throwing, so the flag is checked at every event.
                if token.isCancelled { break }
                switch event {
                case .text(let chunk):
                    streamed += chunk
                    onUpdate(.text(chunk))
                case .discardText:
                    streamed = ""
                    onUpdate(.discardText)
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
