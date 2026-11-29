import Foundation
import GenericAI

extension ClientRuntime {
    /// UI projection actions (`ui_*_action`). The application session that answers them lands with the projections.
    func handleUIAction(_ type: String, _ message: JSON, requestID: String?) async throws -> JSON? {
        throw UnsupportedCommand(name: type)
    }
}
