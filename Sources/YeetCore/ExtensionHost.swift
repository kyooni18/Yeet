import Foundation
import GenericAI

/// Runs the extensions of one workspace: which may run, their processes, their commands, and what they ask for.
public actor ExtensionHost {
    public struct Candidate: Sendable {
        public enum Status: Equatable, Sendable {
            case ready
            case disabled
            /// A project extension the user has not trusted, or whose files changed since.
            case untrusted
            case incompatible
        }
        public let found: DiscoveredExtension
        public let status: Status
    }

    public struct Command: Sendable, Equatable {
        public let name: String
        public let description: String
        public let extensionID: String
    }

    /// Every extension found, with whether it may run. An untrusted or disabled project extension does not hide a global
    /// one of the same id, so a repository cannot switch off the user's own. A broken manifest is reported and skipped.
    public static func candidates(configDirectory: URL, workspace: URL) -> (candidates: [Candidate], problems: [String]) {
        let registry = ExtensionRegistry(configDirectory: configDirectory, workspace: workspace)
        var problems: [String] = []
        var state = ExtensionStateStore.State()
        do { state = try ExtensionStateStore(configDirectory: configDirectory).load() } catch {
            return ([], ["\(error). No extension runs until it is fixed."])
        }
        var chosen: [String: Candidate] = [:]
        var shadowed: [Candidate] = []
        for scope in [ExtensionScope.global, .project] {
            for found in registry.discover(scope: scope, problems: &problems) {
                let status: Candidate.Status
                if state.disabled.contains(found.manifest.id) {
                    status = .disabled
                } else if !found.manifest.supportsCurrentPlatform {
                    status = .incompatible
                } else if scope == .project, state.trusted[found.directory.path] != (try? ExtensionStateStore.digest(of: found.directory)) {
                    status = .untrusted
                } else {
                    status = .ready
                }
                let candidate = Candidate(found: found, status: status)
                if let earlier = chosen[found.manifest.id], status != .ready, earlier.status == .ready {
                    shadowed.append(candidate)
                } else {
                    chosen[found.manifest.id] = candidate
                }
            }
        }
        let all = (Array(chosen.values) + shadowed).sorted {
            ($0.found.manifest.id, $0.found.scope.rawValue) < ($1.found.manifest.id, $1.found.scope.rawValue)
        }
        return (all, problems)
    }

    private let processes: [ExtensionProcess]
    private let mailbox: Mailbox
    public nonisolated let commands: [Command]

    private init(processes: [ExtensionProcess], mailbox: Mailbox) {
        self.processes = processes
        self.mailbox = mailbox
        var taken: Set<String> = []
        commands = processes.flatMap { process in
            process.manifest.commands.compactMap { command in
                taken.insert(command.name).inserted
                    ? Command(name: command.name, description: command.description, extensionID: process.id) : nil
            }
        }
    }

    /// Starts the auto-start extensions that may run. The others that may run start when one of their commands is used.
    /// nil when there are none and nothing to report.
    public static func start(configDirectory: URL, workspace: URL) async -> ExtensionHost? {
        let (candidates, problems) = candidates(configDirectory: configDirectory, workspace: workspace)
        let state = (try? ExtensionStateStore(configDirectory: configDirectory).load()) ?? .init()
        let mailbox = Mailbox()
        for problem in problems { mailbox.post(.notice("Extension \(problem)", from: "yeet")) }
        for candidate in candidates where candidate.status == .untrusted {
            let id = candidate.found.manifest.id
            mailbox.post(.notice("Extension \(id) of this project is not trusted and does not run. Review it, then: yeet extension trust \(id)", from: id))
        }
        let processes = candidates.filter { $0.status == .ready }.map { candidate in
            ExtensionProcess(found: candidate.found, workspace: workspace,
                             settings: ExtensionStateStore.settings(for: candidate.found.manifest, in: state),
                             act: { mailbox.post($0) })
        }
        guard !processes.isEmpty || !candidates.isEmpty || !problems.isEmpty else { return nil }
        await withTaskGroup(of: Void.self) { group in
            for process in processes where process.manifest.autoStart { group.addTask { await process.start() } }
        }
        return ExtensionHost(processes: processes, mailbox: mailbox)
    }

    /// The extensions that take part in runs, in id order.
    public nonisolated var engineExtensions: [any EngineExtension] {
        processes.filter { $0.manifest.autoStart }
    }

    /// Delivers what extensions ask for, starting with what they asked before a handler was set.
    public nonisolated func setActionHandler(_ handler: @escaping @Sendable (ExtensionAction) -> Void) {
        mailbox.setHandler(handler)
    }

    /// Runs `/name`. nil when no extension has that command.
    public func runCommand(_ name: String, arguments: [String]) async -> String?? {
        guard let command = commands.first(where: { $0.name == name }),
              let process = processes.first(where: { $0.id == command.extensionID }) else { return nil }
        return .some(await process.runCommand(name, arguments: arguments))
    }

    public func stop() async {
        for process in processes { await process.stop() }
    }

    private final class Mailbox: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [ExtensionAction] = []
        private var handler: (@Sendable (ExtensionAction) -> Void)?

        func post(_ action: ExtensionAction) {
            lock.lock()
            guard let handler else {
                if waiting.count < 100 { waiting.append(action) }
                lock.unlock()
                return
            }
            lock.unlock()
            handler(action)
        }

        func setHandler(_ next: @escaping @Sendable (ExtensionAction) -> Void) {
            lock.lock()
            handler = next
            let queued = waiting
            waiting = []
            lock.unlock()
            queued.forEach(next)
        }
    }
}

extension Harness {
    /// Puts the extensions of `host` into the run loop.
    public func useExtensions(_ host: ExtensionHost) {
        extensionHost = host
        setEngineExtensions(host.engineExtensions)
    }
}
