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
    /// Fewer than the 256 files a macOS process may open by default, so a flood of connections cannot stop tools from running.
    static let maxConnections = 128

    let service: MCPService
    let store: MCPAuthStore
    let oauth: MCPOAuth
    /// How long a tool call may stay silent before its answer becomes an event stream with keepalives.
    let streamAfter: TimeAmount
    let keepAliveEvery: TimeAmount
    private let lock = NSLock()
    private var running: [String: MCPExchange] = [:]
    private var connections = 0

    init(service: MCPService, store: MCPAuthStore, oauth: MCPOAuth, streamAfter: TimeAmount = .seconds(5), keepAliveEvery: TimeAmount = .seconds(15)) {
        self.service = service
        self.store = store
        self.oauth = oauth
        self.streamAfter = streamAfter
        self.keepAliveEvery = keepAliveEvery
    }

    private static func listen(_ host: String, _ port: Int, _ bootstrap: ServerBootstrap) async throws -> Channel {
        do {
            return try await bootstrap.serverChannelOption(ChannelOptions.backlog, value: 256)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1).bind(host: host, port: port).get()
        } catch {
            let reason = (error as? IOError).map { String(cString: strerror($0.errnoCode)) } ?? "\(error)"
            throw MCPError("could not listen on \(host) port \(port): \(reason)")
        }
    }

    /// Throws when a server could not listen there now.
    static func checkAddress(host: String, port: Int, group: EventLoopGroup) async throws {
        try await listen(host, port, ServerBootstrap(group: group)).close().get()
    }

    /// Listens and returns the channel; its `closeFuture` ends when the server does.
    func start(host: String, port: Int, group: EventLoopGroup) async throws -> Channel {
        try await Self.listen(host, port, ServerBootstrap(group: group)
            .childChannelInitializer { [self] channel in
                guard lock.withLock({ connections < Self.maxConnections }) else { return channel.eventLoop.makeFailedFuture(MCPError("too many connections")) }
                lock.withLock { connections += 1 }
                channel.closeFuture.whenComplete { [self] _ in lock.withLock { connections -= 1 } }
                // The pipelining helper stops reading while a response is pending, which would hide that the client left.
                return channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false).flatMapThrowing {
                    try channel.pipeline.syncOperations.addHandlers([IdleStateHandler(allTimeout: .seconds(120)), MCPHTTPHandler(server: self)])
                }
            })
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
            switch try store.checkKey(token, from: request.source) {
            case .accepted: return .allowed("key")
            case .wrong: return invalid
            case .throttled:
                var response = Response.error(.tooManyRequests, "too many wrong access keys; retry in a minute")
                response.headers.add(name: "Retry-After", value: "60")
                return .refused(response)
            }
        } catch { return .refused(.error(.serviceUnavailable, "\(error)")) }
    }

    /// The answer to a request that will not be served whatever its body says, for one too large to read before knowing.
    func refusal(_ request: Request) -> Response? {
        let origin = request.headers.first(name: "origin")
        if let origin, !originAllowed(origin) { return Self.foreignOrigin }
        guard case .refused(var response) = caller(request) else { return nil }
        if let origin { Self.allow(origin, &response) }
        return response
    }

    // MARK: Routes

    func handle(_ request: Request, _ exchange: MCPExchange) async -> Response {
        let origin = request.headers.first(name: "origin")
        if request.path == MCPOAuth.endpoint {
            // A page on another site must not reach a server on this computer through the owner's browser.
            if let origin, !originAllowed(origin) { return Self.foreignOrigin }
            var response = request.method == .OPTIONS ? Response(status: .noContent) : await mcp(request, exchange)
            if let origin { Self.allow(origin, &response) }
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

    private static let foreignOrigin = Response.error(.forbidden, "browser origin is not allowed")

    /// Web apps that may call from their own pages, with their subdomains. They still need a token: there are no cookies to ride on.
    private static let webApps = ["chatgpt.com", "openai.com"]

    static func isWebApp(_ origin: String) -> Bool {
        guard origin.hasPrefix("https://") else { return false }
        let host = origin.dropFirst("https://".count)
        // Only a bare name, so that no path, port or user part can end in an allowed one.
        guard host.utf8.allSatisfy({ (97 ... 122).contains($0) || (48 ... 57).contains($0) || $0 == 45 || $0 == 46 }) else { return false }
        return webApps.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private func originAllowed(_ origin: String) -> Bool {
        if origin == oauth.publicOrigin || Self.isWebApp(origin) { return true }
        guard let parts = URLComponents(string: origin), let host = parts.host else { return false }
        return MCPRedirect.isLoopback(host)
    }

    private static func allow(_ origin: String, _ response: inout Response) {
        response.headers.replaceOrAdd(name: "Access-Control-Allow-Origin", value: origin)
        if origin != "*" { response.headers.replaceOrAdd(name: "Vary", value: "Origin") }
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
                    do { if let answer = try await answer(item, headers, caller, place, exchange).body { answers.append(answer) } }
                    catch let failure as MCPService.Failure { answers.append(failure.body) }
                }
                return answers.isEmpty ? Response(status: .accepted) : Self.json(.ok, .array(answers))
            }
            let (message, answer) = try await answer(body, headers, caller, place, exchange)
            guard let answer else { return Response(status: .accepted) }
            var response = Self.json(.ok, answer)
            if message.method == "initialize" { response.headers.add(name: "Mcp-Session-Id", value: UUID().uuidString.lowercased()) }
            return response
        } catch let failure as MCPService.Failure {
            return Self.json(HTTPResponseStatus(statusCode: failure.status), failure.body)
        } catch { return .error(.internalServerError, "\(error)") }
    }

    private func answer(_ body: JSONValue, _ headers: MCPService.Headers, _ caller: String, _ place: String,
                        _ exchange: MCPExchange) async throws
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
        do { return (message, try await service.answer(message, caller: caller)) }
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

    /// `checking` is a pause in reading: the body is larger than a stranger may send, so the slow key check comes first.
    private enum Phase { case idle, reading, checking, answering, streaming, closing }

    private let server: MCPHTTPServer
    private var phase = Phase.idle
    private var request: MCPHTTPServer.Request?
    private var limit = 0
    private var keepAlive = true
    /// Parts that had already arrived when reading paused.
    private var waiting: [HTTPServerRequestPart] = []
    private var wantsContinue = false
    /// Whether the client may still be sending the body of a request that is already answered.
    private var unread = false
    private var exchange: MCPExchange?
    private var timer: Scheduled<Void>?

    init(server: MCPHTTPServer) { self.server = server }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        receive(unwrapInboundIn(data), context)
    }

    private func receive(_ part: HTTPServerRequestPart, _ context: ChannelHandlerContext) {
        if phase == .checking { return waiting.append(part) }
        switch part {
        case .head(let head):
            guard phase == .idle else {
                // Pipelined: finish the current answer, then close so the client sends it again.
                keepAlive = false
                return
            }
            let parts = head.uri.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            let request = MCPHTTPServer.Request(method: head.method, path: String(parts.first ?? ""),
                                                query: parts.count > 1 ? MCPOAuth.form(String(parts[1])) ?? [:] : [:],
                                                headers: head.headers, body: [],
                                                source: MCPRateLimit.source(peer: context.remoteAddress, headers: head.headers))
            phase = .reading
            keepAlive = head.isKeepAlive
            limit = server.isKnown(request) ? MCPHTTPServer.maxBody : MCPHTTPServer.maxAnonymousBody
            self.request = request
            wantsContinue = head.headers.first(name: "expect")?.lowercased() == "100-continue"
            if let length = head.headers.first(name: "content-length").flatMap(Int.init), length > limit {
                return tooLarge(request, length, nil, context)
            }
            sendContinue(context)
        case .body(var buffer):
            // No copy of the request here: appending to a shared body would copy all of it for every chunk.
            guard phase == .reading, let count = request?.body.count else { return }
            let size = count + buffer.readableBytes
            if size > limit { return tooLarge(request!, size, part, context) }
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
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop), close = !keepAlive, unread = unread
        phase = close ? .closing : .idle
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            guard close else { return }
            let context = bound.value
            guard unread else { return context.close(promise: nil) }
            // Closing with input unread resets the connection, and the client may lose the answer. Let it finish reading first.
            context.close(mode: .output, promise: nil)
            context.eventLoop.scheduleTask(in: .seconds(2)) { bound.value.close(promise: nil) }
        }
    }

    private func sendContinue(_ context: ChannelHandlerContext) {
        guard wantsContinue else { return }
        wantsContinue = false
        context.writeAndFlush(wrapOutboundOut(.head(.init(version: .http1_1, status: .continue))), promise: nil)
    }

    /// The body is `size` bytes or more, over the limit. A client that is not known yet may still turn out to be allowed
    /// more, and one that is not should hear that it must sign in, so its key is checked before going on with `part`.
    private func tooLarge(_ request: MCPHTTPServer.Request, _ size: Int, _ part: HTTPServerRequestPart?, _ context: ChannelHandlerContext) {
        guard limit < MCPHTTPServer.maxBody, request.path == MCPOAuth.endpoint, request.method != .OPTIONS else { return reject(nil, context) }
        phase = .checking
        waiting = part.map { [$0] } ?? []
        let loop = context.eventLoop, context = NIOLoopBound(context, eventLoop: loop)
        setReading(false, context.value)
        Task { [self, server] in
            let refusal = server.refusal(request)
            loop.execute { [self] in
                let context = context.value
                guard phase == .checking, context.channel.isActive else { return }
                limit = MCPHTTPServer.maxBody
                let parts = waiting
                waiting = []
                if refusal != nil || size > limit { reject(refusal, context) }
                else {
                    phase = .reading
                    sendContinue(context)
                    for part in parts { receive(part, context) }
                }
                setReading(true, context)
            }
        }
    }

    /// Answers without reading the rest of the body, then closes.
    private func reject(_ response: MCPHTTPServer.Response?, _ context: ChannelHandlerContext) {
        request = nil
        keepAlive = false
        unread = true
        phase = .answering
        finish(response ?? .error(.payloadTooLarge, "the request body is limited to \(limit) bytes"), context)
    }

    private func setReading(_ on: Bool, _ context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.autoRead, value: on).whenFailure { _ in }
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
