import Foundation
import Testing
@testable import YeetCore

@Suite struct SkillsTests {
    /// Frontmatter values are read with quotes removed and block scalars folded, a legacy file takes its folder name and
    /// first heading, and a missing description is refused with the sidecar's message.
    @Test func frontmatterAndLegacyFilesParse() throws {
        let quoted = try SkillMarkdown.parse(
            "---\nname: \"PDF Tools\"\ndescription: |\n  Reads PDFs\n  and forms  # comment\n---\nBody\n", fallbackName: "x")
        #expect(quoted == SkillMarkdown.Frontmatter(name: "pdf-tools", description: "Reads PDFs\nand forms"))

        let legacy = try SkillMarkdown.parse("<!-- note -->\n# Deploy Helper\nSteps", fallbackName: "Deploy_Helper")
        #expect(legacy == SkillMarkdown.Frontmatter(name: "deploy-helper", description: "Deploy Helper"))

        #expect(throws: SkillError("Skill pdf frontmatter requires description")) {
            _ = try SkillMarkdown.parse("---\nname: pdf\n---\n", fallbackName: nil)
        }
    }

    /// The first root holding a name wins, the project root comes first, a broken skill in a later root still fails the
    /// listing, and the result is sorted by name.
    @Test func firstRootWinsAndBrokenSkillsFail() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let project = base.appendingPathComponent("project", isDirectory: true)
        let config = base.appendingPathComponent("config", isDirectory: true)
        let bundled = base.appendingPathComponent("bundled", isDirectory: true)
        try writeSkill(project.appendingPathComponent(".yeet/skills/shared"), "---\nname: shared\ndescription: from project\n---\n")
        try writeSkill(config.appendingPathComponent("skills/shared"), "---\nname: shared\ndescription: from user\n---\n")
        try writeSkill(config.appendingPathComponent("skills/zed"), "---\nname: zed\ndescription: last\n---\n")
        try writeSkill(bundled.appendingPathComponent("pdf"), "---\nname: pdf\ndescription: Read PDFs\n---\n")

        let registry = SkillRegistry(configDirectory: config, projectRoot: project, bundledRoot: bundled, codexRoot: nil)
        let listed = try registry.list()
        #expect(listed.map { "\($0.name)\t\($0.description)" } == ["pdf\tRead PDFs", "shared\tfrom project", "zed\tlast"])

        try writeSkill(bundled.appendingPathComponent("broken"), "---\nname: broken\n")
        #expect(throws: (any Error).self) {
            _ = try registry.list()
        }
    }

    private func writeSkill(_ folder: URL, _ text: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appendingPathComponent("SKILL.md"))
    }
}
