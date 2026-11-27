import Foundation
import Testing
import YeetCore
import YeetService

@Suite struct ServiceLifecycleTests {
    #if !os(Windows)
    /// Startup prepares the session store and creates no memory store. With a memory store present, the reconcile runs to
    /// completion and leaves that store in place.
    @Test func startPreparesSessionsAndReconcilesExistingMemory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let memory = root.appendingPathComponent("memory", isDirectory: true)

        let bare = ServiceLifecycle(config: ConfigStore(directory: root), workspace: workspace)
        try await bare.start()
        await bare.waitForReconcile()
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("sessions").path))
        #expect(!FileManager.default.fileExists(atPath: memory.path))

        _ = try MemoryStore(directory: memory)
        let lifecycle = ServiceLifecycle(config: ConfigStore(directory: root), workspace: workspace)
        try await lifecycle.start()
        await lifecycle.waitForReconcile()
        #expect(FileManager.default.fileExists(atPath: memory.appendingPathComponent("shared.sqlite3").path))
    }
    #endif
}
