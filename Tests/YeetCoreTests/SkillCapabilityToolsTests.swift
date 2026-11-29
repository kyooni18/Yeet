import Testing
import Foundation
import GenericAI
@testable import YeetCore

@Suite struct SkillCapabilityToolsTests {
    @Test func skillIsFoundActivatedAndReadUnlessDisabled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yc-" + UUID().uuidString)
        let skill = root.appendingPathComponent(".yeet/skills/pdf", isDirectory: true)
        try FileManager.default.createDirectory(at: skill.appendingPathComponent("ref"), withIntermediateDirectories: true)
        try "---\nname: pdf\ndescription: Work with PDF files\n---\n\nUse ref/notes.md.\n".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try "page tips".write(to: skill.appendingPathComponent("ref/notes.md"), atomically: true, encoding: .utf8)
        let registry = SkillRegistry(configDirectory: root.appendingPathComponent("config"), projectRoot: root, bundledRoot: nil, codexRoot: nil)
        let tools = Dictionary(uniqueKeysWithValues: SkillCapabilityTools.all(registry: registry, workspaceRoot: root).map { ($0.name, $0) })
        func call(_ name: String, _ args: JSON) async -> ToolResult {
            await tools[name]!(ToolCall(id: "1", name: name, arguments: args))
        }

        #expect(await call("skill_read_file", ["skill": "pdf", "path": "ref/notes.md"]).isError)
        let found = JSON(parsing: await call("find_capabilities", ["query": "pdf"]).text)
        #expect(found?.array?.first?["id"]?.string == "skill:pdf")
        let activated = JSON(parsing: await call("activate_capability", ["capability": "skill:pdf"]).text)
        #expect(activated?["instructions"]?.string == "Use ref/notes.md.\n")
        #expect(await call("skill_read_file", ["skill": "pdf", "path": "ref/notes.md"]).text == "page tips")
        #expect(await call("skill_read_file", ["skill": "pdf", "path": "../../settings.json"]).isError)

        var settings = ProjectSettings()
        settings.capabilities.disabled = ["skill:pdf"]
        let store = try ProjectSettingsStore(workspaceRoot: root)
        try store.save(settings)
        #expect(JSON(parsing: await call("find_capabilities", [:]).text)?.array?.isEmpty == true)
    }

    @Test func explicitInvocationAndScriptCommand() throws {
        #expect(SkillActivations.explicitName("$pdf-tools fill this") == "pdf-tools")
        #expect(SkillActivations.explicitName("$Pdf go") == nil)
        #expect(SkillActivations.explicitName("use $pdf") == nil)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yc-" + UUID().uuidString)
        let skill = root.appendingPathComponent(".yeet/skills/pdf", isDirectory: true)
        try FileManager.default.createDirectory(at: skill.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try "---\nname: pdf\ndescription: d\npolicy:\n  allow_implicit_invocation: false\n---\nBody".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try "print(1)".write(to: skill.appendingPathComponent("scripts/fill.py"), atomically: true, encoding: .utf8)
        let state = SkillActivations(
            registry: SkillRegistry(configDirectory: root.appendingPathComponent("config"), projectRoot: root, bundledRoot: nil, codexRoot: nil),
            workspaceRoot: root)
        #expect(throws: (any Error).self) { try state.activate("pdf") }
        #expect(try state.activateExplicit("pdf") == "Body")
        let call = try state.scriptCall(skill: "pdf", path: "scripts/fill.py", args: ["a b"])
        #expect(call["command"]?.string?.hasSuffix("'python3' '\(skill.resolvingSymlinksInPath().path)/scripts/fill.py' 'a b'") == true
            || call["command"]?.string?.hasSuffix("'python3' '\(skill.path)/scripts/fill.py' 'a b'") == true)
        #expect(throws: (any Error).self) { try state.scriptCall(skill: "pdf", path: "SKILL.md", args: []) }
    }
}
