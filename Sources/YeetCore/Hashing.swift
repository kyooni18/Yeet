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

    /// SHA-256 over input assembled from many parts, so large parts never need to be joined in memory.
    struct Stream {
        private var hasher = SHA256()

        mutating func update(_ data: Data) {
            hasher.update(data: data)
        }

        mutating func finalize() -> [UInt8] {
            Array(hasher.finalize())
        }
    }
}
