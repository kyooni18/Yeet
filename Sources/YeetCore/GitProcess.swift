import Foundation

/// Runs `git` for the workspace reads, with the same flags as the Rust harness: literal pathspecs, and no optional index
/// locks, so a read never takes the lock a running commit holds. Both output streams are captured, so a caller can show
/// git's own message when a command fails.
enum GitProcess {
    struct Output {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    /// Runs `git` in `directory`. Nil when no `git` executable is found on `PATH` or it cannot start.
    static func run(_ arguments: [String], in directory: String) -> Output? {
        guard let executable = locate() else { return nil }
        let process = Process()
        let standardOutput = Pipe()
        let standardError = Pipe()
        process.executableURL = executable
        process.arguments = ["-C", directory, "--literal-pathspecs"] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        process.environment = environment
        process.standardOutput = standardOutput
        process.standardError = standardError
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        // Stdout is read before waiting, so a large diff cannot fill its pipe and stall git. Git writes little to stderr
        // for these reads, so reading it after stdout cannot fill its pipe either.
        let stdout = standardOutput.fileHandleForReading.readDataToEndOfFile()
        let stderr = standardError.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Output(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    private static func locate() -> URL? {
        let name = "git" + Platform.executableSuffix
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        return path.components(separatedBy: Platform.pathListSeparator)
            .filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { isExecutable($0.path) }
    }

    /// The name already ends in `.exe` on Windows, where `isExecutableFile` goes through the Safer API, which is slow
    /// and missing under Wine; an existing regular file is enough there.
    private static func isExecutable(_ path: String) -> Bool {
        #if os(Windows)
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
        #else
        return FileManager.default.isExecutableFile(atPath: path)
        #endif
    }
}
