import Foundation
import YeetCore

/// The workspace's files for `@` mentions. They are listed once, off the main thread: `git ls-files` (tracked and
/// untracked, ignoring what `.gitignore` ignores) in a repository, else a walk of the folder that skips hidden and build
/// directories. Until the listing is in, the popup says it is still reading.
public final class WorkspaceFiles: @unchecked Sendable {
    public static let shared = WorkspaceFiles()

    static let limit = 20_000
    private static let skipped: Set<String> = ["node_modules", "build", "dist", "target", "DerivedData", "Pods", "vendor"]

    private let lock = NSLock()
    private var paths: [String] = []
    private var ready = false
    private var started = false
    private var cache: (query: String, results: [String])?

    init() {}

    /// Starts listing `root` in the background. Later calls do nothing.
    public func load(root: URL) {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        DispatchQueue.global(qos: .utility).async { [self] in
            let found = Self.gitFiles(root) ?? Self.walk(root)
            set(found)
        }
    }

    /// Sets the listing directly, for tests.
    func set(_ found: [String]) {
        lock.lock()
        paths = Array(found.prefix(Self.limit))
        ready = true
        cache = nil
        lock.unlock()
    }

    public var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ready
    }

    /// The paths that match `query`, best first, at most `limit`. A match in the file name beats one in the folders, then
    /// shorter paths win. An empty query gives the shortest paths.
    public func matches(_ query: String, limit: Int = 50) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let needle = query.lowercased()
        if let cache, cache.query == needle { return Array(cache.results.prefix(limit)) }
        let ranked: [String]
        if needle.isEmpty {
            ranked = Array(paths.sorted { ($0.count, $0) < ($1.count, $1) }.prefix(50))
        } else {
            ranked = paths.compactMap { path -> (String, Int)? in
                let lower = path.lowercased()
                let name = lower.split(separator: "/").last.map(String.init) ?? lower
                if let score = CommandPalette.score(needle, name) { return (path, score) }
                return CommandPalette.score(needle, lower).map { (path, $0 + 4) }
            }
            .sorted { ($0.1, $0.0.count, $0.0) < ($1.1, $1.0.count, $1.0) }
            .prefix(50).map(\.0)
        }
        cache = (needle, ranked)
        return Array(ranked.prefix(limit))
    }

    private static func gitFiles(_ root: URL) -> [String]? {
        let process = HostCommand.process("git", ["-C", root.path, "ls-files", "--cached", "--others", "--exclude-standard", "-z"])
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        var seen = Set<String>()
        return data.split(separator: 0).compactMap { String(data: Data($0), encoding: .utf8) }
            .filter { seen.insert($0).inserted }
    }

    private static func walk(_ root: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        let prefix = root.standardizedFileURL.path + "/"
        var found: [String] = []
        for case let url as URL in enumerator {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory {
                if skipped.contains(url.lastPathComponent) { enumerator.skipDescendants() }
                continue
            }
            let path = url.standardizedFileURL.path
            found.append(path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path)
            if found.count >= limit { break }
        }
        return found
    }
}

/// The `@` popup over the composer: while the word at the caret starts with `@`, it lists the workspace files that match
/// the rest of the word. Tab or Enter puts `@path ` in place of the whole word, caret inside it or not; Esc hides the popup until the word changes.
struct FileMentions: Equatable, Sendable {
    private var selected = 0
    /// The word Esc hid the popup for.
    private var dismissedFor: String?

    /// The `@word` before the caret, when the `@` starts the text or follows whitespace.
    static func token(_ buffer: TextBuffer) -> String? {
        let before = buffer.textBeforeCursor
        guard let at = before.lastIndex(where: { $0.isWhitespace || $0 == "@" }), before[at] == "@" else { return nil }
        if at != before.startIndex, !before[before.index(before: at)].isWhitespace { return nil }
        return String(before[at...])
    }

    /// The rest of that word, from the caret to the next space or line break.
    private static func tail(_ buffer: TextBuffer) -> Substring {
        buffer.text.dropFirst(buffer.cursor).prefix { !$0.isWhitespace }
    }

    /// The part of the word before the caret, which the list is matched against, unless Esc hid the list for this word.
    private func active(_ buffer: TextBuffer) -> String? {
        guard let token = Self.token(buffer), token + Self.tail(buffer) != dismissedFor else { return nil }
        return token
    }

    private func matches(_ token: String) -> [String] {
        WorkspaceFiles.shared.matches(String(token.dropFirst()), limit: 50)
    }

    /// Returns true when the popup took the key.
    mutating func handle(_ key: ScreenKey, buffer: inout TextBuffer) -> Bool {
        guard let token = active(buffer) else {
            if Self.token(buffer) == nil { dismissedFor = nil }
            selected = 0
            return false
        }
        let found = matches(token)
        switch key {
        case .up, .down:
            guard !found.isEmpty else { return false }
            selected = (selected + (key == .up ? -1 : 1) + found.count) % found.count
            return true
        case .tab, .enter:
            guard found.indices.contains(selected) else { return false }
            let path = found[selected]
            let rest = Self.tail(buffer).count
            for _ in 0..<rest { buffer.moveRight() }
            buffer.deleteBackward(token.count + rest)
            // A space that already follows the word serves as the one after the path.
            if buffer.text.dropFirst(buffer.cursor).first == " " {
                buffer.insert("@" + path)
                buffer.moveRight()
            } else {
                buffer.insert("@" + path + " ")
            }
            selected = 0
            return true
        case .escape:
            dismissedFor = token + Self.tail(buffer)
            return true
        default:
            selected = 0
            return false
        }
    }

    /// Whether the popup is showing for this text, so the slash-command list stays out of the way.
    func isShowing(_ buffer: TextBuffer) -> Bool { active(buffer) != nil }

    func draw(into canvas: inout ScreenCanvas, above row: Int, column: Int, width: Int, buffer: TextBuffer) {
        guard let token = active(buffer), width > 0 else { return }
        let found = matches(token)
        let count = SuggestionPopup.rows(above: row, count: found.count)
        let active = min(selected, max(0, found.count - 1))
        let hint: String
        if !WorkspaceFiles.shared.isReady {
            hint = "Reading the workspace files…"
        } else if found.isEmpty {
            hint = "No file matches \(token)"
        } else {
            hint = SuggestionPopup.hint(position: "\(active + 1) of \(found.count)",
                                        keys: ["↑/↓ choose", "Tab or Enter insert", "Esc hide"], width: width)
        }
        let start = max(0, min(active - count + 1, found.count - count))
        for (offset, path) in found.dropFirst(start).prefix(count).enumerated() {
            let y = row - count - 1 + offset
            let highlighted = start + offset == active
            let style: ScreenLine.Style = highlighted ? .selected : .plain
            let marker = highlighted ? "▸ " : "  "
            let room = max(0, width - ScreenText.columns(of: marker))
            let label = marker + SessionsDialog.truncateMiddle(path.precomposedStringWithCanonicalMapping, room)
            canvas.fill(row: y, column: column, width: width, style: style)
            canvas.write(ScreenText.fit(label, width), row: y, column: column, style: style, maxWidth: width)
        }
        guard row >= 1 else { return }
        canvas.fill(row: row - 1, column: column, width: width, style: .plain)
        canvas.write(hint, row: row - 1, column: column, style: .muted, maxWidth: width)
    }
}
