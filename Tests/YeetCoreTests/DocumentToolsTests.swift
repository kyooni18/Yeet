import Testing
import Foundation
import GenericAI
@testable import YeetCore

@Suite(.serialized) struct DocumentToolsTests {
    /// The document tools over a fresh workspace holding a CSV, a Markdown file and a numeric CSV.
    private func tools() throws -> [String: Tool] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yc-doc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "name,score\nada,3\nbob,\n".write(to: root.appendingPathComponent("people.csv"), atomically: true, encoding: .utf8)
        try "# Title\n\nBody text.\n".write(to: root.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        try "x,y\n1,2\n2,4\n3,6\n".write(to: root.appendingPathComponent("pairs.csv"), atomically: true, encoding: .utf8)
        return Dictionary(uniqueKeysWithValues: DocumentTools.all(Workspace(root: root), store: ArtifactStore()).map { ($0.name, $0) })
    }

    private func call(_ tools: [String: Tool], _ name: String, _ args: JSON) async -> String {
        await tools[name]!(ToolCall(id: "1", name: name, arguments: args)).text
    }

    @Test func readDocumentReturnsKindContentAndArtifact() async throws {
        let t = try tools()
        let csv = JSON(parsing: await call(t, "read_document", ["path": "people.csv"])) ?? .null
        #expect(csv["artifactKind"]?.string == "delimited-data" && csv["mediaType"]?.string == "text/csv")
        #expect(csv["content"]?.string == "name\tscore\nada\t3\nbob\t\n" && csv["truncated"]?.bool == false)
        #expect(csv["artifactId"]?.string?.isEmpty == false)
        let md = JSON(parsing: await call(t, "read_document", ["path": "notes.md"])) ?? .null
        #expect(md["artifactKind"]?.string == "markdown" && md["content"]?.string == "# Title\n\nBody text.\n")
    }

    @Test func readArtifactAndSearchReturnStoredOutput() async throws {
        let t = try tools()
        let id = JSON(parsing: await call(t, "read_document", ["path": "people.csv"]))?["artifactId"]?.string ?? ""
        #expect(!id.isEmpty)
        #expect(await call(t, "read_artifact", ["id": .string(id)]).contains("bob"))
        #expect(await call(t, "search_artifact", ["id": .string(id), "query": "ada"]).contains("ada"))
        #expect(await call(t, "artifact_info", ["id": .string(id)]).contains("delimited-data"))
    }

    @Test func analyzeDataComputesCorrelation() async throws {
        let t = try tools()
        let r = JSON(parsing: await call(t, "analyze_data", ["path": "pairs.csv", "operation": "correlation",
                                                              "column": "x", "with": "y"])) ?? .null
        #expect(r["operation"]?.string == "correlation" && r["pairs"]?.int == 3 && r["rowCount"]?.int == 3)
        #expect(abs((r["pearson"]?.double ?? 0) - 1) < 1e-9)
        #expect(r["artifactKind"]?.string == "data-analysis" && r["artifactId"]?.string?.isEmpty == false)
    }
}
