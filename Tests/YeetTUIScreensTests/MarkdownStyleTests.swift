import Foundation
import Testing
@testable import YeetTUIScreens

@Suite struct StreamingLayoutTests {
    /// A streamed reply laid out in a settled prefix and a growing tail draws the same screen as the whole text at once,
    /// and a blank line inside an open code fence does not split it.
    @Test func streamedReplyMatchesWholeLayout() {
        let text = "# Plan\n\nFirst paragraph.\n\n```swift\nlet a = 1\n\nlet b = 2\n```\n\n- one\n\n- two\n\nTail grows"
        func screen(_ entries: [TranscriptEntry], streaming: String?) -> [String] {
            let screen = SessionScreen(sessionID: "s", title: "T", model: "", entries: entries, streamingText: streaming)
            let canvas = screen.canvas(width: 60, height: 40, location: "")
            return (0..<40).map { canvas.text(row: $0) }
        }
        let user = TranscriptEntry(.user, "go")
        #expect(screen([user], streaming: text) == screen([user, TranscriptEntry(.assistant, text)], streaming: nil))
        let open = "Intro\n\n```\na\n\nb"
        #expect(open[SessionScreen.stableSplit(open)...] == "```\na\n\nb")
    }
}
