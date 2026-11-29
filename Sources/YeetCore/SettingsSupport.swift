import Foundation

// Helpers shared by the persisted settings stores: `config.json` and `.yeet/settings.json`.

/// Private-file handling. Unix modes are applied. Windows ACLs are not applied yet.
enum PrivateFiles {
    /// Creates `directory` if needed and makes it private to the user.
    static func prepareDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try setMode(directory, 0o700)
    }

    static func setMode(_ url: URL, _ mode: Int) throws {
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: url.path)
        #endif
    }

    /// Whether `url` is itself a symbolic link. The link is checked, never its target.
    static func isSymbolicLink(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        let type = attributes[.type] as? FileAttributeType
        return type == .typeSymbolicLink
    }

    /// Writes `data` through a private temporary file beside `target`, then replaces `target`.
    static func replace(_ data: Data, at target: URL, tempName: String) throws {
        let temporary = target.deletingLastPathComponent().appendingPathComponent(tempName)
        // Created private from the start, so the contents are never readable by others.
        guard FileManager.default.createFile(
            atPath: temporary.path,
            contents: data,
            attributes: [.posixPermissions: NSNumber(value: 0o600)]
        ) else {
            throw FileWriteError(path: temporary.path)
        }
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: target)
        }
        try setMode(target, 0o600)
    }
}

struct FileWriteError: Error, CustomStringConvertible {
    let path: String

    var description: String { "Could not write \(path)" }
}

/// UTF-8 byte order, the key order of Rust `String` and `BTreeMap`.
func utf8Precedes(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
}

/// ASCII-only lowercasing, like Rust `to_ascii_lowercase`. Non-ASCII letters, such as the Kelvin sign, stay as they are.
func asciiLowercased(_ value: String) -> String {
    var out = ""
    for scalar in value.unicodeScalars {
        if (0x41...0x5A).contains(scalar.value), let lower = Unicode.Scalar(scalar.value + 0x20) {
            out.unicodeScalars.append(lower)
        } else {
            out.unicodeScalars.append(scalar)
        }
    }
    return out
}
