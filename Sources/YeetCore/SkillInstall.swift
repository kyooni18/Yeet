import Foundation

/// `readSkillFile`, `validate`, `install` and `remove` of `RuntimeSource/src/skills.ts`.
extension SkillRegistry {
    /// A file inside a skill's folder. A path that leaves the folder is refused.
    public func readFile(skill name: String, path: String) throws -> String {
        let skill = try load(name)
        let target = try Self.containedPath(root: skill.summary.root, requested: path)
        do {
            return try String(contentsOf: target, encoding: .utf8)
        } catch {
            throw SkillError("ENOENT: no such file or directory, open '\(target.path)'")
        }
    }

    /// The skills found under `source` (the folder itself, or folders up to two levels down), parsed but not installed.
    public func validate(_ source: String) throws -> [SkillSummary] {
        let root = URL(fileURLWithPath: source).standardizedFileURL
        let candidates = try Self.discoverSkillRoots(root)
        guard !candidates.isEmpty else { throw SkillError("No SKILL.md or skill.md found under \(source)") }
        return try candidates.compactMap { candidate in
            guard let entrypoint = Self.entrypoint(in: candidate) else { return nil }
            let parsed = try SkillMarkdown.parse(String(contentsOf: entrypoint, encoding: .utf8), fallbackName: candidate.lastPathComponent)
            return SkillSummary(name: parsed.name, description: parsed.description, root: candidate)
        }
    }

    /// Copies the skills in a folder, a git repository (`http(s)://` or `git@`) or a `.zip` into the user's skills folder.
    /// Returns the installed names. A skill whose name is already installed stops the install.
    public func install(_ source: String) throws -> [String] {
        try PrivateFiles.prepareDirectory(userRoot)
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("yeet-skill-install-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let prepared: URL
        if source.range(of: "^https?://", options: [.regularExpression, .caseInsensitive]) != nil || source.hasPrefix("git@") {
            prepared = temp.appendingPathComponent("repo")
            try Self.run("git", ["clone", "--depth", "1", source, prepared.path])
        } else if URL(fileURLWithPath: source).pathExtension.lowercased() == "zip" {
            prepared = temp.appendingPathComponent("archive")
            try fm.createDirectory(at: prepared, withIntermediateDirectories: true)
            try Self.run("unzip", ["-q", URL(fileURLWithPath: source).standardizedFileURL.path, "-d", prepared.path])
        } else {
            prepared = URL(fileURLWithPath: source).standardizedFileURL
        }
        let candidates = try Self.discoverSkillRoots(prepared)
        guard !candidates.isEmpty else { throw SkillError("No skills found in \(source)") }
        var installed: [String] = []
        for candidate in candidates {
            guard let entrypoint = Self.entrypoint(in: candidate) else { continue }
            let parsed = try SkillMarkdown.parse(String(contentsOf: entrypoint, encoding: .utf8), fallbackName: candidate.lastPathComponent)
            let destination = userRoot.appendingPathComponent(parsed.name, isDirectory: true)
            if fm.fileExists(atPath: destination.path) { throw SkillError("Skill already installed: \(parsed.name)") }
            try fm.copyItem(at: candidate, to: destination)
            installed.append(parsed.name)
        }
        return installed
    }

    /// Deletes a skill from the user's skills folder. Returns false when it is not there.
    public func remove(_ name: String) throws -> Bool {
        let normalized = SkillMarkdown.sanitizeName(name)
        guard !normalized.isEmpty else { throw SkillError("Skill name is required") }
        let target = try Self.containedPath(root: userRoot, requested: normalized)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
        try FileManager.default.removeItem(at: target)
        return true
    }

    static func containedPath(root: URL, requested: String) throws -> URL {
        guard !requested.isEmpty, !requested.contains("\0") else { throw SkillError("Skill file path is required") }
        let base = root.standardizedFileURL.path
        let target = requested.hasPrefix("/") ? URL(fileURLWithPath: requested).standardizedFileURL
            : URL(fileURLWithPath: base).appendingPathComponent(requested).standardizedFileURL
        guard target.path == base || target.path.hasPrefix(base + "/") else {
            throw SkillError("Skill path escapes its root: \(requested)")
        }
        return target
    }

    static func discoverSkillRoots(_ root: URL, depth: Int = 0) throws -> [URL] {
        if entrypoint(in: root) != nil { return [root] }
        guard depth < 2, FileManager.default.fileExists(atPath: root.path) else { return [] }
        var roots: [URL] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() where !name.hasPrefix(".") {
            let child = root.appendingPathComponent(name, isDirectory: true)
            guard (try? FileManager.default.attributesOfItem(atPath: child.path))?[.type] as? FileAttributeType == .typeDirectory else { continue }
            roots += try discoverSkillRoots(child, depth: depth + 1)
        }
        return roots
    }

    private static func run(_ command: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [command] + arguments
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SkillError("Command failed: \(([command] + arguments).joined(separator: " "))\n\(message)".trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
