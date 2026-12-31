import Foundation
import GenericAI
import Testing
@testable import YeetCore
@testable import YeetService

/// Drives a `context_history` recovery: windows → search the omitted marker → page through the
/// archived item until the marker appears. Compaction requests get a fixed summary.
private actor RecoveryProvider: Provider {
    let marker: String
    private(set) var requests: [ChatRequest] = []
    private var windowID = ""
    private var itemIndex = 0

    init(marker: String) { self.marker = marker }

    nonisolated func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                continuation.yield(.done(await self.answer(request)))
                continuation.finish()
            }
        }
    }

    private func answer(_ request: ChatRequest) -> ChatResponse {
        requests.append(request)
        if request.messages.first?.text.hasPrefix("Compress") == true {
            return ChatResponse(message: .assistant("SUMMARY"), finishReason: .stop)
        }
        if let last = request.messages.last, last.role == .tool {
            let text = last.toolResults.map(\.text).joined(separator: "\n")
            if text.contains(marker) {
                return ChatResponse(message: .assistant("found marker"), finishReason: .stop)
            }
            if let json = JSON(parsing: text), let windows = json["windows"]?.array,
               let first = windows.first, let id = first["id"]?.string {
                windowID = id
                return toolCall(["operation": "search", "query": .string(marker), "windowId": .string(id)])
            }
            if let json = JSON(parsing: text), let items = json["items"]?.array,
               let first = items.first, let item = first["item"]?.int {
                if let id = first["windowId"]?.string { windowID = id }
                itemIndex = item
                return toolCall(["operation": "read", "windowId": .string(windowID),
                                 "item": .number(Double(item)), "offset": 0])
            }
            if let json = JSON(parsing: text), let page = json["text"]?.string {
                if page.contains(marker) {
                    return ChatResponse(message: .assistant("found marker"), finishReason: .stop)
                }
                if json["done"]?.bool == false, let next = json["nextOffset"]?.int {
                    return toolCall(["operation": "read", "windowId": .string(windowID),
                                     "item": .number(Double(itemIndex)), "offset": .number(Double(next))])
                }
            }
            return ChatResponse(message: .assistant("missing marker"), finishReason: .stop)
        }
        let prompt = request.messages.last(where: { $0.role == .user })?.text ?? ""
        if prompt.contains("recover the marker") {
            return toolCall(["operation": "windows"])
        }
        return ChatResponse(message: .assistant(prompt.contains("remember") ? "noted" : "ok"), finishReason: .stop)
    }

    private func toolCall(_ arguments: JSON) -> ChatResponse {
        let call = ToolCall(id: UUID().uuidString.lowercased(), name: "context_history", arguments: arguments)
        return ChatResponse(message: Message(.assistant, parts: [.toolCall(call)]), finishReason: .toolCalls)
    }

    func recordedRequests() -> [ChatRequest] { requests }
    func models() async throws -> [ModelInfo] { [] }
    func countTokens(_ request: ChatRequest) async throws -> TokenCount { throw GenericAIError.noResponse }
}

private func startAndSettle(_ runner: SessionRunner, _ prompt: String,
                            in sessionID: String? = nil) async throws -> (String, RunOutcome?) {
    let (updates, continuation) = AsyncStream<RunUpdate>.makeStream()
    let id = try await runner.start(prompt, in: sessionID) { continuation.yield($0) }
    var outcome: RunOutcome?
    for await update in updates {
        if case .settled(let settled) = update {
            outcome = settled
            break
        }
    }
    return (id, outcome)
}

@Suite struct CompactHistoryTests {
    /// Compaction archives the omitted window on disk; a reopened session can list it, find the
    /// earlier message and page through its full text to recover a detail the summary left out.
    @Test func archivedWindowSurvivesCompactionAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let config = root.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = "SECRET-OMITTED-KOREAN-표식"
        let oldPrompt = String(repeating: "A", count: 9_000) + " " + marker + " remember this"

        func makeHarness(_ provider: RecoveryProvider) async -> Harness {
            let harness = Harness(settings: .init())
            await harness.register(provider, as: "mock")
            await harness.update {
                $0.defaultModel = "mock/m"
                $0.workspaceRoot = workspace
                $0.compactAtTokens = 1_500
                $0.keepRecentTokens = 1_000
            }
            return harness
        }

        let provider = RecoveryProvider(marker: marker)
        let harness = await makeHarness(provider)
        let store = SessionStore(configDirectory: config)
        let runner = SessionRunner(harness: harness, store: store, workspace: workspace)

        let (id, firstOutcome) = try await startAndSettle(runner, oldPrompt)
        #expect(firstOutcome?.status == .completed)
        let (_, secondOutcome) = try await startAndSettle(runner, "trigger compaction", in: id)
        #expect(secondOutcome?.status == .completed)

        let contextDirectory = store.directory.appendingPathComponent(id).appendingPathComponent("context")
        let stateData = try Data(contentsOf: contextDirectory.appendingPathComponent("state.json"))
        let state = try JSONValue(parsing: stateData)
        let windows = try #require(state["windows"]?.arrayValue)
        #expect(windows.count >= 2)
        let firstID = try #require(windows[0]["id"]?.stringValue)
        #expect(FileManager.default.fileExists(atPath: contextDirectory.appendingPathComponent(firstID + ".json").path))

        // The active request sent after compaction no longer carries the old prompt.
        let providerRequests = await provider.recordedRequests()
        let compactedRequest = try #require(providerRequests.last { request in
            request.messages.last(where: { $0.role == .user })?.text == "trigger compaction"
        })
        #expect(compactedRequest.messages.allSatisfy { !$0.text.contains(marker) })
        #expect(compactedRequest.messages.reduce(0) { $0 + $1.text.utf8.count } < 5_000)

        // Reopen the saved session with a fresh harness and runner, then recover the omitted detail.
        let reopenedProvider = RecoveryProvider(marker: marker)
        let reopenedHarness = await makeHarness(reopenedProvider)
        let reopenedStore = SessionStore(configDirectory: config)
        let reopenedRunner = SessionRunner(harness: reopenedHarness, store: reopenedStore, workspace: workspace)
        let (_, recoveryOutcome) = try await startAndSettle(reopenedRunner, "recover the marker", in: id)
        #expect(recoveryOutcome?.status == .completed)

        let saved = try await reopenedStore.load(id)
        let replies = saved.conversation.compactMap { entry -> String? in
            guard case .string("assistant")? = entry["kind"]?["type"],
                  case .string(let content)? = entry["kind"]?["content"] else { return nil }
            return content
        }
        #expect(replies.last == "found marker")
        let reopenedRequests = await reopenedProvider.recordedRequests()
        let firstRecoveryRequest = try #require(reopenedRequests.first { request in
            request.messages.last(where: { $0.role == .user })?.text == "recover the marker"
        })
        #expect(firstRecoveryRequest.messages.allSatisfy { !$0.text.contains(marker) })
        let toolNames = Set(firstRecoveryRequest.tools.map(\.name))
        #expect(toolNames.isSuperset(of: ["context_history", "context_status", "new_context"]))
        #expect(reopenedRequests.contains { request in
            request.messages.last?.toolResults.contains {
                $0.text.contains(marker) && $0.text.contains("\"historical\":true")
            } == true
        })
    }
}

private extension JSONValue {
    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let items) = self { return items }
        return nil
    }
}
