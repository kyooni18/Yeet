import Foundation
import NIOCore
import NIOHTTP1

/// Counts what callers did in the last while, per source and altogether. The total bounds the work when many sources, or
/// one that forges its address, ask at once; a source's own count keeps it from using up everyone else's.
struct MCPRateLimit {
    let perSource: Int
    let total: Int
    let window: Double
    private var taken: [(source: String, time: Double)] = []

    init(perSource: Int, total: Int, window: Double) {
        self.perSource = perSource
        self.total = total
        self.window = window
    }

    /// Counts one more, unless that is too many.
    mutating func take(_ source: String, at now: Double) -> Bool {
        taken.removeAll { $0.time + window <= now }
        guard taken.count < total, taken.count(where: { $0.source == source }) < perSource else { return false }
        taken.append((source, now))
        return true
    }

    mutating func forget(_ source: String) { taken.removeAll { $0.source == source } }

    /// Where a request came from. A reverse proxy on this computer names the client in the last hop of `X-Forwarded-For`;
    /// nobody else's word is taken for it. A home gets a whole IPv6 /64, so that much counts as one source.
    static func source(peer: SocketAddress?, headers: HTTPHeaders) -> String {
        guard let peer, let bytes = bytes(peer) else { return "" }
        let local = bytes.count == 4 ? bytes[0] == 127 : bytes == Array(repeating: 0, count: 15) + [1]
        if local, let hop = headers["x-forwarded-for"].last?.split(separator: ",").last?.trimmingCharacters(in: .whitespaces),
           let client = try? SocketAddress(ipAddress: hop.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port: 0),
           let named = Self.bytes(client) { return name(named) }
        return name(bytes)
    }

    private static func name(_ bytes: [UInt8]) -> String { bytes.prefix(8).map { String($0) }.joined(separator: ".") }

    /// 4 bytes for IPv4, also when it is written as IPv6, or 16 for IPv6.
    private static func bytes(_ address: SocketAddress) -> [UInt8]? {
        switch address {
        case .v4(let v4): return withUnsafeBytes(of: v4.address.sin_addr) { Array($0) }
        case .v6(let v6):
            let bytes = withUnsafeBytes(of: v6.address.sin6_addr) { Array($0) }
            return bytes.prefix(12) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff] ? Array(bytes.suffix(4)) : bytes
        case .unixDomainSocket: return nil
        }
    }
}
