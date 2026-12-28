import Foundation
import YeetCore

/// One git read for a diff tab. `run` blocks while git works, so it is called off the key loop.
public struct DiffLoad: Equatable, Sendable {
    enum Request: Equatable, Sendable {
        case list(URL)
        case patch(root: String, path: String, previousPath: String?, untracked: Bool, hasBase: Bool, full: Bool)
    }

    public struct Result: Sendable {
        enum Content: Sendable {
            case list(GitSnapshot, branch: String, base: String)
            case patch(Swift.Result<[String], GitReview.Failure>)
        }

        let screen: UUID
        let serial: Int
        let content: Content
    }

    let screen: UUID
    let serial: Int
    let request: Request

    public func run() -> Result {
        switch request {
        case .list(let workspace):
            let snapshot = GitSnapshot.load(workspace: workspace)
            let identity = GitReview.identity(root: snapshot.root)
            return Result(screen: screen, serial: serial,
                          content: .list(snapshot, branch: identity.branch, base: identity.base))
        case .patch(let root, let path, let previousPath, let untracked, let hasBase, let full):
            let outcome = Swift.Result { () throws(GitReview.Failure) -> [String] in
                try GitReview.patch(root: root, path: path, previousPath: previousPath, untracked: untracked,
                                    hasBase: hasBase, full: full)
            }
            return Result(screen: screen, serial: serial, content: .patch(outcome))
        }
    }
}

/// The diff view of the changed files, laid out as the Rust diff view lays it out: a rail of the changed files on the left,
/// the unified patch of the selected file in the middle, and an inspector on the right. Scroll steps are measured
/// in rendered rows. The reading position is anchored to patch text so it survives a change in wrapping.
///
/// Git is never read on the caller's thread. A key that needs a read leaves a `DiffLoad` behind, which the caller takes with
/// `takeLoads`, runs elsewhere and hands back to `receive`. A result that no longer matches what the screen asked for last is
/// dropped, so a slow read cannot replace a newer one.
public struct DiffScreen: Equatable, Sendable {
    /// Tells this tab's reads apart from another tab's, however the tabs are moved.
    let id = UUID()
    /// The workspace folder the diff was opened from, shown on the status row.
    public let location: String
    /// The git root the paths are relative to.
    public private(set) var root: String
    public private(set) var paths: [String] = []
    public private(set) var statuses: [String] = []
    private var previousPaths: [String?] = []
    public private(set) var selected = 0
    public private(set) var lines: [String] = [] {
        didSet { renderedPatch = nil }
    }
    public private(set) var full = false
    private var scroll: PatchPosition?
    private var renderedPatch: RenderedPatch?
    public private(set) var error: String?
    public private(set) var branch = ""
    public private(set) var base = ""
    public private(set) var addedTotal = 0
    public private(set) var removedTotal = 0
    /// Why the last key did nothing, shown on the summary row until the next key, such as a deleted file that Files cannot open.
    public private(set) var notice: String?
    /// The git state the rail was filled from. Files opens with it, so Enter needs no second read.
    public private(set) var snapshot: GitSnapshot?
    private var queued: [DiffLoad] = []
    /// The serial of the read this tab waits for, or nil when none is on its way. The file list and the patch are read apart.
    private var listSerial: Int?
    private var patchSerial: Int?
    private var serial = 0
    /// The path to select when the file list first arrives, from `/diff path`.
    private var wanted: String?
    /// The path that `lines` were read for.
    private var shownPath: String?
    /// The absolute path that the last Enter or `o` asked the Files tab to show. The caller takes it once with `takeFileRequest`.
    private var fileRequest: String?

    /// One row of the rail, a directory or a changed file. A blank row separates the top-level groups. The name is kept apart
    /// from its icon and indent so that it alone can be cut to the rail's width.
    private struct RailRow {
        let prefix: String
        let name: String
        /// The index of the changed file, or nil for a directory and a blank row.
        let index: Int?
    }

    private struct PatchViewport {
        let railWidth: Int
        let inspectorWidth: Int
        let width: Int
        let height: Int
        var inset: Int { width >= 50 ? 4 : 1 }

        init(columns: Int, rows: Int) {
            railWidth = columns >= 60 ? min(max(columns * 22 / 100, 14), 34) : 0
            inspectorWidth = columns >= 100 ? columns * 17 / 100 : 0
            width = columns - railWidth - inspectorWidth
            height = max(rows - 8, 0)
        }
    }

    /// Character offset within a raw patch line. Hunk spacers sort just before and after the header text.
    private struct PatchPosition: Equatable, Comparable {
        let line: Int
        let offset: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.line, lhs.offset) < (rhs.line, rhs.offset)
        }
    }

    private struct RenderedPatch: Equatable {
        let width: Int
        let rows: [PatchRow]
        let additions: Int
        let deletions: Int

        func row(at position: PatchPosition?) -> Int {
            guard let position else { return 0 }
            let next = rows.firstIndex { $0.position > position } ?? rows.count
            return max(next - 1, 0)
        }

        func lastTop(height: Int) -> Int {
            max(rows.count - max(height, 1), 0)
        }
    }

    /// One row of the patch, with the column-relative text drawn at this position.
    private struct PatchRow: Equatable {
        let position: PatchPosition
        let segments: [Segment]
    }

    private struct Segment: Equatable {
        let column: Int
        let text: String
        let style: ScreenLine.Style
    }

    init(
        location: String, root: String, paths: [String] = [], statuses: [String] = [], previousPaths: [String?] = [],
        selected: Int = 0, lines: [String] = [], error: String? = nil, branch: String = "", base: String = "",
        addedTotal: Int = 0, removedTotal: Int = 0
    ) {
        self.location = location
        self.root = root
        self.paths = paths
        self.statuses = statuses
        // A file with no earlier name has none listed: keep the list as long as `paths`, which `queuePatch` indexes.
        self.previousPaths = previousPaths + Array(repeating: nil, count: max(paths.count - previousPaths.count, 0))
        self.selected = selected
        self.lines = lines
        self.error = error
        self.branch = branch
        self.base = base
        self.addedTotal = addedTotal
        self.removedTotal = removedTotal
    }

    /// A tab for the repository that holds the workspace, with the file at `path` (relative to the root) selected once the
    /// changes are read. A file that is not changed is added to the list as clean, so it can still be shown.
    public static func open(workspace: URL, selecting path: String? = nil) -> DiffScreen {
        var screen = DiffScreen(location: WorkbenchChrome.displayPath(workspace.path), root: workspace.path)
        screen.wanted = path
        screen.queueList(workspace: workspace)
        return screen
    }

    /// The reads asked for since the last call. The caller runs each off the key loop and passes the result to `receive`.
    public mutating func takeLoads() -> [DiffLoad] {
        defer { queued = [] }
        return queued
    }

    /// Takes a finished read. A result for another tab, or one that a later key made stale, changes nothing.
    @discardableResult
    public mutating func receive(_ result: DiffLoad.Result) -> Bool {
        guard result.screen == id else { return false }
        switch result.content {
        case .list(let snapshot, let branch, let base):
            guard result.serial == listSerial else { return false }
            listSerial = nil
            apply(snapshot, branch: branch, base: base)
        case .patch(let outcome):
            guard result.serial == patchSerial else { return false }
            patchSerial = nil
            switch outcome {
            case .success(let patch):
                lines = patch
                error = nil
            case .failure(let failure):
                lines = []
                error = failure.message
            }
        }
        return true
    }

    private var isReadingList: Bool { listSerial != nil }
    private var isReadingPatch: Bool { patchSerial != nil }

    private mutating func queueList(workspace: URL) {
        serial += 1
        listSerial = serial
        queued.append(DiffLoad(screen: id, serial: serial, request: .list(workspace)))
    }

    /// Asks for the selected file's patch. Rows read for another file leave the screen at once, so they are never shown under
    /// the wrong name. Rows of the same file stay until the new ones arrive.
    private mutating func queuePatch() {
        error = nil
        guard paths.indices.contains(selected) else {
            lines = []
            patchSerial = nil
            return
        }
        if shownPath != paths[selected] {
            lines = []
            shownPath = paths[selected]
        }
        serial += 1
        patchSerial = serial
        queued.append(DiffLoad(screen: id, serial: serial, request: .patch(
            root: root, path: paths[selected], previousPath: previousPaths[selected],
            untracked: statuses[selected] == "??", hasBase: !base.isEmpty, full: full)))
    }

    /// The tab title: the selected file's name, or "Diff" when nothing is selected.
    public var title: String {
        guard let path = selectedPath else { return "Diff" }
        return path.split(separator: "/").last.map(String.init) ?? "Diff"
    }

    /// Handles one key and returns true when Escape asks to leave the diff tab. Enter and `o` ask for the selected file to be
    /// shown in Files; the caller takes that request with `takeFileRequest` and opens the tab.
    public mutating func handle(_ key: ScreenKey, width: Int, height: Int) -> Bool {
        notice = nil
        // No text field on this screen: a jamo reads as the letter on its key (`ㅓ` is `j`, `ㅏ` is `k`).
        let key = KeyboardLayout.command(key)
        switch key {
        case .escape:
            return true
        case .down, .character("j"), .up, .character("k"), .pageDown, .pageUp, .home, .end,
             .character("n"), .character("p"):
            navigatePatch(key, viewport: PatchViewport(columns: width, rows: height))
        case .right, .character("]"):
            moveSelection(by: 1)
        case .left, .character("["):
            moveSelection(by: -1)
        case .character("f"):
            full.toggle()
            scroll = nil
            queuePatch()
        case .character("r"):
            // One read of the list at a time: the one on its way is as new as another would be.
            if !isReadingList { queueList(workspace: URL(fileURLWithPath: root)) }
        case .enter, .character("o"):
            requestSelectedFile()
        default:
            break
        }
        return false
    }

    /// The absolute path of the selected file, once, when Enter or `o` asked for it; nil when nothing was asked.
    public mutating func takeFileRequest() -> String? {
        defer { fileRequest = nil }
        return fileRequest
    }

    /// The root-relative path of the selected file becomes a request for Files. A file that is deleted from the working tree
    /// has nothing to open, so the summary row says so instead.
    private mutating func requestSelectedFile() {
        guard let path = selectedPath else { return }
        guard isFile(path) else {
            notice = "Deleted: no file to open in Files"
            return
        }
        fileRequest = root + "/" + path
    }

    /// Draws the whole screen: the tab row, the rail, the patch, the summary, the inspector, the composer and the status row.
    /// The composer shows the shared draft but takes no input here.
    public mutating func canvas(width: Int, height: Int, now: Date, tabs: [WorkbenchTab], draft: String = "") -> ScreenCanvas {
        var canvas = ScreenCanvas(width: width, height: height, background: .code)
        guard width >= 8, height >= 5 else { return canvas }
        WorkbenchChrome.drawTabs(into: &canvas, width: width, tabs: tabs)

        let body = height - 2
        let viewport = PatchViewport(columns: width, rows: height)
        let railWidth = viewport.railWidth
        let inspectorWidth = viewport.inspectorWidth
        let mainX = railWidth
        let mainWidth = viewport.width
        let mainBottom = 1 + body
        let inset = viewport.inset

        drawRail(into: &canvas, width: railWidth, body: body)
        drawHeading(into: &canvas, x: mainX, width: mainWidth, inset: inset)
        // File count and complete totals on their own row, full width: the composer draws on the row below,
        // so nothing is clipped, and the totals stay visible below 60 columns where the rail closes.
        let countRow = max(body - 1, 2)
        if snapshot != nil || !paths.isEmpty || !isReadingList {
            let head = " \(paths.count) files · "
            canvas.write(head, row: countRow, column: 0, style: .muted, maxWidth: width)
            let added = "+\(addedTotal)"
            let addedX = ScreenText.columns(of: head)
            canvas.write(added, row: countRow, column: addedX, style: ScreenLine.Style(.success),
                         maxWidth: max(width - addedX, 0))
            let removed = " -\(removedTotal)"
            let removedX = addedX + added.count
            canvas.write(removed, row: countRow, column: removedX, style: ScreenLine.Style(.error),
                         maxWidth: max(width - removedX, 0))
        }

        let patch = patch(for: viewport)
        let first = min(patch.row(at: scroll), patch.lastTop(height: viewport.height))
        drawPatch(into: &canvas, x: mainX, width: mainWidth, top: 4,
                  rows: patch.rows.dropFirst(first).prefix(viewport.height))
        let hunks = lines.filter { $0.hasPrefix("@@") }.count
        let counts = " \(hunks) hunks · +\(patch.additions) -\(patch.deletions) · \(stateLabel) "
        // With no rows yet, the patch area says what is being read; the summary only says so over rows that stay up.
        let reading = isReadingList || isReadingPatch
        let summary = notice.map { " \($0) " } ?? (reading ? (lines.isEmpty ? "" : " Refreshing… ") : counts)
        canvas.write(
            summary, row: mainBottom - 3, column: mainX + 1, style: .plain,
            maxWidth: min(summary.count, max(mainWidth - 2, 0)))
        if inspectorWidth > 0 {
            drawInspector(
                into: &canvas, x: mainX + mainWidth, width: inspectorWidth, height: body,
                additions: patch.additions, deletions: patch.deletions)
        }
        drawComposer(into: &canvas, x: mainX, width: mainWidth, row: mainBottom - 2, inset: inset, draft: draft)
        WorkbenchChrome.drawStatus(into: &canvas, row: height - 1, width: width, location: location, now: now)
        return canvas
    }

    // MARK: - State

    /// The path of the file the diff shows, or nil when the workspace has no changed files.
    public var selectedPath: String? {
        paths.indices.contains(selected) ? paths[selected] : nil
    }

    private var status: String {
        statuses.indices.contains(selected) ? statuses[selected] : "  "
    }

    /// The state word of the summary, from the porcelain pair of the selected file.
    private var stateLabel: String {
        let status = self.status
        if status == "??" { return "untracked" }
        if status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "clean" }
        let second = status.utf8.dropFirst().first
        if let second, second != 32, !status.hasPrefix(" ") { return "staged + unstaged" }
        if status.hasPrefix(" ") { return "unstaged" }
        return "staged"
    }

    /// Fills the rail from a fresh read, keeping the selection on the file that is selected now, and asks for its patch.
    private mutating func apply(_ snapshot: GitSnapshot, branch: String, base: String) {
        let previous = selectedPath
        self.snapshot = snapshot
        root = snapshot.root
        self.branch = branch
        self.base = base
        paths = []
        statuses = []
        previousPaths = []
        addedTotal = 0
        removedTotal = 0
        error = snapshot.message
        for change in snapshot.changes {
            if let stats = change.stats {
                addedTotal += stats.added
                removedTotal += stats.removed
            }
            paths.append(change.path)
            statuses.append(change.status)
            previousPaths.append(change.previousPath)
        }
        selected = min(selected, max(paths.count - 1, 0))
        if let path = previous ?? wanted { select(path: path) }
        wanted = nil
        scroll = nil
        let message = error
        queuePatch()
        if paths.isEmpty { error = message }
    }

    /// Selects a listed file, or adds an existing file that is not changed as a clean entry and selects it.
    private mutating func select(path: String) {
        if let index = paths.firstIndex(of: path) {
            selected = index
        } else if isFile(path) {
            paths.append(path)
            statuses.append("  ")
            previousPaths.append(nil)
            selected = paths.count - 1
        } else {
            return
        }
    }

    private func isFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: root + "/" + path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    /// Moves the selection by one file, and clamps it to the list. Each move starts the new file at the top.
    private mutating func moveSelection(by delta: Int) {
        guard !paths.isEmpty else { return }
        let next = min(max(selected + delta, 0), paths.count - 1)
        guard next != selected else { return }
        selected = next
        scroll = nil
        queuePatch()
    }

    // MARK: - Patch

    private mutating func navigatePatch(_ key: ScreenKey, viewport: PatchViewport) {
        guard error == nil, viewport.height > 0 else { return }
        let patch = patch(for: viewport)
        guard !patch.rows.isEmpty else { return }

        let anchoredRow = patch.row(at: scroll)
        let lastTop = patch.lastTop(height: viewport.height)
        let top = min(anchoredRow, lastTop)
        switch key {
        case .down, .character("j"):
            scroll = patch.rows[min(top + 1, lastTop)].position
        case .up, .character("k"):
            scroll = patch.rows[max(top - 1, 0)].position
        case .pageDown:
            scroll = patch.rows[min(top + viewport.height, lastTop)].position
        case .pageUp:
            scroll = patch.rows[max(top - viewport.height, 0)].position
        case .home:
            scroll = nil
        case .end:
            scroll = patch.rows[lastTop].position
        case .character("n"), .character("p"):
            let line = patch.rows[anchoredRow].position.line
            let hunk = key == .character("n")
                ? lines.indices.first { $0 > line && lines[$0].hasPrefix("@@") }
                : lines.indices.last { $0 < line && lines[$0].hasPrefix("@@") }
            // Keep the hunk as the anchor even when the last viewport starts above it.
            if let hunk {
                scroll = patch.rows.first { $0.position.line == hunk }?.position
            }
        default:
            break
        }
    }

    private mutating func patch(for viewport: PatchViewport) -> RenderedPatch {
        if let renderedPatch, renderedPatch.width == viewport.width { return renderedPatch }
        let patch = renderPatch(inset: viewport.inset, width: viewport.width)
        renderedPatch = patch
        return patch
    }

    /// The rows of the patch, with the hunk headers, the line numbers and the counts of added and removed lines. Transport
    /// headers are hidden, and the binary, rename and mode lines before a hunk are kept. A line wider than `width` continues
    /// on rows below it, with the gutter left blank, so the whole line can be read. Each continuation stores its offset in the source text.
    private func renderPatch(inset: Int, width: Int) -> RenderedPatch {
        var rows: [PatchRow] = []
        var additions = 0
        var deletions = 0
        var old = 0
        var new = 0
        var inHunk = false
        let indent = String(repeating: " ", count: inset)
        for (index, line) in lines.enumerated() {
            if line.hasPrefix("@@") {
                let numbers = line.split(whereSeparator: \.isWhitespace).dropFirst()
                old = Self.start(numbers.first, sign: "-")
                new = Self.start(numbers.dropFirst().first, sign: "+")
                inHunk = true
                if !rows.isEmpty { rows.append(PatchRow(position: PatchPosition(line: index, offset: -1), segments: [])) }
                let context = Self.context(of: line)
                let label = context.isEmpty ? line : "@@ \(context)"
                rows += Self.wrapped(index: index, text: indent + label, column: 0, width: width, style: .muted)
                rows.append(PatchRow(position: PatchPosition(line: index, offset: .max), segments: []))
                continue
            }
            let marker = line.first ?? " "
            if !inHunk {
                if line.hasPrefix("Binary files") || line.hasPrefix("rename ") || line.hasPrefix("old mode")
                    || line.hasPrefix("new mode")
                {
                    rows += Self.wrapped(index: index, text: indent + line, column: 0, width: width, style: .muted)
                }
                continue
            }
            let number: Int
            switch marker {
            case "+":
                number = new
                new += 1
                additions += 1
            case "-":
                number = old
                old += 1
                deletions += 1
            case " ":
                number = new
                old += 1
                new += 1
            default:
                rows += Self.wrapped(index: index, text: line, column: 0, width: width, style: .muted)
                continue
            }
            let gutter = String(repeating: " ", count: max(inset - 1, 0)) + Self.padded(number) + "  "
            let gutterWidth = gutter.count
            // As Rust draws the patch: changed lines keep their colour on a tint, and context lines are dim on the code background.
            let (foreground, background): (ScreenLine.Style.Foreground, ScreenLine.Style.Background) =
                switch marker {
                case "+": (.success, .added)
                case "-": (.error, .removed)
                default: (.dim, .code)
                }
            let text = ScreenLine.Style(foreground, on: background)
            let gutterStyle = ScreenLine.Style(.muted, on: background)
            let pieces = Self.chunks(String(line.dropFirst()), width: max(width - gutterWidth - 3, 1))
            var offset = 0
            for (position, piece) in pieces.enumerated() {
                let head = position == 0
                    ? [
                        Segment(column: 0, text: gutter, style: gutterStyle),
                        Segment(column: gutterWidth, text: "\(marker)  ", style: text),
                    ]
                    : [Segment(column: 0, text: String(repeating: " ", count: gutterWidth), style: gutterStyle)]
                rows.append(
                    PatchRow(position: PatchPosition(line: index, offset: offset),
                             segments: head + [Segment(column: gutterWidth + 3, text: piece, style: text)]))
                offset += piece.count
            }
        }
        return RenderedPatch(width: width, rows: rows, additions: additions, deletions: deletions)
    }

    /// The rows of one patch text at `column`, one row for each piece `chunks` cuts it into.
    private static func wrapped(index: Int, text: String, column: Int, width: Int, style: ScreenLine.Style) -> [PatchRow] {
        var offset = 0
        return chunks(text, width: max(width - column, 1)).map { piece in
            let position = PatchPosition(line: index, offset: offset)
            offset += piece.count
            return PatchRow(position: position, segments: [Segment(column: column, text: piece, style: style)])
        }
    }

    /// `text` cut into pieces no wider than `width` columns. A cut falls after the last space in the piece when that space is in
    /// the piece's second half, and between characters otherwise (Korean and identifiers have few spaces). A single character
    /// wider than `width` still gets a piece of its own, so the cut always makes progress.
    static func chunks(_ text: String, width: Int) -> [String] {
        guard width > 0, ScreenText.columns(of: text) > width else { return [text] }
        var pieces: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            var cut = rest.startIndex
            var columns = 0
            while cut < rest.endIndex {
                let next = ScreenText.columns(of: String(rest[cut]))
                guard columns + next <= width else { break }
                columns += next
                cut = rest.index(after: cut)
            }
            if cut < rest.endIndex, let space = rest[..<cut].lastIndex(of: " "), space > rest.startIndex,
                ScreenText.columns(of: String(rest[..<space])) * 2 >= width
            {
                cut = rest.index(after: space)
            }
            if cut == rest.startIndex { cut = rest.index(after: cut) }
            pieces.append(String(rest[..<cut]))
            rest = rest[cut...]
        }
        return pieces
    }

    private func drawPatch(
        into canvas: inout ScreenCanvas, x: Int, width: Int, top: Int, rows: ArraySlice<PatchRow>
    ) {
        if let error {
            canvas.write(error, row: top, column: x, style: .plain, maxWidth: width)
        } else if paths.isEmpty && isReadingList {
            canvas.write(" Reading changes…", row: top, column: x, style: .muted, maxWidth: width)
        } else if paths.isEmpty {
            canvas.write(" Working tree clean — no changes to review.", row: top, column: x, style: .muted, maxWidth: width)
        } else if lines.isEmpty && isReadingPatch {
            canvas.write(" Reading diff…", row: top, column: x, style: .muted, maxWidth: width)
        } else if lines.isEmpty {
            canvas.write(" No content changes for this file.", row: top, column: x, style: .muted, maxWidth: width)
        } else {
            for (offset, row) in rows.enumerated() {
                for segment in row.segments {
                    canvas.write(
                        segment.text, row: top + offset, column: x + segment.column, style: segment.style,
                        maxWidth: max(width - segment.column, 0))
                }
            }
        }
    }

    /// The text after the second `@@` of a hunk header, which names the function the hunk is in.
    private static func context(of line: String) -> String {
        let parts = line.components(separatedBy: "@@")
        return parts.count > 2 ? parts[2].trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    /// The first line number of a hunk range such as `-1,2`, or 0 when it cannot be read.
    private static func start(_ range: Substring?, sign: Character) -> Int {
        guard let range else { return 0 }
        let digits = range.drop(while: { $0 == sign })
        return Int(digits.split(separator: ",", omittingEmptySubsequences: false).first ?? "") ?? 0
    }

    /// The number right-aligned in three columns, as the patch gutter shows it.
    private static func padded(_ number: Int) -> String {
        let text = String(number)
        return String(repeating: " ", count: max(3 - text.count, 0)) + text
    }

    // MARK: - Rail

    /// The rail lists the files in its upper rows. The file count and the complete +N -M totals are drawn below the list
    /// by canvas(), on a single row that the composer does not touch, so they stay complete and visible at every width,
    /// including below 60 columns where the rail closes.
    private func drawRail(into canvas: inout ScreenCanvas, width: Int, body: Int) {
        guard width > 0 else { return }
        let rows = railRows()
        let available = max(body - 4, 0)
        let selectedRow = rows.firstIndex(where: { $0.index == selected }) ?? 0
        let start = max(selectedRow - max(available - 1, 0), 0)
        for (offset, row) in rows.dropFirst(start).prefix(available).enumerated() {
            let style: ScreenLine.Style = row.index == selected ? .selected : (row.index == nil ? .muted : .plain)
            let prefix = row.prefix
            let name = SessionsDialog.truncateMiddle(row.name, max(width - ScreenText.columns(of: prefix), 0))
            canvas.write(prefix + name, row: 2 + offset, column: 0, style: style, maxWidth: width)
        }
    }


    /// The rail rows: a directory row for each folder that changes from the row above, a row for each file, and a blank row
    /// between the top-level folders.
    private func railRows() -> [RailRow] {
        var rows: [RailRow] = []
        var previous: [String] = []
        for (index, path) in paths.enumerated() {
            let parts = path.split(separator: "/").map(String.init)
            let folders = Array(parts.dropLast())
            var directory: [String] = []
            for (depth, folder) in folders.enumerated() {
                directory.append(folder)
                let shared = previous.count >= directory.count && Array(previous.prefix(directory.count)) == directory
                if !shared {
                    if !rows.isEmpty && depth == 0 { rows.append(RailRow(prefix: "", name: "", index: nil)) }
                    let prefix = " " + String(repeating: "  ", count: depth) + Self.expandedChevron
                        + " " + Self.closedFolder + " "
                    rows.append(RailRow(prefix: prefix, name: folder, index: nil))
                }
            }
            let name = parts.last ?? path
            let prefix = " " + String(repeating: "  ", count: folders.count + 1) + Self.fileIcon(name) + " "
            rows.append(RailRow(prefix: prefix, name: name, index: index))
            previous = folders
        }
        return rows
    }

    /// The rail's folder rows show an expanded chevron and a closed folder, as the Rust rail does.
    private static let expandedChevron = "\u{f078}"
    private static let closedFolder = "\u{f07b}"

    /// The Nerd Font glyph for a file, by its extension. The table is the Rust `icons::file` table.
    static func fileIcon(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "\u{f15b}" }
        switch name[name.index(after: dot)...].lowercased() {
        case "rs": return "\u{e7a8}"
        case "py": return "\u{e73c}"
        case "js", "jsx": return "\u{e74e}"
        case "ts", "tsx": return "\u{e628}"
        case "c", "h", "cpp": return "\u{e61e}"
        case "go", "swift", "java", "rb", "sh": return "\u{f121}"
        case "md", "txt", "rst": return "\u{e73e}"
        case "json", "toml", "yaml", "yml", "ini", "cfg": return "\u{e615}"
        case "png", "jpg", "jpeg", "gif", "svg", "webp": return "\u{f1c5}"
        case "lock": return "\u{f023}"
        default: return "\u{f15b}"
        }
    }

    // MARK: - Chrome

    /// The file's name, and under it the full path from the repository root when the file is in a folder. A long name keeps its
    /// start and its end, so the extension and the part that tells paired files apart both stay on screen.
    private func drawHeading(into canvas: inout ScreenCanvas, x: Int, width: Int, inset: Int) {
        let controls = width >= 44 ? 27 : 0
        let headingWidth = max(width - inset, 0)
        canvas.write(
            SessionsDialog.truncateMiddle(title, max(headingWidth - controls, 0)), row: 2, column: x + inset, style: .bold,
            maxWidth: max(headingWidth - controls, 0))
        if let path = selectedPath, path.contains("/") {
            canvas.write(
                SessionsDialog.truncateMiddle(path, headingWidth), row: 3, column: x + inset, style: .muted,
                maxWidth: headingWidth)
        }
        guard controls > 0 else { return }
        let start = x + width - controls - 1
        canvas.write(" full file ", row: 2, column: start, style: full ? .selected : .muted, maxWidth: 11)
        canvas.write(" changes only ", row: 2, column: start + 13, style: full ? .muted : .selected, maxWidth: 14)
    }

    /// The inspector beside the patch: the file, its status and counts, its position in the list, the base and branch, the
    /// hunk contexts, and the keys. The text is cut at the inspector's inner width, as the Rust paragraph is.
    private func drawInspector(
        into canvas: inout ScreenCanvas, x: Int, width: Int, height: Int, additions: Int, deletions: Int
    ) {
        let innerX = x + 2
        let innerWidth = max(width - 3, 0)
        var contexts: [String] = []
        for line in lines where line.hasPrefix("@@") {
            let context = Self.context(of: line)
            if !context.isEmpty && !contexts.contains(context) { contexts.append(context) }
        }
        let statusText = status.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows: [(text: String, style: ScreenLine.Style)] = [
            (SessionsDialog.truncateMiddle(title, innerWidth), .bold),
            ("", .plain),
            (lines.isEmpty && (isReadingPatch || isReadingList) ? "" : "\(statusText)  +\(additions)  -\(deletions)", .plain),
            ("", .plain),
            ("", .plain),
            (paths.isEmpty && isReadingList ? "" : "\(paths.isEmpty ? 0 : selected + 1) / \(paths.count)", .plain),
            ("", .plain),
            (base, .muted),
            ("", .plain),
            ("", .plain),
        ]
        rows += contexts.prefix(6).map { (text: $0, style: .plain) }
        rows += [
            ("", .plain),
            ("", .plain),
            (branch, .muted),
            ("", .plain),
            // One key or action to a row: the inspector's text is about 14 columns wide at 100, so a longer hint is cut.
            ("f context", .muted),
            ("n/p hunk", .muted),
            ("←/→ file", .muted),
            ("Enter open", .muted),
        ]
        for (offset, row) in rows.prefix(max(height - 1, 0)).enumerated() {
            canvas.write(row.text, row: 2 + offset, column: innerX, style: row.style, maxWidth: innerWidth)
        }
    }

    /// The composer rows: the marker, the shared draft, and the arrow at the right edge. The draft starts where the Rust
    /// composer starts it, three columns after the marker.
    private func drawComposer(
        into canvas: inout ScreenCanvas, x: Int, width: Int, row: Int, inset: Int, draft: String
    ) {
        let textX = max(min(x + inset + 2, x + width / 3), x + 5)
        let innerRow = row + 1
        let right = x + width
        canvas.write("+", row: innerRow, column: textX - 3, style: .plain)
        canvas.write(draft, row: innerRow, column: textX, style: .plain, maxWidth: max(right - (textX + 7), 0))
        canvas.write("→", row: innerRow, column: right - 5, style: .plain)
    }
}
