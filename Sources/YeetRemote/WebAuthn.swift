#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// A minimal CBOR reader: enough for WebAuthn attestation objects and COSE keys.
indirect enum CBOR: Equatable {
    case unsigned(UInt64), negative(Int64), bytes([UInt8]), text(String), array([CBOR]), map([(CBOR, CBOR)]), simple(UInt8)

    static func == (a: CBOR, b: CBOR) -> Bool {
        switch (a, b) {
        case (.unsigned(let x), .unsigned(let y)): x == y
        case (.negative(let x), .negative(let y)): x == y
        case (.text(let x), .text(let y)): x == y
        case (.bytes(let x), .bytes(let y)): x == y
        default: false
        }
    }

    subscript(_ key: CBOR) -> CBOR? {
        guard case .map(let pairs) = self else { return nil }
        return pairs.first { $0.0 == key }?.1
    }
    subscript(_ key: String) -> CBOR? { self[.text(key)] }
    subscript(_ key: Int) -> CBOR? { self[key >= 0 ? .unsigned(UInt64(key)) : .negative(Int64(key))] }

    var bytes: [UInt8]? { if case .bytes(let b) = self { b } else { nil } }
    var integer: Int? {
        switch self {
        case .unsigned(let v): return Int(exactly: v)
        case .negative(let v): return Int(exactly: v)
        default: return nil
        }
    }

    /// Decodes one item, advancing `offset`.
    static func decode(_ data: [UInt8], _ offset: inout Int, depth: Int = 0) throws -> CBOR {
        guard depth < 16 else { throw AuthError("CBOR is nested too deeply") }
        func byte() throws -> UInt8 {
            guard offset < data.count else { throw AuthError("truncated CBOR") }
            defer { offset += 1 }
            return data[offset]
        }
        let initial = try byte()
        let major = initial >> 5, info = initial & 0x1f
        var value: UInt64
        switch info {
        case 0..<24: value = UInt64(info)
        case 24, 25, 26, 27:
            value = 0
            for _ in 0..<(1 << (info - 24)) { value = value << 8 | UInt64(try byte()) }
        default: throw AuthError("unsupported CBOR length")
        }
        func take(_ n: Int) throws -> [UInt8] {
            guard n >= 0, offset + n <= data.count else { throw AuthError("truncated CBOR") }
            defer { offset += n }
            return Array(data[offset..<offset + n])
        }
        switch major {
        case 0: return .unsigned(value)
        case 1:
            // -1 - value overflows Int64 when value is UInt64.max; reject instead of trapping.
            guard value <= UInt64(Int64.max) else { throw AuthError("negative CBOR integer out of range") }
            return .negative(-1 - Int64(value))
        case 2:
            guard value <= UInt64(data.count - offset) else { throw AuthError("truncated CBOR") }
            return .bytes(try take(Int(value)))
        case 3:
            guard value <= UInt64(data.count - offset) else { throw AuthError("truncated CBOR") }
            return .text(String(decoding: try take(Int(value)), as: UTF8.self))
        case 4:
            // Each item costs at least one byte, so a count beyond the remaining bytes is truncated input.
            // Checking up front also keeps huge declared counts from burning CPU on a doomed decode.
            guard value <= UInt64(data.count - offset) else { throw AuthError("truncated CBOR") }
            return .array(try (0..<value).map { _ in try decode(data, &offset, depth: depth + 1) })
        case 5:
            guard value <= UInt64((data.count - offset) / 2) else { throw AuthError("truncated CBOR") }
            return .map(try (0..<value).map { _ in (try decode(data, &offset, depth: depth + 1), try decode(data, &offset, depth: depth + 1)) })
        case 7: return .simple(UInt8(truncatingIfNeeded: value))
        default: throw AuthError("unsupported CBOR type")
        }
    }
}

struct AuthError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

enum Base64URL {
    static func encode(_ bytes: some Sequence<UInt8>) -> String {
        Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Accepts base64url or base64, padded or not.
    static func decode(_ text: String) -> [UInt8]? {
        var value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        return Data(base64Encoded: value).map { Array($0) }
    }
}

/// WebAuthn relying-party checks for ES256 passkeys, without attestation (attestation "none").
struct WebAuthn {
    let rpID: String
    let origin: URL

    func random(_ count: Int = 32) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
    }

    /// Checks `clientDataJSON` for the ceremony type, the challenge, and this origin (any port on localhost).
    func checkClientData(_ data: [UInt8], type: String, challenge: [UInt8]) throws {
        guard let client = try? JSONSerialization.jsonObject(with: Data(data)) as? [String: Any] else {
            throw AuthError("clientDataJSON is invalid")
        }
        guard client["type"] as? String == type else { throw AuthError("wrong WebAuthn ceremony") }
        guard let sent = (client["challenge"] as? String).flatMap(Base64URL.decode), sent == challenge else {
            throw AuthError("the challenge does not match")
        }
        guard let value = client["origin"] as? String, let url = URL(string: value), url.scheme == origin.scheme,
              url.host == origin.host, url.port == origin.port || origin.host == "localhost" else {
            throw AuthError("the origin is not allowed")
        }
    }

    struct AuthenticatorData {
        var flags: UInt8
        var counter: UInt32
        var credentialID: [UInt8]?
        var publicKey: CBOR?
    }

    func parseAuthenticatorData(_ data: [UInt8]) throws -> AuthenticatorData {
        guard data.count >= 37 else { throw AuthError("authenticator data is too short") }
        guard Array(data[0..<32]) == Array(SHA256.hash(data: Data(rpID.utf8))) else { throw AuthError("wrong relying party") }
        let flags = data[32]
        guard flags & 0x01 != 0 else { throw AuthError("user presence is required") }
        let counter = data[33..<37].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        var result = AuthenticatorData(flags: flags, counter: counter)
        if flags & 0x40 != 0 {
            guard data.count >= 55 else { throw AuthError("attested credential data is truncated") }
            let length = Int(data[53]) << 8 | Int(data[54])
            guard data.count >= 55 + length else { throw AuthError("credential id is truncated") }
            result.credentialID = Array(data[55..<55 + length])
            var offset = 55 + length
            result.publicKey = try CBOR.decode(data, &offset)
        }
        return result
    }

    /// Verifies an assertion signature over `authenticatorData ‖ SHA-256(clientDataJSON)`.
    static func verify(x: [UInt8], y: [UInt8], signature: [UInt8], authenticatorData: [UInt8], clientData: [UInt8]) -> Bool {
        guard let key = try? P256.Signing.PublicKey(x963Representation: [0x04] + x + y),
              let parsed = try? P256.Signing.ECDSASignature(derRepresentation: signature) else { return false }
        let message = Data(authenticatorData + Array(SHA256.hash(data: Data(clientData))))
        return key.isValidSignature(parsed, for: message)
    }
}
