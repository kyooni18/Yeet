import GenericAI

/// Why a model reply ended before the model was done. A reply that ended normally has none.
public enum CutOff: Sendable, Equatable, CustomStringConvertible {
    case length, contextFull, paused, interrupted, filtered, unknown

    /// GenericAI passes reasons it has no case for through as `.other`, in the provider's own words. Reasons not listed
    /// here count as a normal finish, because some servers name a normal stop in their own way (`eos_token`).
    /// GenericAI 0.1.2 reports Anthropic's `pause_turn` as `.stop`, so a pause is seen only when it comes as `.other`.
    public init?(_ finish: FinishReason) {
        switch finish {
        case .stop, .toolCalls: return nil
        case .length: self = .length
        case .contentFilter: self = .filtered
        case .other(let reason):
            switch reason.lowercased() {
            case "pause_turn": self = .paused
            case "model_context_window_exceeded", "context_length_exceeded", "context_window_exceeded", "context_length",
                 "max_prompt_tokens", "max_input_tokens": self = .contextFull
            case "server_timeout", "timeout", "error", "failed", "incomplete", "insufficient_system_resource": self = .interrupted
            case "unknown": self = .unknown
            default: return nil
            }
        }
    }

    /// Whether tool calls of the reply are dropped. A reply cut at the token limit keeps the calls that arrived whole:
    /// arguments that parse as an object with members cannot be a cut-off prefix.
    var dropsToolCalls: Bool {
        switch self {
        case .length, .unknown: false
        case .contextFull, .paused, .interrupted, .filtered: true
        }
    }

    public var description: String {
        switch self {
        case .length: "The reply was cut off at the output-token limit"
        case .contextFull: "The reply was cut off because the model's context window is full"
        case .paused: "The reply was cut off: the provider kept pausing the turn"
        case .interrupted: "The reply was cut off by a timeout or error at the provider"
        case .filtered: "The reply was cut off by the provider's content filter"
        case .unknown: "The reply may be cut off: the provider gave no reason for stopping"
        }
    }
}
