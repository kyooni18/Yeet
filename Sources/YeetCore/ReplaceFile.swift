import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import WinSDK
#endif

/// Atomically moves `source` over `target`, creating `target` when it does not exist. Foundation's `replaceItemAt` is
/// unimplemented on Windows and fails on Linux when the destination is missing, so this uses the OS rename directly.
func replaceFile(_ target: URL, with source: URL) throws {
    #if os(Windows)
    let moved = source.path.withCString(encodedAs: UTF16.self) { from in
        target.path.withCString(encodedAs: UTF16.self) { to in
            MoveFileExW(from, to, DWORD(MOVEFILE_REPLACE_EXISTING) | DWORD(MOVEFILE_WRITE_THROUGH))
        }
    }
    guard moved else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path, "WindowsError": GetLastError()])
    }
    #else
    guard rename(source.path, target.path) == 0 else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)])
    }
    #endif
}
