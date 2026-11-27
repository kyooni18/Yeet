import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Digests with one API on every platform: CryptoKit on Apple, swift-crypto elsewhere.
enum Hashing {
    static func sha256(_ data: Data) -> [UInt8] {
        Array(SHA256.hash(data: data))
    }
}
