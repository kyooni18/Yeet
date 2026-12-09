import Testing
@testable import YeetRemote

struct WindowsCommandLineTests {
    @Test func quotesLikeCommandLineToArgvW() {
        #expect(windowsQuotedArgument("remote") == "remote")
        #expect(windowsQuotedArgument("") == "\"\"")
        #expect(windowsQuotedArgument("C:\\Program Files\\yeet.exe") == "\"C:\\Program Files\\yeet.exe\"")
        #expect(windowsQuotedArgument("a \"b\"") == "\"a \\\"b\\\"\"")
        #expect(windowsQuotedArgument("dir x\\") == "\"dir x\\\\\"")
    }
}
