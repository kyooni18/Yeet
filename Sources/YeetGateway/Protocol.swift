import Foundation
import GenericAI

/// The Remote semantic protocol (Rust `docs/REMOTE_PROTOCOL.md`, version 1): constants and the server messages.
public enum RemoteProtocol {
    public static let version = 1
    public static let minVersion = 1
    public static let maxVersion = 1
    /// Retained sequenced events per client runtime, for resume.
    public static let retainedEvents = 1024
    public static let features = ["workspace-views-v1"]

    /// What `GET /api/protocol` answers, and the native host's `gateway_info`.
    public static var info: JSON {
        ["version": .int(version), "minVersion": .int(minVersion), "maxVersion": .int(maxVersion),
         "websocket": "/api/ws", "features": .array(features.map { .string($0) })]
    }

    static func error(_ code: String, _ message: String, fatal: Bool, requestID: String? = nil) -> JSON {
        ["type": "error", "version": .int(version), "code": .string(code), "message": .string(message), "fatal": .bool(fatal),
         "request_id": .optional(requestID), "supported_min_version": .int(minVersion), "supported_max_version": .int(maxVersion)]
    }

    static func ack(_ requestID: String?) -> JSON {
        ["type": "ack", "version": .int(version), "request_id": .optional(requestID)]
    }

    /// A `client_id` is 1-128 ASCII letters, digits, `.`, `_` or `-`.
    static func isValidClientID(_ value: String) -> Bool {
        (1...128).contains(value.count) && value.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0))
        }
    }
}
