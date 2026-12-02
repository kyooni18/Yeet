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
