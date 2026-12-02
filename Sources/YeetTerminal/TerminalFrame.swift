/// A colour a cell is drawn in.
public enum TerminalColor: Hashable, Sendable {
    /// The terminal's own foreground or background.
    case `default`
    case rgb(RGB)
    case indexed(UInt8)
}

/// How many colours the terminal shows. Truecolor is drawn as is; the others take the nearest colour they have.
public enum ColorDepth: Int, Comparable, Sendable {
    /// No colour at all (`NO_COLOR`, or a dumb terminal): attributes only.
    case none = 0
    case ansi16 = 1
    case ansi256 = 2
    case trueColor = 3

    public static func < (lhs: ColorDepth, rhs: ColorDepth) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The depth an environment's terminal supports, from `NO_COLOR`, `COLORTERM` and `TERM`.
    public static func detect(environment: [String: String]) -> ColorDepth {
        if let noColor = environment["NO_COLOR"], !noColor.isEmpty { return .none }
        let colorTerm = environment["COLORTERM"]?.lowercased() ?? ""
        if colorTerm == "truecolor" || colorTerm == "24bit" { return .trueColor }
        let term = environment["TERM"]?.lowercased() ?? ""
        if term == "dumb" { return .none }
        if term.contains("direct") || term.hasPrefix("xterm-kitty") || term.hasPrefix("xterm-ghostty") || term.hasPrefix("wezterm") {
            return .trueColor
        }
        let program = environment["TERM_PROGRAM"] ?? ""
        if ["iTerm.app", "WezTerm", "ghostty", "vscode", "Hyper", "Tabby"].contains(program) { return .trueColor }
        if environment["WT_SESSION"] != nil { return .trueColor }
        if term.contains("256") || program == "Apple_Terminal" { return .ansi256 }
        return .ansi16
    }
}

/// The text attributes of a cell.
public struct TextAttributes: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let bold = TextAttributes(rawValue: 1 << 0)
    public static let dim = TextAttributes(rawValue: 1 << 1)
    public static let italic = TextAttributes(rawValue: 1 << 2)
    public static let underline = TextAttributes(rawValue: 1 << 3)
    public static let curlyUnderline = TextAttributes(rawValue: 1 << 4)
    public static let strikethrough = TextAttributes(rawValue: 1 << 5)
    public static let reverse = TextAttributes(rawValue: 1 << 6)
}

public struct CellStyle: Hashable, Sendable {
    public var foreground: TerminalColor
    public var background: TerminalColor
    public var attributes: TextAttributes
    /// An OSC 8 hyperlink target.
    public var link: String?

    public init(foreground: TerminalColor = .default, background: TerminalColor = .default, attributes: TextAttributes = [],
                link: String? = nil) {
        self.foreground = foreground
        self.background = background
        self.attributes = attributes
        self.link = link
    }

    public static let plain = CellStyle()
}

/// One screen cell. A wide character takes two cells; the second has empty text.
public struct TerminalCell: Hashable, Sendable {
    public var text: String
    public var style: CellStyle

    public init(_ text: String, _ style: CellStyle = .plain) {
        self.text = text
        self.style = style
    }

    public static let blank = TerminalCell(" ")
}

/// Where the cursor goes after a frame, and its shape.
public struct TerminalCursor: Hashable, Sendable {
    public enum Shape: Int, Sendable {
        case `default` = 0
        case blinkingBlock = 1, block = 2, blinkingUnderline = 3, underline = 4, blinkingBar = 5, bar = 6
    }

    public var row: Int
    public var column: Int
    public var shape: Shape

    public init(row: Int, column: Int, shape: Shape = .blinkingBar) {
        self.row = row
        self.column = column
        self.shape = shape
    }
}

/// A full screen of cells, row by row.
public struct TerminalFrame: Hashable, Sendable {
    public let columns: Int
    public let rows: Int
    public var cells: [TerminalCell]

    public init(columns: Int, rows: Int, fill: TerminalCell = .blank) {
        self.columns = max(0, columns)
        self.rows = max(0, rows)
        cells = Array(repeating: fill, count: self.columns * self.rows)
    }

    public subscript(row: Int, column: Int) -> TerminalCell {
        get { cells[row * columns + column] }
        set { cells[row * columns + column] = newValue }
    }
}

extension TerminalColor {
    /// The colour as it can be drawn at `depth`.
    func downsampled(to depth: ColorDepth) -> TerminalColor {
        switch (self, depth) {
        case (_, .none): return .default
        case (.default, _), (_, .trueColor): return self
        case (.indexed(let index), .ansi256): return .indexed(index)
        case (.indexed(let index), .ansi16): return index < 16 ? self : .indexed(Self.nearestANSI(Self.rgb(ofIndex: index)))
        case (.rgb(let rgb), .ansi256): return .indexed(Self.nearest256(rgb))
        case (.rgb(let rgb), .ansi16): return .indexed(Self.nearestANSI(rgb))
        }
    }

    private static let cubeLevels: [Int] = [0, 95, 135, 175, 215, 255]

    private static func distance(_ a: RGB, _ r: Int, _ g: Int, _ b: Int) -> Int {
        // Weighted for how the eye sees the channels.
        let dr = Int(a.red) - r, dg = Int(a.green) - g, db = Int(a.blue) - b
        return 2 * dr * dr + 4 * dg * dg + 3 * db * db
    }

    static func nearest256(_ rgb: RGB) -> UInt8 {
        func level(_ value: UInt8) -> Int {
            let v = Int(value)
            return v < 48 ? 0 : v < 115 ? 1 : (v - 35) / 40
        }
        let r = level(rgb.red), g = level(rgb.green), b = level(rgb.blue)
        let cube = 16 + 36 * r + 6 * g + b
        let cubeDistance = distance(rgb, cubeLevels[r], cubeLevels[g], cubeLevels[b])
        let average = (Int(rgb.red) + Int(rgb.green) + Int(rgb.blue)) / 3
        let grayIndex = average > 238 ? 23 : max(0, (average - 3) / 10)
        let grayLevel = 8 + 10 * grayIndex
        let grayDistance = distance(rgb, grayLevel, grayLevel, grayLevel)
        return UInt8(grayDistance < cubeDistance ? 232 + grayIndex : cube)
    }

    /// The xterm default colours of the 16 ANSI slots.
    private static let ansi: [(Int, Int, Int)] = [
        (0, 0, 0), (205, 0, 0), (0, 205, 0), (205, 205, 0), (0, 0, 238), (205, 0, 205), (0, 205, 205), (229, 229, 229),
        (127, 127, 127), (255, 0, 0), (0, 255, 0), (255, 255, 0), (92, 92, 255), (255, 0, 255), (0, 255, 255), (255, 255, 255),
    ]

    static func nearestANSI(_ rgb: RGB) -> UInt8 {
        var best = 0
        var bestDistance = Int.max
        for (index, color) in ansi.enumerated() {
            let d = distance(rgb, color.0, color.1, color.2)
            if d < bestDistance {
                best = index
                bestDistance = d
            }
        }
        return UInt8(best)
    }

    static func rgb(ofIndex index: UInt8) -> RGB {
        let i = Int(index)
        if i < 16 { let c = ansi[i]; return RGB(UInt8(c.0), UInt8(c.1), UInt8(c.2)) }
        if i >= 232 { let level = UInt8(8 + 10 * (i - 232)); return RGB(level, level, level) }
        let cube = i - 16
        return RGB(UInt8(cubeLevels[cube / 36]), UInt8(cubeLevels[(cube / 6) % 6]), UInt8(cubeLevels[cube % 6]))
    }
}
