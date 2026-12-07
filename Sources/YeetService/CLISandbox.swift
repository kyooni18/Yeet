import Foundation
import YeetCore

/// `yeet sandbox ...`, as `src/sandbox_cli.rs`: edits `./.yeet/sandbox.json` and prints the resulting policy.
extension CLICommands {
    static let sandboxHelp = #"""
Project sandbox policy

Usage:
  yeet sandbox show
  yeet sandbox path
  yeet sandbox reset
  yeet sandbox mode sandboxed|unlimited
  yeet sandbox auto-approve on|off
  yeet sandbox scratch on|off
  yeet sandbox workspace none
  yeet sandbox workspace all
  yeet sandbox workspace add RELATIVE_PATH
  yeet sandbox workspace remove RELATIVE_PATH
  yeet sandbox network none
  yeet sandbox network add HOST PORT
  yeet sandbox network add HOST *
  yeet sandbox network remove HOST PORT
  yeet sandbox network remove HOST *
  yeet sandbox env clear
  yeet sandbox env set KEY VALUE
  yeet sandbox env unset KEY
  yeet sandbox secret clear
  yeet sandbox secret add ID
  yeet sandbox secret remove ID
  yeet sandbox limits reset
  yeet sandbox limits set [--wall-time-seconds N] [--stdout-bytes N] [--stderr-bytes N] [--memory-bytes N] [--processes N]
  yeet sandbox command add WORD...
  yeet sandbox command remove WORD...
  yeet sandbox command clear

The file is ./.yeet/sandbox.json. It requests capabilities only; Yeet's
trusted execution ceiling can still reduce them.

Allowed commands are prefixes, such as `yeet sandbox command add cargo build`:
a command whose every part starts with one of them (output filters such as
`| tail` aside) runs outside the sandbox without asking.
"""#

    func sandbox(_ args: [String]) throws -> [String] {
        do {
            return try sandboxCommand(args)
        } catch let error as SandboxPolicyError {
            throw CLIError(error.description)
        }
    }

    private func sandboxCommand(_ args: [String]) throws -> [String] {
        let store = try SandboxPolicyStore(workspaceRoot: workspace)
        func exact(_ count: Int, _ usage: String) throws {
            if args.count != count { throw CLIError("Usage: \(usage)") }
        }
        func render(_ policy: SandboxPolicy) throws -> [String] {
            String(decoding: try policy.encoded(), as: UTF8.self)
                .trimmingCharacters(in: .newlines).components(separatedBy: "\n")
        }
        func save(_ policy: SandboxPolicy) throws -> [String] {
            try store.save(policy)
            return try render(policy)
        }
        func onOff(_ usage: String) throws -> Bool {
            guard args.count == 2, ["on", "off"].contains(args[1]) else { throw CLIError(usage) }
            return args[1] == "on"
        }
        var policy = try store.load()
        switch args.first ?? "show" {
        case "show":
            if !args.isEmpty { try exact(1, "yeet sandbox show") }
            return try render(policy)
        case "path":
            try exact(1, "yeet sandbox path")
            return [store.fileURL.path]
        case "reset":
            try exact(1, "yeet sandbox reset")
            try store.reset()
            return try render(.unlimited)
        case "mode":
            let usage = "Usage: yeet sandbox mode sandboxed|unlimited"
            guard args.count == 2, let mode = SandboxPolicy.Mode(rawValue: args[1]) else { throw CLIError(usage) }
            policy.mode = mode
            return try save(policy)
        case "auto-approve":
            policy.autoApprove = try onOff("Usage: yeet sandbox auto-approve on|off")
            return try save(policy)
        case "scratch":
            policy.scratchWritable = try onOff("Usage: yeet sandbox scratch on|off")
            return try save(policy)
        case "workspace":
            let usage = "Usage: yeet sandbox workspace [none|all|add RELATIVE_PATH|remove RELATIVE_PATH]"
            let allMessage = "Workspace access is set to all. Set it to none before editing individual paths."
            switch args.count > 1 ? args[1] : nil {
            case "none":
                try exact(2, "yeet sandbox workspace none")
                policy.workspaceRead = .none
            case "all":
                try exact(2, "yeet sandbox workspace all")
                policy.workspaceRead = .all
            case let sub? where sub == "add" || sub == "remove":
                try exact(3, "yeet sandbox workspace \(sub) RELATIVE_PATH")
                let path = try SandboxPolicy.validateRelativePath(args[2])
                var paths: Set<String>
                switch policy.workspaceRead {
                case .none: paths = []
                case .all: throw CLIError(allMessage)
                case .paths(let p): paths = p
                }
                if sub == "add" { paths.insert(path) } else { paths.remove(path) }
                policy.workspaceRead = paths.isEmpty ? .none : .paths(paths)
            default:
                throw CLIError(usage)
            }
            return try save(policy)
        case "network":
            switch args.count > 1 ? args[1] : nil {
            case "none":
                try exact(2, "yeet sandbox network none")
                policy.networkAllow.removeAll()
            case let sub? where sub == "add" || sub == "remove":
                try exact(4, "yeet sandbox network \(sub) HOST PORT|*")
                let endpoint = try Self.parseEndpoint(args[2], args[3])
                if sub == "add" {
                    policy.networkAllow.insert(endpoint)
                    policy.normalizeNetwork()
                } else {
                    if endpoint.port != nil, policy.networkAllow.contains(where: { $0.host == endpoint.host && $0.port == nil }) {
                        throw CLIError("\(endpoint.host) is still allowed on all ports. Remove the '*' grant first.")
                    }
                    policy.networkAllow.remove(endpoint)
                }
            default:
                throw CLIError("Usage: yeet sandbox network [none|add HOST PORT|remove HOST PORT]")
            }
            return try save(policy)
        case "env":
            switch args.count > 1 ? args[1] : nil {
            case "clear":
                try exact(2, "yeet sandbox env clear")
                policy.environment.removeAll()
            case "set":
                try exact(4, "yeet sandbox env set KEY VALUE")
                try SandboxPolicy.validateEnvironment([args[2]: args[3]])
                policy.environment[args[2]] = args[3]
            case "unset":
                try exact(3, "yeet sandbox env unset KEY")
                try SandboxPolicy.validateEnvironment([args[2]: ""])
                policy.environment.removeValue(forKey: args[2])
            default:
                throw CLIError("Usage: yeet sandbox env [clear|set KEY VALUE|unset KEY]")
            }
            return try save(policy)
        case "secret":
            switch args.count > 1 ? args[1] : nil {
            case "clear":
                try exact(2, "yeet sandbox secret clear")
                policy.secretIDs.removeAll()
            case let sub? where sub == "add" || sub == "remove":
                try exact(3, "yeet sandbox secret \(sub) ID")
                try SandboxPolicy.validateSecretID(args[2])
                if sub == "add" { policy.secretIDs.insert(args[2]) } else { policy.secretIDs.remove(args[2]) }
            default:
                throw CLIError("Usage: yeet sandbox secret [clear|add ID|remove ID]")
            }
            return try save(policy)
        case "limits":
            switch args.count > 1 ? args[1] : nil {
            case "reset":
                try exact(2, "yeet sandbox limits reset")
                policy.limits = .standard
            case "set":
                var draft = policy.limits
                var seen = Set<String>()
                var index = 2
                while index < args.count {
                    let flag = args[index]
                    guard seen.insert(flag).inserted else { throw CLIError("Duplicate sandbox limit flag: \(flag)") }
                    guard index + 1 < args.count else { throw CLIError("Missing value for \(flag)") }
                    guard let value = UInt64(args[index + 1]) else {
                        throw CLIError("invalid digit found in string")
                    }
                    switch flag {
                    case "--wall-time-seconds": draft.wallTimeSeconds = value
                    case "--stdout-bytes": draft.maxStdoutBytes = value
                    case "--stderr-bytes": draft.maxStderrBytes = value
                    case "--memory-bytes": draft.maxMemoryBytes = value
                    case "--processes": draft.maxProcesses = value
                    default: throw CLIError("Unknown sandbox limit flag: \(flag)")
                    }
                    index += 2
                }
                try draft.validate()
                policy.limits = draft
            default:
                throw CLIError("Usage: yeet sandbox limits [reset|set FLAGS]")
            }
            return try save(policy)
        case "command":
            switch args.count > 1 ? args[1] : nil {
            case "clear":
                try exact(2, "yeet sandbox command clear")
                policy.allowedCommands.removeAll()
            case "add":
                let rule = Array(args.dropFirst(2))
                try SandboxPolicy.validateCommandRule(rule)
                policy.allowedCommands.insert(rule)
            case "remove":
                let rule = Array(args.dropFirst(2))
                guard policy.allowedCommands.remove(rule) != nil else {
                    throw CLIError("`\(rule.joined(separator: " "))` is not an allowed command")
                }
            default:
                throw CLIError("Usage: yeet sandbox command [add WORD...|remove WORD...|clear]")
            }
            return try save(policy)
        case "help", "-h", "--help":
            return Self.sandboxHelp.components(separatedBy: "\n")
        case let other:
            throw CLIError("Unknown sandbox command: \(other)\n\n\(Self.sandboxHelp)")
        }
    }

    private static func parseEndpoint(_ host: String, _ port: String) throws -> SandboxPolicy.NetworkEndpoint {
        if port == "*" { return try .init(host: host, port: nil) }
        guard let value = UInt16(port), value != 0 else {
            throw CLIError("Invalid network port: \(port). Use 1...65535 or '*'.")
        }
        return try .init(host: host, port: value)
    }
}
