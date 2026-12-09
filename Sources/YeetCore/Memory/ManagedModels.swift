#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// One pinned artifact of a local embedding model.
public struct ModelArtifact: Sendable {
    public let name: String
    public let size: UInt64
    public let sha256: String
}

/// A pinned, checksum-verified local embedding model (Rust `LocalModelManifest`).
public struct LocalModelManifest: Sendable {
    public let id: String
    public let repository: String
    public let revision: String
    public let license: String
    public let dimensions: Int
    public let maxTokens: Int
    /// Kept as the Rust runtime's identity: it is part of the profile fingerprint, and the Swift encoder computes the same
    /// model (mean-pooled, L2-normalized BERT), so vectors indexed by either build stay in one space.
    public let runtime: String
    public let pooling: String
    public let artifacts: [ModelArtifact]

    public var json: JSONValue {
        .object([
            JSONMember("id", .string(id)), JSONMember("repository", .string(repository)),
            JSONMember("revision", .string(revision)), JSONMember("license", .string(license)),
            JSONMember("dimensions", .integer(Int64(dimensions))), JSONMember("maxTokens", .integer(Int64(maxTokens))),
            JSONMember("runtime", .string(runtime)), JSONMember("pooling", .string(pooling)),
            JSONMember("artifacts", .array(artifacts.map {
                .object([JSONMember("name", .string($0.name)), JSONMember("size", .unsignedInteger($0.size)),
                         JSONMember("sha256", .string($0.sha256))])
            })),
        ])
    }

    public static let catalog: [LocalModelManifest] = [
        LocalModelManifest(
            id: "minilm-l6-v2", repository: "sentence-transformers/all-MiniLM-L6-v2",
            revision: "1110a243fdf4706b3f48f1d95db1a4f5529b4d41", license: "Apache-2.0", dimensions: 384, maxTokens: 256,
            runtime: "yeet-swift-cpu-1", pooling: "mean-l2",
            artifacts: [
                ModelArtifact(name: "config.json", size: 612,
                              sha256: "953f9c0d463486b10a6871cc2fd59f223b2c70184f49815e7efbcab5d8908b41"),
                ModelArtifact(name: "tokenizer.json", size: 466_247,
                              sha256: "be50c3628f2bf5bb5e3a7f17b1f74611b2561a3a27eeab05e5aa30f411572037"),
                ModelArtifact(name: "model.safetensors", size: 90_868_376,
                              sha256: "53aa51172d142c89d9012cce15ae4d6cc0ca6895895114379cacb4fab128d9db"),
            ]),
    ]
}

public struct ModelInstallStatus: Sendable {
    public var modelId: String
    public var state: String
    public var verifiedBytes: UInt64
    public var totalBytes: UInt64

    public var json: JSONValue {
        .object([
            JSONMember("modelId", .string(modelId)), JSONMember("state", .string(state)),
            JSONMember("verifiedBytes", .unsignedInteger(verifiedBytes)), JSONMember("totalBytes", .unsignedInteger(totalBytes)),
        ])
    }
}

/// The user-level registry of local embedding artifacts (Rust `ManagedModels`). Downloads are explicit, bounded,
/// resumable and verified; no downloaded code is ever run.
public struct ManagedModels: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public func manifest(_ id: String) throws -> LocalModelManifest {
        guard let m = LocalModelManifest.catalog.first(where: { $0.id == id }) else {
            throw MemoryError.invalid("unsupported local embedding model")
        }
        return m
    }

    public func directory(_ id: String) throws -> URL {
        let m = try manifest(id)
        return root.appendingPathComponent("\(m.id)-\(m.revision)", isDirectory: true)
    }

    public func status(_ id: String) throws -> ModelInstallStatus {
        let m = try manifest(id)
        let dir = try directory(id)
        let total = m.artifacts.reduce(0) { $0 + $1.size }
        let verified = m.artifacts.filter { (try? Self.verify(dir.appendingPathComponent($0.name), $0)) == true }
            .reduce(0) { $0 + $1.size }
        let fm = FileManager.default
        let state = verified == total ? "artifacts-verified"
            : m.artifacts.contains { fm.fileExists(atPath: dir.appendingPathComponent($0.name).path)
                || fm.fileExists(atPath: dir.appendingPathComponent("\($0.name).part").path) } ? "incomplete" : "not-installed"
        return ModelInstallStatus(modelId: id, state: state, verifiedBytes: verified, totalBytes: total)
    }

    /// The caller has the user's download approval. Cancellation keeps partial files for a later explicit retry.
    public func install(_ id: String, isCancelled: @Sendable () -> Bool = { false }, session: URLSession = .shared,
                        progress: (String, UInt64, UInt64) -> Void) async throws -> ModelInstallStatus {
        let m = try manifest(id)
        let dir = try directory(id)
        try PrivateFiles.prepareDirectory(root)
        try PrivateFiles.prepareDirectory(dir)
        let lock = try Self.lock(dir, exclusive: true, create: true, busy: "local embedding model is in use")
        defer { close(lock) }
        let needed = m.artifacts.filter { (try? Self.verify(dir.appendingPathComponent($0.name), $0)) != true }
            .reduce(UInt64(0)) { $0 + $1.size }
        if let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity,
           UInt64(max(0, free)) <= needed + 32 * 1024 * 1024 {
            throw MemoryError.invalid("insufficient disk space for embedding model")
        }
        for artifact in m.artifacts {
            guard !isCancelled() else { throw MemoryError.invalid("cancelled") }
            let destination = dir.appendingPathComponent(artifact.name)
            if try Self.verify(destination, artifact) {
                progress(artifact.name, artifact.size, artifact.size)
                continue
            }
            let partial = dir.appendingPathComponent("\(artifact.name).part")
            if Self.size(partial) >= artifact.size { try FileManager.default.removeItem(at: partial) }
            let offset = Self.size(partial)
            var request = URLRequest(
                url: URL(string: "https://huggingface.co/\(m.repository)/resolve/\(m.revision)/\(artifact.name)")!,
                timeoutInterval: 60)
            if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
            let (bytes, response) = try await Self.byteStream(session, request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw MemoryError.invalid("download local embedding artifact: HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            let resume = http.statusCode == 206 && offset > 0
            if resume {
                guard http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(offset)-") == true else {
                    throw MemoryError.invalid("invalid download range")
                }
            }
            if !resume || !FileManager.default.fileExists(atPath: partial.path) {
                guard FileManager.default.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600])
                else { throw MemoryError.invalid("could not create \(partial.lastPathComponent)") }
            }
            let handle = try FileHandle(forWritingTo: partial)
            var received = resume ? offset : 0
            do {
                if resume { try handle.seekToEnd() } else { try handle.truncate(atOffset: 0) }
                var buffer = Data(capacity: 64 * 1024)
                for try await byte in bytes {
                    buffer.append(byte)
                    if buffer.count == 64 * 1024 {
                        guard !isCancelled() else { throw MemoryError.invalid("cancelled") }
                        received += UInt64(buffer.count)
                        guard received <= artifact.size else { throw MemoryError.invalid("artifact exceeds declared size") }
                        try handle.write(contentsOf: buffer)
                        buffer.removeAll(keepingCapacity: true)
                        progress(artifact.name, received, artifact.size)
                    }
                }
                received += UInt64(buffer.count)
                guard received <= artifact.size else { throw MemoryError.invalid("artifact exceeds declared size") }
                try handle.write(contentsOf: buffer)
                progress(artifact.name, received, artifact.size)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard try Self.verify(partial, artifact) else {
                try? FileManager.default.removeItem(at: partial)
                throw MemoryError.invalid("artifact verification failed: \(artifact.name)")
            }
            guard rename(partial.path, destination.path) == 0 else { throw MemoryError.invalid("could not install \(artifact.name)") }
        }
        return try status(id)
    }

    /// Refuses, retryably, while an encoder holds the model, rather than deleting weights beneath it.
    public func remove(_ id: String) throws {
        let m = try manifest(id)
        let dir = try directory(id)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        let lock = try Self.lock(dir, exclusive: true, create: true, busy: "local embedding model is in use")
        defer { close(lock) }
        for artifact in m.artifacts {
            for name in [artifact.name, "\(artifact.name).part"] {
                let path = dir.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
            }
        }
    }

    /// A shared lease that keeps install/remove out while an encoder is loaded. Close the descriptor to release it.
    func readLease(_ id: String) throws -> Int32 {
        let fd = try Self.lock(try directory(id), exclusive: false, create: false,
                               busy: "embedding model is being installed or removed")
        guard (try? status(id).state) == "artifacts-verified" else {
            close(fd)
            throw MemoryError.invalid("local model is not installed or verification failed")
        }
        return fd
    }

    private static func lock(_ dir: URL, exclusive: Bool, create: Bool, busy: String) throws -> Int32 {
        let path = dir.appendingPathComponent(".lock").path
        let fd = open(path, O_RDWR | (create ? O_CREAT : 0), 0o600)
        guard fd >= 0 else {
            throw MemoryError.invalid(create ? "could not open model lock" : "local model is not installed or verification failed")
        }
        #if os(Windows)
        var overlapped = OVERLAPPED()
        let flags = DWORD(LOCKFILE_FAIL_IMMEDIATELY) | (exclusive ? DWORD(LOCKFILE_EXCLUSIVE_LOCK) : 0)
        let locked = LockFileEx(HANDLE(bitPattern: _get_osfhandle(fd)), flags, 0, 1, 0, &overlapped)
        #else
        let locked = flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0
        #endif
        guard locked else {
            close(fd)
            throw MemoryError.invalid(busy)
        }
        return fd
    }

    private static func size(_ url: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    static func verify(_ url: URL, _ artifact: ModelArtifact) throws -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw MemoryError.invalid("invalid model artifact path") }
        guard (attributes[.size] as? NSNumber)?.uint64Value == artifact.size else { return false }
        guard let handle = FileHandle(forReadingAtPath: url.path) else { return false }
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == artifact.sha256
    }
}

extension ManagedModels {
    /// `URLSession.bytes(for:)` streams the download where Foundation has it (Apple platforms). Elsewhere the body is
    /// fetched whole and replayed as a stream, so the resumable download loop above is the same on every platform.
    static func byteStream(_ session: URLSession, _ request: URLRequest) async throws
        -> (AsyncThrowingStream<UInt8, Error>, URLResponse) {
        #if canImport(Darwin)
        let (bytes, response) = try await session.bytes(for: request)
        let stream = AsyncThrowingStream<UInt8, Error> { continuation in
            let task = Task {
                do { for try await byte in bytes { continuation.yield(byte) }; continuation.finish() }
                catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (stream, response)
        #else
        let (data, response) = try await session.data(for: request)
        return (AsyncThrowingStream { continuation in
            for byte in data { continuation.yield(byte) }
            continuation.finish()
        }, response)
        #endif
    }
}
