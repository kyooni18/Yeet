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
        #expect((0..<20).contains { canvas.text(row: $0).contains("and item.quantity > 0)") })
        #expect((0..<20).contains { canvas.text(row: $0).contains("정산 합계는") })
    }
}
