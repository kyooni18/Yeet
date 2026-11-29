import Testing
import Foundation
@testable import YeetCore

@Suite struct TaskStoreTests {
    /// A task Rust wrote is read back; an interval task is claimed when due, advances before it runs, and settles.
    @Test func rustTaskIsClaimedAndSettled() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yc-" + UUID().uuidString)
        let store = try TaskStore(directory: directory)
        let folder = directory.resolvingSymlinksInPath().path
        let body = #"{"id":"t1","draft":{"name":"n","prompt":"p","folder":"\#(folder)","model":"openai/gpt","schedule":{"kind":"interval","seconds":60}},"enabled":true,"next_run":"2026-01-01T00:00:00.123456789Z","running":false,"last_run":null,"last_result":null,"session_id":null}"#
        let db = try MemoryDatabase(path: directory.appendingPathComponent("tasks.sqlite3").path)
        _ = try db.run("INSERT INTO scheduled_tasks(id, body) VALUES (?1, ?2)", [.text("t1"), .text(body)])

        let now = try TaskDates.decode("2026-01-01T00:00:30Z")
        let claimed = try #require(try store.claim(now: now))
        #expect(claimed.running && claimed.nextRun == now.addingTimeInterval(60))
        #expect(try store.claim(now: now) == nil)
        try store.finish("t1", result: "Completed", sessionID: "s1", now: now)
        let settled = try #require(try store.list().first)
        #expect(!settled.running && settled.enabled && settled.lastResult == "Completed" && settled.sessionID == "s1")

        #expect(throws: TaskError.self) {
            try store.apply(.save(id: nil, draft: TaskDraft(name: "x", prompt: "/help", folder: folder, model: "a/b", schedule: .interval(seconds: 5))))
        }
    }
}
