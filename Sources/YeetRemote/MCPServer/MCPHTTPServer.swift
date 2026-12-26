import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import YeetCore

/// Serves MCP over Streamable HTTP at `/mcp`, and the OAuth endpoints beside it. Every MCP request needs the access key or
/// an OAuth access token.
final class MCPHTTPServer: @unchecked Sendable {
    typealias Request = RemoteServer.Request
    typealias Response = RemoteServer.Response

    static let maxBody = 8 * 1024 * 1024
    /// Before a request proves who sent it, little of its body is kept.
    static let maxAnonymousBody = 64 * 1024

    let service: MCPService
    let store: MCPAuthStore
    let oauth: MCPOAuth
    /// How long a tool call may stay silent before its answer becomes an event stream with keepalives.
    let streamAfter: TimeAmount
    let keepAliveEvery: TimeAmount
    private let lock = NSLock()
    private var running: [String: MCPExchange] = [:]

    init(service: MCPService, store: MCPAuthStore, oauth: MCPOAuth, streamAfter: TimeAmount = .seconds(5), keepAliveEvery: TimeAmount = .seconds(15)) {
        self.service = service
        self.store = store
        self.oauth = oauth
        self.streamAfter = streamAfter
        self.keepAliveEvery = keepAliveEvery
    }

    /// Listens and returns the channel; its `closeFuture` ends when the server does.
    func start(host: String, port: Int, group: EventLoopGroup) async throws -> Channel {
        try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                // The pipelining helper stops reading while a response is pending, which would hide that the client left.
                channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false).flatMapThrowing {
                    try channel.pipeline.syncOperations.addHandlers([IdleStateHandler(allTimeout: .seconds(120)), MCPHTTPHandler(server: self)])
                }
            }
            .bind(host: host, port: port).get()
    }

    // MARK: Who is asking

    enum Caller {
        /// A name for the caller that keeps its requests apart from others'.
        case allowed(String)
        case refused(Response)
    }

    private func bearer(_ request: Request) -> String? {
        guard let header = request.headers.first(name: "authorization") else { return nil }
        let parts = header.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return parts[1].trimmingCharacters(in: .whitespaces)
    }

    /// Whether the headers alone show a valid credential, without the slow key check.
    func isKnown(_ request: Request) -> Bool {
        guard request.path == MCPOAuth.endpoint, let token = bearer(request) else { return false }
        if MCPAuthStore.isOAuthToken(token) { return (try? store.grant(accessToken: token)) ?? nil != nil }
        return (try? store.checkKeyQuickly(token)) == true
    }

    func caller(_ request: Request) -> Caller {
        func refuse(_ status: HTTPResponseStatus, _ message: String, challenge: String?) -> Caller {
            var response = Response.error(status, message)
            if let challenge { response.headers.add(name: "WWW-Authenticate", value: challenge) }
            return .refused(response)
        }
        guard request.headers.contains(name: "authorization") else {
            return refuse(.unauthorized, "sign in with OAuth or send the access key as a bearer token", challenge: oauth.challenge(request))
        }
        guard let token = bearer(request), !token.isEmpty else {
            return refuse(.badRequest, "the Authorization header must be: Bearer TOKEN", challenge: oauth.challenge(request, error: "invalid_request"))
        }
        let invalid = refuse(.unauthorized, "the token is wrong, expired or revoked", challenge: oauth.challenge(request, error: "invalid_token"))
        do {
            if MCPAuthStore.isOAuthToken(token) {
                guard let (id, grant) = try store.grant(accessToken: token), oauth.isAudience(grant.resource) else { return invalid }
                return .allowed(id)
            }
            switch try store.checkKey(token) {
            case .accepted: return .allowed("key")
            case .wrong: return invalid
            case .throttled:
                var response = Response.error(.tooManyRequests, "too many wrong access keys; retry in a minute")
                response.headers.add(name: "Retry-After", value: "60")
                return .refused(response)
            }
        } catch { return .refused(.error(.serviceUnavailable, "\(error)")) }
    }

    // MARK: Routes

    func handle(_ request: Request, _ exchange: MCPExchange) async -> Response {
        let origin = request.headers.first(name: "origin")
        if request.path == MCPOAuth.endpoint {
            // A page on another site must not reach a server on this computer through the owner's browser.
            if let origin, !originAllowed(origin) { return .error(.forbidden, "browser origin is not allowed") }
            var response = request.method == .OPTIONS ? Response(status: .noContent) : await mcp(request, exchange)
            if let origin {
                Self.allow(origin, &response)
                response.headers.add(name: "Vary", value: "Origin")
            }
            return response
        }
        if request.path == "/health" { return .json(.ok, ["status": "ok"]) }
        let open = request.path.hasPrefix("/.well-known/") || ["/oauth/token", "/oauth/register", "/oauth/revoke"].contains(request.path)
        if open, request.method == .OPTIONS {
            var response = Response(status: .noContent)
            Self.allow("*", &response)
            return response
        }
        guard var response = await oauth.handle(request) else { return .error(.notFound, "not found") }
        if open { Self.allow("*", &response) }
        return response
    }

    private func originAllowed(_ origin: String) -> Bool {
        if origin == oauth.publicOrigin { return true }
        guard let parts = URLComponents(string: origin), let host = parts.host else { return false }
        return MCPRedirect.isLoopback(host)
    }

    private static func allow(_ origin: String, _ response: inout Response) {
        response.headers.replaceOrAdd(name: "Access-Control-Allow-Origin", value: origin)
        response.headers.replaceOrAdd(name: "Access-Control-Allow-Methods", value: "GET, POST, DELETE, OPTIONS")
        response.headers.replaceOrAdd(name: "Access-Control-Allow-Headers", value:
            "Authorization, Content-Type, Accept, MCP-Protocol-Version, Mcp-Method, Mcp-Name, Mcp-Session-Id, Last-Event-ID")
        response.headers.replaceOrAdd(name: "Access-Control-Expose-Headers", value: "Mcp-Session-Id, WWW-Authenticate, Retry-After")
        response.headers.replaceOrAdd(name: "Access-Control-Max-Age", value: "600")
    }

    private func mcp(_ request: Request, _ exchange: MCPExchange) async -> Response {
        let caller: String
        switch self.caller(request) {
        case .refused(let response): return response
        case .allowed(let name): caller = name
        }
        let session = request.headers.first(name: "mcp-session-id")
        let place = "\(caller)|\(session ?? "")|"
        if request.method == .DELETE, session != nil {
            for exchange in lock.withLock({ running.filter { $0.key.hasPrefix(place) }.map(\.value) }) { exchange.cancel() }
            return Response(status: .noContent)
        }
        guard request.method == .POST else {
            var response = Response.error(.methodNotAllowed, "send MCP messages with POST")
            response.headers.add(name: "Allow", value: "POST")
            return response
        }
        do {
            let headers = MCPService.Headers(version: request.headers.first(name: "mcp-protocol-version"),
                                             method: request.headers.first(name: "mcp-method"), name: request.headers.first(name: "mcp-name"))
            let body = try MCPService.parse(request.body)
            // Only the 2025-03-26 protocol has batches; a client that names no version may be one of those.
            if case .array(let items) = body, headers.version == nil || headers.version == "2025-03-26", !items.isEmpty {
                var answers: [JSONValue] = []
                for item in items {
                    do { if let answer = try await answer(item, headers, place, exchange).body { answers.append(answer) } }
                    catch let failure as MCPService.Failure { answers.append(failure.body) }
                }
                return answers.isEmpty ? Response(status: .accepted) : Self.json(.ok, .array(answers))
            }
            let (message, answer) = try await answer(body, headers, place, exchange)
            guard let answer else { return Response(status: .accepted) }
            var response = Self.json(.ok, answer)
            if message.method == "initialize" { response.headers.add(name: "Mcp-Session-Id", value: UUID().uuidString.lowercased()) }
            return response
        } catch let failure as MCPService.Failure {
            return Self.json(HTTPResponseStatus(statusCode: failure.status), failure.body)
        } catch { return .error(.internalServerError, "\(error)") }
    }

    private func answer(_ body: JSONValue, _ headers: MCPService.Headers, _ place: String, _ exchange: MCPExchange) async throws
        -> (message: MCPService.Message, body: JSONValue?) {
        let message = try MCPService.validate(body, headers)
        func key(_ id: JSONValue) -> String { place + String(decoding: id.compactData(), as: UTF8.self) }
        guard let id = message.id else {
            if message.method == "notifications/cancelled", let id = message.params?["requestId"] {
                lock.withLock { running[key(id)] }?.cancel()
            }
            return (message, nil)
        }
        exchange.accepted(cancelWhenClientLeaves: message.modern, mayStream: service.isToolCall(message))
        if !message.modern { lock.withLock { running[key(id)] = exchange } }
        defer { if !message.modern { lock.withLock { if running[key(id)] === exchange { running[key(id)] = nil } } } }
        do { return (message, try await service.answer(message)) }
        catch where !message.modern && error.status == 404 {
            // Older protocols read a 404 as a lost session.
            var failure = error
            failure.status = 200
            throw failure
        }
    }

    private static func json(_ status: HTTPResponseStatus, _ value: JSONValue) -> Response {
        var response = Response(status: status)
        response.body = Array(value.compactData())
        response.headers.add(name: "Content-Type", value: "application/json")
        response.secure(api: true)
        return response
    }
}

/// One request being answered, for the parts of the server that act on it from outside.
final class MCPExchange: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false
    private var cancelWhenClientLeaves = false
    private let stream: @Sendable () -> Void

    init(stream: @escaping @Sendable () -> Void) { self.stream = stream }

    func run(_ body: @escaping @Sendable () async -> Void) {
        lock.withLock {
            task = Task { await body() }
            if cancelled { task?.cancel() }
        }
    }

    func accepted(cancelWhenClientLeaves: Bool, mayStream: Bool) {
        lock.withLock { self.cancelWhenClientLeaves = cancelWhenClientLeaves }
        if mayStream { stream() }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            task?.cancel()
        }
    }

    /// The 2026-07-28 protocol cancels by disconnecting; before it, a lost connection meant nothing.
    func clientLeft() { if lock.withLock({ cancelWhenClientLeaves }) { cancel() } }
}

/// One connection. Requests are answered one at a time.
final class MCPHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private enum Phase { case idle, reading, answering, streaming, closing }

    private let server: MCPHTTPServer
    private var phase = Phase.idle
    private var request: MCPHTTPServer.Request?
    private var limit = 0
    private var keepAlive = true
    private var exchange: MCPExchange?
    private var timer: Scheduled<Void>?

    init(server: MCPHTTPServer) { self.server = server }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            guard phase == .idle else {
                // Pipelined: finish the current answer, then close so the client sends it again.
                keepAlive = false
                return
            }
            let parts = head.uri.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            let request = MCPHTTPServer.Request(method: head.method, path: String(parts.first ?? ""),
                                                query: parts.count > 1 ? MCPOAuth.form(String(parts[1])) ?? [:] : [:],
                                                headers: head.headers, body: [])
            phase = .reading
            keepAlive = head.isKeepAlive
            limit = server.isKnown(request) ? MCPHTTPServer.maxBody : MCPHTTPServer.maxAnonymousBody
            self.request = request
            if let length = head.headers.first(name: "content-length").flatMap(Int.init), length > limit { return tooLarge(context) }
            if head.headers.first(name: "expect")?.lowercased() == "100-continue" {
                context.writeAndFlush(wrapOutboundOut(.head(.init(version: .http1_1, status: .continue))), promise: nil)
            }
        case .body(var buffer):
            guard phase == .reading, let count = request?.body.count else { return }
            if count + buffer.readableBytes > limit { return tooLarge(context) }
            request?.body.append(contentsOf: buffer.readBytes(length: buffer.readableBytes) ?? [])
        case .end:
            guard phase == .reading, let request else { return }
            self.request = nil
            phase = .answering
            answer(request, context)
        }
    }

    private func answer(_ request: MCPHTTPServer.Request, _ context: ChannelHandlerContext) {
        let loop = context.eventLoop, context = NIOLoopBound(context, eventLoop: loop)
        let streams = request.headers[canonicalForm: "accept"].contains { $0.lowercased().hasPrefix("text/event-stream") }
        let exchange = MCPExchange { [self] in
            guard streams else { return }
            loop.execute { [self] in
                guard phase == .answering, timer == nil else { return }
                timer = loop.scheduleTask(in: server.streamAfter) { [self] in startStream(context.value) }
            }
        }
        self.exchange = exchange
        exchange.run { [self, server] in
            let response = await server.handle(request, exchange)
            loop.execute { [self] in finish(response, context.value) }
        }
    }

    private func startStream(_ context: ChannelHandlerContext) {
        guard phase == .answering, context.channel.isActive else { return }
        phase = .streaming
        var response = RemoteServer.Response(status: .ok)
        response.secure(api: true)
        response.headers.add(name: "Content-Type", value: "text/event-stream")
        // Reverse proxies would otherwise hold the events back.
        response.headers.add(name: "X-Accel-Buffering", value: "no")
        if !keepAlive { response.headers.add(name: "Connection", value: "close") }
        context.write(wrapOutboundOut(.head(.init(version: .http1_1, status: .ok, headers: response.headers))), promise: nil)
        beat(context)
    }

    private func beat(_ context: ChannelHandlerContext) {
        guard phase == .streaming, context.channel.isActive else { return }
        context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: ": keepalive\n\n")))), promise: nil)
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        timer = context.eventLoop.scheduleTask(in: server.keepAliveEvery) { [self] in beat(bound.value) }
    }

    private func finish(_ response: RemoteServer.Response, _ context: ChannelHandlerContext) {
        timer?.cancel()
        timer = nil
        exchange = nil
        guard context.channel.isActive, phase == .answering || phase == .streaming else { return }
        if phase == .streaming {
            var event = ByteBuffer(string: "event: message\ndata: ")
            event.writeBytes(response.body)
            event.writeString("\n\n")
            context.write(wrapOutboundOut(.body(.byteBuffer(event))), promise: nil)
        } else {
            var headers = response.headers
            if response.status != .noContent { headers.replaceOrAdd(name: "Content-Length", value: String(response.body.count)) }
            if !keepAlive { headers.replaceOrAdd(name: "Connection", value: "close") }
            context.write(wrapOutboundOut(.head(.init(version: .http1_1, status: response.status, headers: headers))), promise: nil)
            if !response.body.isEmpty { context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: response.body)))), promise: nil) }
        }
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop), close = !keepAlive
        phase = close ? .closing : .idle
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in if close { bound.value.close(promise: nil) } }
    }

    private func tooLarge(_ context: ChannelHandlerContext) {
        request = nil
        keepAlive = false
        phase = .answering
        finish(.error(.payloadTooLarge, "the request body is limited to \(limit) bytes"), context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        timer?.cancel()
        exchange?.clientLeft()
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is IdleStateHandler.IdleStateEvent, phase == .idle || phase == .reading { return context.close(promise: nil) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}
