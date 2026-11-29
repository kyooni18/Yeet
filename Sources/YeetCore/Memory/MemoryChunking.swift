/// One source span cut from an episode's canonical text. `start` and `end` are UTF-8 byte offsets into that text.
struct MemoryChunk: Equatable {
    let start: Int
    let end: Int
    let text: String
}

/// Cuts `text` into overlapping spans on character boundaries. A span prefers to end at the last newline in its second
/// half, so spans break on lines when they can. The bounds stay conservative because no tokenizer is assumed (Rust
/// `chunk_text`).
func chunkText(_ text: String, maxChars: Int, overlapChars: Int) throws -> [MemoryChunk] {
    guard (64...16_000).contains(maxChars), overlapChars < maxChars / 2 else {
        throw MemoryError.invalid("invalid chunk bounds")
    }
    let bytes = Array(text.utf8)
    // The byte offset of each character, then the end of the text, so character `i` is `boundaries[i]..<boundaries[i + 1]`.
    var boundaries: [Int] = []
    var offset = 0
    for scalar in text.unicodeScalars {
        boundaries.append(offset)
        offset += utf8Width(scalar)
    }
    boundaries.append(offset)
    let length = boundaries.count - 1

    var chunks: [MemoryChunk] = []
    var start = 0
    while start < length {
        var end = min(start + maxChars, length)
        if end < length {
            let floor = start + maxChars / 2
            // A newline is one byte, and no multi-byte character contains that byte, so checking the first byte is exact.
            if floor < end, let newline = (floor..<end).last(where: { bytes[boundaries[$0]] == 0x0A }) {
                end = newline + 1
            }
        }
        let chunk = String(decoding: bytes[boundaries[start]..<boundaries[end]], as: UTF8.self)
        if !chunk.unicodeScalars.allSatisfy({ $0.properties.isWhitespace }) {
            chunks.append(MemoryChunk(start: boundaries[start], end: boundaries[end], text: chunk))
        }
        if end == length { break }
        start = max(end - overlapChars, start + 1)
    }
    return chunks
}

private func utf8Width(_ scalar: Unicode.Scalar) -> Int {
    switch scalar.value {
    case 0..<0x80: 1
    case 0x80..<0x800: 2
    case 0x800..<0x10000: 3
    default: 4
    }
}
