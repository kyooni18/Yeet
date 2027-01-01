import Foundation
import GenericAI

/// What the user decided about extensions, kept in `<config dir>/extension-state.json` so that no repository can set it:
/// which are off, which project extensions may run, and their settings.
public struct ExtensionStateStore: Sendable {
    public struct State: Codable, Equatable, Sendable {
        public var disabled: [String] = []
        /// Project extension folder → digest of its files when the user trusted it.
        public var trusted: [String: String] = [:]
        /// Extension id → the user's settings.
        public var settings: [String: [String: JSON]] = [:]

        public init() {}

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            disabled = try values.decodeIfPresent([String].self, forKey: .disabled) ?? []
            trusted = try values.decodeIfPresent([String: String].self, forKey: .trusted) ?? [:]
            settings = try values.decodeIfPresent([String: [String: JSON]].self, forKey: .settings) ?? [:]
        }
    }

    public let url: URL

    public init(configDirectory: URL) {
        url = configDirectory.appendingPathComponent("extension-state.json")
    }

    /// An absent file is an empty state. A file that cannot be read throws, so nothing disabled or untrusted runs.
    public func load() throws -> State {
        guard FileManager.default.fileExists(atPath: url.path) else { return State() }
        do { return try JSONDecoder().decode(State.self, from: Data(contentsOf: url)) } catch {
            throw ExtensionError("read \(url.path): \(error)")
        }
    }

    public func update(_ change: (inout State) -> Void) throws {
        var state = try load()
        change(&state)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFiles.prepareDirectory(url.deletingLastPathComponent())
        try PrivateFiles.replace(try encoder.encode(state), at: url,
                                 tempName: ".extension-state.\(ProcessInfo.processInfo.processIdentifier).tmp")
    }

    /// The manifest's defaults with the user's values over them.
    public static func settings(for manifest: ExtensionManifest, in state: State) -> [String: JSON] {
        let defaults = JSON(parsing: String(decoding: manifest.settings.compactData(), as: UTF8.self))?.object ?? [:]
        return defaults.merging(state.settings[manifest.id] ?? [:]) { $1 }
    }

    /// A digest of every file in an extension folder, so that trust ends when any of them changes.
    public static func digest(of directory: URL) throws -> String {
        let fileManager = FileManager.default
        var entries: [String] = []
        func walk(_ folder: URL, _ prefix: String) throws {
            for name in try fileManager.contentsOfDirectory(atPath: folder.path).sorted(by: utf8Precedes) {
                let item = folder.appendingPathComponent(name)
                let path = prefix + name
                let type = try fileManager.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType
                if type == .typeDirectory {
                    try walk(item, path + "/")
                } else if type == .typeSymbolicLink {
                    entries.append("\(path)\u{0}link\u{0}\(try fileManager.destinationOfSymbolicLink(atPath: item.path))")
                } else {
                    let bytes = Hashing.sha256(try Data(contentsOf: item))
                    entries.append("\(path)\u{0}file\u{0}\(bytes.map { String(format: "%02x", $0) }.joined())")
                }
            }
        }
        try walk(directory, "")
        return Hashing.sha256(Data(entries.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
