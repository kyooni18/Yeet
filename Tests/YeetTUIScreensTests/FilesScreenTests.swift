import Foundation
import Testing
@testable import YeetTUIScreens
@testable import YeetCore

@Suite struct FilesScreenTests {
    /// Opening a diff file in Files lists its folder and puts the cursor on that file, for a Korean name in a nested folder.
    @Test func revealListsTheFileFolderWithTheFileUnderTheCursor() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let folder = root + "/청구내역/정산"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for name in ["가_첫번째.py", "정산_합계_검증_total.py", "zeta.txt"] {
            FileManager.default.createFile(atPath: folder + "/" + name, contents: Data())
        }
        defer { try? FileManager.default.removeItem(atPath: root) }

        let git = GitSnapshot.load(workspace: URL(fileURLWithPath: root))
        let screen = FilesScreen(workspace: root, git: git, revealing: folder + "/정산_합계_검증_total.py")
        #expect(screen.dir == folder)
        #expect(screen.selectedPath == folder + "/정산_합계_검증_total.py")
        #expect(screen.recent.first == folder)
    }

    @Test func longKoreanNamesKeepTheirSuffixAndTheSelectedNameWraps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let prefix = String(repeating: "정산_보고서_한국어_테스트_공통  파일명_", count: 2)
        let names = ["매출.txt", "환불.txt"].map { prefix + $0 }
        for name in names {
            try Data().write(to: root.appendingPathComponent(name))
        }

        let git = GitSnapshot.load(workspace: root)
        var screen = FilesScreen(workspace: root.path, git: git, revealing: root.appendingPathComponent(names[0]).path)
        for (name, suffix) in zip(names, ["매출.txt", "환불.txt"]) {
            #expect(screen.selectedPath == root.path + "/" + name)
            let canvas = screen.canvas(width: 60, height: 20, now: Date(), tabs: [], location: root.path)
            let rows = (2..<19).map { canvas.text(row: $0) }
            let selected = try #require(rows.first { $0.hasPrefix("▌") })
            #expect(selected.contains("정산_보고서"))
            #expect(selected.contains("…"))
            #expect(selected.trimmingCharacters(in: .whitespaces).hasSuffix(suffix))

            let start = try #require(rows.firstIndex { $0.hasPrefix(" ↳ ") })
            let detail = rows[start...].map { $0.dropFirst(3).trimmingCharacters(in: .whitespaces) }.joined()
            #expect(detail == name)
            screen.handle(.down)
        }
    }

    /// A workspace whose folder name arrives decomposed is kept composed, so the rail and the location line draw Hangul as syllables.
    @Test func workspaceNameIsComposedForDrawing() {
        let composed = "/tmp/청구내역"
        let decomposed = composed.decomposedStringWithCanonicalMapping
        let screen = FilesScreen(workspace: decomposed, git: GitSnapshot.load(workspace: URL(fileURLWithPath: "/tmp")))
        #expect(screen.workspace.unicodeScalars.elementsEqual(composed.unicodeScalars))
    }
}
