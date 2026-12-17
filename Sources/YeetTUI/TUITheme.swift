import Foundation
import YeetCore
import YeetTerminal
import YeetTUIScreens

/// The colours the screens' style roles are drawn in. A theme is a handful of base colours (background, text, accent, the
/// status and syntax colours); the surfaces, borders and quieter text are mixed from them, so every built-in theme and every
/// theme file gets the same layering.
struct TUITheme: Equatable {
    struct Base: Equatable {
        var background, text, accent, warning, success, error: RGB
        var keyword, string, comment, number, type, function, link: RGB
    }

    let id: String
    let isLight: Bool
    private let foregrounds: [ScreenLine.Style.Foreground: RGB]
    private let backgrounds: [ScreenLine.Style.Background: RGB]

    init(id: String, base b: Base) {
        self.id = id
        isLight = b.background.luminance > 0.5
        let mix = Self.mix
        foregrounds = [
            .text: b.text, .muted: mix(b.text, b.background, isLight ? 0.30 : 0.35), .dim: mix(b.text, b.background, 0.2),
            .accent: b.accent, .accentHot: mix(b.accent, b.text, 0.3),
            .border: mix(b.background, b.text, 0.2), .borderDim: mix(b.background, b.text, 0.1),
            .warning: b.warning, .success: b.success, .error: b.error, .user: mix(b.text, b.background, 0.08),
            .keyword: b.keyword, .string: b.string, .comment: b.comment, .number: b.number, .type: b.type,
            .function: b.function, .punctuation: mix(b.text, b.background, 0.25), .heading: mix(b.accent, b.text, 0.3),
            .link: b.link, .diffAdd: b.success, .diffDel: b.error,
        ]
        let shade = isLight ? RGB(0, 0, 0) : RGB(255, 255, 255)
        backgrounds = [
            .background: b.background, .surface: mix(b.background, shade, 0.03), .raised: mix(b.background, shade, 0.07),
            .code: isLight ? mix(b.background, shade, 0.04) : mix(b.background, RGB(0, 0, 0), 0.3),
            .selected: mix(b.background, b.accent, isLight ? 0.18 : 0.22),
            .added: mix(b.background, b.success, 0.12), .removed: mix(b.background, b.error, 0.12),
            .user: mix(b.background, b.accent, isLight ? 0.09 : 0.13),
        ]
    }

    func rgb(_ role: ScreenLine.Style.Foreground) -> RGB { foregrounds[role] ?? RGB(255, 255, 255) }
    func rgb(_ role: ScreenLine.Style.Background) -> RGB { backgrounds[role] ?? RGB(0, 0, 0) }

    private static func mix(_ a: RGB, _ b: RGB, _ amount: Double) -> RGB {
        func channel(_ x: UInt8, _ y: UInt8) -> UInt8 { UInt8((Double(x) + (Double(y) - Double(x)) * amount).rounded()) }
        return RGB(channel(a.red, b.red), channel(a.green, b.green), channel(a.blue, b.blue))
    }

    // MARK: Built-ins

    private static func hex(_ value: UInt32) -> RGB { RGB(UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)) }

    private static func base(_ c: [UInt32]) -> Base {
        let v = c.map(hex)
        return Base(background: v[0], text: v[1], accent: v[2], warning: v[3], success: v[4], error: v[5], keyword: v[6],
                    string: v[7], comment: v[8], number: v[9], type: v[10], function: v[11], link: v[12])
    }

    // background, text, accent, warning, success, error, keyword, string, comment, number, type, function, link
    private static let builtins: [String: Base] = [
        "yeet": base([0x101010, 0xF2F2F2, 0x529CFF, 0xFAC452, 0x6CD28C, 0xFF6666,
                      0xC678DD, 0x98C379, 0x707880, 0xD19A66, 0xE5C07B, 0x61AFEF, 0x56B6C2]),
        "quiet-night": base([0x14161B, 0xD6D9E0, 0x8AA4FF, 0xE6C07B, 0x8CCF9E, 0xF07178,
                             0xB4A0F0, 0x9CCB8C, 0x6A7180, 0xE0A070, 0xE6C88A, 0x82AAFF, 0x7FD1D1]),
        "nord": base([0x2E3440, 0xECEFF4, 0x88C0D0, 0xEBCB8B, 0xA3BE8C, 0xBF616A,
                      0x81A1C1, 0xA3BE8C, 0x616E88, 0xB48EAD, 0x8FBCBB, 0x88C0D0, 0x5E81AC]),
        "catppuccin-mocha": base([0x1E1E2E, 0xCDD6F4, 0x89B4FA, 0xF9E2AF, 0xA6E3A1, 0xF38BA8,
                                  0xCBA6F7, 0xA6E3A1, 0x6C7086, 0xFAB387, 0xF9E2AF, 0x89B4FA, 0x74C7EC]),
        "rose-pine": base([0x191724, 0xE0DEF4, 0xC4A7E7, 0xF6C177, 0x9CCFD8, 0xEB6F92,
                           0x31748F, 0xF6C177, 0x6E6A86, 0xEBBCBA, 0x9CCFD8, 0xEBBCBA, 0xC4A7E7]),
        "adwaita": base([0xFAFAFA, 0x1E1E1E, 0x1C71D8, 0x9C6E03, 0x26A269, 0xC01C28,
                         0x9141AC, 0x26A269, 0x77767B, 0xC64600, 0x1A5FB4, 0x1C71D8, 0x1A5FB4]),
        "solarized-light": base([0xFDF6E3, 0x073642, 0x268BD2, 0xB58900, 0x859900, 0xDC322F,
                                 0x859900, 0x2AA198, 0x93A1A1, 0xD33682, 0xB58900, 0x268BD2, 0x6C71C4]),
        "high-contrast": base([0x000000, 0xFFFFFF, 0x00D7FF, 0xFFFF00, 0x00FF7F, 0xFF5F5F,
                               0xFF87FF, 0x87FF87, 0xBCBCBC, 0xFFAF5F, 0xFFD75F, 0x5FD7FF, 0x5FFFFF]),
    ]

    static let fallbackDark = TUITheme(id: "yeet", base: builtins["yeet"]!)
    static let fallbackLight = TUITheme(id: "adwaita", base: builtins["adwaita"]!)

    /// A built-in theme by name, or a theme file's colours laid over the built-in of the same lightness.
    static func named(_ reference: String, light: Bool) -> TUITheme {
        if let id = ThemeResources.builtinID(reference), let base = builtins[id] { return TUITheme(id: id, base: base) }
        let fallback = light ? fallbackLight : fallbackDark
        guard let file = try? ThemeFile.load(path: reference) else { return fallback }
        var base = builtins[fallback.id]!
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
