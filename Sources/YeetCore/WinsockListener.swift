#if os(Windows)
import Foundation
import WinSDK

/// A TCP listener on 127.0.0.1 over Winsock: the Windows side of the OAuth redirect listeners (ChatGPT sign-in, MCP
/// login) and of the stdio MCP bridge. Requests are small, so each connection is read whole and answered once.
final class WinsockListener: @unchecked Sendable {
    private static let started: Bool = {
        var data = WSADATA()
        return WSAStartup(WORD(0x0202), &data) == 0
    }()

    private let socket: SOCKET
    let port: Int
    private let lock = NSLock()
    private var closed = false

    private init(socket: SOCKET, port: Int) { self.socket = socket; self.port = port }

    /// Listens on `127.0.0.1:port` (`0` picks a free port); nil when the port is taken or Winsock is unavailable.
    static func open(port: Int, backlog: Int32 = 8) -> WinsockListener? {
        guard started else { return nil }
        let fd = WinSDK.socket(AF_INET, SOCK_STREAM, 0)
        guard fd != SOCKET.max else { return nil }
        var address = sockaddr_in()
        address.sin_family = ADDRESS_FAMILY(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.S_un.S_addr = UInt32(0x7F00_0001).bigEndian
        let size = Int32(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { WinSDK.bind(fd, $0, size) }
        }
        guard bound == 0, WinSDK.listen(fd, backlog) == 0 else { closesocket(fd); return nil }
        var length = size
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return WinsockListener(socket: fd, port: Int(UInt16(bigEndian: address.sin_port)))
    }

    enum Accepted { case client(SOCKET), timedOut, closed }

    /// Waits up to `seconds` for a connection. A client socket gets a receive timeout so a silent peer cannot hang it.
    func accept(waitingAtMost seconds: TimeInterval) -> Accepted {
        if lock.withLock({ closed }) { return .closed }
        var poller = WSAPOLLFD(fd: socket, events: SHORT(0x0100) /* POLLRDNORM */, revents: 0)
        let ready = WSAPoll(&poller, 1, Int32(max(0, min(seconds, 1)) * 1000))
        if lock.withLock({ closed }) { return .closed }
        if ready < 0 { return .closed }
        if ready == 0 { return .timedOut }
        let client = WinSDK.accept(socket, nil, nil)
        guard client != SOCKET.max else { return lock.withLock({ closed }) ? .closed : .timedOut }
        var timeout = DWORD(10_000)
        _ = withUnsafeBytes(of: &timeout) {
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32($0.count))
        }
        return .client(client)
    }

    func close() {
        let first = lock.withLock { () -> Bool in defer { closed = true }; return !closed }
        if first { closesocket(socket) }
    }

    /// Reads one HTTP request: the head as text and a body of `Content-Length` bytes (at most `maxBody`).
    static func receive(_ client: SOCKET, maxBody: Int = 64 << 20) -> (head: String, body: Data)? {
        var data = Data()
        var buffer = [CChar](repeating: 0, count: 16384)
        var headEnd: Data.Index?
        var expected = 0
        while true {
            if let end = headEnd, data.count - (end + 4) >= expected { break }
            let count = recv(client, &buffer, Int32(buffer.count), 0)
            guard count > 0 else { return headEnd == nil ? nil : (head(data, headEnd!), body(data, headEnd!)) }
            buffer.withUnsafeBytes { data.append(contentsOf: $0.prefix(Int(count))) }
            if headEnd == nil, let range = data.range(of: Data("\r\n\r\n".utf8)) {
                headEnd = range.lowerBound
                let text = head(data, range.lowerBound)
                for line in text.split(separator: "\r\n").dropFirst() {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    if parts.count == 2, parts[0].lowercased() == "content-length" {
                        expected = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }
                guard expected <= maxBody else { return nil }
            }
            if headEnd == nil, data.count > 65536 { return nil }
        }
        return (head(data, headEnd!), body(data, headEnd!).prefix(expected))
    }

    private static func head(_ data: Data, _ end: Data.Index) -> String {
        String(decoding: data[data.startIndex..<end], as: UTF8.self)
    }

    private static func body(_ data: Data, _ end: Data.Index) -> Data { Data(data[(end + 4)...]) }

    /// The request target of a head (`GET /callback?code=... HTTP/1.1` gives `/callback?code=...`).
    static func target(of head: String) -> (method: String, target: String)? {
        let parts = (head.split(separator: "\r\n").first ?? "").split(separator: " ")
        return parts.count >= 2 ? (String(parts[0]), String(parts[1])) : nil
    }

    @discardableResult
    static func send(_ client: SOCKET, _ data: Data) -> Bool {
        var offset = 0
        while offset < data.count {
            let sent = data.withUnsafeBytes { raw -> Int32 in
                let base = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: CChar.self)
                return WinSDK.send(client, base, Int32(min(data.count - offset, 1 << 20)), 0)
            }
            guard sent > 0 else { return false }
            offset += Int(sent)
        }
        return true
    }

    /// Answers with a complete plain-text response and closes the connection.
    static func reply(_ client: SOCKET, status: String, body: String) {
        let text = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        send(client, Data(text.utf8))
        closeClient(client)
    }

    static func closeClient(_ client: SOCKET) {
        shutdown(client, Int32(SD_SEND))
        closesocket(client)
    }
}
#endif
