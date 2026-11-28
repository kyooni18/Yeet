import Foundation
import Testing
@testable import YeetCore

@Suite struct SandboxPolicyTests {
    /// A missing file reads as unlimited. A saved policy round-trips, and a legacy 30-second limit loads as the default.
    @Test func missingFileIsUnlimitedAndLegacyLimitsLoadAsDefaults() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try SandboxPolicyStore(workspaceRoot: root)
        #expect(try store.load() == .unlimited)

        var policy = SandboxPolicy()
        policy.limits = SandboxPolicy.Limits(
            wallTimeSeconds: 30, maxStdoutBytes: 1_048_576, maxStderrBytes: 1_048_576,
            maxMemoryBytes: 536_870_912, maxProcesses: 32)
        try store.save(policy)
        #expect(try store.load().limits == .standard)
        #expect(try store.load().preset == .safe)
    }

    /// Unknown fields and out-of-range limits are rejected, as the Rust loader does.
    @Test func rejectsUnknownFieldsAndInvalidLimits() throws {
        let unknown = Data(#"{"version":1,"workspaceRead":{"mode":"none"},"scratchWritable":true,"networkAllow":[],"environment":{},"secretIDs":[],"limits":{"wallTimeSeconds":60,"maxStdoutBytes":1,"maxStderrBytes":1,"maxMemoryBytes":67108864,"maxProcesses":1},"extra":1}"#.utf8)
        #expect(throws: SandboxPolicyError.self) { try SandboxPolicy.decode(unknown) }

        let tooLong = Data(#"{"version":1,"workspaceRead":{"mode":"none"},"scratchWritable":true,"networkAllow":[],"environment":{},"secretIds":[],"limits":{"wallTimeSeconds":86401,"maxStdoutBytes":1,"maxStderrBytes":1,"maxMemoryBytes":67108864,"maxProcesses":1}}"#.utf8)
        #expect(throws: SandboxPolicyError.self) { try SandboxPolicy.decode(tooLong) }
    }
}
