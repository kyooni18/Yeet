import Foundation
import YeetCore

/// One argument quoted for a Windows command line as `CommandLineToArgvW` and the MSVC runtime split it: backslashes
/// are literal except before a quote, where they are doubled.
func windowsQuotedArgument(_ argument: String) -> String {
    if !argument.isEmpty, !argument.contains(where: { $0 == " " || $0 == "\t" || $0 == "\"" || $0 == "\n" }) { return argument }
    var result = "\""
    var backslashes = 0
    for character in argument {
        if character == "\\" { backslashes += 1; continue }
        if character == "\"" { result += String(repeating: "\\", count: backslashes * 2 + 1) + "\"" }
        else { result += String(repeating: "\\", count: backslashes) + String(character) }
        backslashes = 0
    }
    return result + String(repeating: "\\", count: backslashes * 2) + "\""
}

#if os(Windows)
import WinSDK

/// `yeet remote --background` on Windows: a detached process (no console, its own process group, so closing the
/// terminal leaves it running) with stdout and stderr appended to the log. Its pid is in `<config>/remote/remote.pid`.
enum RemoteBackground {
    static func pidFile(_ config: URL) -> URL { config.appendingPathComponent("remote/remote.pid") }
    static func logFile(_ config: URL) -> URL { config.appendingPathComponent("remote/remote.log") }

    /// `kill(pid, 0)` has no Windows form: open the process and check it has not exited (`STILL_ACTIVE` is 259).
    static func isAlive(_ pid: pid_t) -> Bool {
        guard pid > 0,
              let handle = OpenProcess(DWORD(truncatingIfNeeded: PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(truncatingIfNeeded: pid))
        else { return false }
        defer { CloseHandle(handle) }
        var code: DWORD = 0
        guard GetExitCodeProcess(handle, &code) else { return false }
        return code == 259
    }

    static func runningPID(_ config: URL) -> pid_t? {
        guard let text = try? String(contentsOf: pidFile(config), encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), isAlive(pid) else { return nil }
        return pid
    }

    static func stop(_ pid: pid_t) {
        let task = HostCommand.process("taskkill.exe", ["/T", "/F", "/PID", String(pid)])
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
        task.waitUntilExit()
    }

    private static func inheritableHandle(_ path: String, access: DWORD, disposition: DWORD) -> HANDLE? {
        var security = SECURITY_ATTRIBUTES(
            nLength: DWORD(MemoryLayout<SECURITY_ATTRIBUTES>.size), lpSecurityDescriptor: nil, bInheritHandle: true)
        let sharing = DWORD(truncatingIfNeeded: FILE_SHARE_READ) | DWORD(truncatingIfNeeded: FILE_SHARE_WRITE)
        let handle = path.withCString(encodedAs: UTF16.self) { name in
            CreateFileW(name, access, sharing, &security, disposition, DWORD(truncatingIfNeeded: FILE_ATTRIBUTE_NORMAL), nil)
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else { return nil }
        return handle
    }

    static func start(_ config: URL, arguments: [String]) throws {
        if let pid = runningPID(config) { throw MCPError("Yeet Remote is already running (pid \(pid)); stop it with `yeet remote stop`") }
        try FileManager.default.createDirectory(at: logFile(config).deletingLastPathComponent(), withIntermediateDirectories: true)
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        guard let log = inheritableHandle(logFile(config).path, access: DWORD(truncatingIfNeeded: FILE_APPEND_DATA),
                                          disposition: DWORD(truncatingIfNeeded: OPEN_ALWAYS)) else {
            throw MCPError("could not open \(logFile(config).path) (error \(GetLastError()))")
        }
        defer { CloseHandle(log) }
        guard let null = inheritableHandle("NUL", access: DWORD(truncatingIfNeeded: GENERIC_READ),
                                           disposition: DWORD(truncatingIfNeeded: OPEN_EXISTING)) else {
            throw MCPError("could not open NUL (error \(GetLastError()))")
        }
        defer { CloseHandle(null) }
        var startup = STARTUPINFOW()
        startup.cb = DWORD(MemoryLayout<STARTUPINFOW>.size)
        startup.dwFlags = DWORD(truncatingIfNeeded: STARTF_USESTDHANDLES)
        startup.hStdInput = null
        startup.hStdOutput = log
        startup.hStdError = log
        var info = PROCESS_INFORMATION()
        let line = ([executable, "remote"] + arguments).map(windowsQuotedArgument).joined(separator: " ")
        var commandLine = Array(line.utf16) + [0]
        let flags = DWORD(truncatingIfNeeded: DETACHED_PROCESS) | DWORD(truncatingIfNeeded: CREATE_NEW_PROCESS_GROUP)
        let created = executable.withCString(encodedAs: UTF16.self) { application in
            CreateProcessW(application, &commandLine, nil, nil, true, flags, nil, nil, &startup, &info)
        }
        guard created else { throw MCPError("could not start Yeet Remote (error \(GetLastError()))") }
        defer { CloseHandle(info.hThread); CloseHandle(info.hProcess) }
        let pid = pid_t(truncatingIfNeeded: info.dwProcessId)
        try "\(pid)\n".write(to: pidFile(config), atomically: true, encoding: .utf8)
        // A server that fails at once (a taken port, a refused bind) shows its error here instead of only in the log.
        if WaitForSingleObject(info.hProcess, 1000) == DWORD(truncatingIfNeeded: WAIT_OBJECT_0) {
            try? FileManager.default.removeItem(at: pidFile(config))
            let text = (try? String(contentsOf: logFile(config), encoding: .utf8)) ?? ""
            throw MCPError("Yeet Remote exited at start:\n" + text.split(whereSeparator: \.isNewline).suffix(5).joined(separator: "\n"))
        }
        print("Yeet Remote is running in the background (pid \(pid)). Log: \(logFile(config).path)")
        let text = (try? String(contentsOf: logFile(config), encoding: .utf8)) ?? ""
        if let found = text.split(whereSeparator: \.isNewline)
            .last(where: { $0.contains("listening") || $0.contains("access key") || $0.contains("enrollment") }) {
            print(found)
        }
    }
}
#endif
