import Foundation

/// What a running tool call has to show before it returns: when its process started and the last lines it printed.
/// It is for the screen only; the model sees the result when the call returns.
public struct ToolProgress: Sendable, Equatable {
    public var callID: String
    public var started: Date
    public var lines: [String]

    public init(callID: String, started: Date, lines: [String]) {
        self.callID = callID
        self.started = started
        self.lines = lines
    }

    /// How many lines of output a running call shows.
    public static let lineLimit = 4

    /// Set around one tool call by the harness. The call reports its start and its latest lines to it.
    @TaskLocal static var sink: (@Sendable (_ started: Date, _ lines: [String]) -> Void)?

    /// The last `lineLimit` non-blank lines of `data`, as a terminal would leave them: a carriage return starts the line
    /// over, and escape sequences and other control characters are dropped. `clipped` says the data's front was cut off,
    /// so its first line is a fragment.
    static func tail(_ data: Data, clipped: Bool) -> [String] {
        var raw = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if clipped, raw.count > 1 { raw.removeFirst() }
        var lines: [String] = []
        for line in raw.reversed() {
            let shown = plain(String(line.split(separator: "\r").last ?? ""))
            if shown.allSatisfy(\.isWhitespace) { continue }
            lines.append(String(shown.prefix(400)))
            if lines.count == lineLimit { break }
        }
        return lines.reversed()
    }

    private static func plain(_ line: String) -> String {
        var out = String.UnicodeScalarView()
        var scalars = line.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            if scalar == "\u{1b}" {
                // CSI runs to its final byte, OSC to BEL or ESC \, and any other escape is two characters.
                guard let kind = scalars.next() else { break }
                if kind == "[" {
                    while let next = scalars.next(), !(0x40...0x7e).contains(next.value) {}
                } else if kind == "]" {
                    while let next = scalars.next(), next != "\u{7}" {
                        if next == "\u{1b}" { _ = scalars.next(); break }
                    }
                }
            } else if scalar == "\t" {
                out.append(contentsOf: "    ".unicodeScalars)
            } else if scalar.value >= 0x20, !(0x7f...0x9f).contains(scalar.value) {
                out.append(scalar)
            }
        }
        return String(out)
    }
}
