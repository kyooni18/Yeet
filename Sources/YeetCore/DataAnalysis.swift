import Foundation
import GenericAI

/// A loaded table: column names, and rows of cell text where nil is a missing cell (empty or null).
struct DataSet {
    var sourceKind: String
    var sheet: String?
    var columns: [String]
    var rows: [[String?]]
}

/// The `analyze_data` operations over CSV, TSV and JSON arrays of objects, with the limits and output of the Rust
/// `general.rs`. Spreadsheets are not read here: YeetCore has no zip or XML reader.
enum DataAnalysis {
    static let maxRows = 250_000
    static let maxColumns = 512
    static let maxJSONBytes = 128 * 1024 * 1024

    static func analyze(_ url: URL, path: String, options: JSON) throws -> [String: Any] {
        let dataset = try load(url, path: path)
        let operation = options["operation"]?.string ?? "describe"
        var result: [String: Any]
        switch operation {
        case "describe":
            result = describe(dataset)
        case "value_counts":
            result = try valueCounts(dataset, column: required(options, "column", "value_counts"),
                                     maxGroups: clamped(options, "maxGroups", default: 20, 1...100))
        case "group_by":
            result = try groupBy(dataset, groupColumn: required(options, "groupBy", "group_by"),
                                 valueColumn: options["valueColumn"]?.string,
                                 aggregation: options["aggregation"]?.string ?? "count",
                                 maxGroups: clamped(options, "maxGroups", default: 50, 1...200))
        case "correlation":
            result = try correlation(dataset, left: required(options, "column", "correlation"),
                                     right: required(options, "with", "correlation"))
        default:
            throw ArgumentError("unsupported data analysis operation: \(operation)")
        }
        result["sourceKind"] = dataset.sourceKind
        result["sheet"] = orNull(dataset.sheet)
        result["rowCount"] = dataset.rows.count
        result["columnCount"] = dataset.columns.count
        return result
    }

    // MARK: Loading

    static func load(_ url: URL, path: String) throws -> DataSet {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw ArgumentError("data path is not a file: \(path)")
        }
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "csv": return try loadDelimited(url, delimiter: 44)
        case "tsv": return try loadDelimited(url, delimiter: 9)
        case "json": return try loadJSON(url)
        case "xlsx", "xls", "xlsb", "ods":
            throw ArgumentError("spreadsheet data (.\(ext)) is not supported by YeetCore; export it as CSV or JSON")
        default:
            throw ArgumentError("unsupported data format .\(ext.isEmpty ? "?" : ext); analyze_data supports CSV, TSV and JSON arrays of objects")
        }
    }

    /// Reads a delimited file: the first record is the header, blanks are missing cells, and short records read as missing.
    static func loadDelimited(_ url: URL, delimiter: UInt8) throws -> DataSet {
        let data = try Data(contentsOf: url)
        let records = DelimitedText.records(data, delimiter: delimiter)
        guard let header = records.first else { throw ArgumentError("dataset has no columns") }
        let columns = uniqueHeaders(header.enumerated().map { headerOrDefault($0.element, index: $0.offset) })
        try validateColumns(columns.count)
        var rows: [[String?]] = []
        for record in records.dropFirst() {
            guard rows.count < maxRows else { throw ArgumentError("dataset exceeds the built-in analysis limit of \(maxRows) rows") }
            rows.append(columns.indices.map { index in index < record.count ? nonEmpty(record[index]) : nil })
        }
        return DataSet(sourceKind: delimiter == 9 ? "tsv" : "csv", sheet: nil, columns: columns, rows: rows)
    }

    /// Reads a top-level array of objects. Columns are the keys in first-seen order, each object's keys sorted.
    static func loadJSON(_ url: URL) throws -> DataSet {
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maxJSONBytes else {
            throw ArgumentError("JSON file is larger than the built-in analysis limit of \(maxJSONBytes) bytes")
        }
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        guard let value = JSON(parsing: text) else { throw ArgumentError("invalid JSON in \(url.lastPathComponent)") }
        guard case .array(let items) = value else {
            throw ArgumentError("JSON data analysis expects a top-level array of objects")
        }
        guard items.count <= maxRows else { throw ArgumentError("dataset exceeds the built-in analysis limit of \(maxRows) rows") }
        var objects: [[String: JSON]] = []
        var columns: [String] = []
        var seen = Set<String>()
        for item in items {
            guard case .object(let object) = item else {
                throw ArgumentError("JSON data analysis expects every array item to be an object")
            }
            for key in object.keys.sorted(by: byteOrder) where !seen.contains(key) {
                seen.insert(key)
                columns.append(key)
            }
            objects.append(object)
        }
        try validateColumns(columns.count)
        let rows: [[String?]] = objects.map { object in columns.map { cellText(object[$0]) } }
        return DataSet(sourceKind: "json", sheet: nil, columns: columns, rows: rows)
    }

    private static func validateColumns(_ count: Int) throws {
        if count == 0 { throw ArgumentError("dataset has no columns") }
        if count > maxColumns { throw ArgumentError("dataset exceeds the built-in analysis limit of \(maxColumns) columns") }
    }

    private static func uniqueHeaders(_ headers: [String]) -> [String] {
        var counts: [String: Int] = [:]
        return headers.map { header in
            counts[header, default: 0] += 1
            let count = counts[header, default: 0]
            return count == 1 ? header : "\(header)_\(count)"
        }
    }

    private static func headerOrDefault(_ value: String, index: Int) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "column_\(index + 1)" : trimmed
    }

    private static func nonEmpty(_ value: String) -> String? {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
    }

    /// The cell text of a JSON value: null is missing, numbers and booleans as written, and nested values as JSON.
    private static func cellText(_ value: JSON?) -> String? {
        switch value {
        case nil, .null?: return nil
        case .string(let text)?: return nonEmpty(text)
        case .bool(let flag)?: return flag ? "true" : "false"
        case .number(let number)?: return numberText(number)
        case let nested?: return nested.description
        }
    }

    private static func numberText(_ number: Double) -> String {
        number.rounded() == number && abs(number) < 1e15 ? String(Int(number)) : String(number)
    }

    // MARK: Operations

    static func describe(_ dataset: DataSet) -> [String: Any] {
        let columns = dataset.columns.enumerated().map { describeColumn(dataset, index: $0.offset, name: $0.element) }
        let sample = dataset.rows.prefix(8).map { rowObject(dataset, $0) }
        return ["operation": "describe", "columns": columns, "sampleRows": sample]
    }

    private static func describeColumn(_ dataset: DataSet, index: Int, name: String) -> [String: Any] {
        var counts: [String: Int] = [:]
        var missing = 0, numeric = 0, boolean = 0
        var sum = 0.0, mean = 0.0, m2 = 0.0
        var minimum = Double.infinity, maximum = -Double.infinity
        for row in dataset.rows {
            guard let value = row[index] else { missing += 1; continue }
            counts[value, default: 0] += 1
            if let number = Double(value) {
                numeric += 1
                sum += number
                minimum = Swift.min(minimum, number)
                maximum = Swift.max(maximum, number)
                let delta = number - mean
                mean += delta / Double(numeric)
                m2 += delta * (number - mean)
            }
            if ["true", "false"].contains(value.lowercased()) { boolean += 1 }
        }
        let present = dataset.rows.count - missing
        let type: String
        if present == 0 { type = "empty" }
        else if numeric == present { type = "number" }
        else if boolean == present { type = "boolean" }
        else if numeric > 0 || boolean > 0 { type = "mixed" }
        else { type = "text" }
        let numericStats: Any = numeric > 0 ? [
            "count": numeric, "sum": sum, "mean": mean, "min": minimum, "max": maximum,
            "stdDev": numeric > 1 ? (m2 / Double(numeric - 1)).squareRoot() : 0.0,
        ] as [String: Any] : NSNull()
        return [
            "name": name, "type": type, "missing": missing, "present": present, "unique": counts.count,
            "topValues": sortedCounts(counts).prefix(5).map { groupEntry(value: $0.key, count: $0.value) },
            "numeric": numericStats,
        ]
    }

    private static func valueCounts(_ dataset: DataSet, column: String, maxGroups: Int) throws -> [String: Any] {
        let index = try columnIndex(dataset, column)
        var counts: [String: Int] = [:]
        var missing = 0
        for row in dataset.rows {
            if let value = row[index] { counts[value, default: 0] += 1 } else { missing += 1 }
        }
        return [
            "operation": "value_counts", "column": column, "missing": missing, "totalGroups": counts.count,
            "groups": sortedCounts(counts).prefix(maxGroups).map { groupEntry(value: $0.key, count: $0.value) },
        ]
    }

    private struct Aggregate {
        var count = 0
        var numeric = 0
        var sum = 0.0
        var minimum = Double.infinity
        var maximum = -Double.infinity
    }

    private static func groupBy(_ dataset: DataSet, groupColumn: String, valueColumn: String?, aggregation: String,
                                maxGroups: Int) throws -> [String: Any] {
        guard ["count", "sum", "mean", "min", "max"].contains(aggregation) else {
            throw ArgumentError("unsupported group_by aggregation: \(aggregation)")
        }
        let groupIndex = try columnIndex(dataset, groupColumn)
        let valueIndex: Int?
        if aggregation == "count" {
            valueIndex = try valueColumn.map { try columnIndex(dataset, $0) }
        } else {
            guard let valueColumn else { throw ArgumentError("group_by aggregation \(aggregation) requires valueColumn") }
            valueIndex = try columnIndex(dataset, valueColumn)
        }
        var groups: [String: Aggregate] = [:]
        for row in dataset.rows {
            let key = row[groupIndex] ?? "(missing)"
            var entry = groups[key, default: Aggregate()]
            entry.count += 1
            if let valueIndex, let text = row[valueIndex], let number = Double(text) {
                entry.numeric += 1
                entry.sum += number
                entry.minimum = Swift.min(entry.minimum, number)
                entry.maximum = Swift.max(entry.maximum, number)
            }
            groups[key] = entry
        }
        let values: [(group: String, rows: Int, numeric: Int, value: Double)] = groups.map { key, entry in
            let value: Double
            switch aggregation {
            case "sum": value = entry.sum
            case "mean": value = entry.numeric == 0 ? .nan : entry.sum / Double(entry.numeric)
            case "min": value = entry.minimum
            case "max": value = entry.maximum
            default: value = Double(entry.count)
            }
            return (key, entry.count, entry.numeric, value)
        }
        let sorted = values.sorted { lhs, rhs in
            if lhs.value != rhs.value && !lhs.value.isNaN && !rhs.value.isNaN { return lhs.value > rhs.value }
            return byteOrder(lhs.group, rhs.group)
        }
        return [
            "operation": "group_by", "groupBy": groupColumn, "valueColumn": orNull(valueColumn),
            "aggregation": aggregation, "totalGroups": groups.count,
            "groups": sorted.prefix(maxGroups).map { entry -> [String: Any] in
                ["group": entry.group, "rows": entry.rows, "numericValues": entry.numeric, "value": entry.value]
            },
        ]
    }

    private static func correlation(_ dataset: DataSet, left: String, right: String) throws -> [String: Any] {
        let leftIndex = try columnIndex(dataset, left)
        let rightIndex = try columnIndex(dataset, right)
        var pairs: [(Double, Double)] = []
        for row in dataset.rows {
            if let a = row[leftIndex].flatMap({ Double($0) }), let b = row[rightIndex].flatMap({ Double($0) }) {
                pairs.append((a, b))
            }
        }
        guard pairs.count >= 2 else {
            throw ArgumentError("correlation requires at least two rows where both columns are numeric")
        }
        let n = Double(pairs.count)
        let meanA = pairs.reduce(0.0) { $0 + $1.0 } / n
        let meanB = pairs.reduce(0.0) { $0 + $1.1 } / n
        var covariance = 0.0, varianceA = 0.0, varianceB = 0.0
        for (a, b) in pairs {
            covariance += (a - meanA) * (b - meanB)
            varianceA += (a - meanA) * (a - meanA)
            varianceB += (b - meanB) * (b - meanB)
        }
        let denominator = (varianceA * varianceB).squareRoot()
        guard denominator != 0 else {
            throw ArgumentError("correlation is undefined because one selected column has zero variance")
        }
        return [
            "operation": "correlation", "column": left, "with": right, "pairs": pairs.count,
            "pearson": covariance / denominator,
        ]
    }

    // MARK: Helpers

    private static func required(_ options: JSON, _ key: String, _ operation: String) throws -> String {
        guard let value = options[key]?.string, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ArgumentError("\(operation) requires \(key)")
        }
        return value
    }

    /// An optional count, read as the Rust `usize_option` does: a non-negative integer, or the default.
    private static func clamped(_ options: JSON, _ key: String, default fallback: Int, _ range: ClosedRange<Int>) -> Int {
        let value = options[key]?.int.flatMap { $0 >= 0 ? $0 : nil } ?? fallback
        return min(max(value, range.lowerBound), range.upperBound)
    }

    private static func columnIndex(_ dataset: DataSet, _ column: String) throws -> Int {
        guard let index = dataset.columns.firstIndex(of: column) else {
            throw ArgumentError("unknown column \"\(column)\"; available columns: \(dataset.columns.joined(separator: ", "))")
        }
        return index
    }

    private static func rowObject(_ dataset: DataSet, _ row: [String?]) -> [String: Any] {
        var object: [String: Any] = [:]
        for (index, column) in dataset.columns.enumerated() {
            object[column] = orNull(index < row.count ? row[index] : nil)
        }
        return object
    }

    private static func sortedCounts(_ counts: [String: Int]) -> [(key: String, value: Int)] {
        counts.sorted { lhs, rhs in lhs.value != rhs.value ? lhs.value > rhs.value : byteOrder(lhs.key, rhs.key) }
    }

    private static func groupEntry(value: String, count: Int) -> [String: Any] {
        ["value": value, "count": count]
    }

    private static func orNull(_ value: String?) -> Any { value.map { $0 as Any } ?? NSNull() }

    /// Byte order, as Rust compares strings.
    private static func byteOrder(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }
}

/// RFC 4180 records: quoted fields may hold the delimiter and line breaks, a doubled quote is one quote, and CR, LF or
/// CRLF end a record. A blank line is not a record.
enum DelimitedText {
    static func records(_ data: Data, delimiter: UInt8) -> [[String]] {
        let bytes = [UInt8](data)
        let quote: UInt8 = 34, lf: UInt8 = 10, cr: UInt8 = 13
        var records: [[String]] = []
        var record: [String] = []
        var field: [UInt8] = []
        var inQuotes = false, fieldQuoted = false, recordQuoted = false
        func endField() {
            record.append(String(decoding: field, as: UTF8.self))
            field.removeAll(keepingCapacity: true)
            fieldQuoted = false
        }
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if inQuotes {
                if byte == quote {
                    if i + 1 < bytes.count && bytes[i + 1] == quote {
                        field.append(quote)
                        i += 2
                        continue
                    }
                    inQuotes = false
                } else {
                    field.append(byte)
                }
                i += 1
                continue
            }
            if byte == quote && field.isEmpty && !fieldQuoted {
                inQuotes = true
                fieldQuoted = true
                recordQuoted = true
            } else if byte == delimiter {
                endField()
            } else if byte == lf || byte == cr {
                if byte == cr && i + 1 < bytes.count && bytes[i + 1] == lf { i += 1 }
                endField()
                if record.count > 1 || record[0] != "" || recordQuoted { records.append(record) }
                record = []
                recordQuoted = false
            } else {
                field.append(byte)
            }
            i += 1
        }
        if !record.isEmpty || !field.isEmpty || fieldQuoted {
            endField()
            records.append(record)
        }
        return records
    }
}
