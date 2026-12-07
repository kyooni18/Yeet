#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import YeetCore

/// `yeet update [check]`, as `src/update.rs`: reads the latest GitHub release, verifies the archive's SHA-256 and installs
/// the bundle into the prefix the running binary lives in.
extension CLICommands {
    func update(_ args: [String]) async throws -> [String] {
        let checkOnly: Bool
        switch args {
        case []: checkOnly = false
        case ["check"], ["--check"]: checkOnly = true
        default: throw CLIError("Usage: yeet update [check]")
        }
        let repository = try Self.releaseRepository()
        let metadata = try await Self.download("https://api.github.com/repos/\(repository)/releases/latest", githubAPI: true)
        guard let release = try? JSONSerialization.jsonObject(with: metadata) as? [String: Any],
              let tag = release["tag_name"] as? String else {
            throw CLIError("parse latest Yeet release metadata")
        }
        guard let latest = Self.semver(tag) else { throw CLIError("invalid Yeet release tag \"\(tag)\"") }
        let current = Self.semver(Self.version) ?? []
        let latestText = latest.map(String.init).joined(separator: ".")
        if latest.lexicographicallyPrecedes(current) || latest == current {
            return ["Yeet \(Self.version) is up to date (latest: \(latestText))."]
        }
        if checkOnly { return ["Yeet \(latestText) is available (current: \(Self.version))."] }
        return try await Self.installRelease(release, tag: tag, version: latestText)
    }

    /// Major, minor, patch of `v1.2.3` or `1.2.3`; a pre-release suffix is ignored.
    static func semver(_ tag: String) -> [Int]? {
        var text = tag.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("v") { text.removeFirst() }
        let core = text.split(separator: "-", maxSplits: 1).first.map(String.init) ?? text
        let parts = core.split(separator: ".").map { Int($0) }
        guard parts.count == 3, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.map { $0! }
    }

    private static func releaseRepository() throws -> String {
        guard let value = ProcessInfo.processInfo.environment["YEET_UPDATE_REPOSITORY"] else { return "kyooni18/Yeet" }
        let trimmed = value.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "/")))
        guard trimmed.split(separator: "/", omittingEmptySubsequences: false).count == 2 else {
            throw CLIError("YEET_UPDATE_REPOSITORY must be owner/repository")
        }
        return trimmed
    }

    private static func download(_ url: String, githubAPI: Bool) async throws -> Data {
        guard let target = URL(string: url) else { throw CLIError("GET \(url) failed: invalid URL") }
        var request = URLRequest(url: target, timeoutInterval: 120)
        request.setValue("Yeet self-updater", forHTTPHeaderField: "User-Agent")
        if githubAPI { request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept") }
        if let token = ProcessInfo.processInfo.environment["GITHUB_TOKEN"]?.trimmingCharacters(in: .whitespaces), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { throw CLIError("GET \(url) failed: status code \(status)") }
            return data
        } catch let error as CLIError {
            throw error
        } catch {
            throw CLIError("GET \(url) failed: \(error.localizedDescription)")
        }
    }

    private static func releaseTarget() throws -> String {
        #if os(macOS) && arch(arm64)
        return "aarch64-apple-darwin"
        #elseif os(macOS) && arch(x86_64)
        return "x86_64-apple-darwin"
        #elseif os(Linux) && arch(arm64)
        return "aarch64-unknown-linux-gnu"
        #elseif os(Linux) && arch(x86_64)
        return "x86_64-unknown-linux-gnu"
        #else
        throw CLIError("self-update is not packaged for this OS/architecture")
        #endif
    }

    private static func installPrefix() throws -> URL {
        if let value = ProcessInfo.processInfo.environment["YEET_UPDATE_PREFIX"], !value.isEmpty {
            return URL(fileURLWithPath: value)
        }
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw CLIError("locate current Yeet executable")
        }
        let bin = executable.deletingLastPathComponent()
        guard bin.lastPathComponent == "bin" else {
            throw CLIError("Yeet was not launched from a standard <prefix>/bin install; set YEET_UPDATE_PREFIX to update it")
        }
        return bin.deletingLastPathComponent()
    }

    private static func installRelease(_ release: [String: Any], tag: String, version: String) async throws -> [String] {
        let target = try releaseTarget()
        let base = "yeet-\(version)-\(target)"
        let archiveName = "\(base).tar.gz"
        let assets = (release["assets"] as? [[String: Any]]) ?? []
        func assetURL(_ name: String) throws -> String {
            guard let url = assets.first(where: { $0["name"] as? String == name })?["browser_download_url"] as? String else {
                throw CLIError("release \(tag) does not contain \(name)")
            }
            return url
        }
        let archive = try await download(try assetURL(archiveName), githubAPI: false)
        let checksum = String(decoding: try await download(try assetURL("\(archiveName).sha256"), githubAPI: false), as: UTF8.self)
        guard let expected = checksum.split(whereSeparator: \.isWhitespace).first.map(String.init) else {
            throw CLIError("release checksum file is empty")
        }
        guard expected.count == 64, expected.allSatisfy(\.isHexDigit) else {
            throw CLIError("release checksum is not a SHA-256 digest")
        }
        let actual = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        guard actual.caseInsensitiveCompare(expected) == .orderedSame else { throw CLIError("release SHA-256 verification failed") }

        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("yeet-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let archiveURL = temp.appendingPathComponent(archiveName)
        try archive.write(to: archiveURL)
        guard try runTool("/usr/bin/env", ["tar", "-xzf", archiveURL.path, "-C", temp.path]) == 0 else {
            throw CLIError("could not unpack \(archiveName)")
        }
        let bundle = temp.appendingPathComponent(base, isDirectory: true)
        guard fm.fileExists(atPath: bundle.path) else { throw CLIError("release archive did not contain \(base)") }
        let prefix = try installPrefix()
        let installer = bundle.appendingPathComponent("install.sh")
        if fm.fileExists(atPath: installer.path) {
            guard try runTool("/bin/sh", [installer.path], environment: ["PREFIX": prefix.path]) == 0 else {
                throw CLIError("Yeet release installer failed")
            }
        } else {
            // Swift release bundles carry bin/yeet and share/yeet; each is swapped in with a rename.
            let binary = bundle.appendingPathComponent("bin/yeet")
            guard fm.fileExists(atPath: binary.path) else { throw CLIError("release archive did not contain bin/yeet") }
            for item in ["bin/yeet", "share/yeet"] {
                let source = bundle.appendingPathComponent(item)
                guard fm.fileExists(atPath: source.path) else { continue }
                let destination = prefix.appendingPathComponent(item)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let staging = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).update")
                try? fm.removeItem(at: staging)
                try fm.copyItem(at: source, to: staging)
                if fm.fileExists(atPath: destination.path), item != "bin/yeet" { try fm.removeItem(at: destination) }
                guard rename(staging.path, destination.path) == 0 else {
                    try? fm.removeItem(at: staging)
                    throw CLIError("could not install \(destination.path): \(String(cString: strerror(errno)))")
                }
            }
        }
        return ["Updated Yeet to \(version)."]
    }

    private static func runTool(_ path: String, _ arguments: [String], environment: [String: String] = [:]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
