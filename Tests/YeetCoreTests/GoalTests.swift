import Foundation
import GenericAI
import Testing
@testable import YeetCore

@Suite struct GoalTests {
    /// Only a verified success passes. Malformed replies, extra members, unsupported verdicts and unexplained blockers do not.
    @Test func judgeAcceptsOnlyVerifiedSuccess() {
        #expect(!GoalJudge.verdict(from: "not json").passed)
        #expect(!GoalJudge.verdict(from: #"{"verdict":"success","evidence":[],"remaining":[]}"#).passed)
        #expect(!GoalJudge.verdict(from: #"{"verdict":"success","evidence":["test passed"],"remaining":["deploy"]}"#).passed)
        #expect(!GoalJudge.verdict(from: #"{"verdict":"success","evidence":["x"],"remaining":[],"extra":1}"#).passed)
        #expect(GoalJudge.verdict(from: #"{"verdict":"success","evidence":["test passed"],"remaining":[]}"#).passed)
        #expect(GoalJudge.verdict(
            from: #"{"verdict":"blocked","evidence":["no device"],"remaining":["connect the device"]}"#).blocked)
        #expect(!GoalJudge.verdict(from: #"{"verdict":"blocked","evidence":[],"remaining":[]}"#).blocked)
    }

    /// A well-formed verdict wrapped in a code fence or a sentence of prose is still read, so a model that cannot emit
    /// bare JSON is not stuck on "invalid JSON"; genuinely malformed replies still fail.
    @Test func judgeReadsVerdictWrappedInFencesOrProse() {
        let fenced = "```json\n{\"verdict\":\"success\",\"evidence\":[\"test passed\"],\"remaining\":[]}\n```"
        #expect(GoalJudge.verdict(from: fenced).passed)
        let prose = "Here is my assessment:\n{\"verdict\":\"success\",\"evidence\":[\"build ok\"],\"remaining\":[]}\nDone."
        #expect(GoalJudge.verdict(from: prose).passed)
        #expect(GoalJudge.verdict(from: prose).reason != "strict goal judge returned invalid JSON")
        // No object at all is still invalid.
        #expect(GoalJudge.verdict(from: "I think the goal is done.").reason == "strict goal judge returned invalid JSON")
    }

    /// The judge reads tool output only, so assistant and user text never reaches it. When the budget runs out, the
    /// oldest observation keeps its tail, where command summaries usually sit.
    @Test func evidenceIsToolOutputWithinBudget() {
        let history: [Message] = [
            Message.user("please ship it"),
            Message.assistant("Everything passed; definitely done."),
            Message.tool(ToolResult(
                callID: "long", name: "run_shell",
                content: [.text(String(repeating: "x", count: 30_000) + "\nverification: passed")])),
            Message.tool(ToolResult(
                callID: "check", name: "run_shell", content: [.text(#"{"exitCode":1,"stderr":"tests failed"}"#)])),
        ]
        let evidence = GoalJudge.renderEvidence(history)
        #expect(evidence.unicodeScalars.count <= 24_000)
        #expect(evidence.contains("tests failed"))
        #expect(evidence.contains("verification: passed"))
        #expect(evidence.contains("omitted for judge budget"))
        #expect(!evidence.contains("definitely done"))
        #expect(!evidence.contains("please ship it"))
    }

    /// Three idle checkpoints ask for a recovery, and real progress clears the streak. A second consecutive blocked
    /// verdict hands the goal to the user until they amend it.
    @Test func stallsRecoverAndBlockersNeedTheUser() {
        var progress = GoalProgress()
        #expect(progress.checkpoint(forceRecovery: false) == .proceed)
        #expect(progress.checkpoint(forceRecovery: false) == .proceed)
        #expect(progress.checkpoint(forceRecovery: false) == .recover)
        progress.recordProgress()
        #expect(progress.checkpoint(forceRecovery: false) == .proceed)
        #expect(progress.recoveries == 0)

        var goal = GoalJob(objective: "flash firmware")
        let blocked = GoalJudge.verdict(
            from: #"{"verdict":"blocked","evidence":["no device attached"],"remaining":["connect the target device"]}"#)
        let failure = GoalJudge.verdict(from: #"{"verdict":"failure","evidence":["build ran"],"remaining":["fix test"]}"#)
        goal.checkpoint(blocked)
        #expect(!goal.needsUser)
        goal.checkpoint(failure)
        goal.checkpoint(blocked)
        #expect(!goal.needsUser)
        goal.checkpoint(blocked)
        #expect(goal.needsUser)
        goal.amend("device is connected now")
        #expect(!goal.needsUser)
    }

    /// Goal mode is stored per session and reads back as off until it is turned on.
    @Test func goalModeIsStoredPerSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(configDirectory: root)
        #expect(try await store.goalMode("goal-1") == false)
        try await store.setGoalMode("goal-1", enabled: true)
        #expect(try await store.goalMode("goal-1"))
        try await store.setGoalMode("goal-1", enabled: false)
        #expect(try await store.goalMode("goal-1") == false)
    }
}
