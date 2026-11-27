import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Durable file primitives for the session store.
///
/// Committed state is written to a uniquely named sibling, fsynced, and renamed over its target. A crash therefore
/// leaves the previous file or the new one, never a partial mix. The POSIX primitives are unavailable on Windows,
/// where the store fails closed when it tries to take its locks.
enum SessionFiles {
    /// Lowercase hex SHA-256 of `data`. It names objects and is the manifest digest of each component.
    static func digest(_ data: Data) -> String {
        let hex = Array("0123456789abcdef")
        return String(Hashing.sha256(data).flatMap { byte in [hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]] })
    }

    /// A unique sibling path for a file that will be renamed into place.
    static func temporaryURL(beside target: URL, suffix: String) -> URL {
        target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString.lowercased()).\(suffix)")
    }

    #if os(Windows)

    static func writeNew(_ data: Data, to url: URL) throws {
        throw SessionStoreError.lockingUnavailable
    }

    static func commit(_ source: URL, to target: URL) throws {
        throw SessionStoreError.lockingUnavailable
    }

    static func writePrivate(_ data: Data, to target: URL) throws {
        throw SessionStoreError.lockingUnavailable
    }

    static func linkExclusive(_ source: URL, to destination: URL) throws -> Bool {
        throw SessionStoreError.lockingUnavailable
    }

    static func materialize(_ object: URL, at view: URL) throws {
        throw SessionStoreError.lockingUnavailable
    }

    static func appendRecord(_ record: Data, to url: URL) throws {
        throw SessionStoreError.lockingUnavailable
    }

    static func removeIfExists(_ url: URL) throws {
        throw SessionStoreError.lockingUnavailable
    }

    static func canonicalPath(_ url: URL) throws -> String {
        throw SessionStoreError.lockingUnavailable
    }

    #else

    /// Creates `url` with mode 0600 and fails if it already exists. The data is fsynced before returning.
    static func writeNew(_ data: Data, to url: URL) throws {
        let descriptor = try openDescriptor(url, flags: O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode: 0o600)
        defer { close(descriptor) }
        try writeAll(data, to: descriptor, path: url.path)
        try flush(descriptor, path: url.path)
    }

    /// Renames `source` over `target` and fsyncs the parent directory so the rename survives a crash.
    static func commit(_ source: URL, to target: URL) throws {
        guard rename(source.path, target.path) == 0 else { throw ioError(target.path) }
        try syncDirectory(target.deletingLastPathComponent())
    }

    /// Writes `data` to `target` through a temporary sibling, so readers see either the old file or the new one.
    static func writePrivate(_ data: Data, to target: URL) throws {
        let temporary = temporaryURL(beside: target, suffix: "tmp")
        do {
            try writeNew(data, to: temporary)
            try commit(temporary, to: target)
        } catch {
            _ = unlink(temporary.path)
            throw error
        }
    }

    /// Creates `destination` as a hard link to `source`. Returns `false` when `destination` already exists, so the
    /// caller can read the existing file instead of overwriting it.
    static func linkExclusive(_ source: URL, to destination: URL) throws -> Bool {
        if link(source.path, destination.path) == 0 {
            return true
        }
        if errno == EEXIST {
            return false
        }
        throw ioError(destination.path)
    }

    /// Appends `record` to `url`, creating the file with mode 0600. If the file ends without a newline (a torn earlier
    /// append), a newline is written first so the new record starts its own line. The append is fsynced.
    static func appendRecord(_ record: Data, to url: URL) throws {
        let descriptor = try openDescriptor(url, flags: O_RDWR | O_CREAT | O_CLOEXEC, mode: 0o600)
        defer { close(descriptor) }
        let end = lseek(descriptor, 0, SEEK_END)
        guard end >= 0 else { throw ioError(url.path) }
        var payload = record
        if end > 0 {
            var last: UInt8 = 0
            guard pread(descriptor, &last, 1, end - 1) == 1 else { throw ioError(url.path) }
            if last != 0x0A {
                payload = Data([0x0A]) + record
            }
        }
        try writeAll(payload, to: descriptor, path: url.path)
        try flush(descriptor, path: url.path)
    }

    /// Makes `view` a hard link to `object`, atomically replacing whatever `view` was before.
    static func materialize(_ object: URL, at view: URL) throws {
        let temporary = temporaryURL(beside: view, suffix: "link")
        guard link(object.path, temporary.path) == 0 else { throw ioError(temporary.path) }
        do {
            try commit(temporary, to: view)
        } catch {
            _ = unlink(temporary.path)
            throw error
        }
    }

    /// Removes `url`. A missing file is not an error.
    static func removeIfExists(_ url: URL) throws {
        guard unlink(url.path) == 0 || errno == ENOENT else { throw ioError(url.path) }
    }

    /// The real absolute path with every symlink resolved.
    static func canonicalPath(_ url: URL) throws -> String {
        guard let resolved = realpath(url.path, nil) else { throw ioError(url.path) }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    fileprivate static func openDescriptor(_ url: URL, flags: Int32, mode: mode_t) throws -> Int32 {
        let descriptor = open(url.path, flags, mode)
        guard descriptor >= 0 else { throw ioError(url.path) }
        return descriptor
    }

    fileprivate static func ioError(_ path: String) -> SessionStoreError {
        .io(path: path, code: errno)
    }

    private static func writeAll(_ data: Data, to descriptor: Int32, path: String) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, base + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ioError(path)
                }
                offset += written
            }
        }
    }

    private static func flush(_ descriptor: Int32, path: String) throws {
        guard fsync(descriptor) == 0 else { throw ioError(path) }
    }

    private static func syncDirectory(_ directory: URL) throws {
        let descriptor = try openDescriptor(directory, flags: O_RDONLY | O_CLOEXEC, mode: 0)
        defer { close(descriptor) }
        try flush(descriptor, path: directory.path)
    }

    #endif
}

/// An advisory `flock` held for the lifetime of this object. Releasing the last reference unlocks and closes the file.
final class SessionFileLock {
    #if os(Windows)

    init(_ url: URL, exclusive: Bool) throws {
        throw SessionStoreError.lockingUnavailable
    }

    #else

    private let descriptor: Int32

    init(_ url: URL, exclusive: Bool) throws {
        let descriptor = try SessionFiles.openDescriptor(url, flags: O_RDWR | O_CREAT | O_CLOEXEC, mode: 0o600)
        let operation: Int32 = exclusive ? LOCK_EX : LOCK_SH
        while flock(descriptor, operation) != 0 {
            if errno == EINTR { continue }
            let error = SessionFiles.ioError(url.path)
            close(descriptor)
            throw error
        }
        self.descriptor = descriptor
    }

    deinit {
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    #endif
}
