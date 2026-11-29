import Foundation

/// The uncompressed tar that session exports use: ustar headers for regular files and directories only. The Rust store
/// writes the same format with the `tar` crate, so either side can read the other's archives.
enum SessionArchive {
    static let blockSize = 512
    private static let regularFlag = UInt8(ascii: "0")
    private static let directoryFlag = UInt8(ascii: "5")
    /// The largest value an 11-digit octal field holds.
    private static let maxField: UInt64 = 0o77_777_777_777

    /// Appends entries to an archive file as they are produced.
    struct Writer {
        let handle: FileHandle

        func appendDirectory(_ name: String, mode: UInt16, modified: Int64) throws {
            let header = try SessionArchive.header(
                name, typeFlag: SessionArchive.directoryFlag, size: 0, mode: mode, modified: modified)
            try handle.write(contentsOf: header)
        }

        func appendFile(_ name: String, contents: Data, mode: UInt16, modified: Int64) throws {
            let header = try SessionArchive.header(
                name, typeFlag: SessionArchive.regularFlag, size: UInt64(contents.count), mode: mode, modified: modified)
            try handle.write(contentsOf: header)
            try handle.write(contentsOf: contents)
            let padding = (SessionArchive.blockSize - contents.count % SessionArchive.blockSize) % SessionArchive.blockSize
            try handle.write(contentsOf: Data(count: padding))
        }

        /// Two zero blocks end the archive.
        func finish() throws {
            try handle.write(contentsOf: Data(count: SessionArchive.blockSize * 2))
        }
    }

    /// The names of the entries in an archive, in order. Directory names carry no trailing slash. Every header must have a
    /// matching checksum, the archive must end with its terminating block, and entries other than regular files and
    /// directories are refused.
    static func entryNames(in data: Data) throws -> [String] {
        let bytes = [UInt8](data)
        var names: [String] = []
        var offset = 0
        while offset + blockSize <= bytes.count {
            let header = Array(bytes[offset..<offset + blockSize])
            if header.allSatisfy({ $0 == 0 }) {
                return names
            }
            let name = try entryName(header)
            try verifyChecksum(header, name: name)
            let size = try parseOctal(header[124..<136], name: name)
            switch header[156] {
            case regularFlag, 0:
                let blocks = (size + UInt64(blockSize) - 1) / UInt64(blockSize)
                offset += blockSize + Int(blocks) * blockSize
            case directoryFlag:
                offset += blockSize
            default:
                throw SessionStoreError.archiveEntryUnsupported(name)
            }
            guard offset <= bytes.count else {
                throw SessionStoreError.archiveInvalid("entry \(name) is truncated")
            }
            names.append(name)
        }
        throw SessionStoreError.archiveInvalid("archive has no terminating block")
    }

    private static func header(
        _ name: String, typeFlag: UInt8, size: UInt64, mode: UInt16, modified: Int64
    ) throws -> Data {
        guard size <= maxField else { throw SessionStoreError.archiveEntryUnsupported(name) }
        let (prefix, base) = try split(name)
        var block = [UInt8](repeating: 0, count: blockSize)
        put(Array(base.utf8), at: 0, in: &block)
        put(octal(UInt64(mode), width: 8), at: 100, in: &block)
        put(octal(0, width: 8), at: 108, in: &block)
        put(octal(0, width: 8), at: 116, in: &block)
        put(octal(size, width: 12), at: 124, in: &block)
        put(octal(UInt64(min(max(modified, 0), Int64(maxField))), width: 12), at: 136, in: &block)
        block[156] = typeFlag
        put(Array("ustar".utf8) + [0], at: 257, in: &block)
        put(Array("00".utf8), at: 263, in: &block)
        put(octal(0, width: 8), at: 329, in: &block)
        put(octal(0, width: 8), at: 337, in: &block)
        put(Array(prefix.utf8), at: 345, in: &block)
        // The checksum is the sum of every header byte, with the checksum field itself read as spaces.
        for index in 148..<156 {
            block[index] = 0x20
        }
        let sum = block.reduce(0) { $0 + Int($1) }
        put(octal(UInt64(sum), width: 7), at: 148, in: &block)
        return Data(block)
    }

    /// Splits a name into the ustar prefix and name fields, at the rightmost slash that lets both fit.
    private static func split(_ name: String) throws -> (prefix: String, base: String) {
        let bytes = Array(name.utf8)
        if bytes.count <= 100 {
            return ("", name)
        }
        for index in stride(from: bytes.count - 1, to: 0, by: -1) where bytes[index] == UInt8(ascii: "/") {
            let baseLength = bytes.count - index - 1
            if index <= 155 && baseLength > 0 && baseLength <= 100 {
                return (
                    String(decoding: bytes[..<index], as: UTF8.self),
                    String(decoding: bytes[(index + 1)...], as: UTF8.self)
                )
            }
        }
        throw SessionStoreError.archiveNameTooLong(name)
    }

    /// A zero-padded octal number of `width - 1` digits, followed by NUL.
    private static func octal(_ value: UInt64, width: Int) -> [UInt8] {
        let digits = Array(String(value, radix: 8).utf8)
        return Array(repeating: UInt8(ascii: "0"), count: width - 1 - digits.count) + digits + [0]
    }

    private static func put(_ bytes: [UInt8], at offset: Int, in block: inout [UInt8]) {
        block.replaceSubrange(offset..<offset + bytes.count, with: bytes)
    }

    private static func entryName(_ header: [UInt8]) throws -> String {
        let base = cString(header[0..<100])
        guard header[257..<262].elementsEqual("ustar".utf8) else { return base }
        let prefix = cString(header[345..<500])
        return prefix.isEmpty ? base : prefix + "/" + base
    }

    private static func cString(_ field: ArraySlice<UInt8>) -> String {
        String(decoding: field.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func verifyChecksum(_ header: [UInt8], name: String) throws {
        var sum: UInt64 = 0
        for (index, byte) in header.enumerated() {
            sum += (148..<156).contains(index) ? 0x20 : UInt64(byte)
        }
        guard try parseOctal(header[148..<156], name: name) == sum else {
            throw SessionStoreError.archiveInvalid("checksum mismatch for \(name)")
        }
    }

    /// Reads an octal field up to its NUL or space terminator. Any other byte makes the field invalid.
    private static func parseOctal(_ field: ArraySlice<UInt8>, name: String) throws -> UInt64 {
        var value: UInt64 = 0
        for byte in field {
            if byte == 0 || byte == 0x20 {
                break
            }
            guard (48...55).contains(byte), value <= maxField else {
                throw SessionStoreError.archiveInvalid("malformed number in \(name)")
            }
            value = value * 8 + UInt64(byte - 48)
        }
        return value
    }
}
