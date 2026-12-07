import Foundation
#if canImport(Accelerate)
import Accelerate
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// CPU-native managed embeddings from the pinned safetensors and tokenizer files (Rust `LocalEmbedder` in
/// `Harness/memory/local.rs`): a BERT encoder, mean-pooled and L2-normalized. No Python, provider process, downloaded
/// executable or network is involved. Holds a shared installation lease until released.
public final class LocalEmbedder: @unchecked Sendable {
    public let profile: EmbeddingProfile
    let tokenizer: WordPieceTokenizer
    let model: BertEncoder
    let maxTokens: Int
    private var lease: Int32

    public init(models: ManagedModels, modelId: String, profileId: String) throws {
        let manifest = try models.manifest(modelId)
        let lease = try models.readLease(modelId)
        do {
            let dir = try models.directory(modelId)
            tokenizer = try WordPieceTokenizer(data: Data(contentsOf: dir.appendingPathComponent("tokenizer.json")))
            model = try BertEncoder(config: Data(contentsOf: dir.appendingPathComponent("config.json")),
                                    weights: dir.appendingPathComponent("model.safetensors"))
            guard model.hidden == manifest.dimensions else { throw MemoryError.invalid("embedding model dimension mismatch") }
            profile = EmbeddingProfile(
                id: profileId, execution: .managedLocal, model: manifest.repository,
                source: "\(manifest.repository)@\(manifest.revision)", resolvedModel: manifest.revision,
                dimensions: manifest.dimensions,
                preprocessingRevision: "\(manifest.runtime):\(manifest.pooling):tokens\(manifest.maxTokens):unpadded:leaves240o24:v1")
            _ = try profile.fingerprint()
            maxTokens = manifest.maxTokens
            self.lease = lease
        } catch {
            close(lease)
            throw error
        }
    }

    deinit { if lease >= 0 { close(lease) } }

    /// Rejects oversized input rather than silently truncating it; use `chunks` for long documents.
    public func embed(_ input: [String], isCancelled: () -> Bool = { false }) throws -> [[Float]] {
        guard !input.isEmpty, input.count <= 64 else { throw MemoryError.invalid("invalid embedding batch size") }
        var vectors: [[Float]] = []
        for text in input {
            guard !isCancelled() else { throw MemoryError.invalid("cancelled") }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 128 * 1024 else {
                throw MemoryError.invalid("invalid embedding input")
            }
            let ids = tokenizer.encode(text, special: true).map(\.id)
            guard ids.count <= maxTokens else {
                throw MemoryError.invalid("embedding_input_too_long: split into model-aware chunks")
            }
            var vector = try model.meanPooled(ids)
            let norm = vector.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
            guard norm > 0, norm.isFinite else { throw MemoryError.invalid("invalid embedding norm") }
            for i in vector.indices { vector[i] = Float(Double(vector[i]) / norm) }
            vectors.append(vector)
        }
        try validateEmbeddingVectors(vectors, count: input.count, dimensions: profile.dimensions)
        return vectors
    }

    /// Stable UTF-8 byte ranges of at most `maxTokens - 16` tokens with a 24-token overlap.
    public func chunks(_ text: String) throws -> [(start: Int, end: Int, text: String)] {
        let bytes = Array(text.utf8)
        guard bytes.count <= 128 * 1024 else { throw MemoryError.invalid("input exceeds 128 KiB") }
        let offsets = tokenizer.encode(text, special: false).map(\.start)
        let capacity = maxTokens - 16
        var start = 0
        var result: [(Int, Int, String)] = []
        while start < offsets.count {
            let end = min(start + capacity, offsets.count)
            let byteStart = start == 0 ? 0 : offsets[start]
            let byteEnd = end == offsets.count ? bytes.count : offsets[end]
            guard let content = String(bytes: bytes[byteStart..<byteEnd], encoding: .utf8) else {
                throw MemoryError.invalid("invalid tokenizer source span")
            }
            result.append((byteStart, byteEnd, content))
            if end == offsets.count { break }
            start = max(0, end - 24)
        }
        return result
    }
}

// MARK: - Tokenizer

/// The BERT tokenizer a `tokenizer.json` describes: BertNormalizer, BertPreTokenizer, WordPiece and `[CLS] … [SEP]`.
/// Padding and truncation in the file are ignored: one unpadded sequence is encoded and overflow is checked by the caller.
struct WordPieceTokenizer {
    struct Token: Equatable { var id: Int; var start: Int; var end: Int }

    let vocab: [String: Int]
    let unk: Int, cls: Int, sep: Int
    let prefix: String
    let maxWordChars: Int
    let lowercase: Bool, stripAccents: Bool, chineseChars: Bool, cleanText: Bool

    init(data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any], let vocab = model["vocab"] as? [String: Int] else {
            throw MemoryError.invalid("tokenizer: unsupported tokenizer.json")
        }
        guard (model["type"] as? String ?? "WordPiece") == "WordPiece" else { throw MemoryError.invalid("tokenizer: not WordPiece") }
        self.vocab = vocab
        let unkToken = model["unk_token"] as? String ?? "[UNK]"
        guard let unk = vocab[unkToken], let cls = vocab["[CLS]"], let sep = vocab["[SEP]"] else {
            throw MemoryError.invalid("tokenizer: missing special tokens")
        }
        (self.unk, self.cls, self.sep) = (unk, cls, sep)
        prefix = model["continuing_subword_prefix"] as? String ?? "##"
        maxWordChars = model["max_input_chars_per_word"] as? Int ?? 100
        let normalizer = root["normalizer"] as? [String: Any] ?? [:]
        lowercase = normalizer["lowercase"] as? Bool ?? true
        stripAccents = normalizer["strip_accents"] as? Bool ?? lowercase
        chineseChars = normalizer["handle_chinese_chars"] as? Bool ?? true
        cleanText = normalizer["clean_text"] as? Bool ?? true
    }

    /// Tokens with UTF-8 byte offsets into `text`.
    func encode(_ text: String, special: Bool) -> [Token] {
        var tokens: [Token] = special ? [Token(id: cls, start: 0, end: 0)] : []
        for word in words(text) { tokens += wordPiece(word) }
        if special { tokens.append(Token(id: sep, start: 0, end: 0)) }
        return tokens
    }

    /// A normalized word: its characters and each one's original byte range.
    private struct Word { var chars: [Character] = []; var ranges: [(Int, Int)] = [] }

    private func words(_ text: String) -> [Word] {
        var result: [Word] = []
        var current = Word()
        func flush() { if !current.chars.isEmpty { result.append(current); current = Word() } }
        var offset = 0
        for scalar in text.unicodeScalars {
            let start = offset
            offset += String(scalar).utf8.count
            let value = scalar.value
            if cleanText && (value == 0 || value == 0xFFFD || isControl(scalar)) { continue }
            if isWhitespace(scalar) { flush(); continue }
            if (chineseChars && isChinese(value)) || isPunctuation(scalar) {
                flush()
                if let normalized = normalize(scalar) {
                    current.chars = normalized.map { $0 }
                    current.ranges = Array(repeating: (start, offset), count: current.chars.count)
                    flush()
                }
                continue
            }
            if let normalized = normalize(scalar) {
                for c in normalized { current.chars.append(c); current.ranges.append((start, offset)) }
            }
        }
        flush()
        return result
    }

    /// Lowercases and strips combining marks from one scalar; `nil` when nothing remains.
    private func normalize(_ scalar: Unicode.Scalar) -> [Character]? {
        var s = String(scalar)
        if lowercase { s = s.lowercased() }
        if stripAccents {
            s = String(String.UnicodeScalarView(s.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
                $0.properties.generalCategory != .nonspacingMark
            }))
        }
        // Work per scalar, as the Rust tokenizer works per `char`.
        let chars = s.unicodeScalars.map { Character($0) }
        return chars.isEmpty ? nil : chars
    }

    private func wordPiece(_ word: Word) -> [Token] {
        let whole = Token(id: unk, start: word.ranges.first!.0, end: word.ranges.last!.1)
        guard word.chars.count <= maxWordChars else { return [whole] }
        var tokens: [Token] = []
        var start = 0
        while start < word.chars.count {
            var end = word.chars.count
            var found: Int?
            while start < end {
                let piece = (start > 0 ? prefix : "") + String(word.chars[start..<end])
                if let id = vocab[piece] { found = id; break }
                end -= 1
            }
            guard let id = found else { return [whole] }
            tokens.append(Token(id: id, start: word.ranges[start].0, end: word.ranges[end - 1].1))
            start = end
        }
        return tokens
    }

    private func isWhitespace(_ s: Unicode.Scalar) -> Bool {
        s == " " || s == "\t" || s == "\n" || s == "\r" || s.properties.generalCategory == .spaceSeparator
            || s.properties.isWhitespace
    }

    private func isControl(_ s: Unicode.Scalar) -> Bool {
        if s == "\t" || s == "\n" || s == "\r" { return false }
        switch s.properties.generalCategory {
        case .control, .format, .privateUse, .surrogate, .unassigned: return true
        default: return false
        }
    }

    private func isPunctuation(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        if (33...47).contains(v) || (58...64).contains(v) || (91...96).contains(v) || (123...126).contains(v) { return true }
        switch s.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
             .finalPunctuation, .otherPunctuation: return true
        default: return false
        }
    }

    private func isChinese(_ v: UInt32) -> Bool {
        (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x20000...0x2A6DF).contains(v)
            || (0x2A700...0x2B73F).contains(v) || (0x2B740...0x2B81F).contains(v) || (0x2B820...0x2CEAF).contains(v)
            || (0xF900...0xFAFF).contains(v) || (0x2F800...0x2FA1F).contains(v)
    }
}

// MARK: - Encoder

/// A BERT encoder over safetensors weights (F32 or F16), computed in F32 on the CPU.
struct BertEncoder {
    struct Layer {
        var q, qb, k, kb, v, vb, ao, aob, ln1w, ln1b, i, ib, o, ob, ln2w, ln2b: [Float]
    }

    let hidden: Int, heads: Int, intermediate: Int, eps: Float, maxPositions: Int
    let wordEmbeddings: [Float], positionEmbeddings: [Float], typeEmbeddings: [Float], lnw: [Float], lnb: [Float]
    let layers: [Layer]

    init(config: Data, weights url: URL) throws {
        guard let c = try JSONSerialization.jsonObject(with: config) as? [String: Any],
              let hidden = c["hidden_size"] as? Int, let heads = c["num_attention_heads"] as? Int,
              let count = c["num_hidden_layers"] as? Int, let intermediate = c["intermediate_size"] as? Int,
              hidden > 0, heads > 0, hidden % heads == 0 else { throw MemoryError.invalid("embedding model: invalid config.json") }
        let act = c["hidden_act"] as? String ?? "gelu"
        guard act == "gelu" else { throw MemoryError.invalid("embedding model: unsupported activation \(act)") }
        (self.hidden, self.heads, self.intermediate) = (hidden, heads, intermediate)
        eps = Float((c["layer_norm_eps"] as? NSNumber)?.doubleValue ?? 1e-12)
        maxPositions = c["max_position_embeddings"] as? Int ?? 512
        let tensors = try SafeTensors(url: url)
        func t(_ name: String, _ count: Int) throws -> [Float] {
            let values = try tensors.floats(name, alternatives: [
                "bert." + name,
                name.replacingOccurrences(of: "LayerNorm.weight", with: "LayerNorm.gamma"),
                name.replacingOccurrences(of: "LayerNorm.bias", with: "LayerNorm.beta"),
            ])
            guard values.count == count else { throw MemoryError.invalid("embedding model: \(name) has the wrong shape") }
            return values
        }
        let vocabSize = try tensors.count("embeddings.word_embeddings.weight", alternatives: ["bert.embeddings.word_embeddings.weight"])
        guard vocabSize % hidden == 0 else { throw MemoryError.invalid("embedding model: invalid word embeddings") }
        wordEmbeddings = try t("embeddings.word_embeddings.weight", vocabSize)
        positionEmbeddings = try t("embeddings.position_embeddings.weight", maxPositions * hidden)
        let typeCount = try tensors.count("embeddings.token_type_embeddings.weight",
                                          alternatives: ["bert.embeddings.token_type_embeddings.weight"])
        typeEmbeddings = try t("embeddings.token_type_embeddings.weight", typeCount)
        lnw = try t("embeddings.LayerNorm.weight", hidden)
        lnb = try t("embeddings.LayerNorm.bias", hidden)
        layers = try (0..<count).map { n in
            let p = "encoder.layer.\(n)."
            return Layer(
                q: try t(p + "attention.self.query.weight", hidden * hidden), qb: try t(p + "attention.self.query.bias", hidden),
                k: try t(p + "attention.self.key.weight", hidden * hidden), kb: try t(p + "attention.self.key.bias", hidden),
                v: try t(p + "attention.self.value.weight", hidden * hidden), vb: try t(p + "attention.self.value.bias", hidden),
                ao: try t(p + "attention.output.dense.weight", hidden * hidden), aob: try t(p + "attention.output.dense.bias", hidden),
                ln1w: try t(p + "attention.output.LayerNorm.weight", hidden), ln1b: try t(p + "attention.output.LayerNorm.bias", hidden),
                i: try t(p + "intermediate.dense.weight", intermediate * hidden), ib: try t(p + "intermediate.dense.bias", intermediate),
                o: try t(p + "output.dense.weight", hidden * intermediate), ob: try t(p + "output.dense.bias", hidden),
                ln2w: try t(p + "output.LayerNorm.weight", hidden), ln2b: try t(p + "output.LayerNorm.bias", hidden))
        }
    }

    /// The mean of the last hidden states over every token (the sequence is unpadded, so no mask is needed).
    func meanPooled(_ ids: [Int]) throws -> [Float] {
        let n = ids.count, h = hidden
        guard n > 0, n <= maxPositions else { throw MemoryError.invalid("embedding_input_too_long: split into model-aware chunks") }
        let vocab = wordEmbeddings.count / h
        var x = [Float](repeating: 0, count: n * h)
        for (row, id) in ids.enumerated() {
            guard id >= 0, id < vocab else { throw MemoryError.invalid("tokenizer: token id out of range") }
            for j in 0..<h {
                x[row * h + j] = wordEmbeddings[id * h + j] + positionEmbeddings[row * h + j] + typeEmbeddings[j]
            }
        }
        layerNorm(&x, n, lnw, lnb)
        let d = h / heads
        let scale = 1 / Float(d).squareRoot()
        for layer in layers {
            let q = linear(x, n, h, layer.q, layer.qb, h)
            let k = linear(x, n, h, layer.k, layer.kb, h)
            let v = linear(x, n, h, layer.v, layer.vb, h)
            var context = [Float](repeating: 0, count: n * h)
            var scores = [Float](repeating: 0, count: n)
            for head in 0..<heads {
                let base = head * d
                for i in 0..<n {
                    var maxScore = -Float.infinity
                    for j in 0..<n {
                        var s: Float = 0
                        for e in 0..<d { s += q[i * h + base + e] * k[j * h + base + e] }
                        scores[j] = s * scale
                        maxScore = max(maxScore, scores[j])
                    }
                    var sum: Float = 0
                    for j in 0..<n { scores[j] = expf(scores[j] - maxScore); sum += scores[j] }
                    for j in 0..<n {
                        let w = scores[j] / sum
                        for e in 0..<d { context[i * h + base + e] += w * v[j * h + base + e] }
                    }
                }
            }
            var attention = linear(context, n, h, layer.ao, layer.aob, h)
            for i in attention.indices { attention[i] += x[i] }
            layerNorm(&attention, n, layer.ln1w, layer.ln1b)
            var inner = linear(attention, n, h, layer.i, layer.ib, intermediate)
            for i in inner.indices { let z = inner[i]; inner[i] = 0.5 * z * (1 + erff(z / Float(2).squareRoot())) }
            var output = linear(inner, n, intermediate, layer.o, layer.ob, h)
            for i in output.indices { output[i] += attention[i] }
            layerNorm(&output, n, layer.ln2w, layer.ln2b)
            x = output
        }
        var pooled = [Float](repeating: 0, count: h)
        for row in 0..<n { for j in 0..<h { pooled[j] += x[row * h + j] } }
        return pooled.map { $0 / Float(n) }
    }

    /// `x[n, inDim] · W[outDim, inDim]ᵀ + b`.
    private func linear(_ x: [Float], _ n: Int, _ inDim: Int, _ w: [Float], _ b: [Float], _ outDim: Int) -> [Float] {
        var y = [Float](repeating: 0, count: n * outDim)
        for row in 0..<n { for j in 0..<outDim { y[row * outDim + j] = b[j] } }
        #if canImport(Accelerate)
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(n), Int32(outDim), Int32(inDim),
                    1, x, Int32(inDim), w, Int32(inDim), 1, &y, Int32(outDim))
        #else
        for row in 0..<n {
            for j in 0..<outDim {
                var s: Float = 0
                for e in 0..<inDim { s += x[row * inDim + e] * w[j * inDim + e] }
                y[row * outDim + j] += s
            }
        }
        #endif
        return y
    }

    private func layerNorm(_ x: inout [Float], _ n: Int, _ w: [Float], _ b: [Float]) {
        let h = hidden
        for row in 0..<n {
            var mean: Float = 0
            for j in 0..<h { mean += x[row * h + j] }
            mean /= Float(h)
            var variance: Float = 0
            for j in 0..<h { let d = x[row * h + j] - mean; variance += d * d }
            variance /= Float(h)
            let inv = 1 / (variance + eps).squareRoot()
            for j in 0..<h { x[row * h + j] = (x[row * h + j] - mean) * inv * w[j] + b[j] }
        }
    }
}

/// A safetensors file: an 8-byte little-endian header length, a JSON header, then raw little-endian tensor data.
struct SafeTensors {
    private let data: Data
    private let base: Int
    private let entries: [String: (dtype: String, start: Int, end: Int)]

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        guard data.count >= 8 else { throw MemoryError.invalid("embedding model: invalid safetensors") }
        let length = data.prefix(8).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        guard length < UInt64(data.count - 8),
              let header = try JSONSerialization.jsonObject(with: data.subdata(in: 8..<(8 + Int(length)))) as? [String: Any]
        else { throw MemoryError.invalid("embedding model: invalid safetensors header") }
        base = 8 + Int(length)
        var entries: [String: (String, Int, Int)] = [:]
        for (name, raw) in header where name != "__metadata__" {
            guard let e = raw as? [String: Any], let dtype = e["dtype"] as? String,
                  let offsets = e["data_offsets"] as? [Int], offsets.count == 2, offsets[0] <= offsets[1],
                  base + offsets[1] <= data.count else { throw MemoryError.invalid("embedding model: invalid tensor \(name)") }
            entries[name] = (dtype, offsets[0], offsets[1])
        }
        self.entries = entries
    }

    private func entry(_ name: String, _ alternatives: [String]) throws -> (dtype: String, start: Int, end: Int) {
        for candidate in [name] + alternatives { if let e = entries[candidate] { return e } }
        throw MemoryError.invalid("embedding model: missing tensor \(name)")
    }

    func count(_ name: String, alternatives: [String] = []) throws -> Int {
        let e = try entry(name, alternatives)
        return (e.end - e.start) / (e.dtype == "F32" ? 4 : 2)
    }

    func floats(_ name: String, alternatives: [String] = []) throws -> [Float] {
        let e = try entry(name, alternatives)
        let bytes = data[(base + e.start)..<(base + e.end)]
        switch e.dtype {
        case "F32":
            var out = [Float](repeating: 0, count: bytes.count / 4)
            _ = out.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
            return out.map { Float(bitPattern: UInt32(littleEndian: $0.bitPattern)) }
        case "F16", "BF16":
            var raw = [UInt16](repeating: 0, count: bytes.count / 2)
            _ = raw.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
            return raw.map {
                let bits = UInt16(littleEndian: $0)
                return e.dtype == "BF16" ? Float(bitPattern: UInt32(bits) << 16) : halfToFloat(bits)
            }
        default:
            throw MemoryError.invalid("embedding model: unsupported dtype \(e.dtype)")
        }
    }
}

/// IEEE 754 half to single precision, written out because `Float16` is unavailable on Intel macOS.
func halfToFloat(_ h: UInt16) -> Float {
    let sign = UInt32(h & 0x8000) << 16
    let exponent = UInt32(h >> 10) & 0x1F
    var mantissa = UInt32(h & 0x3FF)
    if exponent == 0 {
        if mantissa == 0 { return Float(bitPattern: sign) }
        var e: UInt32 = 127 - 15 + 1
        while mantissa & 0x400 == 0 { mantissa <<= 1; e -= 1 }
        return Float(bitPattern: sign | (e << 23) | ((mantissa & 0x3FF) << 13))
    }
    if exponent == 0x1F { return Float(bitPattern: sign | 0x7F80_0000 | (mantissa << 13)) }
    return Float(bitPattern: sign | ((exponent + 127 - 15) << 23) | (mantissa << 13))
}
