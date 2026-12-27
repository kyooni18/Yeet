import Foundation
import YeetCore

/// The Files tab: a browser of one directory, drawn as the Rust Files view draws it. From 100 columns the parent directories
/// sit as columns beside the listing, a places rail shows from 120 columns, and the inspector describes the selected entry.
/// Narrower, the listing sits under the location line, with room to spell out a shortened selection below it.
public struct FilesScreen: Equatable, Sendable {
    /// One entry of a directory listing, as the Rust `FileEntry` holds it.
    public struct Entry: Equatable, Sendable {
        public let name: String
        public let isDirectory: Bool
        public let size: Int
        public let modified: Date?
    }

    /// The absolute path of the directory listed.
    public private(set) var dir: String
    public private(set) var entries: [Entry]
    public private(set) var cursor = 0
    /// The changed files of the workspace's git state, keyed by absolute path, with the porcelain status.
    public private(set) var changes: [String: String]
    public private(set) var branch: String
    /// The short hash of HEAD, the inspector's Commit row.
    public private(set) var commit: String
    /// The directories visited, newest first, as the rail's RECENT lists them.
    public private(set) var recent: [String]
    /// The workspace the rail's RECENT names are relative to.
    public let workspace: String

    /// The Files tab opened on `workspace`, with its git state read once. With `file` (an absolute path), the tab opens the
    /// folder that holds it with the file under the cursor, as Enter on a diff file does.
    public init(workspace: String, git: GitSnapshot, revealing file: String? = nil) {
        // The process can report the folder name decomposed (jamo); the rail and the location line draw it composed.
        let workspace = workspace.precomposedStringWithCanonicalMapping
        self.workspace = workspace
        self.dir = workspace
        self.entries = Self.listing(workspace)
        self.changes = Dictionary(
            git.changes.map { (git.root + "/" + $0.path, $0.status) }, uniquingKeysWith: { first, _ in first })
        self.branch = git.branch
        self.commit = git.commit
        self.recent = [workspace]
        if let file { reveal(file) }
    }

    /// Enters the folder that holds `file` and puts the cursor on it. A name the folder does not list leaves the cursor at the top.
    private mutating func reveal(_ file: String) {
        let folder = (file as NSString).deletingLastPathComponent
        if folder != dir { enter(folder) }
        let name = (file as NSString).lastPathComponent
        cursor = entries.firstIndex { $0.name == name } ?? 0
    }

    public var selected: Entry? { entries.indices.contains(cursor) ? entries[cursor] : nil }

    /// The absolute path of the selected entry, when there is one.
    public var selectedPath: String? { selected.map { dir + "/" + $0.name } }

    /// Moves the cursor, opens a folder, or goes to the parent folder, as the arrow keys and Enter do in the Rust view.
    public mutating func handle(_ key: ScreenKey) {
        switch key {
        case .up:
            cursor = max(cursor - 1, 0)
        case .down:
            cursor = min(cursor + 1, max(entries.count - 1, 0))
        case .home:
            cursor = 0
        case .end:
            cursor = max(entries.count - 1, 0)
        case .right, .enter:
            if let entry = selected, entry.isDirectory {
                enter(dir + "/" + entry.name)
            }
        case .left, .backspace:
            guard dir != "/" else { return }
            let previous = (dir as NSString).lastPathComponent
            enter((dir as NSString).deletingLastPathComponent)
            cursor = entries.firstIndex { $0.name == previous } ?? 0
        default:
            break
        }
    }

    private mutating func enter(_ path: String) {
        dir = path
        entries = Self.listing(path)
        cursor = 0
        recent.removeAll { $0 == path }
        recent.insert(path, at: 0)
    }

    /// The entries of a directory: folders first, then by name without case, the dotfiles included, as the Rust listing sorts.
    static func listing(_ path: String) -> [Entry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return names.compactMap { name -> Entry? in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path + "/" + name) else { return nil }
            return Entry(
                name: name,
                isDirectory: attributes[.type] as? FileAttributeType == .typeDirectory,
                size: (attributes[.size] as? NSNumber)?.intValue ?? 0,
                modified: attributes[.modificationDate] as? Date)
        }
        .sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.lowercased() < rhs.name.lowercased()
        }
    }

    /// Whether an entry is changed: a file with a change, or a folder holding one.
    func isChanged(_ entry: Entry) -> Bool {
        let path = dir + "/" + entry.name
        if entry.isDirectory {
            return changes.keys.contains { $0.hasPrefix(path + "/") }
        }
        return changes[path] != nil
    }

    /// Draws the tab row, the body and the status row, in the layout the Rust Files view uses at this width.
    public func canvas(width: Int, height: Int, now: Date, tabs: [WorkbenchTab], location: String) -> ScreenCanvas {
        var canvas = ScreenCanvas(width: width, height: height)
        guard width >= 8, height >= 5 else { return canvas }
        WorkbenchChrome.drawTabs(into: &canvas, width: width, tabs: tabs)
        if width >= 100 {
            drawWide(into: &canvas, width: width, height: height)
            WorkbenchChrome.drawStatus(into: &canvas, row: height - 1, width: width, location: location, now: now)
        } else {
            drawNarrow(into: &canvas, width: width, height: height)
            drawNarrowStatus(into: &canvas, row: height - 1, width: width)
        }
        return canvas
    }

    /// The narrow status row: the directory on the left and the `? hints` cue on the right, as the Rust Files status draws it.
    private func drawNarrowStatus(into canvas: inout ScreenCanvas, row: Int, width: Int) {
        let cue = "? hints"
        let cueWidth = ScreenText.columns(of: cue) + 1
        canvas.fill(row: row, column: 0, width: width, style: .plain)
        canvas.write(" " + ScreenText.fit(WorkbenchChrome.displayPath(dir), max(0, width - cueWidth - 2)),
                     row: row, column: 0, style: .muted)
        if width > cueWidth {
            canvas.write(cue, row: row, column: width - cueWidth, style: .muted)
        }
    }

    /// The wide layout: the rail, the miller columns, the listing, the inspector, the breadcrumb and the composer row.
    private func drawWide(into canvas: inout ScreenCanvas, width: Int, height: Int) {
        // The body's last row is the breadcrumb row: the breadcrumb is drawn over that row's text cells, as Rust draws it.
        // Below the breadcrumb sit a blank row, the composer's two rows and the status row.
        let bodyHeight = height - 4
        guard bodyHeight > 0 else { return }
        let railWidth = width >= 120 ? 24 : 0
        let inspectorWidth = min(38, width / 3)
        let columnsWidth = width - railWidth - inspectorWidth
        if railWidth > 0 {
            drawRail(into: &canvas, width: railWidth, top: 1, height: bodyHeight)
        }

        let parents = Array(Self.ancestors(of: dir).prefix(2))
        let columnWidth = columnsWidth / (parents.count + 1)
        for (index, parent) in parents.reversed().enumerated() {
            let x = railWidth + columnWidth * index
            let child = index + 1 == parents.count ? dir : parents[parents.count - 2 - index]
            drawParentColumn(into: &canvas, dir: parent, child: child, x: x, width: columnWidth, top: 1, height: bodyHeight)
            for row in 1..<(1 + bodyHeight) {
                canvas.write("│", row: row, column: x + columnWidth - 1, style: .muted)
            }
        }
        let listX = railWidth + columnWidth * parents.count
        drawList(into: &canvas, x: listX, top: 1, width: railWidth + columnsWidth - listX, height: bodyHeight)

        if inspectorWidth > 0 {
            drawInspector(into: &canvas, x: width - inspectorWidth, top: 1, width: inspectorWidth, height: bodyHeight)
        }
        drawBreadcrumb(into: &canvas, width: width, row: height - 4)

        ComposerRow.drawInput(
            into: &canvas, row: height - 2, width: width, anchor: ComposerRow.composerAnchor(width: width),
            draft: TextBuffer(), placeholder: nil)
    }

    /// The narrow layout: the location line over the listing, with the full name below if its list row is shortened.
    private func drawNarrow(into canvas: inout ScreenCanvas, width: Int, height: Int) {
        let parts = Self.names(of: dir).suffix(3)
        let path = parts.joined(separator: " / ")
        canvas.write(" " + ScreenText.fit(path, max(0, width - 2)), row: 1, column: 0, style: .muted)
        let bodyHeight = height - 3
        guard bodyHeight > 0 else { return }
        var detail: [String] = []
        if let entry = selected, ScreenText.columns(of: Self.listName(entry)) > width - 4 {
            let wrapped = Self.nameRows(entry.name, width: width - 4)
            if wrapped.count < bodyHeight { detail = wrapped }
        }
        drawList(into: &canvas, x: 0, top: 2, width: width, height: bodyHeight - detail.count)
        for (offset, line) in detail.enumerated() {
            let prefix = offset == 0 ? " ↳ " : "   "
            canvas.write(prefix + line, row: height - 1 - detail.count + offset, column: 0, style: .bold)
        }
    }

    /// The places rail: the workspace, the changed and open tab counts, and the recent folders.
    private func drawRail(into canvas: inout ScreenCanvas, width: Int, top: Int, height: Int) {
        func row(_ label: String, _ value: String, _ style: ScreenLine.Style) -> String {
            let gap = max(0, width - (3 + label.count + value.count))
            return " \(label)" + String(repeating: " ", count: gap) + value
        }
        let rootName = (workspace as NSString).lastPathComponent
        var lines = [
            "",
            " PLACES",
            "",
            " " + ScreenText.fit(rootName, width - 2).padding(toLength: width - 1, withPad: " ", startingAt: 0),
            row("changed", String(changes.count), .plain),
            row("open tabs", "0", .plain),
            "",
            String(repeating: "─", count: max(0, width - 2)),
            "",
            " RECENT",
        ]
        for path in recent.prefix(5) {
            lines.append(" " + ScreenText.fit(Self.recentName(path, workspace: workspace), max(0, width - 3)))
        }
        for (index, line) in lines.prefix(height).enumerated() {
            let style: ScreenLine.Style = index == 1 || index == 9 ? .muted : .plain
            canvas.write(line, row: top + index, column: 0, style: style, maxWidth: width)
        }
    }

    /// The name a RECENT row shows: the folder relative to the workspace, or its own name for the workspace itself.
    static func recentName(_ path: String, workspace: String) -> String {
        if path.hasPrefix(workspace + "/") {
            return String(path.dropFirst(workspace.count + 1))
        }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    /// One parent directory as a column: its entries from the child's row down, the child highlighted, and a chevron on each
    /// folder.
    private func drawParentColumn(
        into canvas: inout ScreenCanvas, dir: String, child: String, x: Int, width: Int, top: Int, height: Int
    ) {
        let items = Self.listing(dir)
        let childName = (child as NSString).lastPathComponent
        let selected = items.firstIndex { $0.name == childName } ?? 0
        let rowWidth = width - 1
        for (row, index) in (selected..<min(items.count, selected + height)).enumerated() {
            let entry = items[index]
            let isSelected = index == selected
            let icon = entry.isDirectory ? Self.folderIcon(open: isSelected) : DiffScreen.fileIcon(entry.name)
            let label = SessionsDialog.truncateMiddle(entry.name, rowWidth - 5)
            let gap = max(0, rowWidth - (3 + ScreenText.columns(of: label) + 2))
            let text = " \(icon) " + label + String(repeating: " ", count: gap) + (entry.isDirectory ? "›" : " ")
            canvas.write(text, row: top + row, column: x, style: isSelected ? .bold : .plain, maxWidth: rowWidth)
        }
    }

    /// The listing: a marker on the cursor's row, then the icon and the name, a folder with a slash.
    private func drawList(into canvas: inout ScreenCanvas, x: Int, top: Int, width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        let offset = height >= 20 ? max(cursor - 3, 0) : Self.centeredOffset(cursor, count: entries.count, height: height)
        for (row, index) in (offset..<min(entries.count, offset + height)).enumerated() {
            let entry = entries[index]
            let isSelected = index == cursor
            let icon = entry.isDirectory ? Self.folderIcon(open: isSelected) : DiffScreen.fileIcon(entry.name)
            let name = SessionsDialog.truncateMiddle(Self.listName(entry), width - 4)
            let text = (isSelected ? "▌" : " ") + " \(icon) " + name
            canvas.write(text, row: top + row, column: x, style: isSelected ? .bold : .plain, maxWidth: width)
        }
    }

    private static func listName(_ entry: Entry) -> String {
        entry.isDirectory ? entry.name + "/" : entry.name
    }

    /// Wrap a filename at character boundaries, preserving every space in the name.
    private static func nameRows(_ name: String, width: Int) -> [String] {
        var rest = name[...]
        var rows: [String] = []
        while !rest.isEmpty {
            let head = ScreenText.head(rest, columns: width)
            guard !head.isEmpty else { break }
            rows.append(String(head))
            rest = rest[head.endIndex...]
        }
        return rows
    }

    /// The inspector of the selected entry: its icon and name, its kind and size, the information and git rows. A label is
    /// padded to nine columns, and its value follows after a space, as the Rust inspector draws it.
    private func drawInspector(into canvas: inout ScreenCanvas, x: Int, top: Int, width: Int, height: Int) {
        guard let entry = selected else { return }
        let path = dir + "/" + entry.name
        let kind = Self.fileKind(entry)
        let size = entry.isDirectory ? "\(Self.childCount(path)) items" : Self.humanSize(entry.size)
        let icon = entry.isDirectory ? Self.folderIcon(open: false) : DiffScreen.fileIcon(entry.name)
        let information: [(String, String)] = [
            ("Kind", kind),
            ("Size", size),
            ("Created", Self.stamp(Self.creationDate(path))),
            ("Modified", Self.stamp(entry.modified)),
            ("Opened", Self.stamp(Self.accessDate(path))),
            ("Where", ScreenText.fit(WorkbenchChrome.displayPath(dir), max(0, width - 13))),
            ("Perms", Self.permissions(path)),
            ("Lines", entry.isDirectory ? "" : Self.lineSummary(path)),
        ]
        let status = changes[path] ?? ""
        let git: [(String, String)] = [
            ("Status", Self.changeLabel(status) + Self.changeStage(status)),
            ("Branch", branch),
            ("Commit", commit),
        ]
        let name = Self.nameRows(entry.name, width: width - 5)
        var lines: [(text: String, style: ScreenLine.Style)] = name.enumerated().map { index, line in
            ((index == 0 ? " \(icon)  " : "    ") + line, .bold)
        }
        lines += [
            (" \(kind) · \(size)", .muted),
            ("", .plain),
            (" INFORMATION", .muted),
            ("", .plain),
        ]
        lines += information.map { (Self.row($0.0, $0.1), .plain) }
        lines += [("", .plain), (" GIT", .muted), ("", .plain)]
        lines += git.map { (Self.row($0.0, ScreenText.fit($0.1, max(0, width - 12))), .plain) }
        for (index, line) in lines.prefix(height).enumerated() {
            canvas.write(line.text, row: top + index, column: x, style: line.style, maxWidth: width)
        }
    }

    /// One inspector row: the label padded to nine columns, after a leading space, then the value.
    static func row(_ label: String, _ value: String) -> String {
        " " + label.padding(toLength: 9, withPad: " ", startingAt: 0) + value
    }

    /// The breadcrumb on the body's last row: the last four names of the selected entry's path, at the rail's edge.
    private func drawBreadcrumb(into canvas: inout ScreenCanvas, width: Int, row: Int) {
        let x = min(24, width / 4) + 1
        guard width >= 36, width - x > 0 else { return }
        let label = Self.names(of: selectedPath ?? dir).suffix(4).joined(separator: " › ")
        let text = " " + SessionsDialog.truncateMiddle(label, min(width - x, 64) - 2) + " "
        canvas.write(text, row: row, column: x, style: .muted, maxWidth: min(width - x, 64))
    }

    /// The directories above `path`, nearest first, ending at the root, as the Rust `ancestors` skipping the path itself.
    static func ancestors(of path: String) -> [String] {
        var result: [String] = []
        var current = path
        while current != "/" {
            current = (current as NSString).deletingLastPathComponent
            result.append(current)
        }
        return result
    }

    /// The path's components with the root left out.
    static func names(of path: String) -> [String] {
        path.split(separator: "/").map(String.init)
    }

    static func centeredOffset(_ cursor: Int, count: Int, height: Int) -> Int {
        min(max(cursor - height / 2, 0), max(count - height, 0))
    }

    static func folderIcon(open: Bool) -> String {
        open ? "\u{f07c}" : "\u{f07b}"
    }

    static func fileKind(_ entry: Entry) -> String {
        if entry.isDirectory { return "Folder" }
        guard let dot = entry.name.lastIndex(of: "."), dot != entry.name.startIndex else { return "File" }
        switch entry.name[entry.name.index(after: dot)...] {
        case "rs": return "Rust source"
        case "c", "h": return "C source"
        case "md": return "Markdown"
        case let ext: return "\(ext) file"
        }
    }

    /// The Rust `human_size`: mebibytes and kibibytes to one decimal, bytes whole.
    static func humanSize(_ bytes: Int) -> String {
        if bytes >= 1 << 20 { return String(format: "%.1f MB", Double(bytes) / Double(1 << 20)) }
        if bytes >= 1 << 10 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return "\(bytes) B"
    }

    static func changeLabel(_ status: String) -> String {
        switch status.trimmingCharacters(in: .whitespaces) {
        case "M": return "modified"
        case "A": return "added"
        case "D": return "deleted"
        case "??": return "untracked"
        case "R": return "renamed"
        default: return "clean"
        }
    }

    /// The stage a porcelain pair names: staged, unstaged, or both, after the label.
    static func changeStage(_ status: String) -> String {
        let columns = Array(status.utf8)
        guard columns.count == 2, columns != [UInt8(ascii: "?"), UInt8(ascii: "?")] else { return "" }
        let (index, worktree) = (columns[0] != UInt8(ascii: " "), columns[1] != UInt8(ascii: " "))
        switch (index, worktree) {
        case (true, true): return " · staged + unstaged"
        case (true, false): return " · staged"
        case (false, true): return " · unstaged"
        default: return ""
        }
    }

    static func permissions(_ path: String) -> String {
        guard let mode = (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? Int else {
            return ""
        }
        return "rwxrwxrwx".enumerated().map { index, letter in
            mode & (1 << (8 - index)) != 0 ? letter : "-"
        }.map(String.init).joined()
    }

    /// The line count and encoding of a text file, as the Rust inspector shows it. Empty for files it cannot read as text.
    static func lineSummary(_ path: String) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attributes[.size] as? NSNumber)?.intValue, size <= 2 * 1024 * 1024,
              let data = FileManager.default.contents(atPath: path),
              String(data: data, encoding: .utf8) != nil
        else { return "" }
        let newlines = data.filter { $0 == UInt8(ascii: "\n") }.count
        let lines = newlines + (data.isEmpty || data.last == UInt8(ascii: "\n") ? 0 : 1)
        return "\(lines) · UTF-8 · LF"
    }

    static func childCount(_ path: String) -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: path))?.count ?? 0
    }

    static func creationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.creationDate] as? Date
    }

    /// The last access time, read with `stat` as the Rust `metadata` reads it.
    static func accessDate(_ path: String) -> Date? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if os(Windows)
        return Date(timeIntervalSince1970: TimeInterval(info.st_atime))  // the CRT stat has whole seconds only
        #else
        #if canImport(Darwin)
        let time = info.st_atimespec
        #else
        let time = info.st_atim
        #endif
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
        #endif
    }

    /// A date in the inspector's `2026-11-28 06:54` form, in the local time zone.
    static func stamp(_ date: Date?) -> String {
        guard let date else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
