import Foundation

/// The text of an OS error as Rust's `io::Error` displays it: the C `strerror` message and the number, as in
/// `No such file or directory (os error 2)`. Other errors keep their localized description.
enum OSErrorText {
    static func describe(_ error: Error) -> String {
        guard let code = posixCode(error) else {
            return (error as NSError).localizedDescription
        }
        return "\(String(cString: strerror(code))) (os error \(code))"
    }

    /// The POSIX code of an error, looking through the Cocoa wrapper that file APIs use. A missing file without an
    /// underlying POSIX error maps to `ENOENT`, as the wrapper's code means the same thing.
    private static func posixCode(_ error: Error) -> Int32? {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return Int32(nsError.code)
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain {
            return Int32(underlying.code)
        }
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadNoSuchFileError {
            return ENOENT
        }
        return nil
    }
}
