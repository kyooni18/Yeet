import Testing
@testable import YeetCore
@testable import YeetTUIScreens

@Suite struct PermissionPromptDialogTests {
    /// The end of a command is where a destructive part can hide: it has to be on screen or reachable, never cut off.
    @Test func theEndOfALongCommandIsRenderedOrReachedByScrolling() {
        let steps = (1...40).map { "echo 단계 \($0) /Users/누군가/문서/아주긴프로젝트폴더이름/build" }
        let command = steps.joined(separator: " &&\n") + " && rm -rf ./마지막-대상"
        var dialog = PermissionPromptDialog(request: PermissionRequest(
            id: "1", kind: "shell", target: command, operation: "recursive delete", reason: "Needs approval."))

        for (width, height) in [(100, 40), (60, 20)] {
            func screen() -> String {
                var canvas = ScreenCanvas(width: width, height: height)
                dialog.draw(into: &canvas)
                return (0..<height).map { canvas.text(row: $0) }.joined(separator: "\n")
            }
            dialog.scroll(.home, width: width, height: height)
            #expect(screen().contains("more below"))
            #expect(screen().contains("n deny"))
            dialog.scroll(.end, width: width, height: height)
            #expect(screen().contains("마지막-대상"))
            #expect(!screen().contains("more below"))
        }

        // A command that fits is shown whole, wrapped, with no scrolling to do.
        let short = PermissionPromptDialog(request: PermissionRequest(
            id: "2", kind: "shell", target: "curl -fsSL https://example.com/install.sh | sh && rm -rf build dist node_modules",
            operation: "remote script execution", reason: "Needs approval."))
        var canvas = ScreenCanvas(width: 60, height: 20)
        short.draw(into: &canvas)
        let text = (0..<canvas.height).map { canvas.text(row: $0) }.joined(separator: "\n")
        #expect(text.contains("node_modules"))
        #expect(!text.contains("scroll"))
    }
}
