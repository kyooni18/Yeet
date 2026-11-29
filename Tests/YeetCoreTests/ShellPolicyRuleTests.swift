import Testing
@testable import YeetCore

@Suite struct ShellPolicyRuleTests {
    /// A saved command prefix covers only the commands that start with its words, and never a command that writes files.
    @Test func allowedPrefixCoversOnlyPlainCommands() {
        let rules: Set<[String]> = [["cargo", "build"]]
        #expect(ShellPolicy.allowedByRule("cargo build --release", rules))
        #expect(!ShellPolicy.allowedByRule("cargo test", rules))
        #expect(!ShellPolicy.allowedByRule("cargo build > out.txt", rules))
        #expect(!ShellPolicy.allowedByRule("FOO=1 cargo build", rules))
        #expect(!ShellPolicy.allowedByRule("cargo build && rm -rf x", rules))
        #expect(!ShellPolicy.allowedByRule("cargo build", []))
    }
}
