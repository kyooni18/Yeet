import Testing
@testable import YeetTUIScreens

@Suite struct AuthDialogTests {
    /// `k` takes a pasted key for the highlighted provider; Enter returns it trimmed, and `l` signs in.
    @Test func keyEntryAndLogin() {
        var dialog = AuthDialog(rows: [.init(provider: "openai", authenticated: false, method: "none"),
                                       .init(provider: "openrouter", authenticated: false, method: "none")])
        _ = dialog.handle(.down)
        _ = dialog.handle(.character("k"))
        _ = dialog.handle(.paste(" sk-1\n"))
        #expect(dialog.handle(.enter) == .setKey("openrouter", "sk-1"))
        #expect(dialog.handle(.character("l")) == .login("openrouter"))
    }
}
