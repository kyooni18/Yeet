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

    /// A workspace whose folder name arrives decomposed is kept composed, so the rail and the location line draw Hangul as syllables.
    @Test func workspaceNameIsComposedForDrawing() {
        let composed = "/tmp/청구내역"
        let decomposed = composed.decomposedStringWithCanonicalMapping
        let screen = FilesScreen(workspace: decomposed, git: GitSnapshot.load(workspace: URL(fileURLWithPath: "/tmp")))
        #expect(screen.workspace.unicodeScalars.elementsEqual(composed.unicodeScalars))
    }
}
