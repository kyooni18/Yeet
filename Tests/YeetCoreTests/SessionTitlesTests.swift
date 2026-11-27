import Testing
@testable import YeetCore

@Suite struct SessionTitlesTests {
    /// Keeps the Rust title contract: no narration rejection or case rewrite, no
    /// truncation of generated output, four-word and 32-scalar fallback labels, and a
    /// 1,600 + 800 character model input excerpt.
    @Test func titleContractMatchesHarnessRules() {
        #expect(SessionTitles.normalizeGeneratedTitle("Title: \"Rust TUI migration.\"") == "Rust TUI migration")
        #expect(SessionTitles.normalizeGeneratedTitle("The user wants a fix for login redirects.") == "The user wants a fix for login redirects")
        #expect(SessionTitles.normalizeGeneratedTitle("\n  Mün animation bug\nignored") == "Mün animation bug")
        #expect(SessionTitles.normalizeGeneratedTitle("   \n\t ") == nil)
        #expect(SessionTitles.normalizeGeneratedTitle("Title: ...") == nil)
        #expect(SessionTitles.fallbackTitle(firstUserMessage: "find issues and fix the login redirect bug") == "find issues and fix")
        #expect(SessionTitles.fallbackTitle(firstUserMessage: "  ") == "New chat")
        let long = String(repeating: "a", count: 2_400) + "b"
        #expect(SessionTitles.titlePromptExcerpt(long)
            == String(repeating: "a", count: 1_600) + "\n[... title input omitted ...]\n" + String(repeating: "a", count: 799) + "b")
    }
}
