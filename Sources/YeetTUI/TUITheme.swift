import Foundation
import YeetCore
import TesseraTerminal
import YeetTUIScreens

/// The colours the screens' style roles are drawn in: Tessera's theme, with Yeet's own palette name, theme files and
/// settings laid over it.
typealias TUITheme = Theme

extension Theme {
    /// The default uses warm graphite and a persimmon accent. Keep explicit Tessera themes intact.
    private static func yeetBase(_ id: String) -> Base? {
        guard id == "yeet" else { return builtinBases[id] }
        var base = builtinBases["tessera"]!
        base.background = RGB(21, 20, 19)
        base.text = RGB(244, 240, 233)
        base.accent = RGB(255, 133, 77)
        return base
    }

    static let fallbackDark = Theme(id: "yeet", base: yeetBase("yeet")!)
    static let fallbackLight = Theme(id: "adwaita", base: yeetBase("adwaita")!)

    /// A built-in theme by name, or a theme file's colours laid over the built-in of the same lightness.
    static func named(_ reference: String, light: Bool) -> TUITheme {
        if let id = ThemeResources.builtinID(reference), let base = yeetBase(id) { return TUITheme(id: id, base: base) }
        let fallback = light ? fallbackLight : fallbackDark
        guard let file = try? ThemeFile.load(path: reference) else { return fallback }
        var base = yeetBase(fallback.id)!
        // Theme files name their colours many ways; the last path component of each key is matched to a role.
        for color in file.colors {
            let key = color.key.lowercased().split(whereSeparator: { ".:_-/".contains($0) }).last.map(String.init) ?? ""
            let rgb = RGB(color.color.red, color.color.green, color.color.blue)
            switch key {
            case "background", "bg", "base": base.background = rgb
            case "foreground", "fg", "text": base.text = rgb
            case "accent", "primary", "blue": base.accent = rgb
            case "warning", "yellow": base.warning = rgb
            case "success", "green": base.success = rgb
            case "error", "red": base.error = rgb
            case "keyword", "purple", "magenta": base.keyword = rgb
            case "string": base.string = rgb
            case "comment": base.comment = rgb
            case "number", "constant", "orange": base.number = rgb
            case "type": base.type = rgb
            case "function": base.function = rgb
            case "link", "cyan": base.link = rgb
            default: break
            }
        }
        return TUITheme(id: reference, base: base)
    }

    /// The theme the settings choose. `YEET_THEME_MODE` (dark, light) overrides the saved appearance; in auto the terminal's
    /// reported background decides, and dark is assumed until it answers.
    static func resolve(settings: ThemeSettings?, terminalBackground: RGB?,
                        environment: [String: String] = ProcessInfo.processInfo.environment) -> TUITheme {
        let mode = (environment["YEET_THEME_MODE"] ?? settings?.appearance ?? "auto").lowercased()
        let light: Bool
        switch mode {
        case "light": light = true
        case "dark": light = false
        default: light = (terminalBackground?.luminance ?? 0) > 0.5
        }
        let reference = light ? settings?.light ?? "adwaita" : settings?.dark ?? "yeet"
        return named(reference, light: light)
    }
}
