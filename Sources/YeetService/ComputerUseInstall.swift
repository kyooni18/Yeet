import Foundation

/// `yeet install|uninstall computer-use`: the independent Open Computer Use runtime under `<config>/computer-use`, as
/// `src/computer_use.rs`. npm installs it into a staging folder first, so a failed install keeps the previous runtime.
extension CLICommands {
    static let computerUsePackage = "open-computer-use@1.1.2"

    var computerUseDirectory: URL { config.directory.appendingPathComponent("computer-use", isDirectory: true) }

    func computerUseStatus() -> String {
        let root = computerUseDirectory.appendingPathComponent("node_modules/open-computer-use")
        let installed = ["package.json", "bin/open-computer-use", "scripts/node-repl/open-computer-use-repl.mjs",
                         "scripts/node-repl/open-computer-use-kernel.mjs"]
            .allSatisfy { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
        return "computer-use=\(installed ? "installed" : "missing")"
    }

    func installComputerUse() throws -> String {
        let fm = FileManager.default
        let destination = computerUseDirectory
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".computer-use-\(UUID().uuidString.lowercased())")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let env = ProcessInfo.processInfo.environment
        let npm = try Self.execute(env["YEET_NPM"] ?? "npm",
                                   ["install", "--no-audit", "--no-fund", "--save-exact", "--prefix", staging.path, Self.computerUsePackage],
                                   capture: false, what: "start npm to install Open Computer Use (npm is required)")
        guard npm.status == 0 else { throw CLIError("Open Computer Use npm installation failed: exit status: \(npm.status)") }
        let launcher = staging.appendingPathComponent("node_modules/open-computer-use/bin/open-computer-use")
        let check = try Self.execute(env["YEET_NODE"] ?? "node", [launcher.path, "capabilities", "--json"],
                                     capture: true, what: "validate Open Computer Use runtime")
        guard check.status == 0 else { throw CLIError("Open Computer Use validation failed: \(check.stderr)") }
        let report = (try? JSONSerialization.jsonObject(with: Data(check.stdout.utf8))) as? [String: Any]
        let js = ((report?["capabilities"] as? [String: Any])?["js"] as? [String: Any])?["available"] as? Bool
        guard js == true else {
            throw CLIError("Open Computer Use JavaScript/native runtime is unavailable: \(check.stdout)")
        }
        let backup = parent.appendingPathComponent(".computer-use-backup-\(UUID().uuidString.lowercased())")
        let hadPrevious = fm.fileExists(atPath: destination.path)
        if hadPrevious { try fm.moveItem(at: destination, to: backup) }
        do {
            try fm.moveItem(at: staging, to: destination)
        } catch {
            if hadPrevious { try fm.moveItem(at: backup, to: destination) }
            throw CLIError("publish Open Computer Use installation: \(error.localizedDescription)")
        }
        if hadPrevious { try fm.removeItem(at: backup) }
        return "Installed \(Self.computerUsePackage) at \(destination.path). Restart active Yeet sessions to use the new runtime. On macOS 14+, grant Accessibility and Screen Recording when prompted."
    }

    func uninstallComputerUse() throws -> String {
        let path = computerUseDirectory
        if FileManager.default.fileExists(atPath: path.path) {
            do { try FileManager.default.removeItem(at: path) } catch {
                throw CLIError("remove \(path.path): \(error.localizedDescription)")
            }
        }
        return "Removed Open Computer Use from \(path.path). Restart active Yeet sessions to stop the previous runtime."
    }

    private static func execute(_ program: String, _ arguments: [String], capture: Bool,
                                what: String) throws -> (status: Int32, stdout: String, stderr: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = [program] + arguments
        let out = Pipe(), err = Pipe()
        if capture { task.standardOutput = out; task.standardError = err }
        do { try task.run() } catch { throw CLIError("\(what): \(error.localizedDescription)") }
        let stdout = capture ? String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) : ""
        let stderr = capture ? String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) : ""
        task.waitUntilExit()
        return (task.terminationStatus, stdout, stderr)
    }
}
