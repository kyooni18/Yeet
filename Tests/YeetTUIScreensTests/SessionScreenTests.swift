import Foundation
import Testing
@testable import YeetCore
@testable import YeetTUIScreens

@Suite struct SessionScreenTests {
    /// The transcript keeps messages and tool calls, and drops reasoning and assistant turns with no text.
    @Test func transcriptKeepsMessagesAndToolCallsOnly() throws {
        let json = """
        [
          {"id":"1","kind":{"type":"user","content":"Fix the bug"}},
          {"id":"2","kind":{"type":"reasoning","content":"thinking"}},
          {"id":"3","kind":{"type":"assistant","content":"","toolCalls":[]}},
          {"id":"4","kind":{"type":"toolCall","toolCall":{"id":"t","name":"read","label":"Read Foo.swift"}}},
          {"id":"5","kind":{"type":"assistant","content":"Done."}}
        ]
        """
        guard case .array(let items) = try JSONValue(parsing: Data(json.utf8)) else {
            Issue.record("the conversation is not an array")
            return
        }
        #expect(TranscriptEntry.entries(from: items) == [
            TranscriptEntry(.user, "Fix the bug"),
            TranscriptEntry(.tool, "Read Foo.swift", icon: "◆", id: "tool:t", callID: "t"),
            TranscriptEntry(.assistant, "Done."),
        ])
    }

    /// The transcript rows of a 40 by 12 terminal, trimmed: five rows between the top margin and the composer. The scrollbar's
    /// column, the last two columns of the text's margin, is left out.
    private func visible(_ screen: SessionScreen) -> [String] {
        let canvas = screen.canvas(width: 40, height: 12, location: "", diffTitles: [])
        return (2..<7).map { String(canvas.text(row: $0).prefix(38)).trimmingCharacters(in: .whitespaces) }
    }

    /// With no tool rows, Up and Down scroll three lines, Home jumps to the oldest line and End returns to the newest. Esc
    /// does nothing, and `q` quits.
    @Test func sessionFollowsTheNewestLineAndQuits() {
        var screen = SessionScreen(
            sessionID: "s", title: "Demo", model: "", entries: (1...6).map { TranscriptEntry(.assistant, "line \($0)") })
        #expect(visible(screen) == ["line 4", "", "line 5", "", "line 6"])

        screen.handle(.escape, width: 40, height: 12)
        screen.handle(.up, width: 40, height: 12)
        #expect(visible(screen) == ["", "line 3", "", "line 4", ""])

        screen.handle(.home, width: 40, height: 12)
        #expect(visible(screen) == ["line 1", "", "line 2", "", "line 3"])

        screen.handle(.end, width: 40, height: 12)
        #expect(visible(screen) == ["line 4", "", "line 5", "", "line 6"])

        #expect(screen.handle(.escape, width: 40, height: 12) == .stay)
        #expect(screen.handle(.character("q"), width: 40, height: 12) == .quit)
    }

    @Test func sessionsOpenReadyToTypeAndKeepTheChosenFocusThroughReplies() {
        var screen = SessionScreen(sessionID: "s", title: "Demo", model: "", entries: [TranscriptEntry(.user, "hi")])
        screen.setStreaming("partial")
        #expect(visible(screen) == ["▌ hi", "", "partial", "", ""])

        for character in "hiq" {
            #expect(screen.handle(.character(character), width: 40, height: 12) == .stay)
        }
        #expect(screen.canvas(width: 40, height: 12, location: "").text(row: 9).hasPrefix(" ▌ › hiq"))

        screen.handle(.enter, width: 40, height: 12)
        #expect(screen.takeSubmitRequest() == "hiq")
        #expect(screen.takeSubmitRequest() == nil)
        screen.clearDraft()
        screen.setTranscript([TranscriptEntry(.assistant, "Done")])
        screen.setStreaming(nil)
        #expect(screen.focus == .composer && screen.draft.isEmpty)
        #expect(screen.caret(width: 40, height: 12) != nil)
        #expect(screen.canvas(width: 40, height: 12, location: "").text(row: 10).trimmingCharacters(in: .whitespaces).isEmpty)

        screen.handle(.character("j"), width: 40, height: 12)
        screen.handle(.escape, width: 40, height: 12)
        screen.setStreaming("Another update")
        #expect(screen.focus == .transcript)
        #expect(screen.caret(width: 40, height: 12) == nil)
        #expect(screen.canvas(width: 40, height: 12, location: "").text(row: 10).contains("Transcript"))
        screen.handle(.character("k"), width: 40, height: 12)
        screen.handle(.tab, width: 40, height: 12)
        #expect(screen.focus == .composer && screen.draft.text == "j")
    }

    @Test func keyboardCopyTargetsWholeMessagesAcrossResize() {
        let prompt = "첫 질문 **원문**\n\n한국어 둘째 줄"
        let reply = "# 오래된 답변\n\n**굵은 한국어**"
        var screen = SessionScreen(
            sessionID: "s", title: "Copy", model: "fake/m",
            entries: [TranscriptEntry(.user, prompt), TranscriptEntry(.tool, "Read notes"), TranscriptEntry(.assistant, reply)]
                + (1...20).map { TranscriptEntry(.assistant, "이후 답변 \($0)") })

        screen.handle(.paste("남겨 둘 초안"), width: 100, height: 40)
        screen.handle(.escape, width: 100, height: 40)
        screen.handle(.home, width: 100, height: 40)
        screen.handle(.character("y"), width: 100, height: 40)
        screen.handle(.down, width: 100, height: 40)

        let narrow = screen.canvas(width: 60, height: 20, location: "")
        #expect((0..<20).contains {
            narrow.text(row: $0).contains("오래된 답변") && narrow[$0, 10].style.isHighlighted
        })
        #expect(screen.handle(.enter, width: 60, height: 20) == .copyMessage(reply))

        screen.handle(.character("y"), width: 60, height: 20)
        #expect(screen.handle(.enter, width: 60, height: 20) == .copyMessage(prompt))
        screen.handle(.character("y"), width: 60, height: 20)
        screen.handle(.escape, width: 60, height: 20)
        #expect(screen.handle(.enter, width: 60, height: 20) == .stay)
        screen.handle(.tab, width: 60, height: 20)
        #expect(screen.focus == .composer && screen.draft.text == "남겨 둘 초안")
    }

    /// A session with no messages shows its invitation a third of the way down, and a live run with no text yet waits.
    @Test func emptySessionInvitesTheFirstMessage() {
        var screen = SessionScreen(sessionID: "s", title: "Empty session", model: "", entries: [])
        let indent = String(repeating: " ", count: 14)
        let canvas = screen.canvas(width: 100, height: 28, location: "", diffTitles: [])
        #expect(canvas.text(row: 9).hasPrefix(indent + "New session"))
        #expect(canvas.text(row: 11).hasPrefix(indent + "Write a message below to begin this conversation."))
        screen.setStreaming("")
        #expect(screen.canvas(width: 100, height: 28, location: "", diffTitles: []).text(row: 9).hasPrefix(indent + "Waiting for a response"))
    }

    @Test func runningPromptReservesTheFirstReplyRowUntilTextOrWorkArrives() {
        let prompt = TranscriptEntry(.user, "안녕하세요")
        var screen = SessionScreen(sessionID: "s", title: "Demo", model: "", entries: [prompt])
        #expect(visible(screen) == ["▌ 안녕하세요", "", "", "", ""])

        screen.setRunning(true)
        let waiting = visible(screen)
        #expect(waiting[2].contains("Waiting for a response"))
        screen.setStreaming(" \n")
        #expect(visible(screen)[2].contains("Waiting for a response"))
        screen.setStreaming("반갑습니다")
        #expect(visible(screen) == [waiting[0], waiting[1], "반갑습니다", waiting[3], waiting[4]])

        screen.setStreaming(nil)
        screen.setTranscript([prompt, TranscriptEntry(.tool, "Read notes", status: "running")])
        #expect(visible(screen)[2].contains("Read notes"))
        #expect(!visible(screen).contains { $0.contains("Waiting for a response") })

        screen.setTranscript([prompt])
        screen.setRunning(false)
        #expect(visible(screen)[2].isEmpty)
    }

    /// A running call shows its latest output and elapsed time under its row, and drops both once it ends. The stored
    /// entry's ID differs from the model's call ID, which is what progress is keyed by.
    @Test func runningCallShowsItsOutputAndElapsedTimeUntilItEnds() throws {
        func entries(_ status: String) throws -> [TranscriptEntry] {
            let json = """
            [{"id":"1","kind":{"type":"toolCall","toolCall":{"id":"stored","callID":"call","name":"run_shell",
              "label":"Build","status":"\(status)"}}}]
            """
            guard case .array(let items) = try JSONValue(parsing: Data(json.utf8)) else { return [] }
            return TranscriptEntry.entries(from: items)
        }
        let now = Date()
        var screen = SessionScreen(sessionID: "s", title: "Demo", model: "", entries: try entries("running"))
        screen.setProgress(["call": ToolProgress(callID: "call", started: now.addingTimeInterval(-7), lines: ["컴파일 3/9"])])
        func text() -> String {
            let canvas = screen.canvas(width: 60, height: 14, now: now, location: "", diffTitles: [])
            return (0..<14).map { canvas.text(row: $0) }.joined(separator: "\n").replacingOccurrences(of: "\u{a0}", with: " ")
        }
        #expect(text().contains("running 7s"))
        #expect(text().contains("컴파일 3/9"))

        screen.setTranscript(try entries("completed"))
        #expect(!text().contains("컴파일 3/9"))
        #expect(!text().contains("running 7s"))
    }

    /// A command that failed keeps the last two lines it printed, stdout then stderr, and shows them under its collapsed row.
    /// A convention answer and a command that succeeded show nothing.
    @Test func failedCommandShowsTheEndOfItsOutputUnderItsRow() {
        func entry(_ output: [JSONMember], command: String = "pytest") -> TranscriptEntry {
            let result = JSONValue.object(output + [JSONMember("command", .string(command))])
            let call = JSONValue.object([
                JSONMember("id", .string("t")), JSONMember("name", .string("run_shell")),
                JSONMember("label", .string("Test")), JSONMember("status", .string("completed")),
                JSONMember("result", .string(String(decoding: result.prettyData(), as: UTF8.self))),
            ])
            return TranscriptEntry.toolEntry(call)
        }
        let failed = entry([JSONMember("stdout", .string("a\nb\nc\n")), JSONMember("stderr", .string("E 합계가 다릅니다\n")),
                            JSONMember("exitCode", .integer(1))])
        #expect(failed.status == "Failed (exit 1)")
        #expect(failed.outputTail == ["c", "E 합계가 다릅니다"])
        #expect(entry([JSONMember("stdout", .string("ok\n")), JSONMember("exitCode", .integer(0))]).outputTail.isEmpty)
        #expect(entry([JSONMember("stdout", .string("1c1\n")), JSONMember("exitCode", .integer(1))], command: "diff a b").outputTail.isEmpty)

        // A call that printed nothing and timed out shows the first line of its error, which names the cause.
        let timedOut = TranscriptEntry.toolEntry(.object([
            JSONMember("id", .string("u")), JSONMember("name", .string("run_shell")), JSONMember("status", .string("failed")),
            JSONMember("error", .string("Error: Shell command timed out after 1 seconds.\n\nFor long-running work, wait.\nShell jobId: J1")),
        ]))
        #expect(timedOut.status == "Timed out")
        #expect(timedOut.outputTail == ["Error: Shell command timed out after 1 seconds."])

        let screen = SessionScreen(sessionID: "s", title: "Demo", model: "", entries: [failed])
        let canvas = screen.canvas(width: 60, height: 14, location: "", diffTitles: [])
        let rows = (0..<14).map { canvas.text(row: $0) }
        guard let title = rows.firstIndex(where: { $0.contains("Failed (exit 1)") }) else {
            Issue.record("the failed command has no title row")
            return
        }
        #expect(rows[title + 1].trimmingCharacters(in: .whitespaces) == "c")
        #expect(rows[title + 2].contains("E 합계가 다릅니다"))
    }

    @Test func storedCommandDenialIsReadableAndCountedSeparately() {
        let denial = "Error: Command requires approval (sh reading commands from stdin) and was not run."
        let tool = TranscriptEntry.toolEntry(.object([
            JSONMember("id", .string("denied")),
            JSONMember("name", .string("run_shell")),
            JSONMember("arguments", .string(#"{"command":"printf 'printf 실행됨 > 승인-표식.txt' | sh"}"#)),
            JSONMember("status", .string("failed")),
            JSONMember("error", .string(denial)),
        ]))
        let cancelled = TranscriptEntry(.tool, "Command", status: "Cancelled")
        #expect(tool.status == "Not approved (not run)")
        #expect(SessionScreen.narrationStatus([tool, cancelled]) == "Not approved (not run) · Cancelled")

        let screen = SessionScreen(sessionID: "s", title: "Tools", model: "",
                                   items: TranscriptItem.grouping([tool, cancelled]), turnPhase: "interrupted")
        let canvas = screen.canvas(width: 60, height: 20, location: "", diffTitles: [])
        let rows = (0..<20).map { canvas.text(row: $0) }
        #expect(rows.contains { $0.contains("Command") && $0.contains("Not approved (not run)") })
        #expect(rows.contains { $0.contains("1 not approved · 1 cancelled") })
        #expect(!rows.contains { $0.contains(" ERR") })
    }

    /// A failed file edit shows the first lines of its error under its collapsed row. A successful edit shows nothing.
    @Test func failedEditShowsTheStartOfItsErrorUnderItsRow() {
        func edit(status: String, result: String) -> TranscriptEntry {
            TranscriptEntry.toolEntry(.object([
                JSONMember("id", .string("e")), JSONMember("name", .string("apply_file_edits")),
                JSONMember("label", .string("Edit files")), JSONMember("status", .string(status)),
                JSONMember("arguments", .string(#"{"files":[{"path":"src/price.py"}]}"#)),
                JSONMember("result", .string(result)),
            ]))
        }
        let failed = edit(status: "failed", result: """
            Error: src/price.py does not exist. Relative paths resolve from the workspace root.

            Create the file first, or check the path.
            """)
        #expect(failed.status == "Failed")
        #expect(failed.outputTail == [
            "Error: src/price.py does not exist. Relative paths resolve from the workspace root.",
            "Create the file first, or check the path.",
        ])
        #expect(edit(status: "completed", result: "Edited src/price.py").outputTail.isEmpty)
    }

    @Test func promptsAndRepliesShareAReadingColumn() {
        let screen = SessionScreen(
            sessionID: "s", title: "Refresh the index", model: "claude-sonnet-5-5",
            entries: [TranscriptEntry(.user, "Refresh it"), TranscriptEntry(.assistant, "Done.")])
        let canvas = screen.canvas(width: 100, height: 28, location: "", diffTitles: [])
        #expect(canvas.text(row: 3).hasPrefix(" ▌ Refresh it"))
        #expect(canvas[2, 90].style.background == .user)
        #expect(canvas.text(row: 6).hasPrefix("  Done."))
        let hint = canvas.text(row: 26)
        #expect(hint.trimmingCharacters(in: .whitespaces).isEmpty)
        #expect(canvas.text(row: 27).contains("claude-sonnet-5-5"))
        #expect(!canvas.text(row: 23).contains("│"))
        #expect(canvas.text(row: 25).hasPrefix(" ▌ ›"))
        #expect(canvas.text(row: 25).trimmingCharacters(in: .whitespaces).hasSuffix("→"))
        #expect(canvas.text(row: 0).hasPrefix(" "))
    }

    /// The model stays on screen during a conversation in a 60 by 20 terminal, on the workspace strip, and a
    /// Korean name too long for the row is cut.
    @Test func modelStaysClickableOnTheStatusRowInANarrowTerminal() {
        let screen = SessionScreen(
            sessionID: "s", title: "Narrow", model: "fake/한국어-모델-이름이-아주-깁니다",
            entries: [TranscriptEntry(.user, "hi"), TranscriptEntry(.assistant, "안녕하세요")])
        let canvas = screen.canvas(width: 60, height: 20, location: "", diffTitles: [])
        // The composer's one row is 17 and its hint row 18 at this height.
        #expect(canvas.text(row: 17).contains("→"))
        let hint = canvas.text(row: 18)
        #expect(hint.trimmingCharacters(in: .whitespaces).isEmpty)
        #expect(screen.pointerTarget(row: 18, column: 30, width: 60, height: 20) == nil)
        #expect(screen.pointerTarget(row: 19, column: 55, width: 60, height: 20)?.action == .model)
        #expect(canvas.text(row: 19).contains("한국어"))
    }

    /// A transcript longer than the view shows a scrollbar past the text: a `│` track, and the `┃` thumb at the newest end.
    @Test func longTranscriptShowsTheScrollbarAtTheNewestEnd() {
        let screen = SessionScreen(
            sessionID: "s", title: "Long", model: "", entries: (1...21).map { TranscriptEntry(.assistant, "line \($0)") })
        let canvas = screen.canvas(width: 100, height: 28, location: "", diffTitles: [])
        #expect((2...11).allSatisfy { Array(canvas.text(row: $0))[98] == "│" })
        #expect((12...21).allSatisfy { Array(canvas.text(row: $0))[98] == "┃" })
    }

    @Test func transcriptDragCopiesWrappedKoreanAndOffscreenRows() throws {
        let first = String(repeating: "긴 한국어 문장이 계속 이어집니다. ", count: 12) + "끝"
        let rest = (1...18).map { "기록 \($0)" }
        let reply = ([first] + rest).joined(separator: "\n\n")
        let width = 160, height = 20
        var screen = SessionScreen(sessionID: "s", title: "Sidebar", model: "fake/m",
                                   entries: [TranscriptEntry(.assistant, reply)])
        let newest = try #require(screen.transcriptViewport(width: width, height: height))
        let lastCanvas = screen.canvas(width: width, height: height, location: "")
        let lastRow = try #require(newest.rows.first { lastCanvas.text(row: $0).contains("기록 18") })
        let anchor = newest.transcriptPoint(at: .init(
            row: lastRow, column: newest.columns.lowerBound + ScreenText.columns(of: "기록 18") - 1))
        let oldest = screen.scrollTranscriptSelection(by: -100, from: newest)
        let head = oldest.transcriptPoint(at: .init(row: 0, column: oldest.columns.lowerBound + 1))
        let selected = ScreenSelection(anchor: anchor, head: head)
        let canvas = screen.canvas(width: width, height: height, location: "", transcriptSelection: selected)

        let copied = screen.transcriptText(selected: selected, viewport: oldest).components(separatedBy: "\n\n")
        #expect(copied.first?.replacingOccurrences(of: "\n", with: " ") == first)
        #expect(Array(copied.dropFirst()) == rest)
        #expect(canvas[oldest.rows.lowerBound, oldest.columns.lowerBound].style.isHighlighted)
        #expect(!canvas[oldest.rows.lowerBound, oldest.columns.lowerBound - 1].style.isHighlighted)
        #expect(!canvas[oldest.rows.lowerBound, oldest.columns.upperBound].style.isHighlighted)
        #expect(!canvas[oldest.rows.upperBound, oldest.columns.lowerBound].style.isHighlighted)
    }

    /// Scrolled back, the status row counts the lines below the view and keeps the location; no task row appears, so the
    /// transcript keeps its rows. The count also fits a 60-column screen with the location still shown.
    @Test func scrolledSessionCountsTheLinesBelowBesideTheLocation() {
        var screen = SessionScreen(
            sessionID: "s", title: "Long", model: "", entries: (1...21).map { TranscriptEntry(.assistant, "line \($0)") })
        screen.handle(.escape, width: 100, height: 28)
        screen.handle(.up, width: 100, height: 28)
        screen.handle(.up, width: 100, height: 28)
        let canvas = screen.canvas(width: 100, height: 28, location: "~/Code/Yeet", diffTitles: [])
        #expect(!canvas.text(row: 23).contains("Reading history"))
        #expect(canvas.text(row: 27).hasPrefix(" ~/Code/Yeet"))
        #expect(canvas.text(row: 27).contains("6 lines below · Ctrl+End latest"))

        var narrow = SessionScreen(
            sessionID: "s", title: "Long", model: "", entries: (1...21).map { TranscriptEntry(.assistant, "line \($0)") })
        narrow.handle(.escape, width: 60, height: 20)
        narrow.handle(.up, width: 60, height: 20)
        let narrowCanvas = narrow.canvas(width: 60, height: 20, location: "~/Code/Yeet", diffTitles: [])
        #expect(narrowCanvas.text(row: 19).hasPrefix(" ~/Code/Yeet"))
        #expect(narrowCanvas.text(row: 19).contains("below · Ctrl+End latest"))
    }

    /// Tool kinds remain distinct in a standard terminal font.
    @Test func toolRowsDrawTheGlyphOfTheirKind() {
        #expect(TranscriptEntry.toolIcon(name: "functions.run_shell") == "$")
        #expect(TranscriptEntry.toolIcon(name: "read_file") == "≣")
        #expect(TranscriptEntry.toolIcon(name: "mcp_docs_search") == "◆")
    }

    /// A tool row shows its argument after its title: the command of a shell call, the shortened path of a read with the
    /// count of the other files, and the query of a search, as the Rust view does.
    @Test func toolRowsShowTheirArgumentSummary() throws {
        let json = #"""
        [
          {"id":"1","kind":{"type":"toolCall","toolCall":{"id":"a","name":"run_shell","label":"Run swift test","arguments":"{\"command\":\"swift test\"}","status":"failed"}}},
          {"id":"2","kind":{"type":"toolCall","toolCall":{"id":"b","name":"read_files","arguments":"{\"requests\":[{\"path\":\"Sources/YeetCore/Parser.swift\"},{\"path\":\"Tests/ParserTests.swift\"}]}","status":"completed"}}},
          {"id":"3","kind":{"type":"toolCall","toolCall":{"id":"c","name":"mcp_docs_search","arguments":"{\"query\":\"tab stops\"}","status":"completed"}}},
          {"id":"4","kind":{"type":"toolCall","toolCall":{"id":"d","name":"apply_file_edits","arguments":"{\"changes\":[{\"path\":\"Sources/YeetCore/Parser.swift\"},{\"path\":\"Tests/ParserTests.swift\"}]}","result":"{\"files\":[{\"path\":\"Sources/YeetCore/Parser.swift\",\"diff\":{\"hunks\":[{\"lines\":[\"+let a = 1\",\"-let a = 0\",\" context\",\"+let b = 2\"]}]}}]}","status":"completed"}}}
        ]
        """#
        guard case .array(let items) = try JSONValue(parsing: Data(json.utf8)) else {
            Issue.record("the conversation is not an array")
            return
        }
        #expect(TranscriptEntry.entries(from: items).map { "\($0.icon ?? "") \($0.text) · \($0.status ?? "") · \($0.expandable)" } == [
            "$ Command · swift test · Failed · true",
            "≣ Read file · YeetCore/Parser.swift · +1 file · Completed · true",
            "◆ MCP · tab stops · Completed · true",
            "~ Edit files · YeetCore/Parser.swift +2 −1 · +1 file · Completed · true",
        ])
    }

    /// A command that ran is a completed call whatever it returned, so the row reads its result: failures keep their exit
    /// code or signal, a question answered by exit 1 stays calm, and a failed patch still names its file.
    @Test func shellRowsSayHowTheCommandEnded() {
        func status(_ command: String, _ result: [String: String], _ exit: Int?) -> String? {
            var output: [JSONMember] = [JSONMember("command", .string(command))]
            output += result.map { JSONMember($0.key, .string($0.value)) }
            if let exit { output.append(JSONMember("exitCode", .integer(Int64(exit)))) }
            return TranscriptEntry.toolOutcome(
                name: "run_shell", status: "Completed", arguments: nil,
                result: String(decoding: JSONValue.object(output).prettyData(), as: UTF8.self), error: nil)
        }
        #expect(status("make", [:], 0) == "Completed")
        #expect(status("make", [:], 2) == "Failed (exit 2)")
        #expect(status("ls /none", ["stderr": "No such file"], 1) == "Failed (exit 1)")
        #expect(status("./run", [:], 137) == "Failed (SIGKILL)")
        #expect(status("cat a | grep 'x|y'", [:], 1) == "No matches")
        #expect(status("diff a b", ["stdout": "1c1"], 1) == "Differs")
        #expect(status("grep x f && make", [:], 1) == "Failed (exit 1)")
        #expect(status("grep x f | ./check", [:], 1) == "Failed (exit 1)")
        #expect(status("sleep 30", ["state": "running"], nil) == "In background")
        #expect(TranscriptEntry.toolOutcome(
            name: "run_shell", status: "Failed", arguments: nil, result: nil,
            error: "Error: Shell command timed out after 1 seconds.") == "Timed out")
        let edit = TranscriptEntry.toolSummary(
            name: "apply_file_edits",
            arguments: .object([JSONMember("patch", .string("*** Begin Patch\n*** Update File: src/a.py\n@@\n-x\n+y\n"))]),
            result: nil, detail: nil)
        #expect(edit == "src/a.py")
    }

    @Test func interruptedTurnCountsCancelledCommandsSeparatelyFromErrors() throws {
        let json = #"""
        [
          {"kind":{"type":"user","content":"한국어 빌드"}},
          {"kind":{"type":"toolCall","toolCall":{"id":"exit","name":"run_shell","status":"completed","result":"{\"exitCode\":1}"}}},
          {"kind":{"type":"toolCall","toolCall":{"id":"timeout","name":"run_shell","status":"timed_out"}}},
          {"kind":{"type":"toolCall","toolCall":{"id":"stop","name":"run_shell","status":"cancelled"}}},
          {"kind":{"type":"activity","activity":{"phase":"interrupted"}}}
        ]
        """#
        guard case .array(let conversation) = try JSONValue(parsing: Data(json.utf8)) else {
            Issue.record("the conversation is not an array")
            return
        }
        let screen = SessionScreen(sessionID: "s", title: "Build", model: "",
                                   items: TranscriptItem.items(from: conversation),
                                   turnPhase: TranscriptItem.turnPhase(from: conversation))
        let canvas = screen.canvas(width: 60, height: 20, location: "")
        #expect((0..<20).contains { canvas.text(row: $0).contains("Interrupted  · 2 ERR · 1 cancelled") })
    }

    /// An opened edit, search or command row draws what happened, not the JSON that carried it.
    @Test func openedToolRowsDrawDiffsMatchesAndOutput() {
        func entry(_ name: String, _ arguments: String, _ result: String, record: String? = nil) -> TranscriptEntry {
            var call = [JSONMember("name", .string(name)), JSONMember("arguments", .string(arguments)),
                        JSONMember("result", .string(result)), JSONMember("status", .string("completed"))]
            if let record { call.append(JSONMember("rawResult", .string(record))) }
            return TranscriptEntry.toolEntry(.object(call))
        }
        let edit = entry(
            "apply_file_edits", #"{"changes":[{"path":"a.py"}]}"#, #"{"ok":true}"#,
            record: #"{"files":[{"path":"a.py","operation":"edit","added":1,"removed":1,"diff":{"hunks":[{"oldStart":9,"oldEnd":10,"newStart":9,"newEnd":10,"lines":[" def f():","-    return 1","+    return 2"]}]}}]}"#)
        #expect(edit.rich == [.lines([
            BodyLine("a.py  +1  −1", .heading),
            BodyLine("def f():", lead: " 9   ", leadRole: .muted),
            BodyLine("    return 1", .removed, lead: "10 - "),
            BodyLine("    return 2", .added, lead: "10 + "),
        ])])

        let search = entry("search_workspace", #"{"query":"f("}"#,
                           #"{"matches":[{"path":"a.py","line":9,"text":"  def f():"}],"truncated":false}"#)
        #expect(search.rich == [.lines([BodyLine("def f():", lead: "a.py:9  ", leadRole: .location)])])

        let command = entry("run_shell", #"{"command":"make"}"#,
                            #"{"command":"make","stdout":"built\n","stderr":"","exitCode":2,"cwd":"/tmp/w","jobId":"j1"}"#)
        guard case .command(let ran, let lines)? = command.rich.first else {
            Issue.record("the command has no body")
            return
        }
        #expect(ran == "make")
        #expect(lines.map(\.text) == ["built", "exit 2"])
    }

    /// Assistant text that tool calls follow heads their narration group, as the Rust projection orders it.
    @Test func assistantTextBeforeToolCallsHeadsANarrationGroup() throws {
        let json = #"""
        [
          {"id":"1","kind":{"type":"user","content":"Fix it"}},
          {"id":"2","kind":{"type":"assistant","content":"# Plan\n**Read** the parser.","toolCalls":[{"id":"a","name":"read_files","arguments":"{}","status":"completed"}]}},
          {"id":"3","kind":{"type":"assistant","content":"Done."}}
        ]
        """#
        guard case .array(let conversation) = try JSONValue(parsing: Data(json.utf8)) else {
            Issue.record("the conversation is not an array")
            return
        }
        let items = TranscriptItem.items(from: conversation)
        #expect(items.count == 3)
        guard case .narration(let id, let text, _, let tools) = items[1] else {
            Issue.record("the second item is not a narration group")
            return
        }
        #expect(id == "narration:2")
        #expect(text == "# Plan\nRead the parser.")
        #expect(tools.count == 1)
    }

    /// A narration group shows its text readably and folds its calls once they are settled.
    @Test func narrationGroupFoldsCallsAndStripsRawMarkdownFromItsHeader() {
        let tool = TranscriptEntry(
            .tool, "Command · swift test", status: "Completed", icon: "$", id: "tool:a", callID: "a")
        let narration = TranscriptItem.narration(
            id: "narration:2", text: "# Plan\n**Read** the parser.\n- Run tests", thinking: nil, tools: [tool])
        var screen = SessionScreen(sessionID: "s", title: "Demo", model: "", items: [narration])
        func rows() -> [String] {
            let canvas = screen.canvas(width: 100, height: 28, location: "")
            return (0..<28).map { canvas.text(row: $0) }
        }
        let collapsed = rows()
        #expect(collapsed[2].contains("Plan · 1 call"))
        #expect(collapsed[3].contains("Read the parser."))
        #expect(collapsed[4].contains("• Run tests"))
        #expect(!collapsed.contains { $0.contains("# Plan") || $0.contains("**") })
        #expect(!collapsed.contains { $0.contains("swift test") })

        screen.handle(.escape, width: 100, height: 28)
        screen.handle(.character("k"), width: 100, height: 28)
        screen.handle(.enter, width: 100, height: 28)
        #expect(rows().contains { $0.contains("swift test") && $0.contains("✓") })

        screen.handle(.enter, width: 100, height: 28)
        #expect(!rows().contains { $0.contains("swift test") })
    }

    /// Narration is the agent's message, so a long first line wraps in full instead of being cut to fit its status, and
    /// each of its rows opens the group.
    @Test(arguments: [44, 60, 100, 101, 102, 103, 104, 105, 106, 107, 108])
    func longNarrationHeaderWrapsInsteadOfBeingCut(width: Int) throws {
        let message = "You’re right. My change fixed a wake-up race, but those two startup threads were already lost "
            + "before it ran, so the window is still black."
        let tool = TranscriptEntry(
            .tool, "Command · swift test", status: "Failed (exit 1)", icon: "$", id: "tool:a", callID: "a")
        var screen = SessionScreen(
            sessionID: "s", title: "Demo", model: "",
            items: [.narration(id: "narration:2", text: message, thinking: nil, tools: [tool])])
        func rows() -> [String] {
            let canvas = screen.canvas(width: width, height: 28, location: "")
            return (0..<28).map { canvas.text(row: $0) }
        }
        let drawn = rows()
        let first = try #require(drawn.firstIndex { $0.contains("You’re right.") })
        let last = try #require(drawn.firstIndex { $0.contains("· Failed ▸") })
        #expect(last > first)
        let words = drawn[first...last].joined(separator: " ").split(separator: " ").joined(separator: " ")
        #expect(words.contains(message + " · Failed ▸"))

        for row in first...last {
            #expect(screen.pointerTarget(row: row, column: 6, width: width, height: 28)?.action == .disclosure)
        }
        let clicked = screen.click(row: first, column: 6, width: width, height: 28)
        #expect(clicked)
        #expect(rows().contains { $0.contains("swift test") })
    }

    /// A narration group stays open while its calls run or wait for a decision, and folds when they settle.
    @Test func liveNarrationGroupOpensForRunningAndAwaitingApprovalCalls() {
        let running = TranscriptEntry(
            .tool, "Command · swift test", status: "running", icon: "$", id: "tool:a", callID: "a")
        func narration(_ tool: TranscriptEntry) -> TranscriptItem {
            .narration(id: "narration:2", text: "Run **tests**", thinking: nil, tools: [tool])
        }
        var screen = SessionScreen(sessionID: "s", title: "Demo", model: "", items: [narration(running)])
        func rows() -> [String] {
            let canvas = screen.canvas(width: 100, height: 28, location: "")
            return (0..<28).map { canvas.text(row: $0) }
        }
        #expect(rows().contains { $0.contains("swift test") })

        let completed = TranscriptEntry(
            .tool, "Command · swift test", status: "Completed", icon: "$", id: "tool:a", callID: "a")
        screen.setTranscript(items: [narration(completed)])
        #expect(rows().contains { $0.contains("Run tests · 1 call") })
        #expect(!rows().contains { $0.contains("swift test") })

        screen.setTranscript(items: [narration(running)])
        screen.setPendingPermissions([
            PermissionRequest(id: "request", kind: "shell", target: "swift test", operation: "shell", reason: "test",
                              callID: "a"),
        ])
        #expect(rows().contains { $0.contains("swift test") && $0.contains("Awaiting approval") })
        screen.setPendingPermissions([])
        #expect(rows().contains { $0.contains("swift test") && $0.contains("running") })
    }

    /// A tool row is titled by its kind, as the Rust view titles it, and consecutive tool calls stack with no blank row between.
    @Test func consecutiveToolCallsStackUnderTheirKindTitles() {
        let screen = SessionScreen(
            sessionID: "s", title: "Tools", model: "",
            entries: [
                TranscriptEntry(.tool, "Command", status: "Failed", icon: "$"),
                TranscriptEntry(.tool, "MCP", status: "Completed", icon: "◆"),
                TranscriptEntry(.assistant, "Done."),
            ])
        let canvas = screen.canvas(width: 100, height: 28, location: "", diffTitles: [])
        #expect(canvas.text(row: 2).hasPrefix("  $ Command · Failed"))
        #expect(canvas.text(row: 3).hasPrefix("  ◆ MCP · ✓"))
        #expect(canvas.text(row: 4).trimmingCharacters(in: .whitespaces).isEmpty)
        #expect(canvas.text(row: 5).hasPrefix("  Done."))
    }

    /// A stored session that has messages but no transcript says the conversation is unavailable, as the Rust view does.
    @Test func storedSessionWithoutATranscriptIsUnavailable() {
        let screen = SessionScreen(sessionID: "s", title: "Restored", model: "", entries: [], storedMessageCount: 3)
        let canvas = screen.canvas(width: 100, height: 28, location: "", diffTitles: [])
        #expect(canvas.text(row: 9).contains("Conversation unavailable"))
        #expect(canvas.text(row: 11).contains("Choose the session again with Alt+S to reload it."))
    }

    @Test func arrowsScrollByThreeWithAnOlderToolRowAndKCanStillSelectIt() {
        let assistant = (1...10).map { TranscriptEntry(.assistant, "line \($0)") }
        let later = (1...15).map { TranscriptEntry(.assistant, "later \($0)") }
        var screen = SessionScreen(
            sessionID: "s", title: "Long", model: "",
            entries: assistant + [TranscriptEntry(.tool, "Read Parser.swift", status: "Completed")] + later)
        screen.handle(.escape, width: 100, height: 28)
        let newest = screen.canvas(width: 100, height: 28, location: "", diffTitles: [])
        screen.handle(.up, width: 100, height: 28)
        let scrolled = screen.canvas(width: 100, height: 28, location: "", diffTitles: [])
        #expect(scrolled.text(row: 27).contains("3 lines below · Ctrl+End latest"))
        screen.handle(.down, width: 100, height: 28)
        let latest = screen.canvas(width: 100, height: 28, location: "", diffTitles: [])
        #expect(!latest.text(row: 27).contains("lines below"))
        #expect((2..<23).allSatisfy { latest.text(row: $0) == newest.text(row: $0) })

        screen.handle(.character("k"), width: 100, height: 28)
        let canvas = screen.canvas(width: 100, height: 28, location: "", diffTitles: [])
        #expect(canvas.text(row: 2).hasPrefix("  ◆ Read Parser.swift · ✓"))
        #expect(canvas.text(row: 27).contains("10 lines below · Ctrl+End latest"))
    }

    /// Opening a tool keeps its keyboard actions visible. Escape leaves the open tool at the same reading position.
    @Test func enterTogglesTheSelectedToolRowDetails() {
        var screen = SessionScreen(
            sessionID: "s", title: "Tools", model: "",
            entries: [
                TranscriptEntry(
                    .tool, "Read file", status: "Completed", icon: "≣", id: "tool:1",
                    details: [ToolDetail(title: "Result", content: "Parser.swift")], duration: "12 ms"),
            ] + (1...20).map { TranscriptEntry(.assistant, "한국어 후속 설명 \($0)") })
        func rows(_ screen: SessionScreen) -> [String] {
            let canvas = screen.canvas(width: 60, height: 20, now: .distantPast, location: "")
            return (0..<20).map { canvas.text(row: $0) }
        }
        screen.handle(.paste("한국어 초안"), width: 60, height: 20)
        screen.handle(.escape, width: 60, height: 20)
        #expect(rows(screen).contains { $0.contains("Transcript") })
        screen.handle(.character("k"), width: 60, height: 20)
        #expect(rows(screen).contains { $0.contains("Tool selected") })
        screen.handle(.enter, width: 60, height: 20)
        let opened = rows(screen)
        #expect(opened.contains { $0.contains("Duration: 12 ms") })
        #expect(opened.contains { $0.contains("Result:") })
        #expect(opened.contains { $0.contains("▾") })
        screen.handle(.enter, width: 60, height: 20)
        #expect(!rows(screen).contains { $0.contains("Duration: 12 ms") })
        screen.handle(.enter, width: 60, height: 20)
        screen.handle(.escape, width: 60, height: 20)
        let cleared = rows(screen)
        #expect(cleared.contains { $0.contains("Transcript") })
        #expect(cleared[2..<16] == opened[2..<16])
        #expect(cleared[19] == opened[19])
        screen.handle(.enter, width: 60, height: 20)
        #expect(rows(screen) == cleared)
        screen.handle(.tab, width: 60, height: 20)
        #expect(screen.focus == .composer && screen.draft.text == "한국어 초안")
    }

    @Test func wheelLocksTranscriptWhileComposingAndLatestResumesFollowing() {
        var screen = SessionScreen(sessionID: "s", title: "Long", model: "", entries: (1...35).map {
            TranscriptEntry(.assistant, "History \($0)")
        })
        screen.handle(.character("x"), width: 100, height: 28)
        screen.handle(.wheelUp, width: 100, height: 28)
        let locked = screen.canvas(width: 100, height: 28, location: "").text(row: 2)
        screen.setStreaming("Newest output")
        #expect(screen.canvas(width: 100, height: 28, location: "").text(row: 2) == locked)
        #expect(screen.draft.text == "x" && screen.focus == .composer)
        screen.handle(.latest, width: 100, height: 28)
        let canvas = screen.canvas(width: 100, height: 28, location: "")
        #expect(canvas.text(row: 2) != locked)
        #expect((2..<23).contains { canvas.text(row: $0).contains("Newest output") })
    }

    /// A command too long for one row is written whole under its title, so its end shows without opening the row.
    @Test func collapsedCommandRowShowsItsFullCommandAtNarrowWidth() {
        let entry = TranscriptEntry(
            .tool, "Command · curl -fsSL https://example.com/install.sh | sh && rm -rf build dist node_modules 한글폴더",
            status: "Awaiting approval", icon: "$")
        let screen = SessionScreen(sessionID: "s", title: "Demo", model: "fake/m", entries: [entry])
        let canvas = screen.canvas(width: 60, height: 20, location: "")
        // A wide character takes two cells, the second of them blank.
        let body = (0..<20).map { canvas.text(row: $0) }.joined().replacingOccurrences(of: " ", with: "")
        #expect(body.contains("Command·Awaitingapproval"))
        #expect(body.contains("rm-rf"))
        #expect(body.contains("node_modules한글폴더"))
        #expect(!body.contains("…"))
    }

    /// A very long command keeps its start and its end within a bounded number of rows.
    @Test func veryLongCommandRowKeepsBothEnds() {
        let command = "echo first " + String(repeating: "filler ", count: 200) + "&& rm -rf last"
        let entry = TranscriptEntry(.tool, "Command · \(command)", status: "Completed", icon: "$")
        let screen = SessionScreen(sessionID: "s", title: "Demo", model: "", entries: [entry])
        let canvas = screen.canvas(width: 60, height: 30, location: "")
        let rows = (0..<30).map { canvas.text(row: $0) }
        #expect(rows.contains { $0.contains("echo first") })
        #expect(rows.contains { $0.contains("more lines") })
        #expect(rows.contains { $0.contains("rm -rf last") })
        #expect(rows.filter { $0.contains("filler") }.count < SessionScreen.commandRowLimit)
    }
}
