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
