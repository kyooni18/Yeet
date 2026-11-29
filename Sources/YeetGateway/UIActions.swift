import Foundation
import GenericAI

extension ClientRuntime {
    /// A `ui_*_action` message: applies it to the projections, runs the commands it produced, then sends the seven
    /// `ui_*` messages with the request id. The return value answers the asking socket alone (`ui_home_effect`).
    func handleUIAction(_ type: String, _ message: JSON, requestID: String?) async throws -> JSON? {
        guard let outcome = try application.apply(type, message, state: fullState) else { throw UnsupportedCommand(name: type) }
        for command in outcome.commands {
            try await handle(command, requestID: requestID)
        }
        _ = application.refresh(fullState)
        for message in application.messages(fullState, requestID: requestID, effects: outcome.effects) { broadcast(message) }
        return outcome.reply
    }
}
