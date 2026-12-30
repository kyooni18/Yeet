import Foundation
import YeetCore
import GenericAI
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import YeetGateway

/// Yeet Remote over HTTP (Rust `src/remote/server.rs`): the Remote protocol on `/api/ws`, the auth endpoints, attachment
/// uploads, and the installed Web UI.
public final class RemoteServer: @unchecked Sendable {
    public let auth: RemoteAuth
    let gateway: Gateway
    let webDirectory: URL?
    static let maxBody = 25 * 1024 * 1024
    /// Sign-in requests are small; only a signed-in attachment upload may use `maxBody`.
    static let maxSmallBody = 64 * 1024
    static let maxMessage = 16 * 1024 * 1024
    private let connectionIDs = ManagedAtomicCounter()

    public init(gateway: Gateway, auth: RemoteAuth, webDirectory: URL?) {
        self.gateway = gateway
        self.auth = auth
        self.webDirectory = webDirectory
    }

    /// The Web UI at `$YEET_WEBUI_DIR`, or `../share/yeet/webui` beside the executable.
    public static func installedWebUI() -> URL? {
        let candidates = [
            ProcessInfo.processInfo.environment["YEET_WEBUI_DIR"].map { URL(fileURLWithPath: $0) },
            // Not `arguments[0]`: started from PATH it is a bare name, which would resolve against the current folder.
            (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("share/yeet/webui"),
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("index.html").path) }
    }

    public func run(host: String, port: Int) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                let http = HTTPHandler(server: self)
                let upgrader = NIOWebSocketServerUpgrader(
                    maxFrameSize: Self.maxMessage,
                    shouldUpgrade: { channel, head in
                        let headers = head.headers
                        guard self.auth.isAuthorized(cookie: headers.first(name: "cookie")),
                              self.auth.originAllowed(origin: headers.first(name: "origin"), host: headers.first(name: "host")) else {
                            return channel.eventLoop.makeSucceededFuture(nil)
                        }
                        var response = HTTPHeaders()
                        let protocols = headers[canonicalForm: "sec-websocket-protocol"].map(String.init)
                        if protocols.contains("yeet.remote.v1") { response.add(name: "Sec-WebSocket-Protocol", value: "yeet.remote.v1") }
                        return channel.eventLoop.makeSucceededFuture(response)
                    },
                    upgradePipelineHandler: { channel, head in
                        channel.pipeline.removeHandler(http).flatMap { _ in
                            channel.pipeline.addHandler(SocketHandler(server: self, id: self.connectionIDs.next(),
                                                                      cookie: head.headers.first(name: "cookie")))
                        }
                    })
                return channel.pipeline.configureHTTPServerPipeline(
                    withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
                ).flatMap { channel.pipeline.addHandler(http) }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
        let channel = try await bootstrap.bind(host: host, port: port).get()
        try await channel.closeFuture.get()
    }

    // MARK: HTTP

    struct Request {
        var method: HTTPMethod
        var path: String
        var query: [String: String]
        var headers: HTTPHeaders
        var body: [UInt8]
    }

    struct Response {
        var status: HTTPResponseStatus
        var headers: HTTPHeaders = HTTPHeaders()
        var body: [UInt8] = []

        static func json(_ status: HTTPResponseStatus, _ value: Any) -> Response {
            var response = Response(status: status)
            response.body = Array((try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8))
            response.headers.add(name: "Content-Type", value: "application/json")
            response.secure(api: true)
            return response
        }

        static func error(_ status: HTTPResponseStatus, _ message: String) -> Response { json(status, ["error": message]) }

        mutating func secure(api: Bool) {
            headers.replaceOrAdd(name: "Cache-Control", value: "no-store")
            headers.replaceOrAdd(name: "X-Content-Type-Options", value: "nosniff")
            headers.replaceOrAdd(name: "Referrer-Policy", value: "no-referrer")
            if !api {
                headers.replaceOrAdd(name: "Content-Security-Policy", value:
                    "default-src 'self'; connect-src 'self' ws: wss:; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; script-src 'self'; frame-ancestors 'none'; base-uri 'none'")
            }
        }
    }

    func handle(_ request: Request) async -> Response {
        let headers = request.headers
        let originOK = auth.originAllowed(origin: headers.first(name: "origin"), host: headers.first(name: "host"))
        let body = (try? JSONSerialization.jsonObject(with: Data(request.body))) as? [String: Any] ?? [:]
        func session(_ token: String) -> Response {
            var response = Response.json(.ok, ["ok": true])
            response.headers.add(name: "Set-Cookie", value: auth.sessionCookie(token))
            return response
        }
        switch (request.method, request.path) {
        case (.GET, "/api/protocol"):
            return .json(.ok, ["version": RemoteProtocol.version, "minVersion": RemoteProtocol.minVersion,
                               "maxVersion": RemoteProtocol.maxVersion, "websocket": "/api/ws", "features": RemoteProtocol.features])
        case (.GET, "/api/auth/status"):
            let methods = auth.methods
            let access = auth.access(cookie: headers.first(name: "cookie"))
            var status: [String: Any] = ["required": auth.required, "authenticated": access != nil,
                                         "key": methods.key, "passkey": methods.passkey,
                                         "enrollmentValid": request.query["enroll"].map(auth.enrollmentValid) ?? false]
            if let access { status["access"] = Self.describe(access) }
            status["manageKeys"] = auth.required && access?.can(.admin) == true
            return .json(.ok, status)
        case (.POST, "/api/auth/logout"):
            guard originOK else { return .error(.forbidden, "browser origin is not allowed") }
            auth.signOut(cookie: headers.first(name: "cookie"))
            var response = Response.json(.ok, ["ok": true])
            response.headers.add(name: "Set-Cookie", value: auth.clearedCookie)
            return response
        case (_, let path) where path == "/api/keys" || path.hasPrefix("/api/keys/"):
            guard originOK else { return .error(.forbidden, "browser origin is not allowed") }
            return keys(request, body: body)
        case (.POST, "/api/auth/key"):
            guard originOK else { return .error(.forbidden, "browser origin is not allowed") }
            if !auth.takeGuess() {
                var response = Response.error(.tooManyRequests, "too many failed access-key attempts; retry in a minute")
                response.headers.add(name: "Retry-After", value: "60")
                return response
            }
            let key = body["key"] as? String ?? ""
            let auth = self.auth
            let token = await Task.detached { auth.verifyAccessKey(key) }.value
            return token.map(session) ?? .error(.unauthorized, "invalid access key")
        case (.POST, "/api/auth/passkey/begin"):
            guard originOK else { return .error(.forbidden, "browser origin is not allowed") }
            do { return .json(.ok, try auth.beginAuthentication()) } catch { return .error(.badRequest, "\(error)") }
        case (.POST, "/api/auth/passkey/finish"):
            guard originOK else { return .error(.forbidden, "browser origin is not allowed") }
            do {
                return session(try auth.finishAuthentication(
                    transaction: body["transaction"] as? String ?? "", credential: body["credential"] as? [String: Any] ?? [:],
                    enrollment: body["enrollment_token"] as? String))
            } catch { return .error(.unauthorized, "\(error)") }
        case (.POST, "/api/auth/passkey/register/begin"):
            guard originOK else { return .error(.forbidden, "browser origin is not allowed") }
            do { return .json(.ok, try auth.beginRegistration(body["token"] as? String ?? "")) } catch {
                return .error(.unauthorized, "\(error)")
            }
        case (.POST, "/api/auth/passkey/register/finish"):
            guard originOK else { return .error(.forbidden, "browser origin is not allowed") }
            do {
                return session(try auth.finishRegistration(
                    transaction: body["transaction"] as? String ?? "", credential: body["credential"] as? [String: Any] ?? [:]))
            } catch { return .error(.unauthorized, "\(error)") }
        case (.POST, "/api/attachments"):
            guard originOK else { return .error(.forbidden, "browser origin is not allowed") }
            guard let access = auth.access(cookie: headers.first(name: "cookie")) else { return .error(.unauthorized, "authentication required") }
            guard access.can(.prompt) else { return .error(.forbidden, "this access key may not send prompts") }
            let name = headers.first(name: "x-yeet-name").map { $0.removingPercentEncoding ?? $0 }
            do {
                let stored = try AttachmentStore.shared.store(
                    mediaType: headers.first(name: "content-type") ?? "application/octet-stream", bytes: Data(request.body), name: name)
                return .json(.ok, stored.foundation)
            } catch { return .error(.badRequest, "\(error)") }
        case (.DELETE, let path) where path.hasPrefix("/api/attachments/"):
            guard originOK else { return .error(.forbidden, "browser origin is not allowed") }
            guard auth.isAuthorized(cookie: headers.first(name: "cookie")) else { return .error(.unauthorized, "authentication required") }
            return .json(.ok, ["removed": AttachmentStore.shared.remove(String(path.dropFirst("/api/attachments/".count)))])
        case (_, let path) where path.hasPrefix("/api/"):
            return .error(.notFound, "not found")
        case (.GET, let path), (.HEAD, let path):
            return asset(path)
        default:
            return .error(.methodNotAllowed, "method not allowed")
        }
    }

    static func describe(_ access: RemoteAccess) -> [String: Any] {
        ["name": access.name, "keyId": access.keyID as Any? ?? NSNull(),
         "permissions": RemotePermission.allCases.filter(access.can).map(\.rawValue), "workspaces": access.workspaces]
    }

    static func describe(_ key: RemoteAccessKey) -> [String: Any] {
        ["id": key.id, "name": key.name, "hint": key.hint, "permissions": key.permissions, "workspaces": key.workspaces,
         "createdAt": key.createdAt, "expiresAt": key.expiresAt as Any? ?? NSNull(), "expired": key.isExpired()]
    }

    /// `/api/keys`: list (GET), create (POST) and revoke (DELETE `/api/keys/<id>`) scoped access keys.
    private func keys(_ request: Request, body: [String: Any]) -> Response {
        let cookie = request.headers.first(name: "cookie")
        // Only a signed-in admin (an admin key, the owner key or a passkey). A server without authentication has no one
        // signed in, so its first admin key comes from the TUI or `yeet remote key add`.
        guard auth.required else {
            return .error(.forbidden, "create an admin key first: /keys in the TUI, or yeet remote key add <name> --allow admin")
        }
        guard let access = auth.access(cookie: cookie) else { return .error(.unauthorized, "authentication required") }
        guard access.can(.admin) else { return .error(.forbidden, "managing access keys needs an admin key") }
        let store = auth.keyStore
        do {
            switch (request.method, request.path) {
            case (.GET, "/api/keys"):
                return .json(.ok, ["keys": try store.list().map(Self.describe), "ownerKey": auth.hasOwnerKey,
                                   "current": access.keyID as Any? ?? NSNull()])
            case (.POST, "/api/keys"):
                // Only a JSON client gets here, so another site's plain form cannot make one.
                guard request.headers.first(name: "content-type")?.hasPrefix("application/json") == true else {
                    return .error(.badRequest, "send JSON")
                }
                let permissions = body["permissions"] as? [String] ?? []
                let granted = Set(permissions.compactMap(RemotePermission.init(rawValue:)))
                guard granted.count == Set(permissions).count else { return .error(.badRequest, "unknown permission") }
                let created = try store.create(name: body["name"] as? String ?? "", permissions: granted,
                                               workspaces: body["workspaces"] as? [String] ?? [],
                                               expiresInDays: (body["expiresInDays"] as? NSNumber)?.intValue)
                return Response.json(.ok, ["key": Self.describe(created.key), "secret": created.secret,
                                                   "ownerSecret": created.ownerSecret as Any? ?? NSNull()])
            case (.DELETE, let path) where path.hasPrefix("/api/keys/"):
                return try store.revoke(String(path.dropFirst("/api/keys/".count)))
                    ? .json(.ok, ["ok": true]) : .error(.notFound, "no such key")
            default:
                return .error(.methodNotAllowed, "method not allowed")
            }
        } catch {
            return .error(.badRequest, "\(error)")
        }
    }

    func asset(_ path: String) -> Response {
        guard let webDirectory else {
            var response = Response(status: .notFound, body: Array("The Yeet Web UI is not installed. Set YEET_WEBUI_DIR.".utf8))
            response.secure(api: false)
            return response
        }
        let relative = path.split(separator: "/").map(String.init)
        let index = relative.isEmpty || path == "/index.html" || path == "/enroll"
        var file = webDirectory.appendingPathComponent("index.html")
        if !index, !relative.contains(where: { $0 == ".." || $0 == "." || $0.hasPrefix(".") }) {
            let candidate = relative.reduce(webDirectory) { $0.appendingPathComponent($1) }
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory), !isDirectory.boolValue {
                file = candidate
            } else if candidate.pathExtension.isEmpty == false {
                return .error(.notFound, "not found")
            }
        }
        guard let data = try? Data(contentsOf: file) else { return .error(.notFound, "not found") }
        var response = Response(status: .ok, body: Array(data))
        response.headers.add(name: "Content-Type", value: Self.contentType(file.pathExtension))
        response.secure(api: false)
        if file.lastPathComponent != "index.html" && file.path.contains("/assets/") {
            response.headers.replaceOrAdd(name: "Cache-Control", value: "public, max-age=31536000, immutable")
        }
        return response
    }

    static func contentType(_ ext: String) -> String {
        switch ext {
        case "html": "text/html; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "json", "map", "webmanifest": "application/json; charset=utf-8"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "ico": "image/x-icon"
        case "woff": "font/woff"
        case "woff2": "font/woff2"
        default: "application/octet-stream"
        }
    }
}

final class ManagedAtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 1_000_000
    func next() -> Int { lock.withLock { value += 1; return value } }
}

extension JSON {
    /// As Foundation objects, for JSONSerialization.
    var foundation: Any {
        switch self {
        case .null: NSNull()
        case .bool(let b): b
        case .number(let n): n.rounded() == n && abs(n) < 1e15 ? Int(n) as Any : n
        case .string(let s): s
        case .array(let a): a.map(\.foundation)
        case .object(let o): o.mapValues(\.foundation)
        }
    }
}

/// Reads one HTTP request at a time and answers it from `RemoteServer.handle`.
final class HTTPHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    let server: RemoteServer
    private var head: HTTPRequestHead?
    private var body: [UInt8] = []
    private var tooLarge = false
    private var limit = RemoteServer.maxSmallBody
    private var keepsBody = true

    init(server: RemoteServer) { self.server = server }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            self.head = head
            body = []
            tooLarge = false
            let upload = head.uri.hasPrefix("/api/attachments")
            limit = upload ? RemoteServer.maxBody : RemoteServer.maxSmallBody
            keepsBody = !upload || server.auth.isAuthorized(cookie: head.headers.first(name: "cookie")) // Otherwise a 401, with nothing stored.
        case .body(var buffer):
            if !keepsBody { return }
            if tooLarge || body.count + buffer.readableBytes > limit { tooLarge = true; body = [] } else if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                body += bytes
            }
        case .end:
            guard let head else { return }
            self.head = nil
            let components = URLComponents(string: head.uri)
            var query: [String: String] = [:]
            for item in components?.queryItems ?? [] { query[item.name] = item.value }
            let request = RemoteServer.Request(method: head.method, path: components?.path ?? head.uri, query: query,
                                               headers: head.headers, body: body)
            let keepAlive = head.isKeepAlive
            let version = head.version
            let large = tooLarge
            let server = self.server
            let loop = context.eventLoop
            let bound = NIOLoopBound(context, eventLoop: loop)
            Task {
                let response = large ? RemoteServer.Response.error(.payloadTooLarge, "the request body is too large")
                    : await server.handle(request)
                loop.execute {
                    let context = bound.value
                    var headers = response.headers
                    headers.replaceOrAdd(name: "Content-Length", value: "\(response.body.count)")
                    if !keepAlive { headers.replaceOrAdd(name: "Connection", value: "close") }
                    context.write(self.wrapOutboundOut(.head(HTTPResponseHead(version: version, status: response.status, headers: headers))),
                                  promise: nil)
                    if request.method != .HEAD {
                        context.write(self.wrapOutboundOut(.body(.byteBuffer(context.channel.allocator.buffer(bytes: response.body)))),
                                      promise: nil)
                    }
                    context.writeAndFlush(self.wrapOutboundOut(.end(nil))).whenComplete { _ in
                        if !keepAlive { context.close(promise: nil) }
                    }
                }
            }
        }
    }
}

/// One WebSocket: text messages go to the gateway, and gateway messages come back as text frames.
final class SocketHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame
    let server: RemoteServer
    let id: Int
    let cookie: String?
    private var sessionCheck: RepeatedTask?
    private var pending: [UInt8] = []
    private var queue: AsyncStream<String>.Continuation?

    init(server: RemoteServer, id: Int, cookie: String?) {
        self.server = server
        self.id = id
        self.cookie = cookie
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let channel = context.channel
        let server = self.server, cookie = self.cookie
        // A socket ends with the session that opened it, also when it only listens.
        let access = server.auth.access(cookie: cookie)
        sessionCheck = channel.eventLoop.scheduleRepeatedTask(initialDelay: .seconds(5), delay: .seconds(5)) { _ in
            if server.auth.access(cookie: cookie) != access { channel.close(promise: nil) }
        }
        let (stream, continuation) = AsyncStream<String>.makeStream()
        queue = continuation
        let gateway = server.gateway
        let id = self.id
        Task {
            guard let access else { channel.close(promise: nil); return }
            await gateway.open(id, access: access) { text in
                if let text {
                    var buffer = channel.allocator.buffer(capacity: text.utf8.count)
                    buffer.writeString(text)
                    channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .text, data: buffer), promise: nil)
                } else {
                    var buffer = channel.allocator.buffer(capacity: 2)
                    buffer.write(webSocketErrorCode: .normalClosure)
                    channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .connectionClose, data: buffer)).whenComplete { _ in
                        channel.close(promise: nil)
                    }
                }
            }
            for await text in stream { await gateway.receive(id, text: text) }
            await gateway.close(id)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        sessionCheck?.cancel()
        queue?.finish()
        queue = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard server.auth.isAuthorized(cookie: cookie) else { context.close(promise: nil); return }
        var frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text, .continuation:
            var payload = frame.unmaskedData
            pending += payload.readBytes(length: payload.readableBytes) ?? []
            guard pending.count <= RemoteServer.maxMessage else { context.close(promise: nil); return }
            if frame.fin {
                queue?.yield(String(decoding: pending, as: UTF8.self))
                pending = []
            }
        case .ping:
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)), promise: nil)
        case .connectionClose:
            var buffer = context.channel.allocator.buffer(capacity: 2)
            buffer.write(webSocketErrorCode: .normalClosure)
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .connectionClose, data: buffer))).whenComplete { _ in
                context.close(promise: nil)
            }
        default:
            _ = frame
        }
    }
}
