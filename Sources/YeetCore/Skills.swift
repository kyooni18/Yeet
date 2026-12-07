import Foundation

/// A skill found on disk, with the folder it lives in. It ports `SkillSummary` and `list()` in `RuntimeSource/src/skills.ts`.
public struct SkillSummary: Equatable, Sendable {
    public let name: String
    public let description: String
    /// The skill's folder, the one holding its `SKILL.md`.
    public let root: URL
}

/// A skill with its body and files, for activation.
public struct LoadedSkill: Equatable, Sendable {
    public let summary: SkillSummary
    public let instructions: String
    /// Paths relative to the skill folder, sorted.
    public let files: [String]
    public let allowImplicitInvocation: Bool?
}

/// A skill that cannot be read or parsed. Its description is the message the sidecar reports.
public struct SkillError: Error, Equatable, CustomStringConvertible {
    public let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// Finds the skills `yeet skill list` shows. Roots are searched in order, and the first skill holding a name wins.
public struct SkillRegistry: Sendable {
    /// Searched in order: the workspace's `.yeet/skills`, the user's skills, then the optional bundled and Codex roots.
    public let roots: [URL]
    public let userRoot: URL

    public init(configDirectory: URL, projectRoot: URL, bundledRoot: URL?, codexRoot: URL?) {
        userRoot = configDirectory.appendingPathComponent("skills", isDirectory: true)
        roots = [projectRoot.appendingPathComponent(".yeet/skills", isDirectory: true), userRoot]
            + [bundledRoot, codexRoot].compactMap { $0 }
    }

    /// Takes the bundled root from `YEET_BUNDLED_SKILLS_DIR` and adds Codex's skills when `YEET_CODEX_SKILLS` is 1, true or yes,
    /// as the sidecar does. A bundled root is optional here because the Swift product does not ship its own skills yet.
    public static func fromEnvironment(
        configDirectory: URL,
        projectRoot: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> SkillRegistry {
        var bundled: URL?
        if let path = environment["YEET_BUNDLED_SKILLS_DIR"], !path.isEmpty {
            bundled = URL(fileURLWithPath: path, isDirectory: true)
        }
        var codex: URL?
        if let flag = environment["YEET_CODEX_SKILLS"],
           flag.range(of: "^(1|true|yes)$", options: [.regularExpression, .caseInsensitive]) != nil {
            codex = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex/skills", isDirectory: true)
        }
        return SkillRegistry(
            configDirectory: configDirectory, projectRoot: projectRoot, bundledRoot: bundled, codexRoot: codex)
    }

    /// The skills visible from the roots, sorted by name. Every skill in every root is parsed, so a broken skill fails the
    /// listing even when an earlier root already supplies its name, as in the sidecar.
    public func list() throws -> [SkillSummary] {
        try PrivateFiles.prepareDirectory(userRoot)
        var byName: [String: SkillSummary] = [:]
        for root in roots {
            guard let folders = try skillFolders(in: root) else { continue }
            for folder in folders {
                let skillRoot = root.appendingPathComponent(folder, isDirectory: true)
                guard let entrypoint = Self.entrypoint(in: skillRoot) else { continue }
                do {
                    let source = try String(contentsOf: entrypoint, encoding: .utf8)
                    let frontmatter = try SkillMarkdown.parse(source, fallbackName: folder)
                    if byName[frontmatter.name] == nil {
                        byName[frontmatter.name] = SkillSummary(
                            name: frontmatter.name, description: frontmatter.description, root: skillRoot)
                    }
                } catch {
                    let message = (error as? SkillError)?.description ?? error.localizedDescription
                    throw SkillError("Failed to load skill at \(skillRoot.path): \(message)")
                }
            }
        }
        return byName.values.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    /// One skill's instructions and supporting files, as the sidecar's `load`. Throws when no skill holds `name`.
    public func load(_ name: String) throws -> LoadedSkill {
        guard let summary = try list().first(where: { $0.name == name }),
              let entrypoint = Self.entrypoint(in: summary.root) else { throw SkillError("Unknown skill: \(name)") }
        let parsed = try SkillMarkdown.parse(String(contentsOf: entrypoint, encoding: .utf8), fallbackName: summary.root.lastPathComponent)
        var files: [String] = []
        let base = summary.root.resolvingSymlinksInPath().path
        if let walker = FileManager.default.enumerator(at: summary.root, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                let path = url.resolvingSymlinksInPath().path
                if path.hasPrefix(base + "/") { files.append(String(path.dropFirst(base.count + 1))) }
            }
        }
        return LoadedSkill(summary: summary, instructions: parsed.instructions, files: files.sorted(),
                           allowImplicitInvocation: SkillMarkdown.openAIImplicit(in: summary.root) ?? parsed.allowImplicitInvocation)
    }

    /// One supporting file of a skill as text. `path` must stay inside the skill folder.
    public func readFile(skill name: String, path: String) throws -> String {
        let loaded = try load(name)
        let base = loaded.summary.root.resolvingSymlinksInPath().standardizedFileURL.path
        let target = loaded.summary.root.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL.path
        guard target.hasPrefix(base + "/") else { throw SkillError("Skill file path escapes the skill directory: \(path)") }
        guard let data = FileManager.default.contents(atPath: target) else {
            throw SkillError("Skill file not found: \(path)")
        }
        guard data.count <= 1_048_576 else { throw SkillError("Skill file exceeds 1 MiB: \(path)") }
        return String(decoding: data, as: UTF8.self)
    }

    /// The skills in a local folder: the folder itself when it holds `SKILL.md`, else each child folder that does.
    public static func validate(source: URL) throws -> [SkillSummary] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SkillError("Skill source is not a directory: \(source.path)")
        }
        var folders: [URL] = []
        if entrypoint(in: source) != nil {
            folders = [source]
        } else {
            for name in try FileManager.default.contentsOfDirectory(atPath: source.path).sorted() where !name.hasPrefix(".") {
                let child = source.appendingPathComponent(name, isDirectory: true)
                if entrypoint(in: child) != nil { folders.append(child) }
            }
        }
        guard !folders.isEmpty else { throw SkillError("No SKILL.md found in \(source.path)") }
        return try folders.map { folder in
            do {
                let text = try String(contentsOf: entrypoint(in: folder)!, encoding: .utf8)
                let parsed = try SkillMarkdown.parse(text, fallbackName: folder.lastPathComponent)
                return SkillSummary(name: parsed.name, description: parsed.description, root: folder)
            } catch {
                let message = (error as? SkillError)?.description ?? error.localizedDescription
                throw SkillError("Failed to load skill at \(folder.path): \(message)")
            }
        }
    }

    /// Installs skills from a folder, a `.zip` file or a git URL into the user's skill root, replacing same-named skills.
    /// Returns the installed names.
    public func install(source: String) throws -> [String] {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("yeet-skill-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        let local = URL(fileURLWithPath: (source as NSString).expandingTildeInPath)
        var directory = local
        if source.hasSuffix(".git") || source.hasPrefix("git@") || source.hasPrefix("https://") || source.hasPrefix("http://") {
            try Self.runTool("/usr/bin/env", ["git", "clone", "--depth", "1", "--", source, staging.path], "git clone")
            directory = staging
        } else if local.pathExtension.lowercased() == "zip" {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            try Self.runTool("/usr/bin/env", ["unzip", "-q", local.path, "-d", staging.path], "unzip")
            let children = try fm.contentsOfDirectory(atPath: staging.path).filter { !$0.hasPrefix(".") && $0 != "__MACOSX" }
            if Self.entrypoint(in: staging) == nil, children.count == 1 {
                let only = staging.appendingPathComponent(children[0], isDirectory: true)
                if (try? Self.validate(source: only)) != nil { directory = only } else { directory = staging }
            } else {
                directory = staging
            }
        }
        let skills = try Self.validate(source: directory)
        try PrivateFiles.prepareDirectory(userRoot)
        for skill in skills {
            let target = userRoot.appendingPathComponent(skill.name, isDirectory: true)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.copyItem(at: skill.root, to: target)
            try? fm.removeItem(at: target.appendingPathComponent(".git"))
        }
        return skills.map(\.name)
    }

    /// Removes a skill from the user's skill root. False when it is not installed there.
    public func remove(_ name: String) throws -> Bool {
        let clean = SkillMarkdown.sanitizeName(name)
        guard !clean.isEmpty else { return false }
        if let folders = try skillFolders(in: userRoot) {
            for folder in folders {
                let root = userRoot.appendingPathComponent(folder, isDirectory: true)
                guard let entry = Self.entrypoint(in: root),
                      let parsed = try? SkillMarkdown.parse(String(contentsOf: entry, encoding: .utf8), fallbackName: folder),
                      parsed.name == clean else { continue }
                try FileManager.default.removeItem(at: root)
                return true
            }
        }
        return false
    }

    private static func runTool(_ executable: String, _ arguments: [String], _ label: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let detail = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SkillError("\(label) failed: \(detail.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    /// The folder names directly inside `root`, sorted. A missing root has none. Symbolic links are skipped, as in the sidecar.
    private func skillFolders(in root: URL) throws -> [String]? {
        guard FileManager.default.fileExists(atPath: root.path) else { return nil }
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        return names.filter { name in
            let attributes = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)
            return attributes?[.type] as? FileAttributeType == .typeDirectory
        }
    }

    /// `SKILL.md`, or `skill.md` when that is the file present. A link to a file counts, as `stat` follows it.
    private static func entrypoint(in skillRoot: URL) -> URL? {
        for name in ["SKILL.md", "skill.md"] {
            let candidate = skillRoot.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory), !isDirectory.boolValue {
                return candidate
            }
        }
        return nil
    }
}

/// The frontmatter reader of `RuntimeSource/src/skills.ts`. It reads only the fields `skill list` prints.
enum SkillMarkdown {
    struct Frontmatter: Equatable {
        let name: String
        let description: String
        /// `policy.allow_implicit_invocation` when present.
        var allowImplicitInvocation: Bool? = nil
        /// The body after the frontmatter, or the whole file for a legacy skill.
        var instructions: String = ""
    }

    /// Parses a `SKILL.md`. A file without frontmatter is a legacy skill, named by its folder and described by its first
    /// heading or line.
    static func parse(_ source: String, fallbackName: String?) throws -> Frontmatter {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n") else {
            let name = sanitizeName(fallbackName ?? "")
            guard !name.isEmpty else { throw SkillError("SKILL.md must begin with YAML frontmatter") }
            return Frontmatter(name: name, description: inferLegacyDescription(normalized, name: name), instructions: normalized)
        }

        let bodyStart = normalized.index(normalized.startIndex, offsetBy: 4)
        guard let closing = normalized.range(of: "\n---\n", range: bodyStart..<normalized.endIndex) else {
            throw SkillError("SKILL.md frontmatter is not terminated")
        }
        let values = parseFrontmatterValues(
            String(normalized[bodyStart..<closing.lowerBound]).components(separatedBy: "\n"))
        let rawName = values["name"].flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName ?? ""
        let name = sanitizeName(rawName)
        let description = values["description"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { throw SkillError("SKILL.md frontmatter requires name") }
        guard !description.isEmpty else { throw SkillError("Skill \(name) frontmatter requires description") }
        guard name.count <= 64 else { throw SkillError("Skill name exceeds 64 characters: \(name)") }
        let implicit = values["policy.allow_implicit_invocation"].map(implicitFlag)
        var body = String(normalized[closing.upperBound...])
        while body.hasPrefix("\n") { body.removeFirst() }
        return Frontmatter(name: name, description: description, allowImplicitInvocation: implicit, instructions: body)
    }

    static func implicitFlag(_ value: String) -> Bool {
        value.range(of: "^(false|no|0)$", options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// `policy.allow_implicit_invocation` from `agents/openai.yaml`, as the sidecar's `openAiMetadata`.
    static func openAIImplicit(in skillRoot: URL) -> Bool? {
        let url = skillRoot.appendingPathComponent("agents/openai.yaml")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let values = parseFrontmatterValues(text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n"))
        return values["policy.allow_implicit_invocation"].map(implicitFlag)
    }

    /// Lowercases, turns each run of characters outside `a-z0-9` into one dash, and trims the dashes at the ends.
    static func sanitizeName(_ value: String) -> String {
        var output = ""
        var pendingDash = false
        for scalar in value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().unicodeScalars {
            switch scalar.value {
            case 0x30...0x39, 0x61...0x7A:
                if pendingDash, !output.isEmpty { output.append("-") }
                pendingDash = false
                output.unicodeScalars.append(scalar)
            default:
                pendingDash = true
            }
        }
        return output
    }

    private static func inferLegacyDescription(_ source: String, name: String) -> String {
        for line in source.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let hashes = trimmed.prefix(while: { $0 == "#" }).count
            if (1...6).contains(hashes), trimmed.count > hashes,
               trimmed[trimmed.index(trimmed.startIndex, offsetBy: hashes)].isWhitespace {
                let heading = trimmed.dropFirst(hashes).trimmingCharacters(in: .whitespacesAndNewlines)
                if !heading.isEmpty { return heading }
            }
            if !trimmed.hasPrefix("<!--") {
                return String(decoding: Array(trimmed.utf16.prefix(240)), as: UTF16.self)
            }
        }
        return "Instructions for \(name)"
    }

    /// The scalar values of a YAML-like block, keyed by their dotted path. Comments, blank lines and nested keys are handled
    /// as the sidecar handles them.
    private static func parseFrontmatterValues(_ lines: [String]) -> [String: String] {
        var values: [String: String] = [:]
        var stack: [(indent: Int, key: String)] = []
        var index = 0
        while index < lines.count {
            defer { index += 1 }
            let raw = lines[index]
            let content = raw.drop(while: { $0.isWhitespace })
            if content.isEmpty || content.hasPrefix("#") { continue }
            let indent = raw.count - content.count
            while let top = stack.last, indent <= top.indent { stack.removeLast() }

            guard let colon = content.firstIndex(of: ":") else { continue }
            let key = String(content[..<colon])
            guard !key.isEmpty, key.allSatisfy({ isKeyCharacter($0) }) else { continue }
            var value = String(content[content.index(after: colon)...].drop(while: { $0.isWhitespace }))
            let path = (stack.map { $0.key } + [key]).joined(separator: ".")

            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                stack.append((indent: indent, key: key))
                continue
            }
            if value == "|" || value == ">" {
                var block: [String] = []
                while index + 1 < lines.count {
                    let next = lines[index + 1]
                    let nextContent = next.trimmingCharacters(in: .whitespacesAndNewlines)
                    let nextIndent = next.count - next.drop(while: { $0.isWhitespace }).count
                    if !nextContent.isEmpty, nextIndent <= indent { break }
                    index += 1
                    block.append(String(next.dropFirst(min(next.count, indent + 2))))
                }
                let joined = value == ">" ? block.joined(separator: " ") : block.joined(separator: "\n")
                value = joined.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let comment = value.range(of: #"\s+#.*$"#, options: .regularExpression) {
                value.removeSubrange(comment)
            }
            values[path] = unquote(value)
        }
        return values
    }

    private static func isKeyCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == "-")
    }

    /// Removes one pair of double quotes (decoded as JSON) or single quotes (with `''` as an escaped quote).
    private static func unquote(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
            if let parsed = try? JSONValue(parsing: Data(trimmed.utf8)), case .string(let text) = parsed {
                return text
            }
            return String(trimmed.dropFirst().dropLast())
        }
        if trimmed.count >= 2, trimmed.hasPrefix("'"), trimmed.hasSuffix("'") {
            return String(trimmed.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        return trimmed
    }
}
