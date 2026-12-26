import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// Durable file primitives for the session store.
///
/// Committed state is written to a uniquely named sibling, flushed to disk, and renamed over its target. A crash
/// therefore leaves the previous file or the new one, never a partial mix. POSIX fsyncs the parent directory after the
/// rename; Windows renames with `MOVEFILE_WRITE_THROUGH`, which returns only once the rename is on disk.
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

    /// Creates `url` and fails if it already exists. The data is flushed before returning.
    static func writeNew(_ data: Data, to url: URL) throws {
        let handle = try openHandle(url, access: dword(GENERIC_WRITE), disposition: dword(CREATE_NEW))
        defer { CloseHandle(handle) }
        try writeAll(data, to: handle, path: url.path)
        try flush(handle, path: url.path)
    }

    /// Replaces `target` with `source`. `MOVEFILE_WRITE_THROUGH` returns only once the rename is on disk, which is the
    /// Windows counterpart of the POSIX directory fsync.
    static func commit(_ source: URL, to target: URL) throws {
        let moved = source.path.withCString(encodedAs: UTF16.self) { from in
            target.path.withCString(encodedAs: UTF16.self) { to in
                MoveFileExW(from, to, dword(MOVEFILE_REPLACE_EXISTING) | dword(MOVEFILE_WRITE_THROUGH))
            }
        }
        guard moved else { throw windowsError(target.path, code: GetLastError()) }
    }

    /// Writes `data` to `target` through a temporary sibling, so readers see either the old file or the new one.
    static func writePrivate(_ data: Data, to target: URL) throws {
        let temporary = temporaryURL(beside: target, suffix: "tmp")
        do {
            try writeNew(data, to: temporary)
            try commit(temporary, to: target)
        } catch {
            _ = try? removeIfExists(temporary)
            throw error
        }
    }

    /// Creates `destination` as a hard link to `source`. Returns `false` when `destination` already exists, so the
    /// caller can read the existing file instead of overwriting it.
    static func linkExclusive(_ source: URL, to destination: URL) throws -> Bool {
        if createHardLink(existing: source, newName: destination) {
            return true
        }
        let code = GetLastError()
        if code == dword(ERROR_ALREADY_EXISTS) || code == dword(ERROR_FILE_EXISTS) {
            return false
        }
        throw windowsError(destination.path, code: code)
    }

    /// Appends `record` to `url`, creating the file if needed. If the file ends without a newline, a newline is written
    /// first so the new record starts its own line. The append is flushed.
    static func appendRecord(_ record: Data, to url: URL) throws {
        let handle = try openHandle(
            url, access: dword(GENERIC_READ) | dword(GENERIC_WRITE), disposition: dword(OPEN_ALWAYS))
        defer { CloseHandle(handle) }
        var size = LARGE_INTEGER()
        guard GetFileSizeEx(handle, &size) else { throw windowsError(url.path, code: GetLastError()) }
        let end = size.QuadPart
        var payload = record
        if end > 0 {
            try seek(handle, to: end - 1, path: url.path)
            var last: UInt8 = 0
            var count: DWORD = 0
            guard ReadFile(handle, &last, 1, &count, nil), count == 1 else {
                throw windowsError(url.path, code: GetLastError())
            }
            if last != 0x0A {
                payload = Data([0x0A]) + record
            }
        }
        try seek(handle, to: end, path: url.path)
        try writeAll(payload, to: handle, path: url.path)
        try flush(handle, path: url.path)
    }

    /// Makes `view` a hard link to `object`, atomically replacing whatever `view` was before.
    static func materialize(_ object: URL, at view: URL) throws {
        let temporary = temporaryURL(beside: view, suffix: "link")
        guard createHardLink(existing: object, newName: temporary) else {
            throw windowsError(temporary.path, code: GetLastError())
        }
        do {
            try commit(temporary, to: view)
        } catch {
            _ = try? removeIfExists(temporary)
            throw error
        }
    }

    /// Removes `url`. A missing file is not an error.
    static func removeIfExists(_ url: URL) throws {
        let deleted = url.path.withCString(encodedAs: UTF16.self) { DeleteFileW($0) }
        guard deleted else {
            let code = GetLastError()
            guard code == dword(ERROR_FILE_NOT_FOUND) || code == dword(ERROR_PATH_NOT_FOUND) else {
                throw windowsError(url.path, code: code)
            }
            return
        }
    }

    /// The real path of `url` with every link resolved. The `\\?\` prefix that Windows adds is removed, so the result is
    /// an ordinary drive path that `SessionWorkspace.ensureId` and `URL(fileURLWithPath:)` accept.
    static func canonicalPath(_ url: URL) throws -> String {
        let handle = try openHandle(
            url, access: 0, disposition: dword(OPEN_EXISTING), attributes: dword(FILE_FLAG_BACKUP_SEMANTICS))
        defer { CloseHandle(handle) }
        var buffer = [UInt16](repeating: 0, count: 260)
        while true {
            let capacity = DWORD(buffer.count)
            let length = GetFinalPathNameByHandleW(handle, &buffer, capacity, 0)
            guard length > 0 else { throw windowsError(url.path, code: GetLastError()) }
            if Int(length) < buffer.count {
                return stripVerbatimPrefix(String(decoding: buffer[0..<Int(length)], as: UTF16.self))
            }
            buffer = [UInt16](repeating: 0, count: Int(length) + 1)
        }
    }

    fileprivate static func openHandle(
        _ url: URL, access: DWORD, disposition: DWORD, attributes: DWORD = dword(FILE_ATTRIBUTE_NORMAL)
    ) throws -> UnsafeMutableRawPointer {
        let sharing = dword(FILE_SHARE_READ) | dword(FILE_SHARE_WRITE) | dword(FILE_SHARE_DELETE)
        let raw: UnsafeMutableRawPointer? = url.path.withCString(encodedAs: UTF16.self) { path in
            CreateFileW(path, access, sharing, nil, disposition, attributes, nil)
        }
        guard let handle = raw, handle != UnsafeMutableRawPointer(bitPattern: -1) else {
            throw windowsError(url.path, code: GetLastError())
        }
        return handle
    }

    fileprivate static func windowsError(_ path: String, code: DWORD) -> SessionStoreError {
        .io(path: path, code: Int32(bitPattern: code))
    }

    /// Gives `newName` a second name for the file at `existing`. `CreateHardLinkW` takes the new name first.
    fileprivate static func createHardLink(existing: URL, newName: URL) -> Bool {
        newName.path.withCString(encodedAs: UTF16.self) { newPath in
            existing.path.withCString(encodedAs: UTF16.self) { existingPath in
                CreateHardLinkW(newPath, existingPath, nil)
            }
        }
    }

    fileprivate static func seek(_ handle: UnsafeMutableRawPointer, to offset: Int64, path: String) throws {
        var distance = LARGE_INTEGER()
        distance.QuadPart = offset
        guard SetFilePointerEx(handle, distance, nil, dword(FILE_BEGIN)) else {
            throw windowsError(path, code: GetLastError())
        }
    }

    /// Strips the `\\?\` prefix, or `\\?\UNC\` which becomes `\\`, that `GetFinalPathNameByHandleW` returns.
    fileprivate static func stripVerbatimPrefix(_ path: String) -> String {
        if path.hasPrefix(#"\\?\UNC\"#) {
            return #"\\"# + String(path.dropFirst(8))
        }
        if path.hasPrefix(#"\\?\"#) {
            return String(path.dropFirst(4))
        }
        return path
    }

    private static func writeAll(_ data: Data, to handle: UnsafeMutableRawPointer, path: String) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let chunk = DWORD(min(buffer.count - offset, Int(DWORD.max)))
                var written: DWORD = 0
                guard WriteFile(handle, base + offset, chunk, &written, nil), written > 0 else {
                    throw windowsError(path, code: GetLastError())
                }
                offset += Int(written)
            }
        }
    }

    private static func flush(_ handle: UnsafeMutableRawPointer, path: String) throws {
        guard FlushFileBuffers(handle) else { throw windowsError(path, code: GetLastError()) }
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

/// Thrown by a `SessionFileLock` that was asked not to wait and found the lock held elsewhere.
struct SessionFileLockBusy: Error {}

/// A run's claim on its session, held across processes. Release it once the run has saved. The lock also ends with the
/// process that holds it, so a run that was cut off cannot keep its session claimed.
public final class SessionRunClaim: @unchecked Sendable {
    // Only the run that took the claim releases it, so the lock needs no guard.
    private var lock: SessionFileLock?

    init(_ lock: SessionFileLock) {
        self.lock = lock
    }

    /// Lets go of the claim, so another run can start in the session.
    public func release() {
        lock = nil
    }
}

/// An advisory lock held for the lifetime of this object: `flock` on POSIX, `LockFileEx` on Windows. Releasing the last
/// reference unlocks and closes the file. A lock taken without waiting throws `SessionFileLockBusy` when it is held.
public final class SessionFileLock {
    #if os(Windows)

    private let handle: UnsafeMutableRawPointer

    /// Locks the whole file, the range the Rust store's `fs2` lock takes, so the two implementations exclude each other.
    public init(_ url: URL, exclusive: Bool, waiting: Bool = true) throws {
        let handle = try SessionFiles.openHandle(
            url, access: dword(GENERIC_READ) | dword(GENERIC_WRITE), disposition: dword(OPEN_ALWAYS))
        var overlapped = OVERLAPPED()
        var flags = exclusive ? dword(LOCKFILE_EXCLUSIVE_LOCK) : 0
        if !waiting { flags |= dword(LOCKFILE_FAIL_IMMEDIATELY) }
        guard LockFileEx(handle, flags, 0, DWORD.max, DWORD.max, &overlapped) else {
            let code = GetLastError()
            CloseHandle(handle)
            // ERROR_LOCK_VIOLATION: the range is locked by another handle.
            if !waiting, code == 33 { throw SessionFileLockBusy() }
            throw SessionFiles.windowsError(url.path, code: code)
        }
        self.handle = handle
    }

    deinit {
        var overlapped = OVERLAPPED()
        _ = UnlockFileEx(handle, 0, DWORD.max, DWORD.max, &overlapped)
        CloseHandle(handle)
    }

    #else

    private let descriptor: Int32

    public init(_ url: URL, exclusive: Bool, waiting: Bool = true) throws {
        let descriptor = try SessionFiles.openDescriptor(url, flags: O_RDWR | O_CREAT | O_CLOEXEC, mode: 0o600)
        let operation: Int32 = (exclusive ? LOCK_EX : LOCK_SH) | (waiting ? 0 : LOCK_NB)
        while flock(descriptor, operation) != 0 {
            if errno == EINTR { continue }
            if !waiting, errno == EWOULDBLOCK {
                close(descriptor)
                throw SessionFileLockBusy()
            }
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

#if os(Windows)

/// Win32 constants import as `Int32` or `DWORD` depending on the header, so each one is narrowed to `DWORD` the same way.
fileprivate func dword<T: BinaryInteger>(_ value: T) -> DWORD {
    DWORD(truncatingIfNeeded: value)
}

#endif
