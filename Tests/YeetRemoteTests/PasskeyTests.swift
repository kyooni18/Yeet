#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import YeetRemote


/// A software authenticator enrolls a passkey and then signs in with it, through the same JSON the Web UI sends.
@Test func passkeyEnrollmentAndLogin() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let origin = URL(string: "http://localhost:7331")!
    let auth = try RemoteAuth(configDirectory: directory, publicOrigin: origin)
    let key = P256.Signing.PrivateKey()
    let credentialID: [UInt8] = Array(repeating: 7, count: 16)
    let rpHash = Array(SHA256.hash(data: Data("localhost".utf8)))

    func clientData(_ type: String, _ options: [String: Any]) -> [UInt8] {
        let challenge = ((options["options"] as! [String: Any])["publicKey"] as! [String: Any])["challenge"] as! String
        return Array(try! JSONSerialization.data(withJSONObject: ["type": type, "challenge": challenge, "origin": "http://localhost:7331"]))
    }
    func cborBytes(_ b: [UInt8]) -> [UInt8] { [0x58, UInt8(b.count)] + b }

    let link = try auth.issueEnrollment()
    let token = String(link.split(separator: "=").last!)
    let registration = try auth.beginRegistration(token)
    let raw = key.publicKey.x963Representation
    let coseParts: [[UInt8]] = [[0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21], cborBytes(Array(raw[1..<33])), [0x22], cborBytes(Array(raw[33..<65]))]
    let cose: [UInt8] = coseParts.flatMap { $0 }
    // Concatenated piece by piece: one long `+` chain is too slow for older type checkers.
    let flags: [UInt8] = [0x45, 0, 0, 0, 0]
    let aaguid = [UInt8](repeating: 0, count: 16)
    let idLength: [UInt8] = [0, 16]
    let authData: [UInt8] = [rpHash, flags, aaguid, idLength, credentialID, cose].flatMap { $0 }
    let header: [[UInt8]] = [[0xa3, 0x63], Array("fmt".utf8), [0x64], Array("none".utf8), [0x67], Array("attStmt".utf8), [0xa0],
                             [0x68], Array("authData".utf8), [0x59, UInt8(authData.count >> 8), UInt8(authData.count & 0xff)]]
    let attestation: [UInt8] = header.flatMap { $0 } + authData
    _ = try auth.finishRegistration(transaction: registration["transaction"] as! String, credential: ["response": [
        "clientDataJSON": Base64URL.encode(clientData("webauthn.create", registration)), "attestationObject": Base64URL.encode(attestation),
    ]])
    #expect(auth.methods.passkey)

    // Signing in with the enrolled key works once; a bad signature does not.
    let login = try auth.beginAuthentication()
    let client = clientData("webauthn.get", login)
    let assertionData = rpHash + [0x05, 0, 0, 0, 1]
    let signature = try key.signature(for: Data(assertionData + Array(SHA256.hash(data: Data(client))))).derRepresentation
    let credential: [String: Any] = ["rawId": Base64URL.encode(credentialID), "response": [
        "clientDataJSON": Base64URL.encode(client), "authenticatorData": Base64URL.encode(assertionData),
        "signature": Base64URL.encode(signature),
    ]]
    let session = try auth.finishAuthentication(transaction: login["transaction"] as! String, credential: credential, enrollment: nil)
    #expect(auth.isAuthorized(cookie: "yeet_remote_session=\(session)"))

    let again = try auth.beginAuthentication()
    #expect(throws: (any Error).self) {
        try auth.finishAuthentication(transaction: again["transaction"] as! String, credential: credential, enrollment: nil)
    }
}

/// CBOR counts and bounds come from an unauthenticated peer during passkey enrollment/login.
/// Huge declared lengths must be rejected as truncated input, not trapped on or looped over.
@Test func cborRejectsHugeCountsAndOverflows() throws {
    func decodes(_ bytes: [UInt8]) throws -> CBOR {
        var offset = 0
        return try CBOR.decode(bytes, &offset)
    }
    // negative(UInt64.max) would overflow Int64 in -1 - value.
    #expect(throws: (any Error).self) { _ = try decodes([0x3b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]) }
    // byte string declaring 2^64-1 bytes with none following: previously Int(value) trapped on 64-bit overflow paths.
    #expect(throws: (any Error).self) { _ = try decodes([0x5b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]) }
    // array declaring 2^64-1 items: previously looped decrementing toward a truncated read.
    #expect(throws: (any Error).self) { _ = try decodes([0x9b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]) }
    // map declaring 2^64-1 pairs.
    #expect(throws: (any Error).self) { _ = try decodes([0xbb, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]) }
    // A large unsigned value reads back as nil integer rather than trapping in Int(v).
    let huge = try decodes([0x1b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff])
    #expect(huge.integer == nil)
    // Ordinary values still work.
    #expect(try decodes([0x20]).integer == -1)
    #expect(try decodes([0x26]).integer == -7)
    #expect(try decodes([0x01]).integer == 1)
}
/// The PHC parameters come from the auth document on disk. A tampered or foreign document must
/// not be able to make one login attempt allocate unbounded Argon2 memory or burn unbounded CPU:
/// `verify` now caps m/t/p, the expected tag length, and the salt length before deriving.
@Test func argon2VerifyRejectsOversizedParameters() {
    let salt = Argon2.phc([UInt8](repeating: 9, count: 16))
    let tag = Argon2.phc([UInt8](repeating: 3, count: 32))
    func phc(m: Int, t: Int, p: Int, salt: String = salt, tag: String = tag) -> String {
        "$argon2id$v=19$m=\(m),t=\(t),p=\(p)$\(salt)$\(tag)"
    }
    // Legitimate parameters (defaults) verify against the right password and fail against a wrong one.
    let good = Argon2.hash("correct horse battery", salt: [UInt8](repeating: 9, count: 16))
    #expect(Argon2.verify("correct horse battery", phc: good))
    #expect(!Argon2.verify("wrong password", phc: good))
    // Absurd work factors are refused before deriving (these would otherwise allocate gigabytes).
    #expect(!Argon2.verify("correct horse battery", phc: phc(m: 1 << 30, t: 2, p: 1)))
    #expect(!Argon2.verify("correct horse battery", phc: phc(m: 19456, t: 1_000_000, p: 1)))
    #expect(!Argon2.verify("correct horse battery", phc: phc(m: 19456, t: 2, p: 10_000)))
    #expect(!Argon2.verify("correct horse battery", phc: phc(m: 19456, t: 2, p: 1,
                                                             tag: Argon2.phc([UInt8](repeating: 3, count: 4096)))))
    #expect(!Argon2.verify("correct horse battery", phc: phc(m: 19456, t: 2, p: 1,
                                                             salt: Argon2.phc([UInt8](repeating: 9, count: 4096)))))
    // Malformed parameter strings still fail closed.
    #expect(!Argon2.verify("x", phc: "$argon2id$v=19$m=abc,t=2,p=1$\(salt)$\(tag)"))
    #expect(!Argon2.verify("x", phc: "not a phc string"))
    #expect(!Argon2.verify("x", phc: ""))
}

