import Foundation

/// Platform facts the built-in tools branch on. Fixed at compile time; no runtime probing.
enum Platform {
    /// Seatbelt (`sandbox-exec`) is the only shell sandbox YeetCore implements. Elsewhere shell tools fail closed.
    static var hasSeatbelt: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    /// `posix_spawn` process groups and signals back `ShellJobs`. Windows has no equivalent yet.
    static var hasPOSIXProcesses: Bool {
        #if os(Windows)
        return false
        #else
        return true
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
