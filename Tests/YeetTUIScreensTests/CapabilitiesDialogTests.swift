import Foundation
import Testing
import YeetCore
@testable import YeetTUIScreens

@Suite struct CapabilitiesDialogTests {
    /// Every built-in, core ones included, toggles from its saved state.
    @Test func builtinsToggleFromSavedState() {
        var dialog = CapabilitiesDialog(disabled: ["builtin:memory", "builtin:shell"])
        #expect(dialog.items.first { $0.id == "builtin:memory" }?.enabled == false)
        #expect(dialog.items.first { $0.id == "builtin:shell" }?.enabled == false)
        #expect(dialog.items.first { $0.id == "builtin:file-read" }?.enabled == true)

        #expect(dialog.handle(.enter) == .toggle(id: "builtin:file-read", enabled: false))

        for _ in 0..<5 { dialog.handle(.down) }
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
