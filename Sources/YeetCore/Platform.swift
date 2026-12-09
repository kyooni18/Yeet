import Foundation

/// Platform facts the built-in tools branch on. Fixed at compile time; no runtime probing.
enum Platform {
    /// On Windows `isExecutableFile` goes through the Safer API, which is missing under Wine; a regular file is enough.
    static func isExecutable(_ path: String) -> Bool {
        #if os(Windows)
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
        #else
        return FileManager.default.isExecutableFile(atPath: path)
        #endif
    }

    /// Seatbelt (`sandbox-exec`) is the only shell sandbox YeetCore implements. Elsewhere shell tools fail closed.
    static var hasSeatbelt: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    static var isWindows: Bool {
        #if os(Windows)
        return true
        #else
        return false
        #endif
    }

    /// Separator in `PATH`-style variables.
    static var pathListSeparator: String { isWindows ? ";" : ":" }

    /// Suffix tried when resolving a bare command name against `PATH`.
    static var executableSuffix: String { isWindows ? ".exe" : "" }
}

/// Runs helper programs (git, codex, python, npm...) found on `PATH`. POSIX goes through `/usr/bin/env`; Windows has
/// no `env`, so the name is resolved against `PATH` with each `PATHEXT` extension (npm installs `.cmd` shims).
public enum HostCommand {
    public static func find(_ name: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        #if os(Windows)
        let path = environment["PATH"] ?? environment["Path"] ?? ""
        let extensions = name.contains(".") ? [""]
            : [""] + (environment["PATHEXT"] ?? ".COM;.EXE;.BAT;.CMD").split(separator: ";").map { String($0).lowercased() }
        for directory in path.split(separator: ";") where !directory.isEmpty {
            for ext in extensions {
                let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(name + ext).path
                if Platform.isExecutable(candidate) { return candidate }
            }
        }
        return nil
        #else
        for directory in (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":") {
            let candidate = "\(directory)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
        #endif
    }

    /// A `Process` set up to run `name arguments...` from `PATH`. On Windows a missing program fails in `run()`.
    public static func process(_ name: String, _ arguments: [String]) -> Process {
        let process = Process()
        #if os(Windows)
        process.executableURL = URL(fileURLWithPath: find(name) ?? name)
        process.arguments = arguments
        #else
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [name] + arguments
        #endif
        return process
    }
}
