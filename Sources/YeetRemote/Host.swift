import Foundation
import GenericAI
import YeetCore
import YeetGateway
import YeetService

extension YeetHost {
    /// `yeet remote [--bind host:port] [--origin https://host] [--set-key [key]] [--enroll]`.
    public static func remote(_ arguments: [String]) async throws {
        let configDirectory = Self.configDirectory
        switch arguments.first {
        case "status": return BackgroundService.remote.printStatus(configDirectory)
        case "stop": return BackgroundService.remote.stopRunning(configDirectory)
        default:
            break
        }
        if arguments.contains("--background") {
            try BackgroundService.remote.start(configDirectory, arguments: arguments.filter { $0 != "--background" })
            return
        }
        let gateway = Gateway(configDirectory: configDirectory)
        // A long-running host runs the scheduled tasks too; the scheduler's lease keeps them in one process.
        let scheduler = TaskScheduler(configDirectory: configDirectory)
        scheduler.start()
        #if canImport(Darwin)
        setvbuf(stdout, nil, _IOLBF, 0)
        #endif
        var bind = "127.0.0.1:7331", origin: String?, setKey = false, key: String?, enroll = false
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            let value = index + 1 < arguments.count && !arguments[index + 1].hasPrefix("--") ? arguments[index + 1] : nil
            switch argument {
            case "--bind": bind = value ?? bind; index += 1
            case "--origin": origin = value; index += 1
            case "--set-key": setKey = true; key = value; if value != nil { index += 1 }
            case "--enroll": enroll = true
            case "--background": break
            default: FileHandle.standardError.write(Data("unknown argument \(argument)\n".utf8)); exit(2)
            }
            index += 1
        }
        let parts = bind.split(separator: ":")
        guard parts.count >= 2, let port = Int(parts.last!) else { throw CocoaError(.formatting) }
        let host = parts.dropLast().joined(separator: ":")
        let loopback = ["127.0.0.1", "localhost", "::1"].contains(host)
        let publicOrigin = origin.flatMap(URL.init(string:)) ?? (loopback ? URL(string: "http://localhost:\(port)") : nil)
        let auth = try RemoteAuth(configDirectory: configDirectory, publicOrigin: publicOrigin)
        if setKey { print("Remote access key: \(try auth.setAccessKey(key))") }
        if enroll { print("Passkey enrollment link (10 minutes): \(try auth.issueEnrollment())") }
        // A public origin means a tunnel or proxy in front: loopback alone no longer says who is asking.
        let localOrigin = ["127.0.0.1", "localhost", "::1", "[::1]"].contains(publicOrigin?.host ?? "")
        if !(loopback && localOrigin) && !auth.required { throw CocoaError(.userCancelled, userInfo: [NSLocalizedDescriptionKey: "Set an access key (--set-key) or enroll a passkey before binding beyond loopback or using a public --origin"]) }
        let server = RemoteServer(gateway: gateway, auth: auth, webDirectory: RemoteServer.installedWebUI())
        print("Yeet Remote listening on http://\(bind)" + (publicOrigin.map { " (origin \($0.absoluteString))" } ?? ""))
        fflush(nil) // Linux keeps stdout fully buffered into the background log.
        try await server.run(host: host, port: port)
    }
}
