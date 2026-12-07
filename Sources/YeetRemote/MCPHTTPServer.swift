import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import YeetCore
import YeetService

/// `yeet mcpserver` over HTTP: JSON-RPC POSTs on `/mcp`, authorized with `Authorization: Bearer <access key>` when the
/// port's auth mode is not `none`. OAuth endpoints are not served.
public struct MCPHTTPServerBackend: MCPHTTPBackend {
    public init() {}

    public func hashKey(_ key: String) -> String {
        var salt = [UInt8](repeating: 0, count: 16)
        for index in salt.indices { salt[index] = UInt8.random(in: 0...255) }
        return Argon2.hash(key, salt: salt)
    }

    public func verifyKey(_ key: String, hash: String) -> Bool { Argon2.verify(key, phc: hash) }

    public func serve(options: MCPHTTPOptions, server: YeetMCPServer, auth: MCPAuthStore,
                      ready: @escaping @Sendable (String) -> Void) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 64)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(MCPHTTPHandler(server: server, auth: auth))
                }
            }
        let channel = try await bootstrap.bind(host: options.bindHost, port: options.port).get()
        let address = channel.localAddress.map { "\($0.ipAddress ?? options.bindHost):\($0.port ?? options.port)" }
            ?? "\(options.bindHost):\(options.port)"
        FileHandle.standardError.write(Data("Yeet MCP daemon listening on \(address) (\(options.publicURL.absoluteString))\n".utf8))
        ready(address)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let sources = [SIGTERM, SIGINT].map { DispatchSource.makeSignalSource(signal: $0) }
        for source in sources {
            source.setEventHandler { channel.close(promise: nil) }
            source.resume()
        }
        try await channel.closeFuture.get()
        sources.forEach { $0.cancel() }
        try? await group.shutdownGracefully()
    }
}

final class MCPHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    static let maxBody = 16 * 1024 * 1024
    let server: YeetMCPServer
    let auth: MCPAuthStore
    private var head: HTTPRequestHead?
    private var body: [UInt8] = []
    private var tooLarge = false

    init(server: YeetMCPServer, auth: MCPAuthStore) { self.server = server; self.auth = auth }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head): self.head = head; body = []; tooLarge = false
        case .body(var buffer):
            if body.count + buffer.readableBytes > Self.maxBody { tooLarge = true }
            else if let bytes = buffer.readBytes(length: buffer.readableBytes) { body += bytes }
        case .end:
            guard let head else { return }
            self.head = nil
            let request = body
            let large = tooLarge
            let loop = context.eventLoop
            let bound = NIOLoopBound(context, eventLoop: loop)
            Task {
                let (status, text) = large ? (.payloadTooLarge, #"{"error":"request body is too large"}"#) : await self.respond(head, request)
                loop.execute {
                    let context = bound.value
                    var headers = HTTPHeaders()
                    headers.add(name: "Content-Type", value: "application/json")
                    headers.add(name: "Cache-Control", value: "no-store")
                    headers.add(name: "Content-Length", value: "\(text.utf8.count)")
                    if status == .unauthorized { headers.add(name: "WWW-Authenticate", value: #"Bearer realm="yeet-mcp""#) }
                    if !head.isKeepAlive { headers.add(name: "Connection", value: "close") }
                    context.write(self.wrapOutboundOut(.head(HTTPResponseHead(version: head.version, status: status, headers: headers))), promise: nil)
                    context.write(self.wrapOutboundOut(.body(.byteBuffer(context.channel.allocator.buffer(string: text)))), promise: nil)
                    context.writeAndFlush(self.wrapOutboundOut(.end(nil))).whenComplete { _ in
                        if !head.isKeepAlive { context.close(promise: nil) }
                    }
                }
            }
        }
    }

    func respond(_ head: HTTPRequestHead, _ body: [UInt8]) async -> (HTTPResponseStatus, String) {
        let path = URLComponents(string: head.uri)?.path ?? head.uri
        guard path == "/mcp" else { return (.notFound, #"{"error":"not found"}"#) }
        guard head.method == .POST else { return (.methodNotAllowed, #"{"error":"use POST for MCP JSON-RPC"}"#) }
        if let status = try? auth.status(), status.mode != .none {
            let header = head.headers.first(name: "authorization") ?? ""
            let token = header.lowercased().hasPrefix("bearer ") ? String(header.dropFirst(7)).trimmingCharacters(in: .whitespaces) : ""
            guard !token.isEmpty, auth.verifyKey(token) else { return (.unauthorized, #"{"error":"unauthorized"}"#) }
        }
        guard let response = await server.handleText(String(decoding: body, as: UTF8.self)) else { return (.accepted, "") }
        return (.ok, String(decoding: response.compactData(), as: UTF8.self))
    }
}
