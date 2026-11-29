import Foundation

/// Writing to a child process that already exited raises SIGPIPE, which ends the whole process on Linux (Darwin's
/// Foundation masks it). Yeet ignores it so the write fails with EPIPE instead.
public enum BrokenPipe {
    private static let ignored: Void = {
        #if !os(Windows)
        signal(SIGPIPE, SIG_IGN)
        #endif
    }()

    public static func ignore() { _ = ignored }
}
