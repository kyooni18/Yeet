import Foundation
import YeetCore

/// Builds a harness for one workspace the way the TUI host does, so every host (the TUI, scheduled tasks) offers the same
/// tools.
public enum HarnessSetup {
    /// `interactive` hosts answer permission requests and `ask_user`; a headless host (a scheduled task) refuses permission
    /// requests at once and does not offer `ask_user`.
    public static func make(configDirectory: URL, workspace: URL, interactive: Bool) async -> Harness {
        let harness = Harness(settingsDirectory: configDirectory)
        // User hooks come only from the global config folder (hooks.json), never from the workspace.
        await harness.setHooks(HookEngine.load(from: configDirectory))
        await harness.update { $0.workspaceRoot = workspace }
        // The built-in tools run in the workspace. The shell reads the saved sandbox policy per call.
        await harness.useBuiltinTools(Workspace(root: workspace))
        // The memory tools use the shared stores under the config folder, scoped to this workspace.
        await harness.useMemoryTools(directory: configDirectory.appendingPathComponent("memory", isDirectory: true), workspaceRoot: workspace)
        // The document and data tools read local files and keep full output in artifacts the artifact tools read back.
        await harness.useDocumentTools(Workspace(root: workspace))
        // Web search and read need no API key: Exa, then the bundled SearXNG engines, then a configured SearXNG server.
        let projectSettings = try? ProjectSettingsStore(workspaceRoot: workspace).load()
        let searxngURL = (projectSettings?.web.searxngURL ?? ProcessInfo.processInfo.environment["YEET_SEARXNG_URL"])
            .flatMap { URL(string: $0) }
        let webBackend = WebSearchSetup.backend(projectSettings?.web.backend, searxngURL: searxngURL,
                                                bundled: BundledSearXNG.locate())
        await harness.useWebTools(webBackend)
        // Skills are found and activated through find_capabilities and activate_capability (after the built-ins).
        await harness.useSkillCapabilities(
            SkillRegistry.fromEnvironment(configDirectory: configDirectory, projectRoot: workspace), workspaceRoot: workspace)
        // External MCP servers connect in the background, so a slow server does not hold up the host; their tools join
        // the next run once connected.
        Task { await harness.useMCPServers(configDirectory: configDirectory) }
        if interactive {
            harness.permissions.isAnswerable = true
            await harness.useUserQuestions()
            harness.questions.isAnswerable = true
        }
        // Extensions may replace the tools above, so they join last.
        if let host = await ExtensionHost.start(configDirectory: configDirectory, workspace: workspace) {
            await harness.useExtensions(host)
        }
        // The harness creates the workspace's project settings when it starts, as the Rust service does.
        try? ProjectSettingsStore(workspaceRoot: workspace).ensure()
        return harness
    }
}
