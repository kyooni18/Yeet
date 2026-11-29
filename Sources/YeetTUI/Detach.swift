import CYeetTUI
import Foundation

/// Lets Ctrl-D detach the TUI while a reply keeps running. The shell waits on `yeet-tui` as a job, so the process starts a
/// copy of itself as a child that runs the TUI, and waits on a pipe for one of two things: a detach, which the child reports
/// with `D` so the parent exits at once and the shell prompt returns; or the child's end, which closes the pipe, and then the
/// parent exits with the child's status, as if it had run the TUI itself. The child is a fresh process rather than a fork,
/// because a fork of a process that already has threads leaves the child's runtime locks unusable.
enum Detachment {
    /// The descriptor the child finds the pipe on, and the variable that says this process is that child.
    private static let notifyDescriptor: Int32 = 3
    private static let childVariable = "YEET_TUI_DETACH_CHILD"

    /// The child's end of the pipe to the waiting parent. Nil when there is no parent to release.
    nonisolated(unsafe) private static var notifier: Int32?

    /// Starts the child, or is the child. Call it first in `main`, before the TUI or anything it starts creates a thread.
    static func launch() {
        #if !os(Windows)
        if getenv(childVariable) != nil {
            unsetenv(childVariable)
            if fcntl(notifyDescriptor, F_GETFD) != -1 {
                // Jobs the TUI starts must not inherit the pipe, or the parent would wait on them after the TUI ends.
                _ = fcntl(notifyDescriptor, F_SETFD, FD_CLOEXEC)
                notifier = notifyDescriptor
            }
            return
        }
        guard let path = Bundle.main.executablePath else { return }
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return }
        // Keep the pipe out of anything the TUI starts, so a job cannot hold the parent's wait open after the TUI ends.
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        setenv(childVariable, "1", 1)
        let child = yeet_tui_spawn_child(path, CommandLine.unsafeArgv, ends[1])
        unsetenv(childVariable)
        guard child > 0 else {
            close(ends[0])
            close(ends[1])
            return
        }
        close(ends[1])
        var byte: UInt8 = 0
        var count: Int
        repeat { count = read(ends[0], &byte, 1) } while count < 0 && errno == EINTR
        close(ends[0])
        if count == 1 && byte == UInt8(ascii: "D") { _exit(0) }
        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0 && errno == EINTR {}
        // The child's exit code, or 128 plus the signal that ended it, as a shell reports it.
        let code: Int32 = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        _exit(code)
        #endif
    }


    /// Releases the shell and hands the run the process with no terminal. Call it once the terminal is restored. The parent
    /// exits on the message. This process then moves to its own session with its standard streams on /dev/null, so nothing it
    /// writes later reaches the terminal, and closing the terminal does not hang it up. With no parent, the shell keeps waiting.
    static func detach(message: String) {
        print(message)
        fflush(stdout)
        #if !os(Windows)
        if let end = notifier {
            var byte = UInt8(ascii: "D")
            _ = write(end, &byte, 1)
            close(end)
            notifier = nil
        }
        _ = setsid()
        let null = open("/dev/null", O_RDWR)
        if null >= 0 {
            dup2(null, STDIN_FILENO)
            dup2(null, STDOUT_FILENO)
            dup2(null, STDERR_FILENO)
            if null > STDERR_FILENO { close(null) }
        }
        #endif
    }
}
