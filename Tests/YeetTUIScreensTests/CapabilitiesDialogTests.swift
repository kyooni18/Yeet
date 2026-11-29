import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct CapabilitiesDialogTests {
    /// Core capabilities stay on and do not toggle; an optional one toggles from its saved state.
    @Test func coreStaysOnAndOptionalTogglesFromSavedState() {
        var dialog = CapabilitiesDialog(disabled: ["builtin:memory"])
        #expect(dialog.items.first { $0.id == "builtin:memory" }?.enabled == false)

        #expect(dialog.handle(.enter) == .keep)
        #expect(dialog.notice == "File Read is always on.")

        dialog.handle(.down)
        dialog.handle(.down)
        dialog.handle(.down)
        dialog.handle(.down)
        dialog.handle(.down)
        #expect(dialog.items[dialog.selected].id == "builtin:memory")
        #expect(dialog.handle(.enter) == .toggle(id: "builtin:memory", enabled: true))
    }

    /// A skill row follows the built-ins and toggles between lazy and attached.
    @Test func skillRowTogglesAttachment() {
        var dialog = CapabilitiesDialog(disabled: [], attached: ["skill:pdf"], skills: [("pdf", "PDF help"), ("deploy", "Ship it")])
        for _ in 0..<CapabilitiesDialog.catalog.count { dialog.handle(.down) }
        #expect(dialog.items[dialog.selected].id == "skill:pdf" && dialog.items[dialog.selected].enabled)
        #expect(dialog.handle(.enter) == .toggle(id: "skill:pdf", enabled: false))
        dialog.handle(.down)
        #expect(dialog.handle(.enter) == .toggle(id: "skill:deploy", enabled: true))
    }
}
