import Foundation
import GenericAI

extension StoredSession {
    /// The conversation as the model reads it: the user's and the assistant's text turns, in stored order. Tool calls,
    /// reasoning, and system notices are not replayed, and a turn with no text is skipped.
    public var messages: [Message] {
        conversation.compactMap { entry -> Message? in
            guard case .string(let kind)? = entry["kind"]?["type"],
                  case .string(let text)? = entry["kind"]?["content"],
                  !text.isEmpty
            else { return nil }
            switch kind {
            case "user": return Message.user(text)
            case "assistant": return Message.assistant(text)
            default: return nil
            }
        }
    }
}
