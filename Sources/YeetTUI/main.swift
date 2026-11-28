import CYeetTUI
import Foundation
import YeetCore
import YeetService
import YeetTUIScreens

// The Home screen is the workspace overview. In its rail, `n` or `+` starts a new session in the composer, `i` or Tab
// writes, Enter or Right opens the highlighted session or changed file, and `q` quits. A diff tab shows a changed file's patch: the arrows move between files and the lines, `f` toggles the whole file, `r` reads git again, and Esc returns to Home. In the composer, Enter sends the draft as a new
// session, and Esc returns to the rail. In a session, the arrows and PageUp/PageDown scroll the transcript, `i` or Tab
// writes a follow-up, Enter sends it into the session, and Esc returns to Home from the transcript. A sent prompt streams
// its reply into the transcript. Ctrl-C stops a reply that is streaming and quits otherwise, and a resize redraws. The
// sessions are listed before the terminal starts, so a failure shows in the rail.
let workspace = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
let configDirectory = ConfigStore().directory
let store = SessionStore(configDirectory: configDirectory)
let runner = SessionRunner(harness: Harness(settingsDirectory: configDirectory), store: store, workspace: workspace)
let mailbox = RunMailbox()
// The harness creates the workspace's project settings when it starts, as the Rust service does, so the Home lists it the same way.
if let projectSettings = try? ProjectSettingsStore(workspaceRoot: workspace) {
    try? projectSettings.ensure()
}
var sessions: [SessionSummary] = []
var loadError: String?
do {
    sessions = try await store.list(workspace: workspace)
} catch {
    loadError = String(describing: error)
}

let started = yeet_tui_start()
guard started == 0 else {
    print(started == 2 ? "yeet-tui: run it in a terminal" : "yeet-tui: the terminal could not be started")
    exit(1)
}

/// The colour pairs the screens draw with, from the Rust `yeet` dark palette, which the Rust TUI uses when the configured
/// theme is not a built-in one with a file. Every foreground and background the screens use has a pair of its own, numbered
/// from 1, since a pair fixes both colours. Pair 0 is the terminal's own colours.
func colorPair(_ foreground: ScreenLine.Style.Foreground, _ background: ScreenLine.Style.Background) -> Int32 {
    let foregrounds = ScreenLine.Style.Foreground.allCases
    let backgrounds = ScreenLine.Style.Background.allCases
    let fg = foregrounds.firstIndex(of: foreground) ?? 0
    let bg = backgrounds.firstIndex(of: background) ?? 0
    return Int32(1 + fg * backgrounds.count + bg)
}

func channels(_ foreground: ScreenLine.Style.Foreground) -> (Int32, Int32, Int32) {
    switch foreground {
    case .text: return (242, 242, 242)
    case .muted: return (134, 134, 134)
    case .dim: return (188, 188, 188)
    case .accent: return (82, 156, 255)
    case .accentHot: return (122, 182, 255)
    case .border: return (54, 54, 54)
    case .borderDim: return (34, 34, 34)
    case .warning: return (250, 196, 82)
    case .success: return (108, 210, 140)
    case .error: return (255, 102, 102)
    case .user: return (220, 220, 220)
    }
}

func channels(_ background: ScreenLine.Style.Background) -> (Int32, Int32, Int32) {
    switch background {
    case .background: return (16, 16, 16)
    case .surface: return (24, 24, 24)
    case .raised: return (34, 34, 34)
    case .code: return (12, 12, 12)
    case .selected: return (44, 44, 44)
    case .added: return (21, 31, 24)
    case .removed: return (36, 21, 21)
    case .user: return (30, 30, 30)
    }
}

/// Whether the terminal takes colour. Without it every style draws plain, bold, or reverse for a highlighted row.
let colorsOn = yeet_tui_start_colors() == 1
if colorsOn {
    for foreground in ScreenLine.Style.Foreground.allCases {
        for background in ScreenLine.Style.Background.allCases {
            let fg = channels(foreground)
            let bg = channels(background)
            yeet_tui_define_pair(colorPair(foreground, background), fg.0, fg.1, fg.2, bg.0, bg.1, bg.2)
        }
    }
    yeet_tui_set_background(colorPair(.text, .background))
}

/// The run in flight: the session it writes to, and the reply streamed so far.
struct LiveRun {
    let sessionID: String
    var text: String
}

/// The key for a value from `yeet_tui_read_key`, or nil for a key the screens do not read.
/// The keys the modal dialogs read: Ctrl-u clears a form or a search, and Ctrl-d pages down, as the Rust dialogs read them.
func modalKey(_ code: Int32) -> HomeKey? {
    switch code {
    case 21: return .clearLine
    case 4: return .pageDown
    default: return homeKey(code)
    }
}

func homeKey(_ code: Int32) -> HomeKey? {
    switch code {
    case yeet_tui_named_key(YEET_TUI_KEY_UP): return .up
    case yeet_tui_named_key(YEET_TUI_KEY_DOWN): return .down
    case yeet_tui_named_key(YEET_TUI_KEY_LEFT): return .left
    case yeet_tui_named_key(YEET_TUI_KEY_RIGHT): return .right
    case yeet_tui_named_key(YEET_TUI_KEY_PAGE_UP): return .pageUp
    case yeet_tui_named_key(YEET_TUI_KEY_PAGE_DOWN): return .pageDown
    case yeet_tui_named_key(YEET_TUI_KEY_HOME): return .home
    case yeet_tui_named_key(YEET_TUI_KEY_END): return .end
    case yeet_tui_named_key(YEET_TUI_KEY_BACKSPACE), 8, 127: return .backspace
    case 9: return .tab
    case 10, 13: return .enter
    case 27: return .escape
    case 14: return .newConversation // Ctrl-N
    case 32...126: return .character(Character(Unicode.Scalar(UInt8(code))))
    default:
        // Text outside ASCII arrives as its code point. Keys with no character sit above the code-point range.
        guard code >= 160, code < YEET_TUI_KEY_CODE_BASE, let scalar = Unicode.Scalar(UInt32(code)) else { return nil }
        return .character(Character(scalar))
    }
}

/// A workbench tab key, read before the view takes the key, as the Rust workbench reads it first.
enum TabKey {
    case cycle(backwards: Bool)
    case move(by: Int)
    case close
}

/// The tab key for a value from `yeet_tui_read_key`: `≥` and `≤` cycle the tabs, `˘` and `¯` move the diff tab, and Ctrl+W
/// closes the shown tab. The Rust app's Alt bindings cannot be told apart from Esc in a terminal, so they are not read.
func tabKey(_ code: Int32) -> TabKey? {
    switch code {
    case 0x2265: return .cycle(backwards: false) // ≥
    case 0x2264: return .cycle(backwards: true) // ≤
    case 0x02D8: return .move(by: 1) // ˘
    case 0x00AF: return .move(by: -1) // ¯
    case 23: return .close // Ctrl-W
    default: return nil
    }
}

/// The sessions the sidebar lists beside session `id`: the others, most recently updated first, up to four.
@MainActor func sidebarEntries(excluding id: String) -> [SidebarSession] {
    sessions.filter { $0.id != id }.prefix(4).map { SidebarSession(title: $0.title, updatedAt: $0.updatedAt) }
}

/// The transcript of session `id`, with `streaming` drawn after it while its run is live. A session that cannot be read
/// shows its load error in place of the transcript.
@MainActor func openSession(_ id: String, title: String, model: String, store: SessionStore, streaming: String?,
                 storedMessageCount: Int, updatedAt: SessionTimestamp?, sidebar: [SidebarSession]) async -> SessionScreen {
    do {
        let stored = try await store.load(id)
        if !stored.model.isEmpty { home.activeModel = stored.model }
        // A session outside this workspace's list is named by its first prompt in the tab row and the header, as the Rust
        // conversation title names it. A listed session keeps its title.
        let listed = sessions.contains { $0.id == id }
        let shown = listed ? stored.title : (firstUserPrompt(stored.conversation) ?? stored.title)
        home.unlistedSessionTitle = listed ? nil : shown
        return SessionScreen(
            sessionID: id, title: shown, model: stored.model,
            items: TranscriptItem.items(from: stored.conversation),
            turnPhase: TranscriptItem.turnPhase(from: stored.conversation), streamingText: streaming,
            storedMessageCount: storedMessageCount, updatedAt: updatedAt, sidebar: sidebar)
    } catch {
        return SessionScreen(
            sessionID: id, title: title, model: model, entries: [], loadError: String(describing: error),
            streamingText: streaming, storedMessageCount: storedMessageCount, updatedAt: updatedAt, sidebar: sidebar)
    }
}

/// The workspace paths the store knows, the current workspace first: the ones the move form's Tab cycles through.
func knownWorkspacePaths() async -> [String] {
    guard let catalog = try? await store.listWorkspaceCatalog(current: workspace) else { return [] }
    return catalog.workspaces.map(\.path)
}

/// Renames, moves or deletes a session through the store, as the Rust Harness does for the session manager. Returns the
/// failure to show on Home, or nil when the change was made. A deleted session is kept as a verified archive first.
func applySessionChange(_ outcome: SessionManagerDialog.Outcome) async -> String? {
    do {
        switch outcome {
        case .rename(let id, let title):
            try await store.rename(id, title: title)
        case .move(let id, let path):
            try await store.moveToWorkspace(id, to: URL(fileURLWithPath: path))
        case .delete(let id):
            _ = try await store.exportSession(id, deleteSource: true)
        case .keep, .close:
            break
        }
        return nil
    } catch {
        return String(describing: error)
    }
}

/// The sessions of every workspace the store knows, the current workspace first, as the Rust `/sessions` picker lists them.
func sessionPickerItems() async -> [SessionsDialog.Item] {
    guard let catalog = try? await store.listWorkspaceCatalog(current: workspace) else { return [] }
    let owners = Dictionary(uniqueKeysWithValues: catalog.workspaces.map { ($0.id, $0) })
    return catalog.sessionGroups.flatMap { group -> [SessionsDialog.Item] in
        let owner = owners[group.workspaceId]
        return group.sessions.map { summary in
            SessionsDialog.Item(
                id: summary.id, title: summary.title, model: summary.model, updatedAt: summary.updatedAt,
                messageCount: summary.messageCount, workspaceName: owner?.displayName ?? "",
                workspaceCurrent: owner?.isCurrent ?? false)
        }
    }
}

/// The text of the first user entry in a conversation, or nil when there is none.
func firstUserPrompt(_ conversation: [JSONValue]) -> String? {
    for entry in conversation {
        guard case .string("user")? = entry["kind"]?["type"],
              case .string(let content)? = entry["kind"]?["content"]
        else { continue }
        return content
    }
    return nil
}

/// Cancels a live run and waits up to two seconds for it to save its partial reply, so quitting keeps what streamed.
func stopLiveRun(_ runner: SessionRunner) async {
    guard runner.isBusy else { return }
    runner.cancel()
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while runner.isBusy, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(50))
    }
}

/// Writes every span of a canvas to the terminal, row by row.
func paint(_ canvas: ScreenCanvas, rows: Int) {
    for row in 0..<rows {
        for span in canvas.spans(row: row) {
            yeet_tui_put(Int32(row), Int32(span.column), span.text, terminalStyle(span.style))
        }
    }
}

/// Draws the open transcript when there is one, the active diff when its tab is shown, and the Home overview otherwise.
func draw(home: HomeScreen, session: SessionScreen?, diffs: [DiffScreen], activeDiff: Int?, welcome: Bool,
          files: FilesScreen?, filesShown: Bool, picker: SessionsDialog?, manager: SessionManagerDialog?) {
    let rows = Int(yeet_tui_rows())
    let cols = Int(yeet_tui_cols())
    yeet_tui_clear()
    var caret: Caret?
    // The Files tab is in the tab row once `/files` opens it, so every view draws the row with it.
    let hasFiles = files != nil
    if let session {
        // The session fills the terminal under the same tab row as Home: the transcript, the model chip, the composer, the status.
        paint(session.canvas(width: cols, height: rows, location: home.location, diffTitles: diffs.map(\.title),
                             hasFiles: hasFiles), rows: rows)
        caret = session.caret(width: cols, height: rows)
    } else if let index = activeDiff, diffs.indices.contains(index) {
        // A diff fills the terminal under the same tab row as Home.
        let tabs = WorkbenchChrome.tabs(
            sessionTitle: home.sessionTabStrip, diffTitles: diffs.map(\.title), active: .diff(index), hasFiles: hasFiles)
        paint(diffs[index].canvas(width: cols, height: rows, now: Date(), tabs: tabs), rows: rows)
    } else if filesShown, let files {
        // The Files browser fills the terminal under the same tab row as Home.
        let tabs = WorkbenchChrome.tabs(
            sessionTitle: home.sessionTabStrip, diffTitles: diffs.map(\.title), active: .files, hasFiles: true)
        paint(files.canvas(width: cols, height: rows, now: Date(), tabs: tabs, location: home.location), rows: rows)
    } else if welcome {
        // The session tab with no conversation yet shows the wordmark over the composer.
        paint(home.welcomeCanvas(width: cols, height: rows, diffTitles: diffs.map(\.title), hasFiles: hasFiles), rows: rows)
        caret = home.welcomeCaret(width: cols, height: rows)
    } else {
        // Home fills the terminal, as the Rust Home does: the canvas holds the tabs, the panes, the composer and the status.
        // The Sessions picker, when open, is drawn over it and takes the cursor away.
        var canvas = home.canvas(width: cols, height: rows, diffTitles: diffs.map(\.title), hasFiles: hasFiles)
        picker?.draw(into: &canvas, now: Date())
        manager?.draw(into: &canvas)
        paint(canvas, rows: rows)
        caret = picker == nil ? home.caret(width: cols, height: rows) : nil
    }
    if let caret {
        yeet_tui_show_cursor(Int32(caret.row), Int32(caret.column))
    } else {
        yeet_tui_hide_cursor()
    }
    yeet_tui_refresh()
}

/// The terminal attribute for a screen style: its colour pair, and its bold or reverse bits. With colour, a highlighted row is
/// the highlight's background, and without it the row is drawn in reverse video.
func terminalStyle(_ style: ScreenLine.Style) -> Int32 {
    var bits: Int32 = YEET_TUI_STYLE_PLAIN
    if style.isBold {
        bits |= YEET_TUI_STYLE_BOLD
    }
    guard colorsOn else {
        if style.isHighlighted {
            bits |= YEET_TUI_STYLE_REVERSE
        }
        return bits
    }
    return (colorPair(style.foreground, style.background ?? .background) << YEET_TUI_STYLE_PAIR_SHIFT) | bits
}

// The Home shows the directory as the shell reports it, as the Rust Home does, while the store keys sessions by the resolved path.
let homeWorkspace = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
var home = HomeScreen(
    workspace: homeWorkspace, sessions: sessions, loadError: loadError,
    git: GitSnapshot.load(workspace: homeWorkspace))
// The composer names the configured model and reasoning level, as the Rust service's startup reads them from config.json.
if let config = try? ConfigStore() {
    home.activeModel = (try? config.model()) ?? ""
    home.activeReasoning = (try? config.reasoningLevel()) ?? ""
}
var session: SessionScreen?
var live: LiveRun?
/// The diff tabs in the order the tab row shows them, and the one shown in place of Home, when there is one.
var diffs: [DiffScreen] = []
var activeDiff: Int?
/// The session tab is shown with no conversation yet, so the composer and the wordmark are drawn in its place.
var welcomeTab = false
/// The session or diff last recorded as visited, so a view is recorded once per visit rather than once per key.
var observed: RecentView.Target?
/// Whether a session has been shown in this run. Rust has no current session until the first one opens, so that first
/// open records "Current session" before the session itself.
var sessionShown = false
/// The whole second of the last idle redraw, so the screen redraws once a second while nothing else changes.
var lastTickSecond = 0
/// The Files tab, opened by `/files` on the Home composer, and whether it is the view on screen.
var files: FilesScreen?
var filesShown = false
/// The Sessions picker, opened by `/sessions` on the Home composer. While it is open it takes every key.
var picker: SessionsDialog?
/// The session manager that `e` opens over the picker. While it is open it takes the keys the picker would.
var manager: SessionManagerDialog?
draw(home: home, session: session, diffs: diffs, activeDiff: activeDiff, welcome: welcomeTab, files: files,
     filesShown: filesShown, picker: picker, manager: manager)
/// Paints Home, or the open tab, with the picker and the manager over it. The loop calls it after each key.
@MainActor func redrawHome() {
    home.runningSessionIDs = live.map { [$0.sessionID] } ?? []
    draw(home: home, session: session, diffs: diffs, activeDiff: activeDiff, welcome: welcomeTab,
         files: files, filesShown: filesShown, picker: picker, manager: manager)
}

loop: while true {
    var dirty = false
    // Run updates are applied between keys, so the key loop is the only place that redraws.
    for update in mailbox.drain() {
        dirty = true
        switch update {
        case .text(let chunk):
            live?.text += chunk
            if let run = live, session?.sessionID == run.sessionID {
                session?.setStreaming(run.text)
            }
        case .discardText:
            live?.text = ""
            if session?.sessionID == live?.sessionID {
                session?.setStreaming(nil)
            }
        case .settled(let outcome):
            live = nil
            if let refreshed = try? await store.list(workspace: workspace) {
                home.replaceSessions(refreshed)
            }
            // A finished run may have edited files, so the Home's changed files are read again.
            home.replaceGit(GitSnapshot.load(workspace: homeWorkspace))
            if session?.sessionID == outcome.sessionID {
                if let stored = try? await store.load(outcome.sessionID) {
                    session?.setTranscript(items: TranscriptItem.items(from: stored.conversation),
                                           turnPhase: TranscriptItem.turnPhase(from: stored.conversation))
                }
                session?.setStreaming(nil)
            }
            if case .failed(let message) = outcome.status, session?.sessionID != outcome.sessionID {
                home.notice = "Run failed: \(message)"
            }
        }
    }

    // A read with no key in time returns -1, so the loop comes back here to pick up run updates.
    let code = yeet_tui_read_key(50)
    switch code {
    case -1:
        // Rust redraws every tick, so the ages in the activity list count up while the screen is idle.
        let second = Int(Date().timeIntervalSince1970)
        if second != lastTickSecond {
            lastTickSecond = second
            redrawHome()
        }
    case 3: // Ctrl-C stops a live reply, and quits when nothing is running.
        if runner.isBusy {
            runner.cancel()
        } else {
            break loop
        }
    case yeet_tui_named_key(YEET_TUI_KEY_RESIZE):
        dirty = true
    default:
        // The Sessions picker takes the keys while it is open, so the tab keys wait for it to close.
        if var open = manager {
            guard let key = modalKey(code) else { redrawHome(); continue loop }
            dirty = true
            let outcome = open.handle(key, currentSessionID: home.sessionTabID)
            manager = open
            switch outcome {
            case .keep:
                break
            case .close:
                manager = nil
            case .rename, .move, .delete:
                manager = nil
                home.notice = await applySessionChange(outcome)
                // The list, the Home tab and the picker show the change, as Rust requests the sessions again.
                sessions = (try? await store.list(workspace: workspace)) ?? sessions
                home.replaceSessions(sessions)
                picker?.reload(await sessionPickerItems())
                if case .rename(let id, let title) = outcome, session != nil, home.sessionTabID == id {
                    session = await openSession(
                        id, title: title, model: "", store: store,
                        streaming: live?.sessionID == id ? live?.text : nil,
                        storedMessageCount: sessions.first { $0.id == id }?.messageCount ?? 0,
                        updatedAt: sessions.first { $0.id == id }?.updatedAt, sidebar: sidebarEntries(excluding: id))
                }
            }
            redrawHome()
            continue loop
        } else if var dialog = picker {
            guard let key = modalKey(code) else { redrawHome(); continue loop }
            dirty = true
            let outcome = dialog.handle(key)
            picker = dialog
            switch outcome {
            case .keep:
                break
            case .close:
                picker = nil
            case .newSession:
                picker = nil
                home.sessionTabID = nil
                welcomeTab = true
            case .manage(let id):
                if let item = dialog.items.first(where: { $0.id == id }) {
                    manager = SessionManagerDialog(
                        id: id, title: SessionsDialog.displayTitle(item.title), workspaces: await knownWorkspacePaths())
                }
            case .open(let id):
                picker = nil
                let item = dialog.items.first { $0.id == id }
                session = await openSession(
                    id, title: item?.title ?? "", model: item?.model ?? "", store: store,
                    streaming: live?.sessionID == id ? live?.text : nil,
                    storedMessageCount: item?.messageCount ?? 0, updatedAt: item?.updatedAt,
                    sidebar: sidebarEntries(excluding: id))
                welcomeTab = false
                home.sessionTabID = id
            }
            redrawHome()
            continue loop
        }
        // Tab keys act before the view takes the key. Ctrl-W stays a word delete while the Home composer holds a draft.
        let composerEditing = session == nil && activeDiff == nil && home.focus == .composer && !home.draft.isEmpty
        if let tab = tabKey(code), !(code == 23 && composerEditing) {
            dirty = true
            // The tab shown now, with the session tab always in the strip as the Home tab row shows it.
            let place: TabPlace = if session != nil || welcomeTab {
                .session
            } else if let index = activeDiff {
                .diff(index)
            } else if filesShown {
                .files
            } else {
                .home
            }
            var next = place
            switch tab {
            case .cycle(let backwards):
                next = TabOrder.cycled(
                    from: place, hasSession: true, diffCount: diffs.count, backwards: backwards, hasFiles: files != nil)
            case .move(let delta):
                if case .diff(let index) = place {
                    let to = TabOrder.moved(diff: index, by: delta, diffCount: diffs.count)
                    let moving = diffs.remove(at: index)
                    diffs.insert(moving, at: to)
                    next = .diff(to)
                }
            case .close:
                // Ctrl-W on the session tab returns to Home, as Rust does; the session tab itself stays in the strip.
                if case .session = place {
                    next = .home
                    home.sessionTabClosed = true
                } else {
                    next = TabOrder.focusAfterClosing(place, hasSession: true, diffCount: diffs.count, hasFiles: files != nil)
                    if case .diff(let index) = place {
                        diffs.remove(at: index)
                    }
                    if case .files = place {
                        files = nil
                    }
                }
            }
            switch next {
            case .home:
                session = nil
                activeDiff = nil
                welcomeTab = false
                filesShown = false
            case .files:
                session = nil
                activeDiff = nil
                welcomeTab = false
                filesShown = files != nil
            case .session:
                activeDiff = nil
                filesShown = false
                if let id = home.sessionTabID {
                    welcomeTab = false
                    if session == nil {
                        session = await openSession(
                            id, title: home.sessionTabTitle, model: "", store: store,
                            streaming: live?.sessionID == id ? live?.text : nil,
                            storedMessageCount: sessions.first { $0.id == id }?.messageCount ?? 0,
                            updatedAt: sessions.first { $0.id == id }?.updatedAt,
                            sidebar: sidebarEntries(excluding: id))
                    }
                } else {
                    session = nil
                    welcomeTab = true
                }
            case .diff(let index):
                session = nil
                activeDiff = index
                welcomeTab = false
                filesShown = false
            }
            break
        }
        guard let key = homeKey(code) else { break }
        dirty = true
        if var current = session {
            let action = current.handle(key, width: Int(yeet_tui_cols()), height: Int(yeet_tui_rows()))
            if action == .quit {
                await stopLiveRun(runner)
                break loop
            }
            if action == .back {
                session = nil
            } else {
                if let prompt = current.takeSubmitRequest() {
                    let sink = mailbox
                    do {
                        let id = try await runner.start(prompt, in: current.sessionID) { sink.post($0) }
                        live = LiveRun(sessionID: id, text: "")
                        current.clearDraft()
                        current.notice = nil
                        if let stored = try? await store.load(id) {
                            current.setTranscript(items: TranscriptItem.items(from: stored.conversation),
                                                  turnPhase: TranscriptItem.turnPhase(from: stored.conversation))
                        }
                        current.setStreaming("")
                    } catch {
                        current.notice = String(describing: error)
                    }
                }
                session = current
            }
        } else if let index = activeDiff {
            if diffs[index].handle(key) {
                activeDiff = nil
            }
        } else if filesShown {
            // Esc returns to Home from the Files browser, as it does from a diff; the other keys move through the folders.
            if key == .escape {
                filesShown = false
            } else {
                files?.handle(key)
            }
        } else {
            if home.handle(key) {
                await stopLiveRun(runner)
                break loop
            }
            // `r` in the rail reads the git state again.
            if home.takeRefreshRequest() {
                home.replaceGit(GitSnapshot.load(workspace: homeWorkspace))
            }
            // `n` on the rail starts a new conversation: the welcome shows under a new session tab, as Rust does.
            if home.takeNewSessionRequest() {
                home.sessionTabID = nil
                welcomeTab = true
            }
            if let prompt = home.takeSubmitRequest() {
                if prompt == "/sessions" {
                    // `/sessions` opens the Sessions picker over Home rather than starting a session.
                    home.clearDraft()
                    home.notice = nil
                    picker = SessionsDialog(items: await sessionPickerItems(), currentSessionID: home.sessionTabID)
                } else if prompt == "/files" {
                    // `/files` opens the Files browser in a tab rather than starting a session.
                    home.clearDraft()
                    home.notice = nil
                    files = FilesScreen(workspace: homeWorkspace.path, git: GitSnapshot.load(workspace: homeWorkspace))
                    filesShown = true
                    welcomeTab = false
                } else {
                    let sink = mailbox
                    do {
                        let id = try await runner.start(prompt) { sink.post($0) }
                        live = LiveRun(sessionID: id, text: "")
                        home.clearDraft()
                        home.notice = nil
                        session = await openSession(id, title: prompt, model: "", store: store, streaming: "",
                                                    storedMessageCount: sessions.first { $0.id == id }?.messageCount ?? 0,
                                                    updatedAt: sessions.first { $0.id == id }?.updatedAt,
                                sidebar: sidebarEntries(excluding: id))
                        welcomeTab = false
                        home.sessionTabID = id
                        if let refreshed = try? await store.list(workspace: workspace) {
                            home.replaceSessions(refreshed)
                        }
                    } catch {
                        home.notice = String(describing: error)
                    }
                }
            }
            if let request = home.takeOpenRequest() {
                welcomeTab = false
                let streaming: String? = live?.sessionID == request.id ? live?.text : nil
                session = await openSession(
                    request.id, title: request.title, model: request.model, store: store, streaming: streaming,
                    storedMessageCount: sessions.first { $0.id == request.id }?.messageCount ?? 0,
                    updatedAt: sessions.first { $0.id == request.id }?.updatedAt,
                            sidebar: sidebarEntries(excluding: request.id))
                home.sessionTabID = request.id
            }
            if let path = home.takeDiffRequest() {
                welcomeTab = false
                diffs.append(DiffScreen.open(workspace: homeWorkspace, selecting: path))
                activeDiff = diffs.count - 1
            }
        }
    }
    // The view on screen is recorded in Recent views when it changes, as the Rust workbench does. Home clears it, so
    // reopening the same diff records a fresh visit.
    let shown: RecentView.Target? = if let session {
        .session(session.sessionID)
    } else if let index = activeDiff, let path = diffs[index].selectedPath {
        .diff(path)
    } else {
        nil
    }
    if shown != observed {
        if let shown {
            if case .session = shown, !sessionShown {
                home.visit(.currentSession, at: Date())
            }
            home.visit(shown, at: Date())
        }
        if case .session = shown { sessionShown = true }
        observed = shown
        dirty = true
    }
    if dirty {
        redrawHome()
    }
}
yeet_tui_stop()
