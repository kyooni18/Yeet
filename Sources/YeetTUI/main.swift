import CYeetTUI
import Foundation
import GenericAI
import YeetCore
import YeetGateway
#if YEET_REMOTE
import YeetRemote
#endif
import YeetService
import TesseraTerminal
import YeetTUIScreens

// `yeet` with no arguments runs the TUI. `yeet remote` serves Yeet Remote over HTTP, `yeet gateway` the gateway over stdio
// for the native app, and any other argument runs a CLI subcommand.
BrokenPipe.ignore()
if let command = CommandLine.arguments.dropFirst().first {
    let rest = Array(CommandLine.arguments.dropFirst(2))
    do {
        switch command {
        case "remote", "--remote":
            #if YEET_REMOTE
            try await YeetHost.remote(rest)
            #else
            FileHandle.standardError.write(Data("yeet: this build does not include Yeet Remote\n".utf8)); exit(2)
            #endif
        case "gateway": try await YeetHost.stdio()
        case "kill": YeetKill.run(rest).forEach { print($0) }
        default:
            for line in try await CLICommands(config: ConfigStore()).run(Array(CommandLine.arguments.dropFirst())) { print(line) }
        }
        exit(0)
    } catch {
        let text = (error as? CLIError)?.description ?? "yeet: \(error)"
        FileHandle.standardError.write(Data("\(text)\n".utf8))
        exit(1)
    }
}


// The launcher runs before anything else starts a thread, so Ctrl-D can detach the TUI and leave a run going. See Detachment.
Detachment.launch()

// The workbench opens on the session tab, which shows the welcome until a conversation starts: the wordmark over the composer.
// Enter sends the composer's prompt as a new conversation. `/sessions` opens the Sessions picker, `/files` opens the Files tab,
// and `/diff [path]` opens a diff tab; these run from either composer rather than being sent. Sessions open ready to type.
// Esc focuses the transcript for arrow keys and j/k, and `i` or Tab returns to the draft. Esc also returns from a diff or the
// Files tab to the session tab. Ctrl-N starts a new conversation, `≥` and `≤` cycle the tabs, `˘` and `¯` move a diff tab, and
// Ctrl-W closes the tab shown, where the session tab stays. Ctrl-D detaches while a reply runs, which then carries on in the
// background, and quits otherwise. Ctrl-C interrupts an owned run in place; with none it closes what is open, else clears the
// draft, else quits on a second press. A resize redraws. A
// failure to list the sessions shows as the notice of the welcome. A tool that needs leave to act outside the project, or to run
// a restricted command, opens a permission prompt over the tab: `y` allows it once, `a` for the session, and `n` or Esc refuses.
let workspace = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
// The workspace shows as the shell reports it, as the Rust status row does, while the store keys sessions by the resolved path.
let shownWorkspace = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let location = WorkbenchChrome.displayPath(shownWorkspace.path)
let configDirectory = ConfigStore().directory
let store = SessionStore(configDirectory: configDirectory)
// The same tools every host offers; this interface answers permission requests and `ask_user` questions.
let harness = await HarnessSetup.make(configDirectory: configDirectory, workspace: workspace, interactive: true)
let runner = SessionRunner(harness: harness, store: store, workspace: workspace)
let mailbox = RunMailbox()
let extensionHost = await harness.extensionHost
let extensionMailbox = ExtensionMailbox()
CommandSuggestions.register((extensionHost?.commands ?? []).map { ($0.name, $0.description) })
/// Prompts extensions asked to send, waiting for the run slot.
var extensionPrompts: [String] = []
// Scheduled tasks run while the TUI is open (Rust runs them in its background daemon). Only one process owns the scheduler.
let scheduler = TaskScheduler(configDirectory: configDirectory)
var sessions: [SessionSummary] = []
var loadError: String?
do {
    sessions = try await store.list(workspace: workspace)
} catch {
    loadError = String(describing: error)
}

let terminal = TerminalBackend.start()
/// The background colour the terminal reported, which picks light or dark in automatic appearance.
var terminalBackground: RGB?

/// Re-reads the theme settings and repaints in the theme they choose.
@MainActor func applyTheme() {
    terminal.theme = TUITheme.resolve(settings: try? ConfigStore(directory: configDirectory).themeSettings(),
                                      terminalBackground: terminalBackground)
}
applyTheme()

/// The key for a value from `yeet_tui_read_key`, or nil for a key the screens do not read.
/// The keys the modal dialogs read: Ctrl-u clears a form or a search, as the Rust dialogs read it. Ctrl-d detaches the TUI
/// everywhere, so it never reaches a dialog.
/// A key the loop hands on: a legacy code, or an editing key the backend reads whole.
enum InputKey {
    case code(Int32)
    case edit(ScreenKey)
}

func modalKey(_ input: InputKey) -> ScreenKey? {
    switch input {
    case .code(let code): return modalKey(code)
    case .edit(let key): return key
    }
}

func screenKey(_ input: InputKey) -> ScreenKey? {
    switch input {
    case .code(let code): return screenKey(code)
    case .edit(let key): return key
    }
}

func tabKey(_ input: InputKey) -> TabKey? {
    if case .code(let code) = input { return tabKey(code) }
    return nil
}

func modalKey(_ code: Int32) -> ScreenKey? {
    switch code {
    case 21: return .clearLine
    case 19: return .save
    default: return screenKey(code)
    }
}

func screenKey(_ code: Int32) -> ScreenKey? {
    switch code {
    case yeet_tui_named_key(YEET_TUI_KEY_UP): return .up
    case yeet_tui_named_key(YEET_TUI_KEY_DOWN): return .down
    case yeet_tui_named_key(YEET_TUI_KEY_LEFT): return .left
    case yeet_tui_named_key(YEET_TUI_KEY_RIGHT): return .right
    case yeet_tui_named_key(YEET_TUI_KEY_PAGE_UP): return .pageUp
    case yeet_tui_named_key(YEET_TUI_KEY_PAGE_DOWN): return .pageDown
    case yeet_tui_named_key(YEET_TUI_KEY_HOME): return .home
    case yeet_tui_named_key(YEET_TUI_KEY_END): return .end
    case yeet_tui_named_key(YEET_TUI_KEY_WHEEL_UP): return .wheelUp
    case yeet_tui_named_key(YEET_TUI_KEY_WHEEL_DOWN): return .wheelDown
    case yeet_tui_named_key(YEET_TUI_KEY_CTRL_END): return .latest
    case yeet_tui_named_key(YEET_TUI_KEY_BACKSPACE), 8, 127: return .backspace
    case 9: return .tab
    case 10, 13: return .enter
    case 27: return .escape
    case 14: return .newConversation // Ctrl-N
    case 21: return .clearLine // Ctrl-U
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

/// The code F1 arrives as: above every named key, so no screen reads it as text.
let helpKeyCode: Int32 = YEET_TUI_KEY_CODE_BASE + 0x1000

/// Whether the loop goes on after a key, or quits.
enum LoopFlow: Equatable {
    case keep
    case quit
}

/// The view state the loop draws. `session` is the conversation the session tab shows, or nil for the welcome; `place` is the
/// tab on screen; `live` holds the runs in flight, and `stopDialog` confirms an explicit quit while a run is active.
let promptHistory = PromptHistory(configDirectory: configDirectory, workspace: workspace)
var welcome = WelcomeScreen(location: location, model: await harness.settings.defaultModel)
welcome.setHistory(promptHistory.load())
var session: SessionScreen? {
    // Every change to the shown conversation records its composer, so `openSession` can hand the unsent draft back after
    // another conversation, a new one, or a rename replaced the screen.
    didSet { if let session { drafts[session.sessionID] = session.composer } }
}
/// The composer each conversation shown in this process was last left with, by session id.
var drafts: [String: Composer] = [:]
/// The transcript last read for a session whose run another process drives.
var followedConversation: [JSONValue]?
var live = LiveRuns()
/// Read the replay estimate only when loading history. Repaints use the snapshot held by the screen.
@MainActor func loadUsage(_ stored: StoredSession, into screen: inout SessionScreen) async {
    screen.usage = await runner.usage(for: stored.id) ?? stored.usageSnapshot()
    screen.contextLimit = await harness.settings.contextWindows[screen.model]
}

@MainActor func resumeRecent(_ id: String) async {
    guard let item = sessions.first(where: { $0.id == id }) else { return }
    session = await openSession(id, title: item.title, model: item.model, storedMessageCount: item.messageCount,
                                updatedAt: item.updatedAt)
}
/// The stop confirmation. It takes every key while it is open, and it sits above the prompts.
var stopDialog: StopConfirmDialog?
var diffs: [DiffScreen] = []
let diffMailbox = DiffMailbox()
var files: FilesScreen?
var place: TabPlace = .session
var picker: SessionsDialog?
/// The session manager that `e` opens over the picker. While it is open it takes the keys the picker would.
var manager: SessionManagerDialog?
/// The Settings dialog that `/settings` opens. While it is open it takes the keys first, as the Rust settings view does.
var settings: SettingsDialog?
/// The Permissions dialog that `/permissions` opens, over the Settings dialog when Settings opened it.
var permissions: PermissionsDialog?
/// The Capabilities dialog that `/capabilities` opens, over the Settings dialog when Settings opened it.
var capabilities: CapabilitiesDialog?
/// The Reasoning dialog that `/reasoning` and the Settings row open. It takes the keys above Settings.
var reasoning: ReasoningDialog?
/// The Authentication dialog `/login` opens.
var authDialog: AuthDialog?
var keysDialog: RemoteKeysDialog?
/// A ChatGPT sign-in `/login` started; closing the dialog leaves it running until it completes or times out.
var authLogin: Task<Void, Never>?
/// The Ctrl+P command palette, over every other dialog but the prompts a tool waits on.
var palette: CommandPalette?
/// The Goal dialog a bare `/goal` opens.
var goalDialog: GoalDialog?
/// The Tasks dialog `/tasks` opens.
var tasksDialog: TasksDialog?
/// What a section window shows, so it can be rebuilt while open.
enum SectionWindow { case status, workspace, providers, help }
/// The read-only section window for `/status`, `/workspace`, `/provider`, `/help`, F1 and Files hints. It takes the keys above the
/// other dialogs. Status and Workspace rebuild once a second while open, so they follow a live run.
var sectionDialog: SectionDialog?
var sectionWindow: SectionWindow?

@MainActor func sections(for window: SectionWindow) async -> [SectionDialog.Section] {
    switch window {
    case .status: return await statusSections()
    case .workspace: return await workspaceSections()
    case .providers: return await customProviderSections()
    case .help: return KeyReference.helpSections
    }
}

@MainActor func openSection(_ window: SectionWindow) async {
    let title: String
    switch window {
    case .status: title = "Status"
    case .workspace: title = "Workspace"
    case .providers: title = "Custom providers"
    case .help: title = "Keys and commands"
    }
    sectionWindow = window
    sectionDialog = SectionDialog(title: title, sections: await sections(for: window), refreshable: window != .help)
}
/// The searchable Model dialog opened by /model and Settings.
var models: ModelPickerDialog?
var modelRefresh: Task<Void, Never>?
/// The Memories dialog that `/memories` and the Settings row open. It lists this workspace's memories and deletes them.
var memories: MemoriesDialog?
/// The permission prompt for the oldest request the tools wait on. The loop shows it as the request arrives.
var permissionPrompt: PermissionPromptDialog?
/// The question prompt for the oldest `ask_user` question still waiting. The model waits on it, so it shows above the tabs.
var questionPrompt: QuestionDialog?
var notice: String? = loadError.map { "Sessions did not load: \($0)" } {
    didSet { if notice != oldValue { noticeShownAt = Date() } }
}
/// When the notice was set. A notice is a toast: it goes after a while, longer for a long one or a failure.
var noticeShownAt = Date()
let quitAgainNotice = "Press Ctrl+C again to quit"
let draftClearedNotice = "Draft cleared · ↑ brings it back"
/// When Ctrl-C last asked a run to stop.
var lastStopRequest: ContinuousClock.Instant?

/// Clears the notice once it has been read. Returns whether it cleared, so the caller redraws.
@MainActor func expireNotice(now: Date = Date()) -> Bool {
    guard let text = notice else { return false }
    let lowered = text.lowercased()
    let failure = ["fail", "error", "could not", "cannot", "denied", "not found", "usage:", "unknown command"].contains { lowered.contains($0) }
    let seconds = min(15, max(4, Double(text.count) / 12)) * (failure ? 2 : 1)
    guard now.timeIntervalSince(noticeShownAt) >= seconds else { return false }
    notice = nil
    return true
}
var lastTickSecond = Int(Date().timeIntervalSince1970)
/// The spinner frame the screen was last drawn with while a run is live.
var lastSpinnerFrame = 0
/// A mouse selection on a non-transcript surface, read from the canvas it was drawn on.
var selection: ScreenSelection?
var shownCanvas: ScreenCanvas?
var shownAt = Date()
/// Transcript endpoints use laid-out conversation coordinates, so scrolling cannot move the anchor.
struct TranscriptMouseSelection {
    let source: SessionScreen.TranscriptViewport
    var range: ScreenSelection
    var pointer: ScreenSelection.Point?
    var nextScroll: ContinuousClock.Instant?
}
var transcriptSelection: TranscriptMouseSelection?
let dragScrollInterval: Duration = .milliseconds(120)
/// The last left press, to count double and triple clicks, and whether a drag from it is under way.
var lastClick: (point: ScreenSelection.Point, time: Date, count: Int)?
var selecting = false
/// Where the pointer last was, and what it is over on the session screen.
var pointerAt: ScreenSelection.Point?
var pointerTarget: SessionScreen.PointerTarget?
/// The dialog row the pointer is on, lit with the hover surface so a click target reads before the click.
var dialogPointer: DialogPointerTarget?
/// A left drag that began on the trail, which scrubs the transcript and selects nothing.
var scrubbing = false
/// The right-click menu, with the actions available at the point where it opened.
var contextMenu: ContextMenu?

/// Whether the terminal window has focus, from focus reports. Assumed until the terminal says otherwise.
var terminalFocused = true

/// Posts a desktop notification when the terminal is not in front: a run finished or a tool waits on an answer.
/// `YEET_NOTIFY=always` notifies even while focused; `off` never does.
@MainActor func notifyIfAway(_ title: String, _ body: String) {
    let mode = (ProcessInfo.processInfo.environment["YEET_NOTIFY"] ?? "unfocused").lowercased()
    guard mode != "off", mode != "0", mode == "always" || !terminalFocused else { return }
    terminal.notify(title: title, body: body)
}

/// The window title: the shown session and whether a reply runs or waits on an answer.
@MainActor func windowTitle() -> String {
    let name = session.map { $0.title.isEmpty ? "New conversation" : SessionsDialog.displayTitle($0.title) } ?? "New conversation"
    let state = permissionPrompt != nil || questionPrompt != nil ? "? " : runner.isBusy ? "● " : ""
    return "\(state)\(name) — Yeet"
}

/// Shows the oldest request still waiting as the permission prompt, or clears the prompt when none waits. Returns true when the
/// prompt changed, so the caller redraws.
@MainActor func syncPermissionPrompt() -> Bool {
    let requests = harness.permissions.pendingRequests
    let ownsRun = session.map { live.isLive($0.sessionID) } ?? false
    let changed = session?.setPendingPermissions(ownsRun ? requests : []) ?? false
    let pending = requests.first
    guard pending?.id != permissionPrompt?.request.id else { return changed }
    permissionPrompt = pending.map { PermissionPromptDialog(request: $0) }
    if let pending { notifyIfAway("Yeet needs approval", pending.operation) }
    return true
}

/// Shows the oldest question still waiting as the question prompt, or clears it when none waits. Returns true when it changed.
@MainActor func syncQuestionPrompt() -> Bool {
    let pending = harness.questions.pending
    guard pending?.id != questionPrompt?.question.id else { return false }
    questionPrompt = pending.map { QuestionDialog(question: $0) }
    session?.setAwaitingAnswer(pending != nil)
    if pending != nil { notifyIfAway("Yeet has a question", "A tool is waiting for your answer.") }
    return true
}

/// Syncs both prompts the tools wait on. Returns true when either changed, so the caller redraws.
@MainActor func syncPrompts() -> Bool {
    let permissionChanged = syncPermissionPrompt()
    let questionChanged = syncQuestionPrompt()
    return permissionChanged || questionChanged
}

/// The sessions the sidebar lists beside session `id`: the others, most recently updated first, up to four. Each says whether
/// a run is writing it.
@MainActor func sidebarEntries(excluding id: String) async -> [SidebarSession] {
    let listed = Array(sessions.filter({ $0.id != id }).prefix(4))
    let running = await runningSessions(listed.map(\.id))
    return listed.map { summary in
        SidebarSession(id: summary.id, title: summary.title, updatedAt: summary.updatedAt,
                       running: running.contains(summary.id))
    }
}

/// Which of `ids` have a run writing them now, in this process or another: probed in one batch, so a list of hundreds is
/// one call instead of hundreds.
@MainActor func runningSessions(_ ids: [String]) async -> Set<String> {
    let local = Set(ids.filter { live.isLive($0) })
    let rest = ids.filter { !local.contains($0) }
    guard !rest.isEmpty else { return local }
    return local.union(await store.runningSessionIDs(rest))
}

/// Whether a run writes session `id`: one of this process's runs, or one detached in another process.
@MainActor func isSessionRunning(_ id: String) async -> Bool {
    if live.isLive(id) { return true }
    return await store.isRunInProgress(id)
}

/// The transcript of session `id`, with the reply a live run in this process has streamed drawn after it. The live run's
/// transcript stands in for the stored one while the run is in flight. A session that cannot be read shows its load error in
/// place of the transcript. The screen is marked while a run writes the session.
@MainActor func openSession(_ id: String, title: String, model: String, storedMessageCount: Int,
                            updatedAt: SessionTimestamp?) async -> SessionScreen {
    let sidebar = await sidebarEntries(excluding: id)
    let streaming = live.streamingText(for: id)
    let running = await isSessionRunning(id)
    var screen: SessionScreen
    do {
        let stored = try await store.load(id)
        // A session outside this workspace's list is named by its first prompt in the tab row and the header, as the Rust
        // conversation title names it. A listed session keeps its title.
        let listed = sessions.contains { $0.id == id }
        let shown = listed ? stored.title : (firstUserPrompt(stored.conversation) ?? stored.title)
        let conversation = live.conversation(for: id) ?? stored.conversation
        screen = SessionScreen(
            sessionID: id, title: shown, model: stored.model,
            items: TranscriptItem.items(from: conversation),
            turnPhase: TranscriptItem.turnPhase(from: conversation), streamingText: streaming,
            storedMessageCount: storedMessageCount, updatedAt: updatedAt, sidebar: sidebar)
        await loadUsage(stored, into: &screen)
        screen.setProgress(live.progress(for: id))
    } catch {
        screen = SessionScreen(
            sessionID: id, title: title, model: model, entries: [], loadError: String(describing: error),
            streamingText: streaming, storedMessageCount: storedMessageCount, updatedAt: updatedAt, sidebar: sidebar)
    }
    screen.setRunning(running, elsewhere: !live.isLive(id))
    if live.isLive(id) { screen.setPendingPermissions(harness.permissions.pendingRequests) }
    screen.setAwaitingAnswer(questionPrompt != nil)
    if let draft = drafts[id] { screen.restoreComposer(draft) }
    screen.setHistory(promptHistory.load())
    screen.setGoal((try? await store.goalMode(id)) ?? false)
    return screen
}

/// Keeps the shown session's running mark current. A run in another process can start or finish while the session is on
/// screen. When that happens and this process is not driving the run, the transcript reloads to show what was saved. Returns
/// true when the screen changed.
@MainActor func followRunState() async -> Bool {
    guard var shown = session else { return false }
    let running = await isSessionRunning(shown.sessionID)
    // A run another process drives (a detached reply, another client) saves each step, so its transcript is re-read
    // every second while it runs and shown when it changed.
    let foreign = running && !live.isLive(shown.sessionID)
    guard running != shown.isRunning || foreign else { return false }
    if !live.isLive(shown.sessionID), let stored = try? await store.load(shown.sessionID) {
        if foreign, running == shown.isRunning, stored.conversation == followedConversation { return false }
        followedConversation = stored.conversation
        await loadUsage(stored, into: &shown)
        shown.setTranscript(items: TranscriptItem.items(from: stored.conversation),
                            turnPhase: TranscriptItem.turnPhase(from: stored.conversation))
        shown.setStreaming(nil)
    }
    shown.setRunning(running, elsewhere: foreign)
    // A goal the judge accepted turns itself off when the run ends.
    shown.setGoal((try? await store.goalMode(shown.sessionID)) ?? false)
    session = shown
    return true
}

/// The workspace paths the store knows, the current workspace first: the ones the move form's Tab cycles through.
func knownWorkspacePaths() async -> [String] {
    guard let catalog = try? await store.listWorkspaceCatalog(current: workspace) else { return [] }
    return catalog.workspaces.map(\.path)
}

/// Renames, moves or deletes a session through the store, as the Rust Harness does for the session manager. Returns the
/// failure to show, or nil when the change was made. A deleted session is kept as a verified archive first.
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
/// Each row says whether a run is writing its session.
@MainActor func sessionPickerItems() async -> [SessionsDialog.Item] {
    guard let catalog = try? await store.listWorkspaceCatalog(current: workspace) else { return [] }
    let owners = Dictionary(uniqueKeysWithValues: catalog.workspaces.map { ($0.id, $0) })
    let running = await runningSessions(catalog.sessionGroups.flatMap { $0.sessions.map(\.id) })
    var items: [SessionsDialog.Item] = []
    for group in catalog.sessionGroups {
        let owner = owners[group.workspaceId]
        for summary in group.sessions {
            items.append(SessionsDialog.Item(
                id: summary.id, title: summary.title, model: summary.model, updatedAt: summary.updatedAt,
                messageCount: summary.messageCount, workspaceName: owner?.displayName ?? "",
                workspaceCurrent: owner?.isCurrent ?? false, running: running.contains(summary.id)))
        }
    }
    return items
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

/// Detaches the TUI while a reply keeps running: the terminal is restored and the shell released, and this process carries on
/// with no window. Nobody can answer a permission or question from here, so the run's requests are refused, including any
/// already waiting. The process ends once the run has settled and been saved.
@MainActor func detachRun() async {
    harness.permissions.isAnswerable = false
    while let pending = harness.permissions.pending {
        harness.permissions.resolve(pending.id, .deny)
    }
    harness.questions.isAnswerable = false
    while let pending = harness.questions.pending {
        harness.questions.resolve(pending.id, nil)
    }
    terminal.stop()
    Detachment.detach(message: "yeet-tui: detached. The reply keeps running in the background and is saved to its session when it finishes.")
    while runner.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
    }
}

/// The session tab's name: the conversation's title, or "New conversation" while there is none. It is marked while a run writes it.
@MainActor func sessionTabTitle() -> String {
    guard let session, !session.title.isEmpty else { return "New conversation" }
    return WorkbenchChrome.sessionTitle(session.title, running: session.isRunning)
}

/// Starts a new conversation on the session tab. Ctrl-N and `/new` both do this. On the welcome it clears the composer;
/// from a conversation it keeps a draft that was left on the welcome.
@MainActor func startNewConversation() {
    if session == nil { welcome.clearDraft() }
    session = nil
    notice = nil
    place = .session
}

/// The settings the Settings dialog shows, read from the config and the project settings. A value that cannot be read takes its
/// default, as the Rust view does for an unset key.
@MainActor func settingsSnapshot() async -> SettingsDialog.Snapshot {
    let config = ConfigStore(directory: configDirectory)
    let themes = try? config.themeSettings()
    let model = try? config.model()
    return SettingsDialog.Snapshot(
        appearance: themes?.appearance ?? "auto",
        themeDark: themes?.dark ?? "yeet",
        themeLight: themes?.light ?? "adwaita",
        reasoning: try? config.reasoningLevel(),
        openAIFlex: (try? ProjectSettingsStore(workspaceRoot: workspace).load())?.openaiFlex ?? true,
        openAIKeyAvailable: await harness.hasAPIKey("openai"),
        model: model,
        contextLengthOverride: model.flatMap { try? config.contextLengthOverride(model: $0) })
}

/// A settings change the store refused, with the message the status line shows.
struct SettingsFailure: Error, CustomStringConvertible {
    let description: String
}

/// Saves one settings change through the config or the project settings, and returns the notice the status line shows.
@MainActor func applySettingsChange(_ change: SettingsDialog.Change) throws -> String {
    let config = ConfigStore(directory: configDirectory)
    switch change {
    case .appearance(let value):
        try config.setAppearance(value)
        return "Appearance updated."
    case .theme(let mode, let value):
        try config.setTheme(mode: mode, value: value)
        return "Theme updated."
    case .openAIFlex(let enabled):
        try ProjectSettingsStore(workspaceRoot: workspace).saveOpenAIFlex(enabled)
        return "OpenAI Flex \(enabled ? "enabled" : "disabled")."
    case .contextLength(let length):
        guard let model = try config.model() else {
            throw SettingsFailure(description: "Select a model before setting its context window")
        }
        try config.setContextLengthOverride(model: model, length: length)
        return length == nil ? "Context override returned to automatic." : "Context override updated."
    }
}

/// The Permissions dialog over the saved sandbox policy. A policy that cannot be read is shown with its error and no preset.
@MainActor func openPermissions() -> PermissionsDialog {
    do {
        return PermissionsDialog(policy: try SandboxPolicyStore(workspaceRoot: workspace).load())
    } catch {
        var dialog = PermissionsDialog(policy: .unlimited)
        dialog.fail("\(error)")
        return dialog
    }
}

/// Saves a permissions preset as the whole sandbox policy, and returns the notice the dialog shows.
@MainActor func applyPermissions(_ preset: SandboxPolicy.Preset) throws -> String {
    try SandboxPolicyStore(workspaceRoot: workspace).save(preset.policy)
    return "Permissions set to \(preset.rawValue)."
}

/// The Reasoning dialog for the saved model and level. A config that cannot be read opens with its error.
@MainActor func openReasoning() -> ReasoningDialog {
    let config = ConfigStore(directory: configDirectory)
    do {
        return ReasoningDialog(model: try config.model(), current: try config.reasoningLevel())
    } catch {
        var dialog = ReasoningDialog(model: nil, current: nil)
        dialog.fail("\(error)")
        return dialog
    }
}

/// Saves a reasoning level, or clears it for `auto` when `level` is nil, and returns the notice. A level the model does not
/// support is refused, as the Rust `select_reasoning` refuses it.
@MainActor func applyReasoning(_ level: String?) throws -> String {
    let config = ConfigStore(directory: configDirectory)
    guard let level else {
        try config.clearReasoningLevel()
        return "Reasoning: auto"
    }
    let model = try config.model() ?? ""
    if !model.isEmpty, !ReasoningPolicy.choices(for: model).contains(level) {
        throw ReasoningRefusal(message: "Reasoning level \(level) is not supported for \(model)")
    }
    try config.setReasoningLevel(level)
    return "Reasoning: \(level)"
}

/// A reasoning level the current model does not accept. Its message is the notice text.
struct ReasoningRefusal: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

/// Runs `/reasoning ARG` and returns the notice: `auto` clears the level, any other word must be a known level.
@MainActor func reasoningCommandNotice(_ argument: String) -> String {
    let word = argument.trimmingCharacters(in: .whitespaces)
    if word.lowercased() == "auto" {
        return (try? applyReasoning(nil)) ?? "Could not save the reasoning level."
    }
    guard let level = ConfigStore.normalizeReasoningLevel(word) else {
        return "Unsupported reasoning level: \(word). Use auto, low, medium, high, xhigh or max."
    }
    do {
        return try applyReasoning(level)
    } catch {
        return "\(error)"
    }
}

/// The memory store in the app directory, the same one the memory tools use.
@MainActor func memoryStore() throws -> MemoryStore {
    try MemoryStore(directory: configDirectory.appendingPathComponent("memory", isDirectory: true))
}

/// Management access to this workspace's memories, which the TUI owns as the local user.
@MainActor func memoryAccess() throws -> MemoryAccess {
    try MemoryAccess.localManagement(workspaceId: SessionWorkspace.ensureId(at: workspace))
}

/// The Memories dialog over the workspace's memories. A store that cannot be read opens with its error.
@MainActor func openMemories(notice: String? = nil) async -> MemoriesDialog {
    do {
        let store = try memoryStore()
        let access = try memoryAccess()
        let page = try await store.list(access, MemoryFilter(limit: 100))
        let items = page.records.map {
            MemoriesDialog.Item(id: $0.id, revision: $0.revision, kind: $0.kind.rawValue, privacy: $0.privacy.rawValue, text: $0.text)
        }
        var dialog = MemoriesDialog(items: items)
        dialog.reload(items, notice: notice)
        return dialog
    } catch {
        var dialog = MemoriesDialog(items: [])
        dialog.fail("\(error)")
        return dialog
    }
}

/// Deletes one memory the store has at `revision`, and returns the notice the dialog shows.
@MainActor func deleteMemory(id: String, revision: UInt64) async throws -> String {
    let store = try memoryStore()
    let access = try memoryAccess()
    try await store.delete(access, id: id, revision: revision)
    return "Memory deleted."
}

@MainActor func activeModel() -> String? {
    if let session, !session.model.isEmpty { return session.model }
    return try? ConfigStore(directory: configDirectory).model()
}

/// Open immediately from the cache; provider discovery must not block typing in the picker.
@MainActor func openModelPicker() async {
    let config = ConfigStore(directory: configDirectory)
    let current = await availableCurrentModel()
    let cached = await harness.availableModels((try? config.modelCatalogCache()) ?? [])
    let initial = modelPickerItems(cached, current: current)
    models = ModelPickerDialog(items: initial, current: current)
    models?.isLoading = true
    modelRefresh?.cancel()
    modelRefresh = Task { @MainActor in
        let discovered = await harness.discoverModels()
        guard !Task.isCancelled else { return }
        if !discovered.isEmpty {
            var merged = Dictionary(cached.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for model in discovered {
                if model.contextLength != nil || merged[model.id] == nil { merged[model.id] = model }
            }
            let catalog = merged.values.sorted { $0.id < $1.id }
            try? config.setModelCatalogCache(catalog)
            models?.reload(modelPickerItems(catalog, current: current))
        } else {
            models?.isLoading = false
        }
        modelRefresh = nil
        redraw()
    }
}

/// The model in use, when its provider resolves with the current configuration. A model whose provider was removed or has no
/// key is not offered, so the picker does not highlight it either. A hidden provider (`anthropic`) is not offered.
@MainActor func availableCurrentModel() async -> String? {
    guard let model = activeModel(), let provider = model.split(separator: "/").first,
          !Harness.pickerHiddenProviders.contains(String(provider)),
          await harness.canResolve(model) else { return nil }
    return model
}

func modelPickerItems(_ catalog: [ModelCatalogItem], current: String?) -> [ModelPickerDialog.Item] {
    var items = catalog.map { ModelPickerDialog.Item(id: $0.id, contextLength: $0.contextLength) }
    if let current, !items.contains(where: { $0.id == current }) {
        items.insert(ModelPickerDialog.Item(id: current, contextLength: nil), at: 0)
    }
    return items
}

@MainActor func closeModelPicker() {
    modelRefresh?.cancel()
    modelRefresh = nil
    models = nil
}

/// Selects the default and, if a conversation is open, its model for subsequent turns.
@MainActor func applyModel(_ id: String) async throws -> String {
    let config = ConfigStore(directory: configDirectory)
    let id = try ConfigStore.validateModelID(id)
    guard !runner.isBusy else { throw SessionRunnerError.busy }
    let stored: StoredSession?
    if let session { stored = try await store.load(session.sessionID) }
    else { stored = nil }
    try config.setModel(id)
    try await harness.reload()
    welcome.model = id
    if stored?.model != id, var changed = stored {
        changed.model = id
        try await store.save(changed)
        session?.model = id
        session?.contextLimit = await harness.settings.contextWindows[id]
    }
    return "Model set to \(id)."
}

/// The status of each provider's API key. The key itself is never shown.
/// The rows of the Authentication dialog, from the same status `yeet auth status` prints.
@MainActor func authRows() -> [AuthDialog.Row] {
    CLICommands(config: ConfigStore(directory: configDirectory)).authStatuses()
        .map { AuthDialog.Row(provider: $0.provider, authenticated: $0.authenticated, method: $0.method) }
}

/// Runs one Authentication dialog action, as the Rust TUI's AuthLogin, AuthLogout and AuthSetApiKey.
@MainActor func applyAuth(_ outcome: AuthDialog.Outcome) async {
    let cli = CLICommands(config: ConfigStore(directory: configDirectory))
    switch outcome {
    case .keep: break
    case .close: authDialog = nil
    case .refresh: authDialog?.reload(authRows())
    case .setKey(let provider, let key):
        do {
            try cli.saveAPIKey(key, for: provider)
            await harness.setAPIKey(key, for: provider)
            authDialog?.reload(authRows(), notice: "\(provider): authenticated")
        } catch { authDialog?.fail("Could not save the key: \(error)") }
    case .logout(let provider):
        do {
            if provider == OpenCodeGo.providerID { await OpenCodeGoLogin.revoke(directory: OpenCodeGo.directory) }
            try cli.logout(provider)
            await harness.setAPIKey(nil, for: provider)
            try? await harness.reload()
            authDialog?.reload(authRows(), notice: "\(provider): logged out")
        } catch { authDialog?.fail("Could not sign out: \(error)") }
    case .login(let provider):
        switch provider {
        case "openai", "codex-cli", "codex":
            let env = ProcessInfo.processInfo.environment
            let headless = env["SSH_CONNECTION"] != nil || env["SSH_TTY"] != nil
            authLogin?.cancel()
            authLogin = Task { @MainActor in
                do {
                    try await CodexLogin.login(directory: CodexCLI.directory, openBrowser: !headless) { @Sendable url in
                        Task { @MainActor in
                            authDialog?.fail(headless ? "Open on your local machine: \(url.absoluteString)"
                                                      : "Finish signing in in your browser…")
                            authDialog?.working = true
                            redraw()
                        }
                    }
                    authDialog?.reload(authRows(), notice: "\(provider): authenticated via browser")
                    notice = "\(provider): authenticated via browser"
                } catch {
                    authDialog?.fail("Sign-in failed: \(error)")
                }
                authLogin = nil
                redraw()
            }
        case GrokCLI.providerID:
            let env = ProcessInfo.processInfo.environment
            let headless = env["SSH_CONNECTION"] != nil || env["SSH_TTY"] != nil
            authLogin?.cancel()
            authLogin = Task { @MainActor in
                do {
                    try await GrokLogin.login(directory: GrokCLI.directory, openBrowser: !headless) { prompt in
                        Task { @MainActor in
                            authDialog?.fail(headless ? "Open on any device: \(prompt.url.absoluteString) (code \(prompt.code))"
                                                      : "Finish signing in in your browser… (code \(prompt.code))")
                            authDialog?.working = true
                            redraw()
                        }
                    }
                    authDialog?.reload(authRows(), notice: "\(provider): authenticated via browser")
                    notice = "\(provider): authenticated via browser"
                } catch {
                    authDialog?.fail("Sign-in failed: \(error)")
                }
                authLogin = nil
                redraw()
            }
        case OpenCodeGo.providerID:
            let env = ProcessInfo.processInfo.environment
            let headless = env["SSH_CONNECTION"] != nil || env["SSH_TTY"] != nil
            authLogin?.cancel()
            authLogin = Task { @MainActor in
                do {
                    try await OpenCodeGoLogin.login(directory: OpenCodeGo.directory, openBrowser: !headless) { prompt in
                        Task { @MainActor in
                            authDialog?.fail(headless ? "Open on any device: \(prompt.url.absoluteString) (code \(prompt.code))"
                                                      : "Finish signing in in your browser… (code \(prompt.code))")
                            authDialog?.working = true
                            redraw()
                        }
                    }
                    authDialog?.reload(authRows(), notice: "\(provider): authenticated via browser")
                    notice = "\(provider): authenticated via browser"
                } catch {
                    authDialog?.fail("Sign-in failed: \(error)")
                }
                authLogin = nil
                redraw()
            }
        case "claude":
            authDialog?.fail("Headless Claude login is managed by Claude Code. Run `claude auth login` on this host or set CLAUDE_CODE_OAUTH_TOKEN.")
        case "claude-api":
            authDialog?.reload(authRows(), notice: "claude-api signs in with an API key: press k")
        default:
            authDialog?.fail("Browser sign-in is not available for \(provider) in this build; press k to set an API key")
        }
    }
}

/// The custom OpenAI-compatible providers in config.json, sorted by id. Adding or editing them is not ported.
@MainActor func customProviderSections() async -> [SectionDialog.Section] {
    let providers = await harness.settings.providers
    guard !providers.isEmpty else {
        return [.init("Providers", [.init("", "No custom providers are configured in config.json.", tone: .muted)])]
    }
    return providers.sorted { $0.key < $1.key }.map { entry in
        .init(entry.key, [
            .init("Base URL", entry.value.baseUrl),
            .init("API key", entry.value.requireApiKey == true ? "required" : "not required",
                  tone: entry.value.requireApiKey == true ? .warning : .muted),
        ])
    }
}

/// The shown session's environment for the Workspace window, or the primary workspace when no session is open.
@MainActor func workspaceSections() async -> [SectionDialog.Section] {
    typealias Row = SectionDialog.Row
    let usage = [
        Row("/cd PATH", "change the working directory"),
        Row("/workspace add PATH", "add a context root"),
        Row("/workspace remove PATH", "remove a context root"),
        Row("/workspace reset", "back to the primary workspace"),
    ]
    guard let id = session?.sessionID, let environment = try? await runner.environment(id) else {
        return [
            .init("Folders", [Row.path("Primary", shownWorkspace.path), Row.path("Working directory", shownWorkspace.path)]),
            .init("Context roots", [Row("", "none", tone: .muted)]),
            .init("Change", [Row("", "Start a conversation to change its working directory or context roots.", tone: .muted)]),
        ]
    }
    let moved = environment.workingDirectory != workspace.path
    return [
        .init("Folders", [
            Row.path("Primary", shownWorkspace.path),
            Row.path("Working directory", environment.workingDirectory, tone: moved ? .warning : .plain),
        ]),
        .init("Context roots", environment.roots.isEmpty
            ? [Row("", "none", tone: .muted)] : environment.roots.map { Row.path("", $0) }),
        .init("Change", usage),
    ]
}

/// Runs `/cd PATH` or `/workspace cd|set|add|remove|reset ...` for the shown session and returns the notice.
@MainActor func environmentNotice(_ change: SessionRunner.EnvironmentChange) async -> String {
    guard let id = session?.sessionID else { return "Start a conversation first; the working directory belongs to a session." }
    do { return try await runner.changeEnvironment(id, change) } catch { return String(describing: error) }
}

/// The context window of `model` for display: a manual override, the automatic length, or unknown. Matches `yeet model context`.
@MainActor func contextSummary(model: String) -> String {
    let config = ConfigStore(directory: configDirectory)
    if let length = try? config.contextLengthOverride(model: model) {
        return "\(length) tokens (manual override)"
    }
    if let length = try? config.contextLength(model: model) {
        return "\(length) tokens (automatic)"
    }
    return "unknown"
}

/// Plan usage by provider, kept for `planUsageLife` so the Status window's once-a-second rebuild never waits on, or floods,
/// a provider's server.
var planUsage: [String: (usage: ProviderUsage, at: Date)] = [:]
var planUsageFetching: Set<String> = []
let planUsageLife: TimeInterval = 120

/// The rows of the provider's plan limits. A missing or old value is fetched in the background and shown on a later rebuild.
@MainActor func planUsageRows(provider: String) -> [SectionDialog.Row] {
    typealias Row = SectionDialog.Row
    let cached = planUsage[provider]
    if cached.map({ Date().timeIntervalSince($0.at) >= planUsageLife }) ?? true, !planUsageFetching.contains(provider) {
        planUsageFetching.insert(provider)
        Task { @MainActor in
            let usage = await ProviderUsage.fetch(provider, configDirectory: configDirectory)
            planUsage[provider] = (usage, Date())
            planUsageFetching.remove(provider)
        }
    }
    guard let usage = cached?.usage else { return [Row(provider, "checking…", tone: .muted)] }
    var rows: [Row] = []
    if let plan = usage.plan { rows.append(Row("Plan", plan)) }
    for window in usage.windows {
        let reset = window.resetsAt.flatMap(resetCountdown).map { " · resets in \($0)" } ?? ""
        rows.append(Row(
            window.label, "\(window.usedPercent)% used · \(window.remainingPercent)% left\(reset)",
            tone: window.remainingPercent <= 10 ? .bad : window.remainingPercent <= 25 ? .warning : .good))
    }
    if let message = usage.message { rows.append(Row("", message, tone: .muted)) }
    return rows
}

/// The time from now to an ISO 8601 reset, as its two largest units; nil once it has passed.
func resetCountdown(_ iso: String) -> String? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let date = formatter.date(from: iso), date > Date() else { return nil }
    let minutes = Int(date.timeIntervalSinceNow / 60)
    if minutes >= 1440 { return "\(minutes / 1440)d \(minutes % 1440 / 60)h" }
    if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
    return "\(max(1, minutes))m"
}

/// The sections `/status` shows. Each value comes from the saved config, project settings or the live harness, and reads
/// as unknown when it cannot be read.
@MainActor func statusSections() async -> [SectionDialog.Section] {
    typealias Row = SectionDialog.Row
    let config = ConfigStore(directory: configDirectory)
    let model = activeModel()
    let reasoningLevel = try? config.reasoningLevel()
    let policy = try? SandboxPolicyStore(workspaceRoot: workspace).load()
    let disabled = (try? ProjectSettingsStore(workspaceRoot: workspace).load().capabilities.disabled) ?? []
    let usage = await harness.usage
    let cost = await harness.estimatedCostUSD
    let cached = usage.cachedInputTokens
    let hitRate = usage.inputTokens > 0 ? String(format: "%.1f%%", Double(cached) * 100 / Double(usage.inputTokens)) : "n/a"
    let goal = await currentGoalMode()

    var modelRows = [
        Row("Model", model ?? "not selected", tone: model == nil ? .warning : .plain),
        Row("Context", model.map(contextSummary(model:)) ?? "no model selected", tone: model == nil ? .muted : .plain),
        Row("Reasoning", reasoningLevel ?? "auto"),
    ]
    if let provider = model?.split(separator: "/").first.map(String.init),
       let auth = CLICommands(config: config).authStatuses().first(where: { $0.provider == provider }) {
        modelRows.append(Row(
            "Auth", "\(provider) \(auth.authenticated ? "authenticated" : "not authenticated") via \(auth.method)",
            tone: auth.authenticated ? .good : .bad))
    }

    let pending = harness.permissions.pending != nil
    var sessionRows = [
        Row("Session", session?.sessionID ?? "none yet", tone: session == nil ? .muted : .plain, wrapping: .words),
        Row("Runtime", runner.isBusy ? "executing" : "idle", tone: runner.isBusy ? .warning : .good),
        Row("Permission ask", pending ? "waiting for an answer" : "none", tone: pending ? .warning : .muted),
        Row("Goal", goal.rawValue.uppercased()),
    ]
    if let title = session?.title, !title.isEmpty {
        sessionRows.insert(Row("Title", title.precomposedStringWithCanonicalMapping, wrapping: .words), at: 1)
    }

    var usageRows = [
        Row("Input", "\(usage.inputTokens) tokens"),
        Row("Output", "\(usage.outputTokens) tokens"),
        Row("Reasoning", "\(usage.reasoningTokens) tokens"),
        Row("Cache", "read \(cached) · write \(usage.cacheWriteTokens) · hit \(hitRate)"),
        Row("Provider calls", "\(usage.requests)"),
    ]
    if let cost {
        usageRows.append(Row("Estimated cost", String(format: "$%.4f", cost)))
    } else if usage.requests == 0 {
        usageRows.append(Row("Estimated cost", "no provider calls yet", tone: .muted))
    } else {
        usageRows.append(Row("Estimated cost", "unknown · no \"pricing\" entry for this model in config", tone: .muted))
    }

    let workspaceRows = [
        Row.path("Folder", shownWorkspace.path),
        Row("Permission", policy.map { $0.preset?.rawValue ?? "custom" } ?? "unknown", tone: policy == nil ? .warning : .plain),
        Row("Capabilities", disabled.isEmpty ? "all on" : "\(disabled.count) turned off for this project",
            tone: disabled.isEmpty ? .good : .warning),
    ]

    var result: [SectionDialog.Section] = [.init("Session", sessionRows), .init("Usage and cost", usageRows)]
    if let provider = model?.split(separator: "/").first.map(String.init) {
        result.append(.init("Plan limits", planUsageRows(provider: provider)))
    }
    result += [.init("Model", modelRows), .init("Workspace", workspaceRows)]
    return result
}

/// Runs `/context [LENGTH|auto]` and returns the notice. With no argument it shows the window, `auto` clears the override,
/// and a number sets it, as the Rust `/context` does.
@MainActor func contextNotice(_ argument: String) -> String {
    let config = ConfigStore(directory: configDirectory)
    guard let model = activeModel() else { return "No model is selected." }
    let word = argument.trimmingCharacters(in: .whitespaces)
    do {
        switch word.lowercased() {
        case "":
            return "Context length for \(model): \(contextSummary(model: model))."
        case "auto", "reset":
            try config.setContextLengthOverride(model: model, length: nil)
            return "Context length override cleared for \(model)."
        default:
            let length = try ConfigStore.parseContextLength(word)
            try config.setContextLengthOverride(model: model, length: length)
            return "Context length for \(model) set to \(length) tokens."
        }
    } catch {
        return "\(error)"
    }
}

/// Answers the waiting permission request with `decision` and returns the notice. With none waiting it says so.
@MainActor func answerPermission(_ decision: PermissionDecision) -> String {
    guard let pending = harness.permissions.pending else { return "No permission request is waiting." }
    harness.permissions.resolve(pending.id, decision)
    _ = syncPrompts()
    return decision == .deny ? "Pending permission denied." : "Pending permission allowed once."
}

/// Turns a built-in capability on or off for this project, as the Capabilities dialog does, and returns the notice.
@MainActor func capabilityNotice(_ argument: String, enable: Bool) -> String {
    let id = argument.trimmingCharacters(in: .whitespaces)
    let verb = enable ? "/attach" : "/detach"
    guard !id.isEmpty else { return "Usage: \(verb) capability-id" }
    if id == "vision" { return "Vision is handled automatically when an image is present." }
    guard let entry = CapabilitiesDialog.catalog.first(where: { $0.id == id }) else {
        return "Unknown capability: \(id)"
    }
    do {
        _ = try applyCapabilities(id: id, enabled: enable)
        return "\(entry.name) is \(enable ? "on" : "off") for this project."
    } catch {
        return "\(error)"
    }
}

/// The Capabilities dialog over the saved project capabilities. Settings that cannot be read are shown with their error and no rows.
@MainActor func openCapabilities() -> CapabilitiesDialog {
    do {
        let saved = try ProjectSettingsStore(workspaceRoot: workspace).load()
        let skills = (try? SkillRegistry.fromEnvironment(configDirectory: configDirectory, projectRoot: workspace).list()) ?? []
        return CapabilitiesDialog(disabled: saved.capabilities.disabled, attached: saved.capabilities.attached ?? [],
                                  skills: skills.map { ($0.name, $0.description) })
    } catch {
        var dialog = CapabilitiesDialog(disabled: [])
        dialog.fail("\(error)")
        return dialog
    }
}

/// Turns one built-in capability on or off for this project, or attaches or detaches a skill, and returns what was saved.
@MainActor @discardableResult func applyCapabilities(id: String, enabled: Bool) throws -> ProjectCapabilities {
    let store = try ProjectSettingsStore(workspaceRoot: workspace)
    let saved = try store.load().capabilities
    var disabled = saved.disabled
    if id.hasPrefix("skill:") {
        var attached = saved.attached ?? []
        attached.removeAll { $0 == id }
        if enabled { attached.append(id) }
        try store.saveCapabilities(attached: attached, disabled: disabled)
        return try store.load().capabilities
    }
    if enabled {
        disabled.removeAll { $0 == id }
    } else if !disabled.contains(id) {
        disabled.append(id)
    }
    try store.saveCapabilities(attached: saved.attached, disabled: disabled)
    return try store.load().capabilities
}

/// Reads the sessions again after a change, keeping the list it had when the store fails.
@MainActor func refreshSessions() async {
    if let refreshed = try? await store.list(workspace: workspace) {
        sessions = refreshed
    }
}

/// Runs a composer line that names a local command rather than a prompt: `/sessions` opens the picker, `/files` opens the
/// Files tab, and `/diff [path]` opens a diff tab. Returns false for any other line, which is sent as a prompt.
@MainActor func runCommand(_ prompt: String) async -> Bool {
    let parts = prompt.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
    let argument = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
    switch parts.first ?? "" {
    case "/new":
        startNewConversation()
        return true
    case "/model":
        if argument.isEmpty {
            await openModelPicker()
        } else {
            do { notice = try await applyModel(argument) }
            catch { notice = String(describing: error) }
            return true
        }
    case "/sessions":
        picker = SessionsDialog(items: await sessionPickerItems(), currentSessionID: session?.sessionID)
    case "/settings":
        settings = SettingsDialog(snapshot: await settingsSnapshot())
    case "/permissions":
        permissions = openPermissions()
    case "/keys":
        keysDialog = openKeys()
    case "/tasks":
        tasksDialog = openTasks()
    case "/capabilities":
        capabilities = openCapabilities()
    case "/reasoning", "/effort":
        if argument.isEmpty {
            reasoning = openReasoning()
        } else {
            notice = reasoningCommandNotice(argument)
            return true
        }
    case "/memories":
        memories = await openMemories()
    case "/login":
        authDialog = AuthDialog(rows: authRows())
    case "/provider", "/providers":
        await openSection(.providers)
    case "/help":
        await openSection(.help)
    case "/status":
        await openSection(.status)
    case "/workspace":
        let words = argument.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        let path = words.count > 1 ? words[1].trimmingCharacters(in: .whitespaces) : ""
        switch words.first ?? "" {
        case "", "list", "show":
            await openSection(.workspace)
        case "cd", "set":
            notice = path.isEmpty ? "Usage: /workspace cd PATH" : await environmentNotice(.workingDirectory(path))
            return true
        case "add":
            notice = path.isEmpty ? "Usage: /workspace add PATH" : await environmentNotice(.addRoot(path))
            return true
        case "remove":
            notice = path.isEmpty ? "Usage: /workspace remove PATH" : await environmentNotice(.removeRoot(path))
            return true
        case "reset":
            notice = await environmentNotice(.reset)
            return true
        default:
            notice = "Usage: /workspace [show|cd|add|remove|reset] PATH"
            return true
        }
    case "/cd":
        guard argument.isEmpty else {
            notice = await environmentNotice(.workingDirectory(argument))
            return true
        }
        await openSection(.workspace)
    case "/context":
        notice = contextNotice(argument)
        return true
    case "/allow":
        notice = answerPermission(.once)
        return true
    case "/deny":
        notice = answerPermission(.deny)
        return true
    case "/permission":
        switch argument {
        case "allow": notice = answerPermission(.once)
        case "deny": notice = answerPermission(.deny)
        default: notice = "Usage: /permission [allow|deny]"
        }
        return true
    case "/image":
        notice = imageNotice(argument)
        return true
    case "/goal":
        notice = await goalNotice(argument)
        return true
    case "/compact":
        guard let id = session?.sessionID else {
            notice = "Nothing to compact yet."
            return true
        }
        do { notice = try await runner.compact(id) }
        catch { notice = String(describing: error) }
        if var shown = session, let stored = try? await store.load(id) {
            await loadUsage(stored, into: &shown)
            shown.setTranscript(items: TranscriptItem.items(from: stored.conversation),
                                turnPhase: TranscriptItem.turnPhase(from: stored.conversation))
            session = shown
        }
        return true
    case "/attach":
        notice = capabilityNotice(argument, enable: true)
        return true
    case "/detach":
        notice = capabilityNotice(argument, enable: false)
        return true
    case "/clear":
        break
    case "/files":
        files = FilesScreen(workspace: shownWorkspace.path, git: GitSnapshot.load(workspace: shownWorkspace))
        place = .files
    case "/diff":
        diffs.append(DiffScreen.open(workspace: shownWorkspace, selecting: argument.isEmpty ? nil : argument))
        place = .diff(diffs.count - 1)
    default:
        guard let extensionHost, let first = parts.first, first.hasPrefix("/"),
              extensionHost.commands.contains(where: { "/" + $0.name == first }) else { return false }
        // On its own task, so a slow extension does not freeze the keys.
        let arguments = argument.split(whereSeparator: \.isWhitespace).map(String.init)
        Task {
            if case .some(.some(let text)) = await extensionHost.runCommand(String(first.dropFirst()), arguments: arguments) {
                extensionMailbox.post(.notice(text, from: first))
            }
        }
    }
    notice = nil
    return true
}

/// The scheduler line of the Tasks dialog.
@MainActor func schedulerHost() -> String {
    if scheduler.isOwner { return "Scheduler running in this TUI · tasks run while a Yeet TUI, yeet remote or the app is open" }
    if scheduler.isRunningAnywhere { return "Scheduler running in another Yeet process" }
    return "Scheduler unavailable"
}

/// The Remote access keys dialog.
@MainActor func openKeys() -> RemoteKeysDialog {
    let store = RemoteAccessKeyStore(configDirectory: configDirectory)
    let auth = configDirectory.appendingPathComponent("remote/auth.json")
    let hasOwnerKey = (try? Data(contentsOf: auth)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["key_hash"] is String
    var dialog = RemoteKeysDialog(keys: [], workspace: workspace.path, hasOwnerKey: hasOwnerKey)
    do { dialog.reload(try store.list()) } catch { dialog.fail(String(describing: error)) }
    return dialog
}

/// The Tasks dialog over the saved tasks, with new tasks defaulting to this workspace and the current model.
@MainActor func openTasks() -> TasksDialog {
    let model = ((try? ConfigStore(directory: configDirectory).model()) ?? nil) ?? ""
    var dialog = TasksDialog(tasks: [], folder: workspace.path, model: model, host: schedulerHost())
    do { dialog.reload(try TaskStore(directory: configDirectory).list()) } catch { dialog.fail(String(describing: error)) }
    return dialog
}

/// Images `/image` queued for the next prompt.
var pendingImages: [Media] = []

/// Runs `/image [PATH|clear]` and returns the notice. A relative path is read from the workspace.
@MainActor func imageNotice(_ argument: String) -> String {
    if argument.isEmpty {
        let count = pendingImages.count
        return "\(count) image\(count == 1 ? "" : "s") queued for the next turn. Use /image PATH to add one or /image clear to remove them."
    }
    if argument == "clear" {
        pendingImages = []
        return "Cleared queued images."
    }
    let expanded = (argument as NSString).expandingTildeInPath
    let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : workspace.appendingPathComponent(expanded)
    do {
        let media = try Media(contentsOf: url)
        guard media.isImage else { return "Not an image: \(argument)" }
        pendingImages.append(media)
        return "Queued \(url.lastPathComponent) for the next turn (\(pendingImages.count) total)."
    } catch {
        return "Could not read \(argument): \(error.localizedDescription)"
    }
}

/// Goal mode for the next new conversation, set by `/goal` before any session is open.
var goalForNewSession: GoalDialog.Mode = .off

/// The Goal mode of the shown session, or of the next new conversation.
@MainActor func currentGoalMode() async -> GoalDialog.Mode {
    guard let id = session?.sessionID else { return goalForNewSession }
    guard (try? await store.goalMode(id)) == true else { return .off }
    return (try? await store.load(id).autonomyMode) == .infinite ? .infinite : .on
}

/// Saves Goal mode for the shown session, or for the next new conversation, and returns the notice.
@MainActor func applyGoal(_ mode: GoalDialog.Mode) async throws -> String {
    if let id = session?.sessionID {
        let saved = try await runner.setGoal(id, enabled: mode != .off, infinite: mode == .infinite)
        if !saved, mode != .off {
            session?.setGoal(true)
            return "Goal: ON. Switching between On and Infinite applies once the running reply ends."
        }
    } else {
        goalForNewSession = mode
    }
    session?.setGoal(mode != .off)
    switch mode {
    case .off: return "Goal: OFF"
    case .on: return "Goal: ON. The next reply keeps going until a strict judge accepts it."
    case .infinite: return "Goal: INFINITE. The next reply keeps going, past blockers, until a strict judge accepts it."
    }
}

/// Runs `/goal [on|off|infinite|toggle|status]` and returns the notice. A bare `/goal` opens the dialog instead.
@MainActor func goalNotice(_ argument: String) async -> String? {
    let current = await currentGoalMode()
    let mode: GoalDialog.Mode
    switch argument.lowercased() {
    case "":
        goalDialog = GoalDialog(current: current)
        return nil
    case "status": return "Goal: \(current.rawValue.uppercased())"
    case "on", "enable": mode = .on
    case "off", "disable": mode = .off
    case "infinite": mode = .infinite
    case "toggle": mode = current == .off ? .on : .off
    default: return "Usage: /goal [on|off|infinite|toggle|status]"
    }
    do { return try await applyGoal(mode) } catch { return String(describing: error) }
}

/// Starts a run for `prompt`, into session `id` when one is given, and returns the id it writes to. A refused start shows
/// as the notice and returns nil.
@MainActor func startRun(_ prompt: String, in id: String?) async -> String? {
    // The serial is known before the run starts, so every update of the run carries it, even one that arrives first.
    let serial = live.makeSerial()
    let sink = mailbox
    do {
        // A new conversation takes the Goal mode `/goal` set on the welcome screen.
        let fresh = id == nil && goalForNewSession != .off
        let started = try await runner.start(prompt, in: id, goalMode: fresh ? true : nil,
                                             infiniteGoal: goalForNewSession == .infinite, images: pendingImages) {
            sink.post($0, serial: serial)
        }
        if id == nil { goalForNewSession = .off }
        pendingImages = []
        live.track(serial, sessionID: started)
        notice = nil
        return started
    } catch {
        notice = String(describing: error)
        return nil
    }
}

/// Records an accepted send or a handled local command in the workspace and welcome histories.
@MainActor func rememberPrompt(_ prompt: String) {
    promptHistory.append(prompt)
    welcome.remember(prompt)
}

/// Sends a line from the welcome composer: a command, or the first prompt of a new conversation, which the session tab then shows.
@MainActor func submitWelcome(_ prompt: String) async {
    if let unknown = CommandSuggestions.unknownCommand(prompt) {
        notice = "Unknown command \(unknown) · Ctrl+P lists the commands"
        return
    }
    if await runCommand(prompt) {
        rememberPrompt(prompt)
        welcome.clearDraft()
        return
    }
    guard let started = await startRun(prompt, in: nil) else { return }
    rememberPrompt(prompt)
    welcome.clearDraft()
    await refreshSessions()
    session = await openSession(
        started, title: prompt, model: "",
        storedMessageCount: sessions.first { $0.id == started }?.messageCount ?? 0,
        updatedAt: sessions.first { $0.id == started }?.updatedAt)
    place = .session
}

/// Sends a line from the session composer: a command, or the next turn of the conversation, which then shows its reply.
@MainActor func submit(_ prompt: String, into current: inout SessionScreen) async {
    if let unknown = CommandSuggestions.unknownCommand(prompt) {
        notice = "Unknown command \(unknown) · Ctrl+P lists the commands"
        return
    }
    let handled = await runCommand(prompt)
    if !handled {
        guard await startRun(prompt, in: current.sessionID) != nil else { return }
    }
    rememberPrompt(prompt)
    current.remember(prompt)
    current.clearDraft()
    if handled {
        if let updated = session, updated.sessionID == current.sessionID {
            current.model = updated.model
            current.usage = updated.usage
            current.contextLimit = updated.contextLimit
        }
        return
    }
    if let stored = try? await store.load(current.sessionID) {
        await loadUsage(stored, into: &current)
        current.setTranscript(items: TranscriptItem.items(from: stored.conversation),
                              turnPhase: TranscriptItem.turnPhase(from: stored.conversation))
    }
    current.setStreaming("")
    current.setRunning(true)
}

/// Does what extensions asked for, and sends a waiting prompt once no run holds the slot. Returns whether the screen changed.
@MainActor func applyExtensionActions() async -> Bool {
    var changed = false
    for action in extensionMailbox.drain() {
        switch action {
        case .notice(let text, _): notice = text
        case .submit(let text, _): if extensionPrompts.count < 20 { extensionPrompts.append(text) }
        case .cancel:
            extensionPrompts = []
            if runner.isBusy { stopRun() }
        }
        changed = true
    }
    guard !runner.isBusy, !extensionPrompts.isEmpty else { return changed }
    let prompt = extensionPrompts.removeFirst()
    guard let started = await startRun(prompt, in: session?.sessionID) else { return true }
    await refreshSessions()
    // The draft being typed is the user's, so it is left alone.
    if var current = session, current.sessionID == started {
        if let stored = try? await store.load(started) {
            await loadUsage(stored, into: &current)
            current.setTranscript(items: TranscriptItem.items(from: stored.conversation),
                                  turnPhase: TranscriptItem.turnPhase(from: stored.conversation))
        }
        current.setStreaming("")
        current.setRunning(true)
        session = current
    } else {
        session = await openSession(
            started, title: prompt, model: "",
            storedMessageCount: sessions.first { $0.id == started }?.messageCount ?? 0,
            updatedAt: sessions.first { $0.id == started }?.updatedAt)
        place = .session
    }
    return true
}

/// Applies one update of the run with `serial`. The update lands in the shown session only when that session is the run's own, so
/// a reply reaches its session whichever session is on screen. A settlement ends the run.
@MainActor func apply(_ update: RunUpdate, serial: Int) async {
    let owner = live.sessionID(of: serial)
    if let outcome = live.apply(update, serial: serial) {
        await finishRun(outcome)
        return
    }
    guard let owner, var shown = session, shown.sessionID == owner else { return }
    if case .transcript(let conversation) = update {
        shown.setTranscript(items: TranscriptItem.items(from: conversation),
                            turnPhase: TranscriptItem.turnPhase(from: conversation))
    }
    shown.setStreaming(live.streamingText(for: owner))
    shown.setProgress(live.progress(for: owner))
    session = shown
}

/// Settles a run: the session list is read again, and the shown session, if the run wrote it, reloads what the run saved. When
/// that reload fails, the reply on screen stays, and a notice says so.
@MainActor func finishRun(_ outcome: RunOutcome) async {
    await refreshSessions()
    if notice == "Stopping run…" || notice == SessionRunnerError.busy.description {
        notice = nil
    }
    switch outcome.status {
    case .completed: notifyIfAway("Yeet finished", "The reply is ready.")
    case .failed(let message): notifyIfAway("Yeet run failed", message)
    case .cancelled: notice = "Run stopped"
    }
    guard var shown = session, shown.sessionID == outcome.sessionID else {
        if case .failed(let message) = outcome.status { notice = "Run failed: \(message)" }
        return
    }
    shown.setRunning(false)
    shown.setProgress([:])
    if let stored = try? await store.load(outcome.sessionID) {
        await loadUsage(stored, into: &shown)
        shown.setTranscript(items: TranscriptItem.items(from: stored.conversation),
                            turnPhase: TranscriptItem.turnPhase(from: stored.conversation))
        shown.setStreaming(nil)
    } else {
        notice = "Could not reload the session; the reply shown is what streamed."
    }
    session = shown
}

/// Moves between the tabs, moves the diff tab shown, or closes the tab shown. The session tab never closes.
@MainActor func moveTab(_ tab: TabKey) {
    switch tab {
    case .cycle(let backwards):
        place = TabOrder.cycled(from: place, diffCount: diffs.count, backwards: backwards, hasFiles: files != nil)
    case .move(let delta):
        guard case .diff(let index) = place else { return }
        let to = TabOrder.moved(diff: index, by: delta, diffCount: diffs.count)
        diffs.insert(diffs.remove(at: index), at: to)
        place = .diff(to)
    case .close:
        switch place {
        case .session:
            return
        case .files:
            place = TabOrder.focusAfterClosing(.files, diffCount: diffs.count, hasFiles: true)
            files = nil
        case .diff(let index):
            place = TabOrder.focusAfterClosing(place, diffCount: diffs.count, hasFiles: files != nil)
            diffs.remove(at: index)
        }
    }
}

/// Paints the tab shown with the picker and the manager over it, and places the cursor where the view takes text.
@MainActor func redraw() {
    repaintNeeded = false
    let (cols, rows) = terminal.size
    // A queued repaint can see the new dimensions before the resize event reaches the loop.
    if let shownCanvas, shownCanvas.width != cols || shownCanvas.height != rows {
        discardMouseState()
    }
    shownAt = Date()
    if let transcriptSelection,
       mouseTranscriptViewport(width: cols, height: rows, now: shownAt)?.hasSameTranscript(as: transcriptSelection.source) != true {
        discardMouseState()
    }
    let tabs = WorkbenchChrome.tabs(
        sessionTitle: sessionTabTitle(), diffTitles: diffs.map(\.title), active: place, hasFiles: files != nil)
    var canvas: ScreenCanvas
    var caret: Caret?
    if case .diff(let index) = place, diffs.indices.contains(index) {
        canvas = diffs[index].canvas(width: cols, height: rows, now: Date(), tabs: tabs)
    } else if case .files = place, let files {
        canvas = files.canvas(width: cols, height: rows, now: Date(), tabs: tabs, location: location)
    } else if var shown = session {
        shown.notice = notice
        canvas = shown.canvas(width: cols, height: rows, now: shownAt, location: location, diffTitles: diffs.map(\.title),
                              hasFiles: files != nil, transcriptSelection: transcriptSelection?.range)
        caret = shown.caret(width: cols, height: rows)
    } else {
        welcome.notice = notice
        welcome.recent = sessions.prefix(6).map {
            SidebarSession(id: $0.id, title: $0.title, updatedAt: $0.updatedAt, running: live.isLive($0.id))
        }
        canvas = welcome.canvas(width: cols, height: rows, tabs: tabs)
        caret = welcome.caret(width: cols, height: rows)
    }
    // The Sessions picker is drawn over the tab. The manager draws over the picker.
    let pickerCaret = picker?.draw(into: &canvas, now: Date())
    manager?.draw(into: &canvas)
    settings?.draw(into: &canvas)
    memories?.draw(into: &canvas)
    permissions?.draw(into: &canvas)
    capabilities?.draw(into: &canvas)
    models?.draw(into: &canvas)
    reasoning?.draw(into: &canvas)
    authDialog?.draw(into: &canvas)
    keysDialog?.draw(into: &canvas)
    goalDialog?.draw(into: &canvas)
    tasksDialog?.draw(into: &canvas)
    sectionDialog?.draw(into: &canvas)
    let paletteCaret = palette?.draw(into: &canvas)
    // The permission prompt is drawn last: a tool waits on it, so it stays on top of the other dialogs.
    permissionPrompt?.draw(into: &canvas)
    let questionCaret = questionPrompt?.draw(into: &canvas)
    stopDialog?.draw(into: &canvas)
    if dialogOpen() {
        caret = nil
    }
    if let pickerCaret, manager == nil, sectionDialog == nil,
       permissionPrompt == nil, questionPrompt == nil, stopDialog == nil {
        caret = pickerCaret
    }
    if let models, reasoning == nil, sectionDialog == nil, permissionPrompt == nil, questionPrompt == nil {
        caret = models.caret(width: cols, height: rows)
    }
    if palette != nil, permissionPrompt == nil, questionPrompt == nil, stopDialog == nil {
        caret = paletteCaret
    }
    if let questionCaret, permissionPrompt == nil, stopDialog == nil {
        caret = questionCaret
    }
    shownCanvas = canvas
    drawPointer(into: &canvas)
    shownCanvas = canvas
    selection?.highlight(&canvas)
    if let contextMenu {
        contextMenu.draw(into: &canvas)
        caret = nil
    }
    terminal.paint(canvas, caret: caret)
    terminal.setTitle(windowTitle())
}

// Consume input in order and draw the resulting state once for a burst of keys or run updates.
var repaintNeeded = false
var repaintQueued = false
@MainActor func requestRepaint() {
    repaintNeeded = true
    guard !repaintQueued else { return }
    repaintQueued = true
    terminal.enqueueRepaint()
}

/// Whether a dialog is drawn over the tab, which takes the keys and the cursor.
@MainActor func dialogOpen() -> Bool {
    picker != nil || settings != nil || permissions != nil || capabilities != nil || models != nil || memories != nil
        || reasoning != nil || authDialog != nil || keysDialog != nil || goalDialog != nil || tasksDialog != nil || sectionDialog != nil || permissionPrompt != nil
        || questionPrompt != nil || stopDialog != nil || palette != nil
}

/// Copies the selection, if it holds any text, and says so on the status row. Returns whether it copied.
@MainActor func copySelection() -> Bool {
    guard let shownCanvas else { return false }
    let (cols, rows) = terminal.size
    guard shownCanvas.width == cols, shownCanvas.height == rows else { return false }
    let text: String
    if let transcriptSelection, let session,
       let viewport = mouseTranscriptViewport(width: cols, height: rows, now: shownAt),
       viewport.hasSameTranscript(as: transcriptSelection.source) {
        text = session.transcriptText(selected: transcriptSelection.range, viewport: viewport, now: shownAt)
    } else {
        text = selection?.text(in: shownCanvas) ?? ""
    }
    guard !text.isEmpty else { return false }
    terminal.copy(text)
    notice = "Copied \(text.count) character\(text.count == 1 ? "" : "s")"
    return true
}

@MainActor func hasMouseSelection() -> Bool {
    (transcriptSelection?.range ?? selection)?.isEmpty == false
}

@MainActor func mouseTranscriptViewport(width: Int, height: Int, now: Date) -> SessionScreen.TranscriptViewport? {
    guard place == .session, !dialogOpen() else { return nil }
    return session?.transcriptViewport(width: width, height: height, now: now)
}

/// Advances the window under a held pointer. Wheel events use the same remapping with their usual three-row step.
@MainActor func scrollTranscriptDrag(wheel: Int? = nil) -> Bool {
    guard selecting, var current = transcriptSelection, let pointer = current.pointer,
          contextMenu == nil, var shown = session else { return false }
    let time = ContinuousClock.now
    if wheel == nil {
        guard let next = current.nextScroll, time >= next else { return false }
        current.nextScroll = time + dragScrollInterval
    }
    let now = Date()
    let (cols, rows) = terminal.size
    guard shownCanvas?.width == cols, shownCanvas?.height == rows,
          let viewport = mouseTranscriptViewport(width: cols, height: rows, now: now),
          viewport.hasSameTranscript(as: current.source) else { return false }
    let lines: Int
    if let wheel {
        lines = wheel
    } else {
        if pointer.row <= viewport.rows.lowerBound {
            lines = -1
        } else if pointer.row >= viewport.rows.upperBound - 1 {
            lines = 1
        } else {
            return false
        }
    }
    let moved = shown.scrollTranscriptSelection(by: lines, from: viewport)
    let oldHead = current.range.head
    current.range.head = moved.transcriptPoint(at: pointer)
    transcriptSelection = current
    session = shown
    if moved != viewport || current.range.head != oldHead { requestRepaint() }
    return true
}

/// A mouse press, drag or release. A left drag selects the text under it and copies it on release; a double click selects a
/// word and a triple click a line. A plain click switches or closes a tab, or opens and shuts a tool row. Returns whether
/// the screen changed.
@MainActor func handleMouse(_ mouse: MouseEvent) async -> Bool {
    let point = ScreenSelection.Point(row: mouse.row, column: mouse.column)
    guard let canvas = shownCanvas else { return false }
    if var menu = contextMenu {
        switch mouse.kind {
        case .move, .drag:
            let moved = menu.hover(row: point.row, column: point.column, width: canvas.width, height: canvas.height)
            contextMenu = menu
            return moved
        case .press:
            let action = menu.action(atRow: point.row, column: point.column, width: canvas.width, height: canvas.height)
            closeContextMenu()
            if let action { await perform(action) }
            return true
        case .release:
            return false
        }
    }
    if mouse.kind == .move { return movePointer(to: point) }
    if scrubbing {
        if mouse.kind == .release { scrubbing = false }
        guard mouse.kind == .drag, var shown = session else { return false }
        pointerAt = point
        shown.scrub(toRow: point.row, width: canvas.width, height: canvas.height)
        session = shown
        return true
    }
    switch (mouse.button, mouse.kind) {
    case (.right, .press):
        // Right-clicking inside the selection keeps it; anywhere else lets it go.
        selecting = false
        if let current = selection, !current.isEmpty,
           current.columns(row: point.row, width: canvas.width)?.contains(point.column) != true {
            selection = nil
        }
        let (cols, rows) = terminal.size
        let onSession = place == .session && !dialogOpen()
        if let current = transcriptSelection {
            if let viewport = mouseTranscriptViewport(width: cols, height: rows, now: shownAt), viewport.contains(point) {
                let hit = viewport.transcriptPoint(at: point)
                if current.range.columns(row: hit.row, width: viewport.columns.count)?.contains(hit.column) != true {
                    transcriptSelection = nil
                }
            } else {
                transcriptSelection = nil
            }
        }
        let message = onSession ? session?.message(atRow: point.row, width: cols, height: rows) : nil
        contextMenu = ContextMenu(row: point.row, column: point.column, message: message,
                                  hasSelection: hasMouseSelection(),
                                  canPaste: onSession && session != nil && Clipboard.canRead())
        return true
    case (.left, .press):
        if place == .session, !dialogOpen(), var shown = session,
           case .trail = shown.pointerTarget(row: point.row, column: point.column,
                                             width: canvas.width, height: canvas.height)?.action {
            clearMouseSelection()
            shown.scrub(toRow: point.row, width: canvas.width, height: canvas.height)
            session = shown
            pointerAt = point
            scrubbing = true
            return true
        }
        let now = Date()
        var count = 1
        if let last = lastClick, last.point == point, now.timeIntervalSince(last.time) < 0.4 { count = last.count % 3 + 1 }
        lastClick = (point, now, count)
        let hadSelection = hasMouseSelection()
        clearMouseSelection()
        switch count {
        case 2: selection = .word(at: point, in: canvas)
        case 3: selection = .line(point.row, in: canvas)
        default:
            if let viewport = mouseTranscriptViewport(width: canvas.width, height: canvas.height, now: shownAt),
               viewport.contains(point) {
                let anchor = viewport.transcriptPoint(at: point)
                transcriptSelection = TranscriptMouseSelection(source: viewport, range: ScreenSelection(anchor: anchor, head: anchor))
            } else {
                selection = ScreenSelection(anchor: point, head: point)
            }
        }
        selecting = count == 1
        if count > 1 { _ = copySelection() }
        return count > 1 || hadSelection
    case (.left, .drag):
        if selecting, var current = transcriptSelection,
           let viewport = mouseTranscriptViewport(width: canvas.width, height: canvas.height, now: shownAt) {
            let oldHead = current.range.head
            current.range.head = viewport.transcriptPoint(at: point)
            current.pointer = point
            if point.row <= viewport.rows.lowerBound || point.row >= viewport.rows.upperBound - 1 {
                current.nextScroll = current.nextScroll ?? ContinuousClock.now + dragScrollInterval
            } else {
                current.nextScroll = nil
            }
            transcriptSelection = current
            return current.range.head != oldHead
        }
        guard selecting, var current = selection else { return false }
        let clamped = ScreenSelection.Point(row: min(max(point.row, 0), canvas.height - 1),
                                            column: min(max(point.column, 0), canvas.width - 1))
        guard current.head != clamped else { return false }
        current.head = clamped
        selection = current
        return true
    case (_, .release) where selecting:
        selecting = false
        if transcriptSelection?.pointer != nil { lastClick = nil }
        if hasMouseSelection() { return copySelection() }
        let dragged = transcriptSelection?.pointer != nil
        clearMouseSelection()
        if dragged { return false }
        return await click(at: point)
    default:
        return false
    }
}

@MainActor func closeContextMenu() {
    contextMenu = nil
}

@MainActor func clearMouseSelection() {
    selection = nil
    transcriptSelection = nil
    selecting = false
}

/// Mouse endpoints and menus belong to the layout in which they were opened.
@MainActor func discardMouseState() {
    clearMouseSelection()
    scrubbing = false
    lastClick = nil
    if contextMenu != nil { closeContextMenu() }
}

/// Runs a context menu item.
@MainActor func perform(_ action: ContextMenu.Action) async {
    switch action {
    case .copyMessage(let text):
        terminal.copy(text)
        notice = "Copied the message"
    case .copySelection:
        _ = copySelection()
    case .paste:
        if let text = Clipboard.read() { _ = await handleKey(.edit(.paste(text))) }
    case .clearSelection:
        clearMouseSelection()
    }
}

/// A key while the context menu is open: it moves through the items, picks one, or closes the menu.
@MainActor func handleMenuKey(_ input: InputKey) async {
    guard var menu = contextMenu, let key = modalKey(input) else { return }
    let outcome = menu.handle(key)
    contextMenu = menu
    switch outcome {
    case .keep: break
    case .close: closeContextMenu()
    case .pick(let action):
        closeContextMenu()
        await perform(action)
    }
}

/// A click inside an open dialog: selects the row under the pointer, and for menu-like choices activates it through the key
/// path so a click and Enter cannot differ. Returns whether a dialog took the click; a click outside the topmost dialog is
/// swallowed so it cannot reach a dialog behind it or the tab underneath.
@MainActor func clickDialog(row: Int, column: Int, width: Int, height: Int) async -> Bool {
    if stopDialog != nil { return false }
    if let prompt = permissionPrompt {
        guard let decision = prompt.click(row: row, column: column, width: width, height: height) else { return false }
        harness.permissions.resolve(prompt.request.id, decision)
        _ = syncPrompts()
        return true
    }
    if let question = questionPrompt {
        guard let index = question.click(row: row, column: column, width: width, height: height),
              question.question.options.indices.contains(index) else { return false }
        harness.questions.resolve(question.question.id, question.question.options[index])
        _ = syncPrompts()
        return true
    }
    if var dialog = palette {
        guard dialog.click(row: row, column: column, width: width, height: height) else { return false }
        palette = dialog
        _ = await handleKey(.code(13))
        return true
    }
    if var dialog = manager {
        guard dialog.click(row: row, column: column, width: width, height: height) else { return false }
        manager = dialog
        return true
    }
    if sectionDialog != nil || keysDialog != nil || tasksDialog != nil { return false }
    if var dialog = memories {
        guard dialog.click(row: row, column: column, width: width, height: height) else { return false }
        memories = dialog
        return true
    }
    if var dialog = models {
        guard dialog.click(row: row, column: column, width: width, height: height) else { return false }
        models = dialog
        _ = await handleKey(.code(13))
        return true
    }
    if var dialog = goalDialog {
        guard dialog.click(row: row, column: column, width: width, height: height) else { return false }
        goalDialog = dialog
        _ = await handleKey(.code(13))
        return true
    }
    if var dialog = authDialog {
        guard dialog.click(row: row, column: column, width: width, height: height) else { return false }
        authDialog = dialog
        return true
    }
    if var dialog = reasoning {
        guard dialog.click(row: row, column: column, width: width, height: height) else { return false }
        reasoning = dialog
        _ = await handleKey(.code(13))
        return true
    }
    if var dialog = capabilities {
        guard dialog.click(row: row, column: column, width: width, height: height) else { return false }
        capabilities = dialog
        _ = await handleKey(.code(13))
        return true
    }
    if var dialog = permissions {
        guard dialog.click(row: row, column: column, width: width, height: height) else { return false }
        permissions = dialog
        _ = await handleKey(.code(13))
        return true
    }
    if var dialog = settings {
        guard dialog.click(row: row, column: column, width: width, height: height) else { return false }
        settings = dialog
        _ = await handleKey(.code(13))
        return true
    }
    if var dialog = picker {
        guard dialog.click(row: row, column: column, width: width, height: height) else { return false }
        picker = dialog
        _ = await handleKey(.code(13))
        return true
    }
    return false
}

/// The dialog row under the pointer, in the same top-to-bottom order the keys use, so hover always names the dialog that
/// would take a click. Nil while the pointer is off a selectable row or over a dialog that takes no clicks.
@MainActor func dialogHoverTarget(row: Int, column: Int, width: Int, height: Int) -> DialogPointerTarget? {
    func target(_ columns: Range<Int>?) -> DialogPointerTarget? {
        columns.map { DialogPointerTarget(row: row, columns: $0) }
    }
    if stopDialog != nil { return nil }
    if let prompt = permissionPrompt {
        return target(prompt.hoverColumns(row: row, column: column, width: width, height: height))
    }
    if let question = questionPrompt {
        return target(question.hoverColumns(row: row, column: column, width: width, height: height))
    }
    if let dialog = palette { return target(dialog.hoverColumns(row: row, column: column, width: width, height: height)) }
    if let dialog = manager { return target(dialog.hoverColumns(row: row, column: column, width: width, height: height)) }
    if sectionDialog != nil || keysDialog != nil || tasksDialog != nil { return nil }
    if let dialog = memories { return target(dialog.hoverColumns(row: row, column: column, width: width, height: height)) }
    if let dialog = models { return target(dialog.hoverColumns(row: row, column: column, width: width, height: height)) }
    if let dialog = goalDialog { return target(dialog.hoverColumns(row: row, column: column, width: width, height: height)) }
    if let dialog = authDialog { return target(dialog.hoverColumns(row: row, column: column, width: width, height: height)) }
    if let dialog = reasoning { return target(dialog.hoverColumns(row: row, column: column, width: width, height: height)) }
    if let dialog = capabilities { return target(dialog.hoverColumns(row: row, column: column, width: width, height: height)) }
    if let dialog = permissions { return target(dialog.hoverColumns(row: row, column: column, width: width, height: height)) }
    if let dialog = settings { return target(dialog.hoverColumns(row: row, column: column, width: width, height: height)) }
    if let dialog = picker { return target(dialog.hoverColumns(row: row, column: column, width: width, height: height)) }
    return nil
}

/// A plain click: an open dialog takes it first, then the tab row switches to the tab under it or closes it at its ×, a listed
/// entry of the palette, the picker or a dialog is chosen, and on the session tab the control under the pointer acts.
@MainActor func click(at point: ScreenSelection.Point) async -> Bool {
    let (cols, rows) = terminal.size
    if await clickDialog(row: point.row, column: point.column, width: cols, height: rows) { return true }
    guard !dialogOpen() else { return false }
    if point.row == 0, cols >= 70 {
        let tabs = workbenchTabs()
        guard let hit = WorkbenchChrome.tabHit(column: point.column, width: cols, tabs: tabs) else { return false }
        let places = TabOrder.places(diffCount: diffs.count, hasFiles: files != nil)
        guard places.indices.contains(hit.index) else { return false }
        place = places[hit.index]
        if hit.close { moveTab(.close) }
        return true
    }
    if place == .session, session == nil {
        switch welcomeControl(at: point)?.action {
        case .openSession(let id): await resumeRecent(id)
        case .send: if !welcome.draft.isEmpty { _ = await handleKey(.code(13)) }
        case .model: await openModelPicker()
        default: return false
        }
        return true
    }
    guard place == .session, var shown = session else { return false }
    shown.notice = notice
    let target = shown.pointerTarget(row: point.row, column: point.column, width: cols, height: rows)
    switch target?.action {
    case .newSession:
        startNewConversation()
    case .openSession(let id):
        await resumeRecent(id)
    case .send:
        shown.focusComposer()
        session = shown
        if composerHasText() { _ = await handleKey(.code(13)) }
    case .stop:
        stopRun()
    case .model:
        await openModelPicker()
    case .latest:
        shown.followLatest()
        session = shown
    case .trail:
        return true
    case .disclosure, nil:
        if shown.click(row: point.row, column: point.column, width: cols, height: rows) {
            session = shown
            return true
        }
        guard row(point.row, isInComposerOf: rows) else { return false }
        shown.focusComposer()
        session = shown
    }
    return true
}

/// The composer's rows are the ones just above the status and hint rows.
private func row(_ row: Int, isInComposerOf height: Int) -> Bool {
    row >= height - 5 && row < height - 1
}

/// The send arrow, recent sessions and footer model use the same positions for hover and click.
@MainActor func welcomeControl(at point: ScreenSelection.Point)
    -> (action: SessionScreen.PointerTarget.Action, columns: Range<Int>)? {
    let (cols, rows) = terminal.size
    return welcome.control(row: point.row, column: point.column, width: cols, height: rows)
}

@MainActor func workbenchTabs() -> [YeetTUIScreens.WorkbenchTab] {
    WorkbenchChrome.tabs(sessionTitle: sessionTabTitle(), diffTitles: diffs.map(\.title), active: place, hasFiles: files != nil)
}

/// Records where the pointer is. Returns whether what it is over changed, which is when the screen needs painting again.
@MainActor func movePointer(to point: ScreenSelection.Point) -> Bool {
    let previous = pointerAt
    pointerAt = point
    let (cols, rows) = terminal.size
    // An open dialog lights the row under the pointer with its own hover surface.
    if dialogOpen() {
        return dialogHoverTarget(row: point.row, column: point.column, width: cols, height: rows) != dialogPointer
    }
    if point.row == 0 || previous?.row == 0 { return tabColumns(at: previous) != tabColumns(at: point) }
    if place == .session, session == nil {
        let current = welcomeControl(at: point)
        let old = previous.flatMap { welcomeControl(at: $0) }
        return current?.columns != old?.columns || (current != nil && point.row != previous?.row)
    }
    let target = place == .session && !dialogOpen()
        ? session?.pointerTarget(row: point.row, column: point.column, width: cols, height: rows) : nil
    return target != pointerTarget
}

/// The columns of the tab under `point`, which light up while the pointer is on it.
@MainActor func tabColumns(at point: ScreenSelection.Point?) -> Range<Int>? {
    let cols = terminal.size.columns
    guard let point, point.row == 0, cols >= 70, !dialogOpen() else { return nil }
    let tabs = workbenchTabs()
    func index(_ column: Int) -> Int? { WorkbenchChrome.tabHit(column: column, width: cols, tabs: tabs)?.index }
    guard let hit = index(point.column) else { return nil }
    var lower = point.column, upper = point.column + 1
    while lower > 0, index(lower - 1) == hit { lower -= 1 }
    while upper < cols, index(upper) == hit { upper += 1 }
    return lower..<upper
}

/// Lights what the pointer is over, and beside a mark on the trail shows the prompt it stands for.
@MainActor func drawPointer(into canvas: inout ScreenCanvas) {
    pointerTarget = nil
    guard let pointerAt, contextMenu == nil, !dialogOpen() else { return }
    if let columns = tabColumns(at: pointerAt) {
        canvas.restyle(row: 0, columns: columns) { $0.background = .selected }
        return
    }
    if place == .session, session == nil, let control = welcomeControl(at: pointerAt) {
        canvas.restyle(row: pointerAt.row, columns: control.columns) { $0.background = .selected }
        return
    }
    guard place == .session, let session, !selecting,
          let target = session.pointerTarget(row: pointerAt.row, column: pointerAt.column,
                                             width: canvas.width, height: canvas.height) else { return }
    pointerTarget = target
    switch target.action {
    case .latest:
        canvas.restyle(row: target.row, columns: target.columns) { $0.isUnderlined = true }
    case .trail(let prompt):
        canvas.restyle(row: target.row, columns: target.columns) { $0.background = .selected }
        guard let prompt, let line = prompt.split(whereSeparator: \.isNewline).first else { return }
        let room = min(48, target.columns.lowerBound - 4)
        guard room >= 8 else { return }
        let label = " " + ScreenText.fit(String(line), room - 2) + " "
        canvas.write(label, row: target.row, column: target.columns.lowerBound - 1 - ScreenText.columns(of: label),
                     style: .selected)
    default:
        canvas.restyle(row: target.row, columns: target.columns) { $0.background = .selected }
    }
}

/// Stops the run this TUI owns, as Ctrl+C and the composer's ■ do.
@MainActor func stopRun() {
    lastStopRequest = .now
    stopDialog = nil
    if contextMenu != nil { closeContextMenu() }
    runner.cancel()
    notice = "Stopping run…"
}

/// Quits the TUI, or asks first when a reply is running: quitting stops that reply, so the stop confirmation opens instead.
@MainActor func requestQuit() -> LoopFlow {
    guard runner.isBusy else { return .quit }
    stopDialog = StopConfirmDialog()
    return .keep
}

/// Handles one key that the loop did not take as a run update, a tick or a resize. Modal dialogs take the keys first, then the
/// tab keys, then the tab shown.
@MainActor func handleKey(_ input: InputKey) async -> LoopFlow {
    var code = input

    // The stop confirmation takes every key while it is open. Its yes ends the TUI, and its no closes it and the reply goes on.
    if let dialog = stopDialog {
        if let key = modalKey(code), let answer = dialog.handle(key) {
            stopDialog = nil
            if answer == .stop { return .quit }
        }
        return .keep
    }
    // The permission prompt takes every key while a tool waits on it.
    if let prompt = permissionPrompt {
        if let key = modalKey(code) {
            if let decision = prompt.handle(key) {
                harness.permissions.resolve(prompt.request.id, decision)
            } else {
                let (cols, rows) = terminal.size
                permissionPrompt?.scroll(key, width: cols, height: rows)
            }
        }
        _ = syncPrompts()
        return .keep
    }
    // The question prompt takes the keys next: Esc dismisses it, and the answer goes back to the asking tool.
    if let question = questionPrompt {
        let (cols, rows) = terminal.size
        if let key = modalKey(code), let outcome = questionPrompt?.handle(key, width: cols, height: rows) {
            switch outcome {
            case .answer(let answer): harness.questions.resolve(question.question.id, answer)
            case .dismiss: harness.questions.resolve(question.question.id, nil)
            }
        }
        _ = syncPrompts()
        return .keep
    }
    if var open = palette {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key)
        palette = open
        switch outcome {
        case .keep: break
        case .close: palette = nil
        case .pick(let target):
            palette = nil
            switch target {
            case .run(let command):
                _ = await runCommand(command)
            case .compose(let text):
                return await handleKey(.edit(.paste(text)))
            case .session(let id):
                let item = sessions.first { $0.id == id }
                session = await openSession(
                    id, title: item?.title ?? "", model: item?.model ?? "",
                    storedMessageCount: item?.messageCount ?? 0, updatedAt: item?.updatedAt)
                place = .session
            case .model(let id):
                do { notice = try await applyModel(id) } catch { notice = "Could not switch the model: \(error)" }
            case .file(let path):
                return await handleKey(.edit(.paste("@" + path + " ")))
            }
        }
        return .keep
    }
    // F1 opens the key reference over the tab.
    if case .code(helpKeyCode) = code, !dialogOpen() {
        await openSection(.help)
        return .keep
    }
    // Ctrl+P opens the command palette over the tab.
    if case .code(16) = code, !dialogOpen() {
        let cachedModels = await harness.availableModels(
            (try? ConfigStore(directory: configDirectory).modelCatalogCache()) ?? []).map(\.id)
        palette = CommandPalette(sessions: sessions.map { ($0.id, $0.title) }, models: cachedModels, searchesFiles: true)
        return .keep
    }
    if var open = manager {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key, currentSessionID: session?.sessionID)
        manager = open
        switch outcome {
        case .keep:
            break
        case .close:
            manager = nil
        case .rename, .move, .delete:
            manager = nil
            notice = await applySessionChange(outcome)
            await refreshSessions()
            picker?.reload(await sessionPickerItems())
            if case .rename(let id, let title) = outcome, session?.sessionID == id {
                session = await openSession(
                    id, title: title, model: "",
                    storedMessageCount: sessions.first { $0.id == id }?.messageCount ?? 0,
                    updatedAt: sessions.first { $0.id == id }?.updatedAt)
            }
        }
        return .keep
    }
    if var open = sectionDialog {
        guard let key = modalKey(code) else { return .keep }
        switch open.handle(key) {
        case .close:
            sectionDialog = nil
            sectionWindow = nil
        case .refresh:
            if sectionWindow == .status { planUsage = [:] }
            if let window = sectionWindow { open.update(await sections(for: window)) }
            sectionDialog = open
        case .keep: sectionDialog = open
        }
        return .keep
    }
    if var open = memories {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key)
        memories = open
        switch outcome {
        case .keep:
            break
        case .close:
            memories = nil
        case .delete(let id, let revision):
            do {
                let message = try await deleteMemory(id: id, revision: revision)
                memories = await openMemories(notice: message)
            } catch {
                memories?.fail("\(error)")
            }
        }
        return .keep
    }
    if var open = models {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key)
        models = open
        switch outcome {
        case .keep:
            break
        case .close:
            closeModelPicker()
        case .choose(let id):
            do {
                let message = try await applyModel(id)
                closeModelPicker()
                notice = message
                settings?.reload(await settingsSnapshot(), notice: message)
            } catch {
                models?.fail("\(error)")
            }
        }
        return .keep
    }
    if var open = keysDialog {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key)
        keysDialog = open
        let store = RemoteAccessKeyStore(configDirectory: configDirectory)
        do {
            switch outcome {
            case .keep: break
            case .close: keysDialog = nil
            case .create(let name, let permissions, let workspaces, let days):
                let made = try store.create(name: name, permissions: permissions, workspaces: workspaces, expiresInDays: days)
                keysDialog?.created(try store.list(), secret: made.secret, owner: made.ownerSecret)
            case .revoke(let id):
                try store.revoke(id)
                keysDialog?.reload(try store.list(), notice: "Key revoked")
            case .copy(let secret):
                terminal.copy(secret)
            }
        } catch { keysDialog?.fail(String(describing: error)) }
        return .keep
    }
    if var open = tasksDialog {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key)
        tasksDialog = open
        switch outcome {
        case .keep: break
        case .close: tasksDialog = nil
        case .refresh:
            if let tasks = try? TaskStore(directory: configDirectory).list() { tasksDialog?.reload(tasks) }
        case .apply(let action):
            do {
                let store = try TaskStore(directory: configDirectory)
                try store.apply(action)
                tasksDialog?.reload(try store.list(), notice: "Task updated", saved: true)
            } catch {
                tasksDialog?.fail(String(describing: error))
            }
        }
        return .keep
    }
    if var open = goalDialog {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key)
        goalDialog = open
        switch outcome {
        case .keep: break
        case .close: goalDialog = nil
        case .apply(let mode):
            do {
                notice = try await applyGoal(mode)
                goalDialog = nil
            } catch {
                goalDialog?.fail("\(error)")
            }
        }
        return .keep
    }
    if var open = authDialog {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key)
        authDialog = open
        await applyAuth(outcome)
        return .keep
    }
    if var open = reasoning {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key)
        reasoning = open
        switch outcome {
        case .keep:
            break
        case .close:
            reasoning = nil
        case .apply(let level):
            do {
                let message = try applyReasoning(level)
                reasoning = nil
                notice = message
                settings?.reload(await settingsSnapshot(), notice: message)
            } catch {
                reasoning?.fail("\(error)")
            }
        }
        return .keep
    }
    if var open = capabilities {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key)
        capabilities = open
        switch outcome {
        case .keep:
            break
        case .close:
            capabilities = nil
        case .refresh:
            capabilities = openCapabilities()
        case .toggle(let id, let enabled):
            do {
                let saved = try applyCapabilities(id: id, enabled: enabled)
                let state = id.hasPrefix("skill:") ? (enabled ? "attached" : "lazy") : (enabled ? "on" : "off")
                capabilities?.reload(disabled: saved.disabled, attached: saved.attached ?? [],
                                     notice: "\(id) is \(state) for this project.")
            } catch {
                capabilities?.fail("\(error)")
            }
        }
        return .keep
    }
    if var open = permissions {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key)
        permissions = open
        switch outcome {
        case .keep:
            break
        case .close:
            permissions = nil
        case .refresh:
            permissions = openPermissions()
        case .apply(let preset):
            do {
                let message = try applyPermissions(preset)
                permissions?.reload(preset.policy, notice: message)
            } catch {
                permissions?.fail("\(error)")
            }
        }
        return .keep
    }
    if var open = settings {
        guard let key = modalKey(code) else { return .keep }
        let outcome = open.handle(key)
        settings = open
        switch outcome {
        case .keep:
            break
        case .close:
            settings = nil
        case .refresh:
            settings?.reload(await settingsSnapshot())
        case .apply(let change):
            do {
                let message = try applySettingsChange(change)
                applyTheme()
                settings?.reload(await settingsSnapshot(), notice: message)
            } catch {
                settings?.fail("\(error)")
            }
        case .openPermissions:
            permissions = openPermissions()
        case .openCapabilities:
            capabilities = openCapabilities()
        case .openReasoning:
            reasoning = openReasoning()
        case .openModels:
            await openModelPicker()
        case .openAuthentication:
            authDialog = AuthDialog(rows: authRows())
        case .openCustomProviders:
            await openSection(.providers)
        case .openMemories:
            memories = await openMemories()
        }
        return .keep
    }
    if var dialog = picker {
        guard let key = modalKey(code) else { return .keep }
        let (cols, rows) = terminal.size
        let outcome = dialog.handle(key, width: cols, height: rows)
        picker = dialog
        switch outcome {
        case .keep:
            break
        case .close:
            picker = nil
        case .newSession:
            picker = nil
            session = nil
            place = .session
        case .manage(let id):
            if let item = dialog.items.first(where: { $0.id == id }) {
                manager = SessionManagerDialog(
                    id: id, title: SessionsDialog.displayTitle(item.title), workspaces: await knownWorkspacePaths())
            }
        case .open(let id):
            picker = nil
            let item = dialog.items.first { $0.id == id }
            session = await openSession(
                id, title: item?.title ?? "", model: item?.model ?? "",
                storedMessageCount: item?.messageCount ?? 0, updatedAt: item?.updatedAt)
            place = .session
        }
        return .keep
    }
    // Ctrl+W deletes a word while the composer has text, as readline does, and closes the tab otherwise.
    if case .code(23) = code, place == .session, composerHasText() {
        code = .edit(.deleteWordBackward)
    }
    if let tab = tabKey(code) {
        moveTab(tab)
        return .keep
    }
    guard let key = screenKey(code) else { return .keep }
    if key == .newConversation {
        startNewConversation()
        return .keep
    }
    switch place {
    case .session:
        if var current = session {
            switch current.handle(key, width: terminal.size.columns, height: terminal.size.rows) {
            case .quit:
                session = current
                return requestQuit()
            case .copyMessage(let text):
                await perform(.copyMessage(text))
            case .stay:
                break
            }
            if let prompt = current.takeSubmitRequest() {
                // `/new` is handled here, before the write-back below, so it is not undone by it.
                if prompt == "/new" {
                    // The command is spent, so it is not left as this conversation's draft.
                    current.clearDraft()
                    session = current
                    startNewConversation()
                    return .keep
                }
                await submit(prompt, into: &current)
            }
            session = current
        } else {
            if let id = welcome.handle(key, width: terminal.size.columns, height: terminal.size.rows) {
                await resumeRecent(id)
            }
            if let prompt = welcome.takeSubmitRequest() {
                if prompt == "/new" {
                    startNewConversation()
                } else {
                    await submitWelcome(prompt)
                }
            }
        }
    case .diff(let index):
        guard diffs.indices.contains(index) else { break }
        let (columns, rows) = terminal.size
        if diffs[index].handle(key, width: columns, height: rows) {
            place = .session
        } else if let file = diffs[index].takeFileRequest() {
            // Enter or `o` on a changed file opens its folder in Files with the file selected, from the diff's own repository.
            let root = URL(fileURLWithPath: diffs[index].root)
            files = FilesScreen(
                workspace: shownWorkspace.path, git: diffs[index].snapshot ?? GitSnapshot.load(workspace: root), revealing: file)
            place = .files
        }
    case .files:
        switch key {
        case .escape:
            place = .session
        case .character("?"):
            sectionDialog = FilesScreen.navigationHelp()
        default:
            files?.handle(key)
        }
    }
    return .keep
}

/// Whether the shown composer has focus and text, so Ctrl+W edits it rather than closing the tab.
/// Ctrl-C with no run to stop and nothing selected. It closes what is open, else clears the draft, keeping it for ↑, else
/// asks for a second press and quits on it.
@MainActor func interruptWhileIdle() async -> LoopFlow {
    // A press that was meant to stop a run can land just after the run has settled.
    if let stopped = lastStopRequest, ContinuousClock.now - stopped < .seconds(1) { return .keep }
    if contextMenu != nil {
        closeContextMenu()
        return .keep
    }
    if dialogOpen() || manager != nil { return await handleKey(.code(27)) }
    if place == .session, var shown = session, !shown.draft.isEmpty {
        promptHistory.append(shown.draft.text)
        shown.remember(shown.draft.text)
        welcome.remember(shown.draft.text)
        shown.clearDraft()
        session = shown
        notice = draftClearedNotice
        return .keep
    }
    if place == .session, session == nil, !welcome.draft.isEmpty {
        promptHistory.append(welcome.draft.text)
        welcome.remember(welcome.draft.text)
        welcome.clearDraft()
        notice = draftClearedNotice
        return .keep
    }
    // The second press counts while the first one's notice is still on screen.
    if notice == quitAgainNotice { return .quit }
    notice = quitAgainNotice
    return .keep
}

@MainActor func composerHasText() -> Bool {
    if let session { return session.focus == .composer && !session.draft.isEmpty }
    return !welcome.draft.isEmpty
}

mailbox.onPost = { [terminal] in terminal.wake() }
harness.permissions.setChangeHandler { [terminal] in terminal.wake() }
diffMailbox.onPost = { [terminal] in terminal.wake() }
extensionMailbox.onPost = { [terminal] in terminal.wake() }
extensionHost?.setActionHandler { extensionMailbox.post($0) }

/// Starts the git reads the diff tabs asked for while they handled a key or took a result.
@MainActor func startDiffLoads() {
    for index in diffs.indices {
        for load in diffs[index].takeLoads() { diffMailbox.run(load) }
    }
}
redraw()
WorkspaceFiles.shared.load(root: workspace)
scheduler.start()
/// Set when Ctrl-D leaves the loop while a reply runs, so the run is detached rather than stopped.
var detach = false
// Motion is reported with no button held, so what the pointer is over can light up.
terminal.setMouseMotion(true)
loop: for await input in terminal.inputs {
    switch input {
    case .repaint:
        repaintQueued = false
        if repaintNeeded { redraw() }
    case .wake:
        let updates = mailbox.drain()
        for update in updates {
            await apply(update.update, serial: update.serial)
        }
        var changed = !updates.isEmpty
        for result in diffMailbox.drain() {
            // A tab closed while its read ran matches nothing.
            for index in diffs.indices where diffs[index].receive(result) { changed = true }
        }
        changed = syncPrompts() || changed
        changed = await applyExtensionActions() || changed
        _ = scrollTranscriptDrag()
        // The stop confirmation has nothing to confirm once its reply has ended.
        if stopDialog != nil && !runner.isBusy {
            stopDialog = nil
            changed = true
        }
        // The ages on the screen count up while it is idle, so it redraws once a second. The shown session's run is checked then too.
        let second = Int(Date().timeIntervalSince1970)
        if second != lastTickSecond {
            lastTickSecond = second
            if runner.isBusy, let id = session?.sessionID, let usage = await runner.usage(for: id) {
                session?.usage = usage
            }
            _ = await followRunState()
            _ = expireNotice()
            // An open Tasks dialog follows the scheduler: states, last results and next runs change as tasks run.
            if second % 2 == 0, tasksDialog?.stage == .browse, let tasks = try? TaskStore(directory: configDirectory).list() {
                let kept = tasksDialog?.notice
                tasksDialog?.reload(tasks, notice: kept)
                tasksDialog?.host = schedulerHost()
            }
            if let window = sectionWindow, window == .status || window == .workspace {
                sectionDialog?.update(await sections(for: window))
            }
            changed = true
        }
        // A live run spins its tool rows: about twelve frames a second, unless motion is reduced.
        if runner.isBusy && !SessionScreen.reducedMotion {
            let frame = Int(Date().timeIntervalSinceReferenceDate * 12)
            if frame != lastSpinnerFrame {
                lastSpinnerFrame = frame
                changed = true
            }
        }
        if changed { requestRepaint() }
    case .key(3):
        if hasMouseSelection() && repaintNeeded { redraw() }
        let copied = copySelection()
        // An empty or invalidated selection leaves Ctrl-C available to the normal interrupt handling.
        clearMouseSelection()
        if copied {
            if contextMenu != nil { closeContextMenu() }
            redraw()
            break
        }
        guard runner.isBusy else {
            if await interruptWhileIdle() == .quit { break loop }
            requestRepaint()
            continue
        }
        stopRun()
        requestRepaint()
    case .key(let code) where contextMenu != nil:
        await handleMenuKey(.code(code))
        requestRepaint()
    case .edit(let key) where contextMenu != nil:
        await handleMenuKey(.edit(key))
        requestRepaint()
    case .key(4):
        // Ctrl-D detaches while a reply runs, which then carries on in the background, and quits when nothing runs.
        detach = runner.isBusy
        break loop
    case .key(let code):
        if let key = screenKey(code), key == .wheelUp || key == .wheelDown,
           scrollTranscriptDrag(wheel: key == .wheelUp ? -3 : 3) { break }
        clearMouseSelection()
        if notice == quitAgainNotice { notice = nil }
        if await handleKey(.code(code)) == .quit { break loop }
        requestRepaint()
    case .edit(let key):
        clearMouseSelection()
        if notice == quitAgainNotice { notice = nil }
        if await handleKey(.edit(key)) == .quit { break loop }
        requestRepaint()
    case .mouse(let mouse):
        // Hit testing uses the canvas and its layout for the current view state.
        let (cols, rows) = terminal.size
        if repaintNeeded || shownCanvas?.width != cols || shownCanvas?.height != rows { redraw() }
        if await handleMouse(mouse) {
            // Pointer motion only moves the highlight: a run of motion events paints once, for the last position. A press,
            // drag or release answers at once.
            if mouse.kind == .move { requestRepaint() } else { redraw() }
        }
    case .resize:
        pointerAt = nil
        discardMouseState()
        terminal.invalidate()
        redraw()
    case .background(let color):
        terminalBackground = color
        let previousTheme = terminal.theme
        applyTheme()
        if terminal.theme != previousTheme { requestRepaint() }
    case .focus(let focused):
        terminalFocused = focused
        if !focused, pointerAt != nil {
            pointerAt = nil
            requestRepaint()
        }
        if !focused && selecting {
            discardMouseState()
            requestRepaint()
        }
    case .suspend:
        terminal.suspend()
        terminal.setMouseMotion(true)
        redraw()
    }
    startDiffLoads()
}
if detach {
    await detachRun()
} else {
    // Quitting stops a reply that is still running. The stop saves what it streamed before the terminal is restored.
    await stopLiveRun(runner)
    terminal.stop()
}
