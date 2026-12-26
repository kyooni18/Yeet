import Foundation
import GenericAI

/// The diff an edit made, for the screen. It is stored with the call and is never part of what the model reads.
public enum EditRecord {
    /// Set around one tool call by the harness. The call reports its record to it.
    @TaskLocal static var sink: (@Sendable (_ record: String) -> Void)?

    static let lineLimit = 400
    private static let columnLimit = 500
    private static let context = 3

    /// The hunks that turn `old` into `new`, with `context` unchanged lines around each change, at most `lineLimit` lines
    /// in all, and the full counts of added and removed lines.
    static func diff(_ old: [String], _ new: [String]) -> (hunks: [[String: Any]], added: Int, removed: Int) {
        var head = 0
        while head < old.count, head < new.count, old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < old.count - head, tail < new.count - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        let oldMiddle = Array(old[head..<old.count - tail]), newMiddle = Array(new[head..<new.count - tail])

        var removals = Set<Int>(), insertions = Set<Int>()
        // A rewrite of two large blocks is shown as one, without the quadratic search for lines they share.
        if oldMiddle.count * newMiddle.count > 4_000_000 {
            removals = Set(oldMiddle.indices); insertions = Set(newMiddle.indices)
        } else {
            for change in newMiddle.difference(from: oldMiddle) {
                switch change {
                case .remove(let offset, _, _): removals.insert(offset)
                case .insert(let offset, _, _): insertions.insert(offset)
                }
            }
        }

        /// One line of the whole file's diff, with its numbers on both sides.
        struct Line { var sign: Character; var old: Int; var new: Int; var text: String }
        var lines: [Line] = []
        var i = 0, j = 0
        func keep(_ text: String) { lines.append(Line(sign: " ", old: i, new: j, text: text)); i += 1; j += 1 }
        while i < head { keep(old[i]) }
        var a = 0, b = 0
        while a < oldMiddle.count || b < newMiddle.count {
            if removals.contains(a) { lines.append(Line(sign: "-", old: i, new: j, text: oldMiddle[a])); a += 1; i += 1 }
            else if insertions.contains(b) { lines.append(Line(sign: "+", old: i, new: j, text: newMiddle[b])); b += 1; j += 1 }
            else { keep(oldMiddle[a]); a += 1; b += 1 }
        }
        while i < old.count, j < new.count { keep(old[i]) }

        let changed = lines.indices.filter { lines[$0].sign != " " }
        var ranges: [ClosedRange<Int>] = []
        for index in changed {
            let range = max(0, index - context)...min(lines.count - 1, index + context)
            if let last = ranges.last, range.lowerBound <= last.upperBound + 1 {
                ranges[ranges.count - 1] = last.lowerBound...range.upperBound
            } else {
                ranges.append(range)
            }
        }

        var hunks: [[String: Any]] = []
        var room = lineLimit
        for range in ranges where room > 0 {
            let shown = lines[range].prefix(room)
            room -= shown.count
            let oldCount = shown.filter { $0.sign != "+" }.count, newCount = shown.filter { $0.sign != "-" }.count
            let oldStart = lines[range.lowerBound].old + 1, newStart = lines[range.lowerBound].new + 1
            hunks.append(["oldStart": oldStart, "oldEnd": oldStart + oldCount - 1,
                          "newStart": newStart, "newEnd": newStart + newCount - 1,
                          "lines": shown.map { String($0.sign) + String($0.text.prefix(columnLimit)) },
                          "truncated": shown.count < range.count])
        }
        return (hunks, lines.filter { $0.sign == "+" }.count, lines.filter { $0.sign == "-" }.count)
    }

    /// One changed file of the record: the result's description of it, and its diff.
    static func file(_ info: [String: Any], old: [String], new: [String]) -> [String: Any] {
        var file = info.filter { ["path", "destination", "operation"].contains($0.key) }
        let result = diff(old, new)
        file["diff"] = ["hunks": result.hunks]
        file["added"] = result.added
        file["removed"] = result.removed
        if result.hunks.contains(where: { $0["truncated"] as? Bool == true })
            || result.added + result.removed > result.hunks.reduce(0, { $0 + (($1["lines"] as? [String])?.filter { $0.first != " " }.count ?? 0) }) {
            file["truncated"] = true
        }
        return file
    }

    static func report(_ files: [[String: Any]]) {
        guard let sink, let data = try? JSONSerialization.data(withJSONObject: ["files": files], options: [.sortedKeys]) else { return }
        sink(String(decoding: data, as: UTF8.self))
    }
}
