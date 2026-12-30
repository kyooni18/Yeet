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
        case "key": return try remoteKey(Array(arguments.dropFirst()), configDirectory: configDirectory)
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

    /// `yeet remote key [list|add <name>|revoke <id>]`.
    static func remoteKey(_ arguments: [String], configDirectory: URL) throws {
        let store = RemoteAccessKeyStore(configDirectory: configDirectory)
        let usage = """
        usage: yeet remote key list
               yeet remote key add <name> [--allow prompt,approve,manage,admin] [--workspace <folder>]... [--expires <days>]
               yeet remote key revoke <id>
        """
        func fail() -> Never { FileHandle.standardError.write(Data((usage + "\n").utf8)); exit(2) }
        switch arguments.first ?? "list" {
        case "list":
            let keys = try store.list()
            if keys.isEmpty { print("No scoped access keys.") }
            for key in keys {
                let scope = key.workspaces.isEmpty ? "every workspace" : key.workspaces.joined(separator: ", ")
                let allowed = key.permissions.isEmpty ? "read only" : key.permissions.joined(separator: ",")
                print("\(key.id)  \(key.hint)…  \(key.name)  [\(allowed)]  \(scope)\(key.isExpired() ? "  (expired)" : "")")
            }
        case "add":
            var rest = Array(arguments.dropFirst())
            guard !rest.isEmpty, !rest[0].hasPrefix("--") else { fail() }
            let name = rest.removeFirst()
            var permissions: Set<RemotePermission> = [], workspaces: [String] = [], days: Int?
            while !rest.isEmpty {
                let flag = rest.removeFirst()
                guard !rest.isEmpty else { fail() }
                let value = rest.removeFirst()
                switch flag {
                case "--allow":
                    for part in value.split(separator: ",") {
                        guard let permission = RemotePermission(rawValue: String(part)) else { fail() }
                        permissions.insert(permission)
                    }
                case "--workspace": workspaces.append(value)
                case "--expires": guard let number = Int(value) else { fail() }; days = number
                default: fail()
                }
            }
            let created = try store.create(name: name, permissions: permissions, workspaces: workspaces, expiresInDays: days)
            if let owner = created.ownerSecret { print("Owner key (full access, shown once): \(owner)") }
            print("Access key \(created.key.name) (shown once): \(created.secret)")
        case "revoke":
            guard arguments.count == 2 else { fail() }
            guard try store.revoke(arguments[1]) else { throw RemoteAccessKeyError("no key has the id \(arguments[1])") }
            print("Revoked. Its signed-in clients disconnect within a few seconds.")
        default:
            fail()
        }
    }
}
