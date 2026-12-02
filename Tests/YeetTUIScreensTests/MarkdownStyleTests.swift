import Foundation
import Testing
@testable import YeetTUIScreens

@Suite struct MarkdownStyleTests {
    @Test func markdownSpansCarryTheirStyles() {
        let rows = Markdown.sessionRows("# Title\n**bold** `code` [site](https://a.example)\n```swift\nlet x = 1\n```", width: 60)
        let spans = rows.flatMap { $0 }
        func style(of text: String) -> ScreenLine.Style? { spans.first { $0.text == text }?.style }

        #expect(style(of: "Title")?.foreground == .heading)
        #expect(style(of: "bold")?.isBold == true)
        #expect(style(of: "code")?.background == .code)
        #expect(style(of: "site")?.link == "https://a.example")
        #expect(style(of: "let")?.foreground == .keyword)
        #expect(style(of: "1")?.foreground == .number)
        #expect(style(of: "1")?.background == .code)
        // The text reads as before styles were added.
        #expect(rows[1].map(\.text).joined() == "bold code site (https://a.example)")
    }
}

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
