import Foundation
import YeetCore

/// `yeet sandbox`, ported from `src/sandbox_cli.rs`. It edits `./.yeet/sandbox.json` and prints the resulting policy.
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
        let store = try SandboxPolicyStore(workspaceRoot: workspace)
        let render = { (policy: SandboxPolicy) -> [String] in
            String(decoding: policy.rendered.prettyData(), as: UTF8.self).components(separatedBy: "\n")
        }
        func exact(_ count: Int, _ usage: String) throws {
            if args.count != count { throw CLIError("Usage: \(usage)") }
        }
        func usage(_ text: String) -> CLIError { CLIError("Usage: \(text)") }

        let command = args.first ?? "show"
        switch command {
        case "show":
            if !args.isEmpty { try exact(1, "yeet sandbox show") }
            return render(try store.load())
        case "path":
            try exact(1, "yeet sandbox path")
            return [store.fileURL.path]
        case "reset":
            try exact(1, "yeet sandbox reset")
            try store.reset()
            return render(.unlimited)
        case "help", "-h", "--help":
            return Self.sandboxHelp.components(separatedBy: "\n")
        case "mode", "auto-approve", "scratch", "workspace", "network", "env", "secret", "limits", "command":
            break
        default:
            throw CLIError("Unknown sandbox command: \(command)\n\n\(Self.sandboxHelp)")
        }

        var policy = try store.load()
        let sub = args.count > 1 ? args[1] : nil
        switch command {
        case "mode", "auto-approve", "scratch":
            let text = command == "mode" ? "yeet sandbox mode sandboxed|unlimited" : "yeet sandbox \(command) on|off"
            guard args.count == 2 else { throw usage(text) }
            switch (command, args[1]) {
            case ("mode", "sandboxed"): policy.mode = .sandboxed
            case ("mode", "unlimited"): policy.mode = .unlimited
            case ("auto-approve", "on"): policy.autoApprove = true
            case ("auto-approve", "off"): policy.autoApprove = false
            case ("scratch", "on"): policy.scratchWritable = true
            case ("scratch", "off"): policy.scratchWritable = false
            default: throw usage(text)
            }
        case "command":
            switch sub {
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
        case "workspace":
            let general = "yeet sandbox workspace [none|all|add RELATIVE_PATH|remove RELATIVE_PATH]"
            let allMessage = "Workspace access is set to all. Set it to none before editing individual paths."
            switch sub {
            case "none":
                try exact(2, "yeet sandbox workspace none")
                policy.workspaceRead = .none
            case "all":
                try exact(2, "yeet sandbox workspace all")
                policy.workspaceRead = .all
            case "add", "remove":
                try exact(3, "yeet sandbox workspace \(sub!) RELATIVE_PATH")
                let path = try SandboxPolicy.validateRelativePath(args[2])
                var paths: Set<String>
                switch policy.workspaceRead {
                case .none: paths = []
                case .paths(let values): paths = values
                case .all: throw CLIError(allMessage)
                }
                if sub == "add" { paths.insert(path) } else { paths.remove(path) }
                policy.workspaceRead = paths.isEmpty ? .none : .paths(paths)
            default:
                throw usage(general)
            }
        case "network":
            switch sub {
            case "none":
                try exact(2, "yeet sandbox network none")
                policy.networkAllow.removeAll()
            case "add", "remove":
                try exact(4, "yeet sandbox network \(sub!) HOST PORT|*")
                let endpoint = try Self.parseEndpoint(args[2], args[3])
                if sub == "add" {
                    policy.networkAllow.insert(endpoint)
                    policy.normalizeNetwork()
                } else {
                    if endpoint.port != nil,
                       policy.networkAllow.contains(where: { $0.host == endpoint.host && $0.port == nil }) {
                        throw CLIError("\(endpoint.host) is still allowed on all ports. Remove the '*' grant first.")
                    }
                    policy.networkAllow.remove(endpoint)
                }
            default:
                throw usage("yeet sandbox network [none|add HOST PORT|remove HOST PORT]")
            }
        case "env":
            switch sub {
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
                throw usage("yeet sandbox env [clear|set KEY VALUE|unset KEY]")
            }
        case "secret":
            switch sub {
            case "clear":
                try exact(2, "yeet sandbox secret clear")
                policy.secretIDs.removeAll()
            case "add", "remove":
                try exact(3, "yeet sandbox secret \(sub!) ID")
                try SandboxPolicy.validateSecretID(args[2])
                if sub == "add" { policy.secretIDs.insert(args[2]) } else { policy.secretIDs.remove(args[2]) }
            default:
                throw usage("yeet sandbox secret [clear|add ID|remove ID]")
            }
        default: // limits
            switch sub {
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
                    let value = args[index + 1]
                    switch flag {
                    case "--wall-time-seconds": draft.wallTimeSeconds = try Self.parseUnsigned(value)
                    case "--stdout-bytes": draft.maxStdoutBytes = try Self.parseUnsigned(value)
                    case "--stderr-bytes": draft.maxStderrBytes = try Self.parseUnsigned(value)
                    case "--memory-bytes": draft.maxMemoryBytes = try Self.parseUnsigned(value)
                    case "--processes": draft.maxProcesses = try Self.parseUnsigned(value)
                    default: throw CLIError("Unknown sandbox limit flag: \(flag)")
                    }
                    index += 2
                }
                try draft.validate()
                policy.limits = draft
            default:
                throw usage("yeet sandbox limits [reset|set FLAGS]")
            }
        }
        try store.save(policy)
        return render(policy)
    }

    private static func parseEndpoint(_ host: String, _ port: String) throws -> SandboxPolicy.NetworkEndpoint {
        if port == "*" {
            return .init(host: try SandboxPolicy.validateHost(host), port: nil)
        }
        guard let value = UInt16(port), value != 0 else {
            throw CLIError("Invalid network port: \(port). Use 1...65535 or '*'.")
        }
        return .init(host: try SandboxPolicy.validateHost(host), port: value)
    }

    /// Rust's `str::parse::<u64>` with its error messages.
    static func parseUnsigned(_ text: String) throws -> UInt64 {
        if text.isEmpty { throw CLIError("cannot parse integer from empty string") }
        let digits = text.hasPrefix("+") ? String(text.dropFirst()) : text
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw CLIError("invalid digit found in string")
        }
        guard let value = UInt64(digits) else { throw CLIError("number too large to fit in target type") }
        return value
    }
}
