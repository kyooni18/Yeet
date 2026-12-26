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
}
