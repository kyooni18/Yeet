import Foundation
import GenericAI

extension StoredSession {
    /// The conversation as the model reads it: the user's and the assistant's text turns, in stored order. Tool calls,
    /// reasoning, and system notices are not replayed, and a turn with no text is skipped. A compaction checkpoint (a system
    /// entry with a `compaction` object) replaces everything before it with its summary, keeping its last `keptMessages`
    /// turns verbatim.
    public var messages: [Message] {
        var result: [Message] = []
        for entry in conversation {
            guard case .string(let kind)? = entry["kind"]?["type"] else { continue }
            if kind == "system", let checkpoint = entry["kind"]?["compaction"],
               case .string(let summary)? = checkpoint["summary"] {
                var kept = 0
                if case .unsignedInteger(let n)? = checkpoint["keptMessages"] { kept = Int(n) }
                else if case .integer(let n)? = checkpoint["keptMessages"] { kept = max(Int(n), 0) }
                result = [Message.user(Compaction.header + summary)] + result.suffix(kept)
                continue
            }
            guard case .string(let text)? = entry["kind"]?["content"], !text.isEmpty else { continue }
            switch kind {
            case "user": result.append(.user(text))
            case "assistant": result.append(.assistant(text))
            default: break
            }
        }
        return result
    }
}
