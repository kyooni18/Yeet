import Foundation
import Testing
import TesseraTerminal
@testable import YeetCore
@testable import YeetTUIScreens

/// With the Korean input source on, a kitty-protocol terminal sends Ctrl+C as Ctrl+ㅊ, which was dropped.
@Test func shortcutsTypedInKoreanReadAsTheirKeys() {
    var parser = TerminalInputParser()
    #expect(parser.feed(Array("\u{1B}[12618;5u".utf8)) == [.key(KeyEvent(.char("ㅊ"), .ctrl))])
    #expect(KeyboardLayout.shortcut(KeyEvent(.char("ㅊ"), .ctrl)) == KeyEvent(.char("c"), .ctrl))
    #expect(KeyboardLayout.shortcut(KeyEvent(.char("ㅔ"), .ctrl)) == KeyEvent(.char("p"), .ctrl))
    #expect(KeyboardLayout.shortcut(KeyEvent(.char("ㅠ"), .alt)) == KeyEvent(.char("b"), .alt))
    // Typed text stays Korean.
    #expect(KeyboardLayout.shortcut(KeyEvent(.char("ㅊ"))) == KeyEvent(.char("ㅊ")))
}

/// With the Korean input source on, the keys under y, a and n type jamo. The prompts answer them; a syllable answers nothing.
@Test func promptsAnswerTheKoreanKeys() {
    let approval = PermissionPromptDialog(request: PermissionRequest(
        id: "1", kind: "shell", target: "ls", operation: "shell", reason: "test"))
    #expect(approval.handle(.character("ㅛ")) == .once)
    #expect(approval.handle(.character("ㅁ")) == .session)
    #expect(approval.handle(.character("ㅜ")) == .deny)
    #expect(approval.handle(.character("요")) == nil)
    #expect(approval.handle(.enter) == nil)
    #expect(StopConfirmDialog().handle(.character("ㅛ")) == .stop)
    #expect(StopConfirmDialog().handle(.character("ㅜ")) == .keep)
}

/// In transcript focus there is no text field, so `ㅏ`/`ㅓ` scroll and select like `k`/`j`, `ㅛ` picks a message to copy
/// like `y`, `ㅑ` returns to the composer like `i` and `ㅂ` quits like `q`. In the composer the same jamo are typed.
@Test func transcriptKeysReadAsTheirKoreanKeysAndTheComposerKeepsHangul() {
    var screen = SessionScreen(
        sessionID: "s", title: "Demo", model: "", entries: (1...6).map { TranscriptEntry(.assistant, "line \($0)") })
    func visible() -> [String] {
        let canvas = screen.canvas(width: 40, height: 12, location: "", diffTitles: [])
        return (2..<7).map { String(canvas.text(row: $0).prefix(38)).trimmingCharacters(in: .whitespaces) }
    }

    screen.handle(.escape, width: 40, height: 12)
    #expect(screen.focus == .transcript)
    // `ㅛ` starts message copy, `ㅏ` walks to the previous message, Enter copies it.
    _ = screen.handle(.character("ㅛ"), width: 40, height: 12)
    _ = screen.handle(.character("ㅏ"), width: 40, height: 12)
    #expect(screen.handle(.enter, width: 40, height: 12) == .copyMessage("line 5"))
    // `ㅏ`/`ㅓ` scroll like `k`/`j` when there are no tool rows to select.
    _ = screen.handle(.character("ㅏ"), width: 40, height: 12)
    #expect(visible() == ["", "line 3", "", "line 4", ""])
    _ = screen.handle(.character("ㅓ"), width: 40, height: 12)
    #expect(visible() == ["line 4", "", "line 5", "", "line 6"])
    // `ㅑ` is `i`: back to the composer, where the same jamo now type Hangul.
    _ = screen.handle(.character("ㅑ"), width: 40, height: 12)
    #expect(screen.focus == .composer)
    _ = screen.handle(.character("ㅏ"), width: 40, height: 12)
    _ = screen.handle(.character("ㅎ"), width: 40, height: 12)
    #expect(screen.draft.text == "ㅏㅎ")
    screen.handle(.escape, width: 40, height: 12)
    #expect(screen.focus == .transcript)
    #expect(screen.handle(.character("ㅂ"), width: 40, height: 12) == .quit)
}

/// The diff screen has no text field: each jamo key does exactly what its Latin letter does, row for row.
private func diffShown(_ screen: inout DiffScreen) -> [String] {
    let canvas = screen.canvas(width: 60, height: 20, now: Date(timeIntervalSince1970: 0), tabs: [])
    return (0..<20).map { canvas.text(row: $0) }
}

private func diffTwin(_ latin: [ScreenKey], _ jamo: [Character], paths: [String], lines: [String]) {
    var latinScreen = DiffScreen(
        location: "~/Code", root: "/tmp/repo", paths: paths,
        statuses: Array(repeating: " M", count: paths.count), lines: lines)
    var jamoScreen = DiffScreen(
        location: "~/Code", root: "/tmp/repo", paths: paths,
        statuses: Array(repeating: " M", count: paths.count), lines: lines)
    for (key, jamoKey) in zip(latin, jamo) {
        _ = latinScreen.handle(key, width: 60, height: 20)
        _ = jamoScreen.handle(.character(jamoKey), width: 60, height: 20)
        #expect(diffShown(&jamoScreen) == diffShown(&latinScreen))
    }
}

@Test func diffScrollKeysReadAsTheirKoreanKeys() {
    let longPatch = ["@@ -0,0 +1,60 @@"] + (1...60).map { "+한국어 정산 \($0)" }
    diffTwin([.down, .down, .up], ["ㅓ", "ㅓ", "ㅏ"], paths: ["src/price.py"], lines: longPatch)
}

@Test func diffHunkAndFullKeysReadAsTheirKoreanKeys() {
    let twoHunks = ["@@ -1,30 +1,30 @@"] + (1...30).map { "+첫째 \($0)" } + ["@@ -31,1 +31,1 @@", "+둘째"]
    diffTwin([.character("n"), .character("p"), .character("f")], ["ㅜ", "ㅔ", "ㄹ"],
             paths: ["src/price.py"], lines: twoHunks)
}

@Test func diffOpenKeyReadsAsItsKoreanKey() {
    // `ㅐ` is `o`: the deleted file is named, as with `o`, and no file is requested.
    var deleted = DiffScreen(
        location: "~/Code", root: "/tmp/repo", paths: ["src/gone.py"], statuses: [" M"],
        lines: ["@@ -1,1 +1,1 @@", "-a", "+b"])
    _ = deleted.handle(.character("ㅐ"), width: 60, height: 20)
    #expect(deleted.takeFileRequest() == nil)
    #expect(diffShown(&deleted).contains { $0.contains("Deleted: no file to open in Files") })

    var full = DiffScreen(
        location: "~/Code", root: "/tmp/repo", paths: ["src/price.py"], statuses: [" M"],
        lines: ["@@ -1,30 +1,30 @@", "+x"])
    _ = full.handle(.character("ㄹ"), width: 60, height: 20)
    #expect(full.full)
}

/// The list dialogs read jamo as the letters on their keys in their command modes, and only there: a search query, a
/// settings edit, an API key and a task form field keep the Hangul the owner types.
@Test func listDialogsReadJamoAsCommandsAndKeepHangulInTheirTextFields() {
    func session(_ id: String, _ title: String) -> SessionsDialog.Item {
        SessionsDialog.Item(
            id: id, title: title, model: "fake/m", updatedAt: SessionTimestamp(rfc3339: "2026-11-27T16:03:50Z")!,
            messageCount: 2, workspaceName: "workspace", workspaceCurrent: false, running: false)
    }
    var sessions = SessionsDialog(
        items: [session("a", "First"), session("b", "Second"), session("c", "Third")], currentSessionID: nil)
    _ = sessions.handle(.character("ㅓ"))
    #expect(sessions.handle(.enter) == .open("b"))
    #expect(sessions.handle(.character("ㅜ")) == .newSession)
    #expect(sessions.handle(.character("ㄷ")) == .manage("b"))
    _ = sessions.handle(.character("/"))
    _ = sessions.handle(.character("ㅏ"))
    _ = sessions.handle(.character("ㅓ"))
    #expect(sessions.filter == "ㅏㅓ")
    _ = sessions.handle(.escape)
    #expect(sessions.handle(.character("ㅂ")) == .close)

    var section = SectionDialog(title: "Status", sections: [
        SectionDialog.Section("Usage", (0..<12).map { SectionDialog.Row("k\($0)", "v") }),
    ])
    _ = section.handle(.character("ㅓ"))
    #expect(section.offset == 1)
    _ = section.handle(.character("ㅓ"))
    _ = section.handle(.character("ㅎ"))
    #expect(section.offset == 0)
    #expect(section.handle(.character("ㄱ")) == .refresh)
    #expect(section.handle(.character("ㅂ")) == .close)

    var reasoning = ReasoningDialog(model: "openai/gpt-5.4", current: "medium")
    _ = reasoning.handle(.character("ㅓ"))
    #expect(reasoning.handle(.enter) == .apply("high"))

    var goal = GoalDialog(current: .off)
    _ = goal.handle(.character("ㅓ"))
    #expect(goal.handle(.enter) == .apply(.on))

    var capabilities = CapabilitiesDialog(disabled: [])
    _ = capabilities.handle(.character("ㅓ"))
    let second = capabilities.items[capabilities.selected]
    #expect(capabilities.handle(.enter) == .toggle(id: second.id, enabled: !second.enabled))
    #expect(capabilities.handle(.character("ㄱ")) == .refresh)

    var permissions = PermissionsDialog(policy: SandboxPolicy())
    _ = permissions.handle(.character("ㅓ"))
    #expect(permissions.selected != .safe)
    _ = permissions.handle(.character("ㅏ"))
    #expect(permissions.selected == SandboxPolicy.Preset.safe)
    #expect(permissions.handle(.character("ㄱ")) == .refresh)

    var memories = MemoriesDialog(items: [
        MemoriesDialog.Item(id: "m1", revision: 1, kind: "explicit", privacy: "shared", text: "One"),
        MemoriesDialog.Item(id: "m2", revision: 1, kind: "explicit", privacy: "shared", text: "Two"),
    ])
    _ = memories.handle(.character("ㅓ"))
    #expect(memories.selected == 1)
    _ = memories.handle(.character("ㅇ"))
    #expect(memories.confirmingDelete)
    _ = memories.handle(.escape)
    #expect(memories.handle(.character("ㅂ")) == .close)
}

@Test func dialogsWithTextFieldsKeepHangulWhileEditing() {
    var settings = SettingsDialog(snapshot: SettingsDialog.Snapshot(
        appearance: "auto", themeDark: "yeet", themeLight: "adwaita", reasoning: nil, openAIFlex: true,
        openAIKeyAvailable: false, model: "fake/m", contextLengthOverride: nil))
    _ = settings.handle(.character("ㅓ"))
    #expect(settings.selectedID != "appearance")
    #expect(settings.handle(.character("ㄱ")) == .refresh)
    for _ in 0..<settings.controls.count where settings.selectedID != "theme_dark" {
        _ = settings.handle(.down)
    }
    _ = settings.handle(.enter)
    #expect(settings.editor != nil)
    _ = settings.handle(.character("ㅏ"))
    #expect(settings.editor?.text.hasSuffix("ㅏ") == true)

    var auth = AuthDialog(rows: [
        .init(provider: "openai", authenticated: false, method: "none"),
        .init(provider: "openrouter", authenticated: false, method: "none"),
    ])
    _ = auth.handle(.character("ㅏ"))
    #expect(auth.keyProvider == "openai")
    _ = auth.handle(.character("ㅎ"))
    _ = auth.handle(.character("ㅏ"))
    #expect(auth.keyText == "ㅎㅏ")
    _ = auth.handle(.escape)
    #expect(auth.handle(.character("ㅌ")) == .logout("openai"))
    #expect(auth.handle(.character("ㄱ")) == .refresh)
    #expect(auth.handle(.character("ㅣ")) == .login("openai"))

    var manager = SessionManagerDialog(id: "a", title: "Rich", workspaces: ["/work"])
    _ = manager.handle(.character("ㅡ"), currentSessionID: nil)
    #expect(manager.stage == .move)
    _ = manager.handle(.escape, currentSessionID: nil)
    _ = manager.handle(.character("ㄱ"), currentSessionID: nil)
    #expect(manager.stage == .rename)
    _ = manager.handle(.character("ㅏ"), currentSessionID: nil)
    #expect(manager.text == "Richㅏ")
    _ = manager.handle(.escape, currentSessionID: nil)
    #expect(manager.handle(.character("ㅂ"), currentSessionID: nil) == .close)

    func task(_ id: String) -> ScheduledTask {
        ScheduledTask(id: id, draft: TaskDraft(
            name: id, prompt: "prompt", folder: "/work", model: "fake/m",
            schedule: .interval(seconds: 3600)))
    }
    var tasks = TasksDialog(tasks: [task("t1"), task("t2")], folder: "/work", model: "fake/m", host: "local")
    _ = tasks.handle(.character("ㅓ"))
    #expect(tasks.selected == 1)
    _ = tasks.handle(.character("ㅜ"))
    #expect(tasks.stage == .edit)
    _ = tasks.handle(.character("ㅏ"))
    #expect(tasks.fields[0].hasSuffix("ㅏ"))
    _ = tasks.handle(.escape)
    #expect(tasks.stage == .browse)
    if case .close = tasks.handle(.character("ㅂ")) {} else {
        Issue.record("ㅂ should close Tasks browsing")
    }
}

/// At 60x20 a focused Prompt keeps its last three rows on screen with the save hint, and at 100x40 the hints sit one
/// blank row under the preview.
@Test func focusedTaskPromptStaysReadableOnAShortWindow() {
    var tasks = TasksDialog(tasks: [], folder: "/work", model: "fake/m", host: "local")
    _ = tasks.handle(.character("n"))
    for _ in 0..<4 { _ = tasks.handle(.tab) }
    for line in ["첫째 줄", "둘째 줄", "셋째 줄"] {
        if line != "첫째 줄" { _ = tasks.handle(.enter) }
        for character in line { _ = tasks.handle(.character(character)) }
    }
    func rows(_ width: Int, _ height: Int) -> [String] {
        var canvas = ScreenCanvas(width: width, height: height)
        tasks.draw(into: &canvas)
        return (0..<height).map { canvas.text(row: $0) }
    }
    let short = rows(60, 20)
    for line in ["첫째 줄", "둘째 줄", "셋째 줄▏", "Ctrl+S save"] {
        #expect(short.contains { $0.contains(line) })
    }
    #expect(!short.contains { $0.contains("RFC3339") || $0.contains("reset, once") })
    let tall = rows(100, 40)
    let last = tall.lastIndex { $0.contains("셋째 줄▏") }
    #expect(last.map { tall[$0 + 2].contains("RFC3339") } == true)
}

/// Short windows keep the focused Prompt's newest text clear of the hints, the delete prompt still draws, and tabbing
/// onto the Prompt does not move the fields above it.
@Test func taskFormAndDeletePromptSurviveShortWindows() {
    var tasks = TasksDialog(
        tasks: [ScheduledTask(id: "t", draft: TaskDraft(
            name: "t", prompt: "p", folder: "/work", model: "fake/m", schedule: .interval(seconds: 3600)))],
        folder: "/work", model: "fake/m", host: "local")
    func rows(_ width: Int, _ height: Int) -> [String] {
        var canvas = ScreenCanvas(width: width, height: height)
        tasks.draw(into: &canvas)
        return (0..<height).map { canvas.text(row: $0) }
    }
    _ = tasks.handle(.character("d"))
    #expect(rows(80, 14).contains { $0.contains("Type delete") })
    _ = tasks.handle(.escape)
    _ = tasks.handle(.character("n"))
    func nameRow(_ width: Int, _ height: Int) -> Int? { rows(width, height).firstIndex { $0.contains("Name:") } }
    let before = [(40, 14), (60, 16), (80, 24), (100, 40)].map { nameRow($0.0, $0.1) }
    for _ in 0..<4 { _ = tasks.handle(.tab) }
    for character in "마지막 글" { _ = tasks.handle(.character(character)) }
    for (index, size) in [(40, 14), (60, 16), (80, 24), (100, 40)].enumerated() {
        let shown = rows(size.0, size.1)
        #expect(shown.contains { $0.contains("마지막 글▏") && !$0.contains("Prompt:") })
        #expect(shown.contains { $0.contains("Schedule: every 3600") })
        #expect(shown.contains { $0.contains("Ctrl+S save") })
        #expect(nameRow(size.0, size.1) == before[index])
    }
}
