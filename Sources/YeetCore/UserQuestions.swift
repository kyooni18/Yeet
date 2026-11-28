import Foundation
import GenericAI

/// A question the model put to the user with `ask_user`, as the interface shows it.
public struct UserQuestion: Sendable, Equatable, Identifiable {
    public let id: String
    public let question: String
    /// One to three suggested answers, most recommended first.
    public let options: [String]
    /// Whether the user may type an answer of their own.
    public let allowCustom: Bool

    public init(id: String, question: String, options: [String], allowCustom: Bool) {
        self.id = id
        self.question = question
        self.options = options
        self.allowCustom = allowCustom
    }
}

/// Holds the questions the model asks and waits for the interface to answer them, as `PermissionBroker` holds its requests. A
/// question waits while `isAnswerable` is set; otherwise it is dismissed at once, so a headless run never waits. Cancelling the
/// asking task dismisses its question.
public final class UserQuestionBroker: @unchecked Sendable {
    private struct Waiting {
        let question: UserQuestion
        let continuation: CheckedContinuation<String?, Never>
    }

    private let lock = NSLock()
    private var waiting: [Waiting] = []
    /// Questions cancelled before they started waiting, so their late registration resumes at once.
    private var cancelled: Set<String> = []
    private var onChange: (@Sendable () -> Void)?
    private var answerable = false

    public init() {}

    /// True while an interface can answer. A question asked while none can is dismissed at once.
    public var isAnswerable: Bool {
        get { locked { answerable } }
        set { locked { answerable = newValue } }
    }

    /// The question to show now: the oldest one still waiting.
    public var pending: UserQuestion? {
        locked { waiting.first?.question }
    }

    /// Called whenever a question starts waiting or is answered, from whichever thread did it.
    public func setChangeHandler(_ handler: @escaping @Sendable () -> Void) {
        locked { onChange = handler }
    }

    /// Returns the user's answer, or nil when the question is dismissed, cancelled or cannot be answered.
    public func ask(_ question: UserQuestion) async -> String? {
        guard locked({ answerable }) else { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                let (resumeNow, notify): (Bool, (@Sendable () -> Void)?) = locked {
                    if cancelled.remove(question.id) != nil { return (true, nil) }
                    waiting.append(Waiting(question: question, continuation: continuation))
                    return (false, onChange)
                }
                if resumeNow {
                    continuation.resume(returning: nil)
                } else {
                    notify?()
                }
            }
        } onCancel: {
            self.cancel(question.id)
        }
    }

    /// Answers the waiting question `id`; a nil answer dismisses it. Returns false when no question with that id is waiting.
    @discardableResult
    public func resolve(_ id: String, _ answer: String?) -> Bool {
        let (entry, notify): (Waiting?, (@Sendable () -> Void)?) = locked {
            guard let index = waiting.firstIndex(where: { $0.question.id == id }) else { return (nil, nil) }
            return (waiting.remove(at: index), onChange)
        }
        guard let entry else { return false }
        entry.continuation.resume(returning: answer)
        notify?()
        return true
    }

    private func cancel(_ id: String) {
        let (entry, notify): (Waiting?, (@Sendable () -> Void)?) = locked {
            guard let index = waiting.firstIndex(where: { $0.question.id == id }) else {
                cancelled.insert(id)
                return (nil, nil)
            }
            return (waiting.remove(at: index), onChange)
        }
        entry?.continuation.resume(returning: nil)
        notify?()
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

extension Harness {
    /// Adds `ask_user`. Only the interactive main agent has it, so the interface calls this and no headless run does.
    public func useUserQuestions() {
        tools = tools.filter { $0.name != UserQuestionTool.name } + [UserQuestionTool.tool(questions)]
    }
}

/// The `ask_user` tool: the schema, the validation and the answer shape the Rust tool returns.
enum UserQuestionTool {
    static let name = "ask_user"

    static func tool(_ broker: UserQuestionBroker) -> Tool {
        let schema = #"{"type":"object","properties":{"question":{"type":"string","minLength":1},"options":{"type":"array","items":{"type":"string","minLength":1},"minItems":1,"maxItems":3},"allowCustom":{"type":"boolean"}},"required":["question","options"],"additionalProperties":false}"#
        return Tool(name,
                    "Ask the user one question and wait for the answer. Use only when a decision genuinely needs the user (ambiguous requirements, risky or irreversible choices, preferences); do not ask what you can discover yourself. Provide 1-3 short suggested options, most recommended first; the user may also type a custom answer unless allowCustom=false.",
                    parameters: .raw(JSON(parsing: schema)!)) { (a: JSON) async throws -> String in
            let question = (a["question"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !question.isEmpty else { throw ArgumentError("ask_user requires a question") }
            var options: [String] = []
            for option in a["options"]?.array?.compactMap(\.string) ?? [] {
                let trimmed = option.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !options.contains(trimmed) { options.append(trimmed) }
            }
            options = Array(options.prefix(3))
            guard !options.isEmpty else { throw ArgumentError("ask_user requires at least one option") }
            // Custom answers are allowed unless the model turns them off; with no options they are the only way to answer.
            let allowCustom = a["allowCustom"]?.bool ?? true
            let asked = UserQuestion(id: UUID().uuidString, question: question, options: options, allowCustom: allowCustom)
            let answer = await broker.ask(asked)
            guard let answer else {
                return json(["question": question, "answer": NSNull(), "dismissed": true, "note":
                    "The user dismissed the question. Proceed with your best judgment or stop and explain."])
            }
            return json(["question": question, "answer": answer, "custom": !options.contains(answer)])
        }
    }

    private static func json(_ value: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
