import Foundation

/// Where an extension is installed: the user's config directory, or the workspace's `.yeet/extensions`.
public enum ExtensionScope: String, Equatable, Sendable {
    case global
    case project
}

/// An extension found on disk, with the folder it was read from.
public struct DiscoveredExtension: Equatable, Sendable {
    public let manifest: ExtensionManifest
    public let directory: URL
    public let scope: ExtensionScope
}

/// A manifest read from a source folder or manifest file, with the path of that manifest.
public struct ExtensionSource: Equatable, Sendable {
    public let manifest: ExtensionManifest
    public let manifestURL: URL
}

/// An extension copied into a scope, and where it now lives.
public struct InstalledExtension: Equatable, Sendable {
    public let manifest: ExtensionManifest
    public let destination: URL
}

/// Discovers, validates, installs and removes extensions on disk. It holds two URLs and nothing else, so it is a
/// value type: any layer can copy it and call it without shared state.
public struct ExtensionRegistry: Equatable, Sendable {
    public let configDirectory: URL
    public let workspace: URL

    public init(configDirectory: URL, workspace: URL) {
        self.configDirectory = configDirectory
        self.workspace = workspace
    }

    public func root(scope: ExtensionScope) -> URL {
        switch scope {
        case .global:
            return configDirectory.appendingPathComponent("extensions")
        case .project:
            return workspace.appendingPathComponent(".yeet").appendingPathComponent("extensions")
        }
    }

    /// Extensions from both scopes, keyed by id. A project extension replaces a global one with the same id.
    public func discover() throws -> [String: DiscoveredExtension] {
        var extensions: [String: DiscoveredExtension] = [:]
        try discoverRoot(root(scope: .global), scope: .global, into: &extensions)
        try discoverRoot(root(scope: .project), scope: .project, into: &extensions)
        return extensions
    }

    /// The extensions of one scope in name order. One that cannot be read is added to `problems` and left out.
    public func discover(scope: ExtensionScope, problems: inout [String]) -> [DiscoveredExtension] {
        let folder = root(scope: scope)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted(by: utf8Precedes).compactMap { name in
            let directory = folder.appendingPathComponent(name)
            let manifestURL = directory.appendingPathComponent(ExtensionManifest.fileName)
            guard FileManager.default.fileExists(atPath: manifestURL.path) else { return nil }
            do {
                return DiscoveredExtension(manifest: try ExtensionManifest.load(from: manifestURL), directory: directory,
                                           scope: scope)
            } catch {
                problems.append("\(name): \(error)")
                return nil
            }
        }
    }

    /// Reads a manifest from an extension folder, or from the manifest file itself.
    public func validate(source: URL) throws -> ExtensionSource {
        var isDirectory: ObjCBool = false
        let manifestURL: URL
        if FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue {
            manifestURL = source.appendingPathComponent(ExtensionManifest.fileName)
        } else {
            manifestURL = source
        }
        guard manifestURL.lastPathComponent == ExtensionManifest.fileName else {
            throw ExtensionError(
                "extension source must be a directory containing \(ExtensionManifest.fileName) or the manifest itself"
            )
        }
        return ExtensionSource(manifest: try ExtensionManifest.load(from: manifestURL), manifestURL: manifestURL)
    }

    /// Copies a source folder into a scope, named by the manifest id. An existing copy is replaced only with `force`.
    public func install(source: URL, scope: ExtensionScope, force: Bool) throws -> InstalledExtension {
        let found = try validate(source: source)
        let scopeRoot = root(scope: scope)
        try FileManager.default.createDirectory(at: scopeRoot, withIntermediateDirectories: true)
        let destination = scopeRoot.appendingPathComponent(found.manifest.id)
        if FileManager.default.fileExists(atPath: destination.path) {
            guard force else {
                throw ExtensionError(
                    "extension \(found.manifest.id) is already installed at \(destination.path); use --force to replace it"
                )
            }
            try FileManager.default.removeItem(at: destination)
        }
        try copyDirectory(found.manifestURL.deletingLastPathComponent(), to: destination)
        return InstalledExtension(manifest: found.manifest, destination: destination)
    }

    /// Deletes an installed extension folder from one scope.
    public func remove(id: String, scope: ExtensionScope) throws {
        try ExtensionManifest.validateID(id)
        let destination = root(scope: scope).appendingPathComponent(id)
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw ExtensionError("extension \(id) is not installed in \(scope.rawValue) scope")
        }
        try FileManager.default.removeItem(at: destination)
    }

    private func discoverRoot(
        _ root: URL,
        scope: ExtensionScope,
        into extensions: inout [String: DiscoveredExtension]
    ) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: root.path) else { return }
        for name in try fileManager.contentsOfDirectory(atPath: root.path).sorted(by: utf8Precedes) {
            let directory = root.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                continue
            }
            let manifestURL = directory.appendingPathComponent(ExtensionManifest.fileName)
            var isFile: ObjCBool = false
            guard fileManager.fileExists(atPath: manifestURL.path, isDirectory: &isFile), !isFile.boolValue else {
                continue
            }
            let manifest = try ExtensionManifest.load(from: manifestURL)
            extensions[manifest.id] = DiscoveredExtension(manifest: manifest, directory: directory, scope: scope)
        }
    }

    /// Copies regular files and folders. Symbolic links are skipped, as in `copy_directory`.
    private func copyDirectory(_ source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in try fileManager.contentsOfDirectory(atPath: source.path) {
            let from = source.appendingPathComponent(name)
            let to = destination.appendingPathComponent(name)
            let type = try fileManager.attributesOfItem(atPath: from.path)[.type] as? FileAttributeType
            if type == .typeDirectory {
                try copyDirectory(from, to: to)
            } else if type == .typeRegular {
                try fileManager.copyItem(at: from, to: to)
            }
        }
    }
}
