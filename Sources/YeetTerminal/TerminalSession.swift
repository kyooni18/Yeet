import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The terminal while the TUI owns it: raw input, the alternate screen, and the modes the TUI reads (bracketed paste,
/// focus reports, SGR mouse, the kitty keyboard protocol). Input is read on a thread of its own and handed to `onEvent`
/// as events, so the caller never blocks on the terminal. The terminal is restored on `stop()`, on exit, on a fatal
/// signal, and around a Ctrl+Z suspend.
public final class TerminalSession: @unchecked Sendable {
    public enum StartError: Error, Equatable {
        /// Standard input or output is not a terminal.
        case notATerminal
        /// This platform has no VT session here yet.
        case unsupported
        case failed(String)
    }

    #if os(Windows)
    public static func start(environment: [String: String] = ProcessInfo.processInfo.environment,
                             onEvent: @escaping @Sendable (TerminalEvent) -> Void) throws -> TerminalSession {
        throw StartError.unsupported
    }

    public var size: (columns: Int, rows: Int) { (80, 24) }
    public func write(_ text: String) {}
    public func setMouseMotion(_ enabled: Bool) {}
    public func suspend() {}
    public func stop() {}
    #else

    private let onEvent: @Sendable (TerminalEvent) -> Void
    private let wake: (read: Int32, write: Int32)
    private var winch: DispatchSourceSignal?
    private var reader: Thread?
    private let lock = NSLock()
    private var stopped = false

    /// The bytes that put the terminal into the TUI's modes, and the bytes that take it back out.
    private static let enterSequence = [
        "\u{1B}[22;0t", // save the window title, which the TUI sets while it runs
        "\u{1B}[?1049h", // alternate screen
        "\u{1B}[?25l", // hide the cursor until a frame places it
        "\u{1B}[?7l", // no autowrap: the last column never scrolls the screen
        "\u{1B}[?2004h", // bracketed paste
        "\u{1B}[?1004h", // focus in and out
        "\u{1B}[?1000h\u{1B}[?1002h\u{1B}[?1006h", // mouse buttons and drags, SGR coordinates
        "\u{1B}[>1u", // kitty keyboard: disambiguate escape codes (ignored where unsupported)
        "\u{1B}[?u", // ask for the kitty flags, to learn whether it is spoken
        "\u{1B}]11;?\u{1B}\\", // ask for the background colour
    ].joined()
    private static let leaveSequence = [
        "\u{1B}[<u",
        "\u{1B}[?1003l\u{1B}[?1002l\u{1B}[?1000l\u{1B}[?1006l",
        "\u{1B}[?1004l",
        "\u{1B}[?2004l",
        "\u{1B}[?7h",
        "\u{1B}[0m\u{1B}[0 q",
        "\u{1B}[?25h",
        "\u{1B}[23;0t", // give back the saved window title
        "\u{1B}[?1049l",
    ].joined()

    /// Starts the session. `onEvent` is called on the input thread.
    public static func start(environment: [String: String] = ProcessInfo.processInfo.environment,
                             onEvent: @escaping @Sendable (TerminalEvent) -> Void) throws -> TerminalSession {
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else { throw StartError.notATerminal }
        var pipeEnds: [Int32] = [-1, -1]
        guard pipe(&pipeEnds) == 0 else { throw StartError.failed("pipe: \(String(cString: strerror(errno)))") }
        for end in pipeEnds { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        let session = TerminalSession(onEvent: onEvent, wake: (pipeEnds[0], pipeEnds[1]))
        try session.enter()
        EmergencyRestore.install()
        session.startReader()
        session.startResizeWatch()
        return session
    }

    private init(onEvent: @escaping @Sendable (TerminalEvent) -> Void, wake: (read: Int32, write: Int32)) {
        self.onEvent = onEvent
        self.wake = wake
    }

    /// The terminal size in cells.
    public var size: (columns: Int, rows: Int) {
        var window = winsize()
        if ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &window) == 0, window.ws_col > 0, window.ws_row > 0 {
            return (Int(window.ws_col), Int(window.ws_row))
        }
        return (80, 24)
    }

    /// Writes bytes to the terminal, all of them.
    public func write(_ text: String) {
        var bytes = Array(text.utf8)
        Self.writeAll(&bytes)
    }

    private static func writeAll(_ bytes: inout [UInt8]) {
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { buffer in
                Foundation.write(STDOUT_FILENO, buffer.baseAddress! + offset, buffer.count - offset)
            }
            if written < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return
            }
            offset += written
        }
    }

    /// Reports mouse motion with no button held too (`?1003`), which menus use for hover. It is off otherwise: every
    /// motion would be an event.
    public func setMouseMotion(_ enabled: Bool) {
        write(enabled ? "\u{1B}[?1003h" : "\u{1B}[?1003l")
    }

    private func enter() throws {
        var saved = termios()
        guard tcgetattr(STDIN_FILENO, &saved) == 0 else { throw StartError.failed("tcgetattr: \(String(cString: strerror(errno)))") }
        EmergencyRestore.saved = saved
        var raw = saved
        raw.c_iflag &= ~tcflag_t(BRKINT | ICRNL | INPCK | ISTRIP | IXON)
        raw.c_oflag &= ~tcflag_t(OPOST)
        raw.c_cflag |= tcflag_t(CS8)
        raw.c_lflag &= ~tcflag_t(ECHO | ICANON | IEXTEN | ISIG)
        withUnsafeMutableBytes(of: &raw.c_cc) { cc in
            cc[Int(VMIN)] = 1
            cc[Int(VTIME)] = 0
        }
        guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else { throw StartError.failed("tcsetattr: \(String(cString: strerror(errno)))") }
        EmergencyRestore.active = 1
        write(Self.enterSequence)
    }

    private func leave() {
        guard EmergencyRestore.active == 1 else { return }
        write(Self.leaveSequence)
        var saved = EmergencyRestore.saved
        _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &saved)
        EmergencyRestore.active = 0
    }

    private func startReader() {
        let wakeRead = wake.read
        let onEvent = onEvent
        let thread = Thread {
            var parser = TerminalInputParser()
            var buffer = [UInt8](repeating: 0, count: 4096)
            var fds = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)]
            while true {
                fds[0].revents = 0
                fds[1].revents = 0
                // A held Esc becomes the Esc key when nothing follows it within 25 ms.
                let ready = poll(&fds, 2, parser.hasPending ? 25 : -1)
                if ready < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if fds[1].revents != 0 { return }
                if ready == 0 {
                    for event in parser.flush() { onEvent(event) }
                    continue
                }
                if fds[0].revents & Int16(POLLIN) != 0 {
                    let count = buffer.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress!, $0.count) }
                    if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                    guard count > 0 else { return }
                    for event in parser.feed(buffer[0..<count]) { onEvent(event) }
                } else if fds[0].revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 {
                    return
                }
            }
        }
        thread.name = "yeet.terminal.input"
        thread.start()
        reader = thread
    }

    private func startResizeWatch() {
        signal(SIGWINCH, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .global(qos: .userInteractive))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let size = self.size
            self.onEvent(.resize(columns: size.columns, rows: size.rows))
        }
        source.resume()
        winch = source
    }

    /// Ctrl+Z: gives the terminal back, stops the process group as the shell's job control expects, and takes the
    /// terminal again once the job is continued. The caller redraws the whole screen afterwards.
    public func suspend() {
        leave()
        signal(SIGTSTP, SIG_DFL)
        kill(0, SIGTSTP)
        // Execution resumes here after `fg`.
        try? enter()
    }

    /// Restores the terminal and stops reading. Safe to call more than once.
    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        winch?.cancel()
        var byte: UInt8 = 0
        _ = Foundation.write(wake.write, &byte, 1)
        leave()
    }
    #endif
}

#if !os(Windows)
/// What a signal handler needs to give the terminal back if the process dies while the TUI owns it. It is set before the
/// handlers can run and read only from them, so the handlers touch no locks and no Swift runtime state but these globals.
enum EmergencyRestore {
    nonisolated(unsafe) static var saved = termios()
    nonisolated(unsafe) static var active: sig_atomic_t = 0
    nonisolated(unsafe) private static var installed = false
    nonisolated(unsafe) private static var leaveBytes: UnsafeMutablePointer<UInt8>?
    nonisolated(unsafe) private static var leaveCount = 0

    private static let fatalSignals: [Int32] = [SIGTERM, SIGHUP, SIGINT, SIGQUIT, SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE]

    static func install() {
        guard !installed else { return }
        installed = true
        let bytes = Array("\u{1B}[<u\u{1B}[?1003l\u{1B}[?1002l\u{1B}[?1000l\u{1B}[?1006l\u{1B}[?1004l\u{1B}[?2004l\u{1B}[?7h\u{1B}[0m\u{1B}[0 q\u{1B}[?25h\u{1B}[?1049l".utf8)
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bytes.count)
        buffer.initialize(from: bytes, count: bytes.count)
        leaveBytes = buffer
        leaveCount = bytes.count
        for number in fatalSignals {
            signal(number) { received in
                EmergencyRestore.restore()
                signal(received, SIG_DFL)
                raise(received)
            }
        }
        atexit { EmergencyRestore.restore() }
    }

    /// Async-signal-safe: `write` and `tcsetattr` only.
    static func restore() {
        guard active == 1 else { return }
        active = 0
        if let leaveBytes { _ = write(STDOUT_FILENO, leaveBytes, leaveCount) }
        _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &saved)
    }
}
#endif
