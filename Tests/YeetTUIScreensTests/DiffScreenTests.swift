import Foundation
import Testing
@testable import YeetTUIScreens

@Suite struct DiffScreenTests {
    /// A changed line wider than the patch pane continues on the rows below its first row, so its end can still be read
    /// at 60 columns, where the pane is narrowest.
    @Test func longChangedLineWrapsInsteadOfBeingCut() {
        let added = "+    정산 합계는 item.quantity > 0 인 항목만 포함하도록 바꾸고 나머지 조건도 그대로 둔다 and item.quantity > 0)"
        let screen = DiffScreen(
            location: "~/Code", root: "/tmp/repo", paths: ["src/price.py"], statuses: [" M"],
            lines: ["@@ -1,1 +1,1 @@", "-    return total", added])
        let canvas = screen.canvas(width: 60, height: 20, now: Date(timeIntervalSince1970: 0), tabs: [])
        // The end of the line wraps across two rows at this width, so each half is checked on its own.
        #expect((0..<20).contains { canvas.text(row: $0).contains("and item.quantity") })
        #expect((0..<20).contains { canvas.text(row: $0).contains("> 0)") })
        #expect((0..<20).contains { canvas.text(row: $0).contains("정산 합계는") })
    }

    /// At 60 columns the rail is too narrow to show paired Korean names in full, so the selected file's whole path sits under
    /// its heading, and the totals of all changed files stay on screen.
    @Test func narrowDiffShowsSelectedPathAndTotals() {
        let screen = DiffScreen(
            location: "~/Code", root: "/tmp/repo",
            paths: ["청구내역/정산_합계_검증_discount.py", "청구내역/정산_합계_검증_total.py"], statuses: [" M", " M"],
            selected: 1, lines: ["@@ -1,1 +1,1 @@", "-a", "+b"], addedTotal: 30, removedTotal: 12)
        let canvas = screen.canvas(width: 60, height: 20, now: Date(timeIntervalSince1970: 0), tabs: [])
        #expect(canvas.text(row: 3).contains("청구내역/정산_합계_검증_total.py"))
        #expect((0..<20).contains { canvas.text(row: $0).contains("+30 -12") })
    }

    /// Enter asks for a changed file to be shown in Files by its absolute path, even when the path is nested and holds Korean.
    /// A deleted file has nothing to open, so the summary says so and no request is made.
    @Test func enterRequestsTheChangedFileAndNamesADeletedOne() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let folder = root + "/청구내역"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder + "/정산_합계_검증_total.py", contents: Data("a = 1\n".utf8))
        defer { try? FileManager.default.removeItem(atPath: root) }

        var changed = DiffScreen(
            location: "~/Code", root: root, paths: ["청구내역/정산_합계_검증_total.py"], statuses: [" M"],
            lines: ["@@ -1 +1 @@", "-a = 0", "+a = 1"])
        _ = changed.handle(.enter)
        let request = changed.takeFileRequest()
        #expect(request == folder + "/정산_합계_검증_total.py")
        #expect(changed.takeFileRequest() == nil)

        var deleted = DiffScreen(
            location: "~/Code", root: root, paths: ["청구내역/정산_합계_검증_total.py", "src/gone.py"], statuses: [" M", " D"],
            selected: 1, lines: ["@@ -1 +0,0 @@", "-gone = 1"])
        _ = deleted.handle(.character("o"))
        #expect(deleted.takeFileRequest() == nil)
        #expect(deleted.notice == "Deleted: no file to open in Files")
        _ = deleted.handle(.down)
        #expect(deleted.notice == nil)
    }

    /// Git is read after the key returns. A patch that arrives after the selection moved on must not show under the other
    /// file's name, and a refresh keeps the selected file when a new one sorts above it.
    @Test func lateReadsStayWithTheirFileAndRefreshKeepsTheSelection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        git.arguments = ["git", "-C", root.path, "init", "-q"]
        try git.run()
        git.waitUntilExit()
        try "첫째\n".write(to: root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try "둘째\n".write(to: root.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)

        var screen = DiffScreen.open(workspace: root)
        #expect(screen.paths.isEmpty)
        func finish() { while case let loads = screen.takeLoads(), !loads.isEmpty { loads.forEach { screen.receive($0.run()) } } }
        finish()
        #expect(screen.lines.contains("+첫째"))

        _ = screen.handle(.right)
        #expect(screen.lines.isEmpty)
        let second = screen.takeLoads()
        _ = screen.handle(.left)
        let first = screen.takeLoads()
        first.forEach { screen.receive($0.run()) }
        second.forEach { screen.receive($0.run()) }
        #expect(screen.selectedPath == "b.txt")
        #expect(screen.lines.contains("+첫째"))
        #expect(!screen.lines.contains("+둘째"))

        _ = screen.handle(.right)
        finish()
        try "새\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = screen.handle(.character("r"))
        finish()
        #expect(screen.paths == ["a.txt", "b.txt", "c.txt"])
        #expect(screen.selectedPath == "c.txt")
        #expect(screen.lines.contains("+둘째"))
    }

    /// The complete +N -M totals render on one row at every width, never clipped by a narrow rail
    /// or by the composer marker below it. Large totals stay whole at 60 columns.
    @Test func totalsRenderCompleteAtEveryWidth() {
        let screen = DiffScreen(
            location: "~/Code", root: "/tmp/repo",
            paths: ["a.py", "b.py"], statuses: [" M", " M"],
            selected: 0, lines: ["@@ -1,1 +1,1 @@", "-a", "+b"], addedTotal: 1234567, removedTotal: 8901234)
        for width in [60, 100, 160] {
            let canvas = screen.canvas(width: width, height: 20, now: Date(timeIntervalSince1970: 0), tabs: [])
            #expect((0..<20).contains { canvas.text(row: $0).contains("+1234567 -8901234") })
        }
    }

    /// Below 60 columns the rail closes, so the file count and totals stay visible on their own row
    /// instead of disappearing with the rail.
    @Test func totalsVisibleBelowSixtyColumns() {
        let screen = DiffScreen(
            location: "~/Code", root: "/tmp/repo",
            paths: ["a.py", "b.py"], statuses: [" M", " M"],
            selected: 0, lines: ["@@ -1,1 +1,1 @@", "-a", "+b"], addedTotal: 30, removedTotal: 12)
        for width in [44, 50, 59] {
            let canvas = screen.canvas(width: width, height: 20, now: Date(timeIntervalSince1970: 0), tabs: [])
            #expect((0..<20).contains { canvas.text(row: $0).contains("2 files · +30 -12") })
        }
    }
}
