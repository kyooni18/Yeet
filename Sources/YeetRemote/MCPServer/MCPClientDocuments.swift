import Foundation
import YeetCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Windows)
import WinSDK
#endif

/// Clients that identify themselves by an https URL instead of registering: the URL serves a JSON document with the
/// client's name and redirect addresses. Anyone can make this server fetch one, so it only fetches small documents from
/// public addresses, follows no redirects, and does so a limited number of times a minute. A name that changes its address
/// between the check and the fetch still has to present an https certificate for that name.
final class MCPClientDocuments: @unchecked Sendable {
    typealias Fetch = @Sendable (URL) async throws -> Data
    static let maxBytes = 64 * 1024

    private let fetch: Fetch
    private let lock = NSLock()
    private var cache: [String: (client: MCPAuthStore.Client, expires: Date)] = [:]
    private var fetches = MCPRateLimit(perSource: 10, total: 60, window: 60)

    init(fetch: @escaping Fetch = MCPClientDocuments.download) { self.fetch = fetch }

    func client(_ id: String, from source: String = "") async throws -> MCPAuthStore.Client {
        guard id.utf8.count <= 2048, let parts = URLComponents(string: id), let url = parts.url, parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.path.count > 1, !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw MCPError("The app identifies itself with an address that is not a valid client document.")
        }
        let known: MCPAuthStore.Client? = try lock.withLock {
            if let entry = cache[id], entry.expires > Date() { return entry.client }
            guard fetches.take(source, at: Date().timeIntervalSince1970) else {
                throw MCPError("Too many apps are asking at once. Wait a minute, then try again.")
            }
            return nil
        }
        if let known { return known }
        let data: Data
        do { data = try await fetch(url) } catch { throw MCPError("The app's description at \(host) could not be loaded: \(error)") }
        guard let document = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], document["client_id"] as? String == id,
              let name = MCPOAuth.cleanName(document["client_name"] as? String),
              let uris = document["redirect_uris"] as? [String], (1 ... 50).contains(uris.count) else {
            throw MCPError("The app's description at \(host) is not valid.")
        }
        let client = MCPAuthStore.Client(name: name, redirectURIs: uris, createdAt: 0)
        lock.withLock {
            if cache.count >= 64 { cache = [:] }
            cache[id] = (client, Date().addingTimeInterval(600))
        }
        return client
    }

    // MARK: Download

    static let download: Fetch = { url in
        guard let host = url.host else { throw MCPError("it has no host") }
        let addresses = try await Task.detached { try resolve(host) }.value
        guard !addresses.isEmpty, addresses.allSatisfy(isPublic) else { throw MCPError("it is not a public address") }
        return try await Download().run(url)
    }

    /// Every address a name has, as raw bytes: 4 for IPv4, 16 for IPv6.
    static func resolve(_ host: String) throws -> [[UInt8]] {
        var hints = addrinfo()
        #if canImport(Glibc) || canImport(Musl)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif
        var list: UnsafeMutablePointer<addrinfo>?
        let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard getaddrinfo(name, "443", &hints, &list) == 0 else { throw MCPError("its host was not found") }
        defer { freeaddrinfo(list) }
        var result: [[UInt8]] = []
        var next = list
        while let entry = next {
            if let address = entry.pointee.ai_addr {
                // Offsets of sin_addr and sin6_addr, the same on every platform.
                if Int32(entry.pointee.ai_family) == Int32(AF_INET) {
                    result.append(Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(address) + 4, count: 4)))
                } else if Int32(entry.pointee.ai_family) == Int32(AF_INET6) {
                    result.append(Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(address) + 8, count: 16)))
                }
            }
            next = entry.pointee.ai_next
        }
        return result
    }

    static func isPublic(_ address: [UInt8]) -> Bool {
        if address.count == 16 {
            // IPv4 written as IPv6 (mapped, or through a NAT64 gateway) is judged as IPv4.
            if address.prefix(12) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff] || address.prefix(12) == [0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0] {
                return isPublic(Array(address.suffix(4)))
            }
            // 2000::/3 is the only global range; leave out documentation, Teredo and 6to4.
            return address[0] & 0xe0 == 0x20 && address.prefix(4) != [0x20, 0x01, 0x0d, 0xb8]
                && address.prefix(4) != [0x20, 0x01, 0, 0] && address.prefix(2) != [0x20, 0x02]
        }
        guard address.count == 4 else { return false }
        switch (address[0], address[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (172, 16 ... 31), (192, 168), (100, 64 ... 127), (198, 18 ... 19), (224..., _): return false
        case (192, 0): return address[2] != 0 && address[2] != 2
        case (198, 51): return address[2] != 100
        case (203, 0): return address[2] != 113
        default: return true
        }
    }

    /// One GET that gives up on a redirect, a large body or five seconds.
    private final class Download: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private var continuation: CheckedContinuation<Data, Error>?
        private var data = Data()

        func run(_ url: URL) async throws -> Data {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 5
            configuration.timeoutIntervalForResource = 5
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            defer { session.finishTasksAndInvalidate() }
            var request = URLRequest(url: url)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let task = session.dataTask(with: request)
            return try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    self.continuation = continuation
                    task.resume()
                }
            }
        }

        private func finish(_ result: Result<Data, Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status != 200 { finish(.failure(MCPError("HTTP \(status)"))) }
            completionHandler(status == 200 ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            data.append(chunk)
            if data.count > MCPClientDocuments.maxBytes {
                finish(.failure(MCPError("it is larger than 64 KB")))
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(error.map { .failure(MCPError($0.localizedDescription)) } ?? .success(data))
        }
    }
}
