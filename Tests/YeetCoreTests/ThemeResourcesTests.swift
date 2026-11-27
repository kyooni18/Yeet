import Foundation
import Testing
@testable import YeetCore

@Suite struct ThemeResourcesTests {
    /// Built-in names ignore case and surrounding space, empty input is refused, and a Lua palette's `bg` and `fg`
    /// also appear under the app's role names.
    @Test func referencesAndLuaAliasesFollowRustRules() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let palette = directory.appendingPathComponent("palette.lua")
        try Data("""
        return {
          bg = "#101010",
          fg = "#eeeeee",
        }
        """.utf8).write(to: palette)

        #expect(ThemeResources.builtinID("  Ember ") == "yeet")
        #expect(throws: ThemeError.self) { try ThemeResources.validateReference("  ") }
        let theme = try ThemeFile.load(path: palette.path)
        #expect(theme.colors.contains(
            ThemeColor(key: "background", color: ResourceColor(red: 0x10, green: 0x10, blue: 0x10))
        ))
        #expect(theme.colors.contains(
            ThemeColor(key: "text", color: ResourceColor(red: 0xee, green: 0xee, blue: 0xee))
        ))
    }

    /// `setTheme` writes the mode's key, `both` clears the mode keys, and an unknown mode is refused.
    @Test func setThemeWritesModeKeys() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(directory: directory)

        try store.setTheme(mode: "dark", value: " nord ")
        let dark = try store.themeSettings()
        #expect(dark.dark == "nord" && dark.light == nil && dark.theme == nil)

        try store.setTheme(mode: "both", value: "yeet")
        let both = try store.themeSettings()
        #expect(both.theme == "yeet" && both.dark == "yeet" && both.light == "yeet")

        #expect(throws: ConfigError.self) { try store.setTheme(mode: "sideways", value: "nord") }
    }
}
