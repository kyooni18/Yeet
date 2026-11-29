import Foundation
import GenericAI
import Testing
@testable import YeetGateway

@Suite struct ConversationProjectionTests {
    @Test func rustFixturesMatchExactly() throws {
        let fixtures = try RustFixture.all("ui_conversation")
        #expect(!fixtures.isEmpty)
        for (index, fixture) in fixtures.enumerated() {
            let view = ConversationSession().view(fixture.state)
            let difference = firstJSONDifference(view, fixture.message["view"]!)
            #expect(difference == nil, "fixture \(index): \(difference ?? "")")
        }
    }

    /// Refreshing one session through a captured run reproduces Rust's revision numbering.
    @Test func refreshBumpsRevisionOnlyWhenTheViewChanges() throws {
        for name in ["rust-run", "rust-s1"] {
            let fixtures = try RustFixture.load(name).filter { $0.type == "ui_conversation" }
            var session = ConversationSession(fixtures[0].state)
            let base = fixtures[0].message["conversation_revision"]!.double!
            for fixture in fixtures.dropFirst() {
                session.refresh(fixture.state)
                #expect(Double(session.revision) - Double(base)
                    == fixture.message["conversation_revision"]!.double! - base)
            }
            #expect(session.refresh(fixtures.last!.state) == nil)
        }
    }

    // MARK: - Ported from UI/conversation/tests.rs and rich.rs

    private static func state(_ entries: [JSON], streaming: Bool = false) -> JSON {
        ["conversation": .array(entries), "is_streaming": .bool(streaming)]
    }

    private static func toolEntry(_ id: String, _ name: String, status: String, arguments: JSON = [:],
                                  raw: JSON? = nil, result: String? = nil, error: String? = nil) -> JSON {
        var call: JSON = ["id": .string(id), "name": .string(name), "status": .string(status),
                          "arguments": .string(arguments.jsonString)]
        if let raw { call["rawResult"] = .string(raw.jsonString) }
        if let result { call["result"] = .string(result) }
        if let error { call["error"] = .string(error) }
        return ["id": .string("entry-\(id)"), "kind": ["type": "toolCall", "toolCall": call]]
    }

    private static func firstTrace(_ view: JSON) -> JSON { view["items"]![0]!["group"]!["events"]![0]!["trace"]! }

    @Test func failedToolsStartCollapsedAndToggleOpen() {
        for individual in [false, true] {
            let harness = Self.state([Self.toolEntry("call-1", "terminal", status: "failed")])
            var session = ConversationSession(harness, individualWorkRows: individual)
            let group = session.projection.view["items"]![0]!["group"]!
            #expect(group["failed"] == true && group["expanded"] == false && group["status_label"] == "Failed")
            let id = session.projection.view["items"]![0]!["id"]!.string!
            let (projection, _) = session.apply(["type": "toggle", "value": .string(id)], state: harness)!
            #expect(projection.view["items"]![0]!["group"]!["expanded"] == true)
            #expect(projection.conversationRevision == 1)
        }
    }

    @Test func awaitingApprovalAutoExpandsAndIsAttention() {
        var session = ConversationSession(Self.state([Self.toolEntry("call-1", "run_shell", status: "running",
                                                                     arguments: ["command": "ls"])]))
        #expect(session.projection.view["items"]![0]!["group"]!["expanded"] == false)
        let approval = Self.state([Self.toolEntry("call-1", "run_shell", status: "awaiting_permission",
                                                  arguments: ["command": "ls"])])
        let view = session.refresh(approval)!.view
        let group = view["items"]![0]!["group"]!
        #expect(group["expanded"] == true && group["awaits_permission"] == true)
        #expect(group["status_label"] == "Awaiting approval")
        let trace = Self.firstTrace(view)
        #expect(trace["attention"] == ["label": "Awaiting approval", "kind": "approval"])
        #expect(trace["context"] == "ls" && trace["label"] == "Command")
        #expect(trace["rich"]![0]!["state"] == "waiting")
    }

    @Test func shellTraceSeparatesStreamsAndReportsFailure() {
        let args: JSON = ["command": "cargo test", "workingDirectory": "/w"]
        let ok = Self.toolEntry("a", "run_shell", status: "completed", arguments: args, raw: [
            "command": "cargo test", "workingDirectory": "/w/sub", "exitCode": 0, "succeeded": true,
            "durationMilliseconds": 1200, "stdoutBytes": 3, "stderrBytes": 9, "stdout": "ok\n", "stderr": "warning: x\n",
        ])
        let failed = Self.toolEntry("b", "run_shell", status: "completed", arguments: args,
                                    raw: ["exitCode": 2, "succeeded": false, "stdout": nil, "stderr": "boom\n"])
        let liveResult: JSON = [
            "status": "running", "command": "cargo test", "elapsedMilliseconds": 3400,
            "progress": ["stdoutBytes": 11, "stderrBytes": 0, "stdoutTail": "compiling\n", "stderrTail": nil],
        ]
        let live = Self.toolEntry("c", "run_shell", status: "running", arguments: args, result: liveResult.jsonString)
        let session = ConversationSession(Self.state([ok, failed, live]), individualWorkRows: true)
        let items = session.projection.view["items"]!.array!
        let terminals = items.map { $0["group"]!["events"]![0]!["trace"]!["rich"]![0]! }
        #expect(terminals[0]["state"] == "succeeded" && terminals[0]["working_directory"] == "/w/sub")
        #expect(terminals[0]["stderr"]!["text"] == "warning: x\n")
        #expect(terminals[0]["status"] == "Finished · exit 0 · 1.2 s")
        #expect(terminals[1]["state"] == "failed" && terminals[1]["exit_code"] == 2)
        #expect(terminals[2]["state"] == "running" && terminals[2]["stdout"]!["tail"] == true)
        #expect(terminals[2]["stderr"] == .null)
    }

    @Test func editDiffNumbersHunksAcrossTruncation() {
        let tool = Self.toolEntry("e", "apply_file_edits", status: "completed", arguments: [
            "changes": [["path": "src/a.rs"], ["path": "old.rs", "fileOp": ["kind": "rename", "destination": "new.rs"]]],
        ], raw: [
            "files": [
                ["path": "src/a.rs", "operation": "update", "diff": ["path": "src/a.rs", "hunks": [
                    ["oldStart": 10, "oldEnd": 13, "newStart": 10, "newEnd": 13, "truncated": false,
                     "lines": [" ctx", "-    old", "+    new", " tail"]],
                    ["oldStart": 40, "oldEnd": 200, "newStart": 41, "newEnd": 201, "truncated": true,
                     "lines": [" a", "-b", "+c", " ... diff preview truncated ...", " y", "-z", "+w", " end"]],
                ]]],
                ["path": "old.rs", "destination": "new.rs", "operation": "rename", "diff": ["path": "new.rs", "hunks": []]],
            ],
            "diagnostics": [["path": "src/a.rs", "severity": "warning", "message": "unused", "line": 12, "column": 3]],
        ])
        let trace = Self.firstTrace(ConversationSession(Self.state([tool])).projection.view)
        let diff = trace["rich"]![0]!
        let file = diff["files"]![0]!
        #expect(file["added"] == 3 && file["removed"] == 3 && file["truncated"] == true)
        let first = file["hunks"]![0]!
        #expect(first["header"] == "@@ -10,4 +10,4 @@")
        #expect(first["lines"]![1]! == ["kind": "removed", "old": 11, "new": nil, "text": "    old"])
        let second = file["hunks"]![1]!["lines"]!
        #expect(second[3]!["kind"] == "omitted")
        #expect(second[4]!["old"] == 198 && second[4]!["new"] == 199)
        #expect(second[7]!["old"] == 200 && second[7]!["new"] == 201)
        let renamed = diff["files"]![1]!
        #expect(renamed["path"] == "new.rs" && renamed["previous_path"] == "old.rs" && renamed["has_diff"] == true)
        #expect(trace["rich"]![1]!["items"]![0]!["line"] == 12)
        // Failed edits with no result keep their targets and add the error notice.
        let failed = Self.toolEntry("f", "apply_file_edits", status: "failed",
                                    arguments: ["changes": [["path": "big.rs"]]], error: "stale snapshot")
        let failedTrace = Self.firstTrace(ConversationSession(Self.state([failed])).projection.view)
        #expect(failedTrace["rich"]![0]!["files"]![0]!["has_diff"] == false)
        #expect(failedTrace["rich"]![1]! == ["type": "notice", "message": "stale snapshot", "is_error": true])
        #expect(failedTrace["attention"]!["kind"] == "problem")
    }

    @Test func readFileParsesAnchorsAndPreviews() {
        let single = Self.toolEntry("r", "read_file", status: "completed",
                                    arguments: ["path": "src/main.rs", "startLine": 1, "endLine": 400], raw: [
            "path": "src/main.rs", "snapshot": "s", "startLine": 3, "endLine": 6, "totalLines": 9,
            "lines": "3:ab12|fn main() {\n4:cd34|\n5:ef56|\tlet x = \"é|漢\";\n6:0a0a|}", "nextStartLine": 7,
        ])
        let batch = Self.toolEntry("b", "read_file", status: "completed",
                                   arguments: ["requests": [["path": "a"], ["path": "b"], ["path": "c"]]], raw: [
            ["path": "a", "startLine": 1, "endLine": 1, "totalLines": 1, "lines": "1:aa|only"],
            ["error": "no such file", "path": "b"],
            ["path": "c", "externalized": true, "artifactId": "art-3", "startLine": 1, "endLine": 900,
             "totalLines": 900, "preview": "1:aa|one\n2:bb|two\n3:cc|thr"],
        ])
        let items = ConversationSession(Self.state([single, batch]), individualWorkRows: true).projection.view["items"]!
        let file = items[0]!["group"]!["events"]![0]!["trace"]!["rich"]![0]!["files"]![0]!
        #expect(file["start_line"] == 3 && file["total_lines"] == 9 && file["next_start_line"] == 7)
        #expect(file["lines"]!.array!.map { $0["text"]!.string! } == ["fn main() {", "", "\tlet x = \"é|漢\";", "}"])
        let files = items[1]!["group"]!["events"]![0]!["trace"]!["rich"]![0]!["files"]!.array!
        #expect(files[1]["availability"] == "failed")
        #expect(files[2]["availability"] == "preview" && files[2]["artifact_id"] == "art-3")
        #expect(files[2]["lines"]!.array!.map { $0["number"]! } == [1, 2])
        let summary = items[1]!["group"]!["events"]![0]!["trace"]!["context"]
        #expect(summary == "a · +2 files")
    }

    @Test func textWithToolsHeadsDropdownAndOnlyLatestMessagesOfferMutation() {
        let harness = Self.state([
            ["id": "u1", "kind": ["type": "user", "content": "first"]],
            ["id": "r1", "kind": ["type": "reasoning", "content": "", "summary": "**Planning** the change"]],
            ["id": "a1", "kind": ["type": "assistant", "content": "Let me look.", "toolCalls": [
                ["id": "t1", "name": "read_file", "status": "completed", "arguments": "{\"path\":\"a.txt\"}"],
            ]]],
            ["id": "t1-dup", "kind": ["type": "toolCall", "toolCall":
                ["id": "t1", "name": "read_file", "status": "completed", "arguments": "{\"path\":\"a.txt\"}"]]],
            ["id": "a2", "kind": ["type": "assistant", "content": "Done.", "toolCalls": []]],
        ])
        var session = ConversationSession(harness)
        let items = session.projection.view["items"]!.array!
        #expect(items.map { $0["type"]!.string! } == ["entry", "activity", "entry"])
        let group = items[1]["group"]!
        #expect(group["narration"] == "Let me look." && group["thinking"] == "Planning the change")
        #expect(group["events"]!.array!.count == 1)
        #expect(items[0]["controls"]!.array!.map { $0["label"]!.string! } == ["Copy message", "Edit message"])
        #expect(items[2]["controls"]!.array!.map { $0["label"]!.string! } == ["Copy message", "Regenerate response"])
        let regenerate = session.apply(["type": "regenerate", "value": "a2"], state: harness)!
        #expect(regenerate.effect.regenerateLast)
        let copy = session.apply(["type": "copy", "value": "u1"], state: harness)!
        #expect(copy.effect.uiJSON == ["copy": ["entry_id": "u1", "text": "first"], "edit_draft": nil])
    }

    @Test func rawValuesKeepKeyOrderAndRustNumberText() {
        let value = ConversationRawValue.parse("{\"b\":1,\"a\":[1.0,1e21,-2,1.5e-7],\"c\":{}}")!
        #expect(value.prettyText == "{\n  \"b\": 1,\n  \"a\": [\n    1.0,\n    1e21,\n    -2,\n    1.5e-7\n  ],\n  \"c\": {}\n}")
        #expect(ConversationRawValue.parse("{\"a\":1,}") == nil)
    }
}
