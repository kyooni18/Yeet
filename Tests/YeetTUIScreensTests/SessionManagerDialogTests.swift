import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct SessionManagerDialogTests {
    @Test func theOpenSessionCanBeRenamedButNotMovedOrDeleted() {
        var manager = SessionManagerDialog(id: "a", title: "Rich", workspaces: ["/work"])
        _ = manager.handle(.character("m"), currentSessionID: "a")
        #expect(manager.stage == .actions)
        #expect(manager.error != nil)
        #expect(manager.handle(.character("r"), currentSessionID: "a") == .keep)
        #expect(manager.stage == .rename)
    }

    @Test func deleteNeedsTheWordDeleteAndEnterSubmitsIt() {
        var manager = SessionManagerDialog(id: "b", title: "Old", workspaces: [])
        _ = manager.handle(.character("d"), currentSessionID: nil)
        #expect(manager.handle(.enter, currentSessionID: nil) == .keep)
        for character in "delete" { _ = manager.handle(.character(character), currentSessionID: nil) }
        #expect(manager.handle(.enter, currentSessionID: nil) == .delete(id: "b"))
    }
}
