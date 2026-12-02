import Foundation

/// The prompts sent from each workspace, newest last, kept in `prompt-history.json` in the config directory so Up and Ctrl+R
/// in the composer reach prompts from earlier runs of the TUI.
struct PromptHistory {
    let file: URL
    let workspace: String
    static let limit = 500

    init(configDirectory: URL, workspace: URL) {
        file = configDirectory.appendingPathComponent("prompt-history.json")
        self.workspace = workspace.path
    }

    private func all() -> [String: [String]] {
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return decoded
    }

    func load() -> [String] {
        all()[workspace] ?? []
    }

    /// Appends a sent prompt, unless it repeats the newest one. A failed write loses only the history.
    func append(_ prompt: String) {
        var entries = all()
        var list = entries[workspace] ?? []
        guard !prompt.isEmpty, list.last != prompt else { return }
        list.append(prompt)
        entries[workspace] = Array(list.suffix(Self.limit))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(entries) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}
