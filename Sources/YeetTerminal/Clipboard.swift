import Foundation

/// Copies text to the system clipboard two ways at once: OSC 52 through the terminal, which reaches the local clipboard over
/// SSH and in tmux with passthrough, and the platform's own tool where one is installed. Either may be missing or refused;
/// together they cover the terminals and hosts the TUI runs on.
public enum Clipboard {
    /// The OSC 52 sequence that sets the clipboard to `text`.
    public static func osc52(_ text: String) -> String {
        "\u{1B}]52;c;\(Data(text.utf8).base64EncodedString())\u{1B}\\"
    }

    /// Hands `text` to the first platform clipboard tool found, off the caller's thread. Returns whether one was found.
    @discardableResult
    public static func copyWithTool(_ text: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let (tool, arguments) = tool(environment: environment) else { return false }
        let data = Data(text.utf8)
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardInput = pipe
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                try pipe.fileHandleForWriting.write(contentsOf: data)
                try pipe.fileHandleForWriting.close()
                process.waitUntilExit()
            } catch {}
        }
        return true
    }

    /// The clipboard's text from the platform's own tool, or nil where there is none or it holds no text.
    public static func read(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let found: (String, [String])?
        #if os(macOS)
        found = executable("pbpaste", environment).map { ($0, []) }
        #else
        if environment["WAYLAND_DISPLAY"] != nil, let path = executable("wl-paste", environment) {
            found = (path, ["--no-newline"])
        } else if environment["DISPLAY"] != nil, let path = executable("xclip", environment) {
            found = (path, ["-selection", "clipboard", "-o"])
        } else if environment["DISPLAY"] != nil, let path = executable("xsel", environment) {
            found = (path, ["--clipboard", "--output"])
        } else {
            found = executable("powershell.exe", environment).map { ($0, ["-NoProfile", "-Command", "Get-Clipboard"]) }
        }
        #endif
        guard let (tool, arguments) = found else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }
            return text.replacingOccurrences(of: "\r\n", with: "\n")
        } catch {
            return nil
        }
    }

    /// Whether a tool that reads the clipboard is installed.
    public static func canRead(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        #if os(macOS)
        return executable("pbpaste", environment) != nil
        #else
        return ["wl-paste", "xclip", "xsel", "powershell.exe"].contains { executable($0, environment) != nil }
        #endif
    }

    private static func tool(environment: [String: String]) -> (String, [String])? {
        #if os(macOS)
        return executable("pbcopy", environment).map { ($0, []) }
        #elseif os(Windows)
        return executable("clip.exe", environment).map { ($0, []) }
        #else
        if environment["WAYLAND_DISPLAY"] != nil, let path = executable("wl-copy", environment) { return (path, []) }
        if environment["DISPLAY"] != nil {
            if let path = executable("xclip", environment) { return (path, ["-selection", "clipboard"]) }
            if let path = executable("xsel", environment) { return (path, ["--clipboard", "--input"]) }
        }
        // WSL reaches the Windows clipboard.
        return executable("clip.exe", environment).map { ($0, []) }
        #endif
    }

    private static func executable(_ name: String, _ environment: [String: String]) -> String? {
        #if os(Windows)
        let paths = (environment["PATH"] ?? environment["Path"] ?? "").split(separator: ";")
        #else
        let paths = (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":")
        #endif
        for directory in paths {
            let path = "\(directory)/\(name)"
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
}
