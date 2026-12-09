import Foundation

/// Argon2id (RFC 9106, version 0x13) for the Remote access-key hash, in the PHC string form the Rust harness stores:
/// `$argon2id$v=19$m=19456,t=2,p=1$<salt>$<hash>`.
enum Argon2 {
    struct Parameters { var memory: Int; var passes: Int; var lanes: Int }
    static let defaults = Parameters(memory: 19456, passes: 2, lanes: 1)

    static func hash(_ password: String, salt: [UInt8], parameters: Parameters = defaults) -> String {
        let tag = derive(Array(password.utf8), salt: salt, parameters: parameters, length: 32)
        return "$argon2id$v=19$m=\(parameters.memory),t=\(parameters.passes),p=\(parameters.lanes)$\(phc(salt))$\(phc(tag))"
    }

    static func verify(_ password: String, phc string: String) -> Bool {
        let parts = string.split(separator: "$", omittingEmptySubsequences: true)
        guard parts.count == 5, parts[0] == "argon2id", parts[1] == "v=19" else { return false }
        var values: [String: Int] = [:]
        for pair in parts[2].split(separator: ",") {
            let kv = pair.split(separator: "=")
            if kv.count == 2 { values[String(kv[0])] = Int(kv[1]) }
        }
        guard let m = values["m"], let t = values["t"], let p = values["p"], p > 0, t > 0, m >= 8 * p,
              let salt = unphc(String(parts[3])), let expected = unphc(String(parts[4])) else { return false }
        // The PHC string comes from the auth document on disk, so its parameters are not trusted:
        // cap the work `derive` will do before allocating. `hash` only ever writes `defaults`
        // (m=19456, t=2, p=1, 32-byte tag), so these bounds accept every legitimate hash this
        // build produces, plus stronger ones a future build might write, while keeping a
        // tampered document from turning one login attempt into a huge allocation/CPU burn.
        guard m <= 1_048_576, t <= 64, p <= 64, expected.count >= 4, expected.count <= 128,
              salt.count >= 4, salt.count <= 1024 else { return false }
        let tag = derive(Array(password.utf8), salt: salt, parameters: Parameters(memory: m, passes: t, lanes: p),
                         length: expected.count)
        return zip(tag, expected).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0 && tag.count == expected.count
    }

    static func phc(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    static func unphc(_ text: String) -> [UInt8]? {
        let padded = text + String(repeating: "=", count: (4 - text.count % 4) % 4)
        return Data(base64Encoded: padded).map { Array($0) }
    }

    // MARK: Core

    static func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * $0)) & 0xff) } }

    static func derive(_ password: [UInt8], salt: [UInt8], parameters: Parameters, length: Int) -> [UInt8] {
        // Defence in depth for direct callers: the segment arithmetic below assumes at least
        // 4*p blocks and a positive output length. `verify` bounds these from untrusted input;
        // `hash` passes its own constants, so refusing an empty tag here changes nothing valid.
        precondition(parameters.memory >= 0 && parameters.passes > 0 && parameters.lanes > 0 && length > 0,
                     "Argon2 parameters must describe positive work and output")
        let p = parameters.lanes, t = parameters.passes
        var h0Input = le32(p) + le32(length) + le32(parameters.memory) + le32(t) + le32(0x13) + le32(2)
        h0Input += le32(password.count) + password + le32(salt.count) + salt + le32(0) + le32(0)
        let h0 = Blake2b.hash(h0Input, length: 64)
        let blocks = 4 * p * (parameters.memory / (4 * p))
        let laneLength = blocks / p, segment = laneLength / 4
        var memory = [UInt64](repeating: 0, count: blocks * 128)

        func load(_ bytes: [UInt8], into index: Int) {
            for w in 0..<128 {
                var v: UInt64 = 0
                for b in 0..<8 { v |= UInt64(bytes[w * 8 + b]) << (8 * b) }
                memory[index * 128 + w] = v
            }
        }
        for lane in 0..<p {
            load(hashPrime(h0 + le32(0) + le32(lane), 1024), into: lane * laneLength)
            load(hashPrime(h0 + le32(1) + le32(lane), 1024), into: lane * laneLength + 1)
        }

        var address = [UInt64](repeating: 0, count: 128)
        var input = [UInt64](repeating: 0, count: 128)
        let zero = [UInt64](repeating: 0, count: 128)
        for pass in 0..<t {
            for slice in 0..<4 {
                for lane in 0..<p {
                    let independent = pass == 0 && slice < 2
                    if independent {
                        input = zero
                        input[0] = UInt64(pass); input[1] = UInt64(lane); input[2] = UInt64(slice)
                        input[3] = UInt64(blocks); input[4] = UInt64(t); input[5] = 2
                    }
                    func nextAddresses() {
                        input[6] &+= 1
                        address = compress(zero, input)
                        address = compress(zero, address)
                    }
                    var start = 0
                    if pass == 0 && slice == 0 {
                        start = 2
                        if independent { nextAddresses() }
                    }
                    var current = lane * laneLength + slice * segment + start
                    var previous = current % laneLength == 0 ? current + laneLength - 1 : current - 1
                    for index in start..<segment {
                        if current % laneLength == 1 { previous = current - 1 }
                        let random: UInt64
                        if independent {
                            if index % 128 == 0 { nextAddresses() }
                            random = address[index % 128]
                        } else {
                            random = memory[previous * 128]
                        }
                        let refLane = pass == 0 && slice == 0 ? lane : Int((random >> 32) % UInt64(p))
                        let sameLane = refLane == lane
                        var area: Int
                        if pass == 0 {
                            area = sameLane ? slice * segment + index - 1 : slice * segment + (index == 0 ? -1 : 0)
                        } else {
                            area = sameLane ? laneLength - segment + index - 1 : laneLength - segment + (index == 0 ? -1 : 0)
                        }
                        let j1 = random & 0xffff_ffff
                        let x = (j1 &* j1) >> 32
                        let y = (UInt64(area) &* x) >> 32
                        let relative = area - 1 - Int(y)
                        let startPosition = pass == 0 ? 0 : (slice == 3 ? 0 : (slice + 1) * segment)
                        let refIndex = refLane * laneLength + (startPosition + relative) % laneLength
                        let prevBlock = Array(memory[previous * 128..<previous * 128 + 128])
                        let refBlock = Array(memory[refIndex * 128..<refIndex * 128 + 128])
                        var next = compress(prevBlock, refBlock)
                        if pass > 0 { for w in 0..<128 { next[w] ^= memory[current * 128 + w] } }
                        memory.replaceSubrange(current * 128..<current * 128 + 128, with: next)
                        current += 1
                        previous += 1
                    }
                }
            }
        }
        var final = Array(memory[(laneLength - 1) * 128..<laneLength * 128])
        for lane in 1..<max(p, 1) {
            let last = lane * laneLength + laneLength - 1
            for w in 0..<128 { final[w] ^= memory[last * 128 + w] }
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(1024)
        for word in final { for b in 0..<8 { bytes.append(UInt8((word >> (8 * b)) & 0xff)) } }
        return hashPrime(bytes, length)
    }

    /// H′: the variable-length hash.
    static func hashPrime(_ input: [UInt8], _ length: Int) -> [UInt8] {
        // Callers pass 32 (hash) or a PHC-bounded expected length (verify). Refuse non-positive
        // output instead of deriving a negative suffix length into Blake2b.
        precondition(length > 0, "Argon2 variable-length hash needs a positive output length")
        if length <= 64 { return Blake2b.hash(le32(length) + input, length: length) }
        let r = (length + 31) / 32 - 2
        var v = Blake2b.hash(le32(length) + input, length: 64)
        var out = Array(v.prefix(32))
        for _ in 1..<r {
            v = Blake2b.hash(v, length: 64)
            out += v.prefix(32)
        }
        out += Blake2b.hash(v, length: length - 32 * r)
        return out
    }

    /// G: `P(X ⊕ Y) ⊕ X ⊕ Y`.
    static func compress(_ x: [UInt64], _ y: [UInt64]) -> [UInt64] {
        var r = [UInt64](repeating: 0, count: 128)
        for i in 0..<128 { r[i] = x[i] ^ y[i] }
        var q = r
        q.withUnsafeMutableBufferPointer { v in
            for row in 0..<8 {
                let b = row * 16
                permute(v, b, b + 1, b + 2, b + 3, b + 4, b + 5, b + 6, b + 7, b + 8, b + 9, b + 10, b + 11, b + 12, b + 13, b + 14, b + 15)
            }
            for col in 0..<8 {
                let b = col * 2
                permute(v, b, b + 1, b + 16, b + 17, b + 32, b + 33, b + 48, b + 49, b + 64, b + 65, b + 80, b + 81, b + 96, b + 97,
                        b + 112, b + 113)
            }
        }
        for i in 0..<128 { q[i] ^= r[i] }
        return q
    }

    @inline(__always)
    static func permute(_ v: UnsafeMutableBufferPointer<UInt64>, _ i0: Int, _ i1: Int, _ i2: Int, _ i3: Int, _ i4: Int, _ i5: Int,
                        _ i6: Int, _ i7: Int, _ i8: Int, _ i9: Int, _ i10: Int, _ i11: Int, _ i12: Int, _ i13: Int, _ i14: Int,
                        _ i15: Int) {
        gb(v, i0, i4, i8, i12); gb(v, i1, i5, i9, i13); gb(v, i2, i6, i10, i14); gb(v, i3, i7, i11, i15)
        gb(v, i0, i5, i10, i15); gb(v, i1, i6, i11, i12); gb(v, i2, i7, i8, i13); gb(v, i3, i4, i9, i14)
    }

    @inline(__always)
    static func gb(_ v: UnsafeMutableBufferPointer<UInt64>, _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
        func f(_ x: UInt64, _ y: UInt64) -> UInt64 { x &+ y &+ 2 &* (x & 0xffff_ffff) &* (y & 0xffff_ffff) }
        func rotr(_ x: UInt64, _ n: UInt64) -> UInt64 { (x >> n) | (x << (64 - n)) }
        v[a] = f(v[a], v[b]); v[d] = rotr(v[d] ^ v[a], 32)
        v[c] = f(v[c], v[d]); v[b] = rotr(v[b] ^ v[c], 24)
        v[a] = f(v[a], v[b]); v[d] = rotr(v[d] ^ v[a], 16)
        v[c] = f(v[c], v[d]); v[b] = rotr(v[b] ^ v[c], 63)
    }
}

/// BLAKE2b (RFC 7693), unkeyed, any output length up to 64 bytes.
enum Blake2b {
    static let iv: [UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
    ]
    static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15], [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4], [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13], [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11], [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5], [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
    ]

    static func hash(_ input: [UInt8], length: Int) -> [UInt8] {
        var h = iv
        h[0] ^= 0x0101_0000 ^ UInt64(length)
        var offset = 0
        var counter: UInt64 = 0
        repeat {
            let remaining = input.count - offset
            let last = remaining <= 128
            let take = min(remaining, 128)
            var block = [UInt8](repeating: 0, count: 128)
            if take > 0 { block.replaceSubrange(0..<take, with: input[offset..<offset + take]) }
            counter += UInt64(take)
            compress(&h, block, counter, last)
            offset += take
            if last { break }
        } while true
        var out: [UInt8] = []
        for word in h { for b in 0..<8 { out.append(UInt8((word >> (8 * b)) & 0xff)) } }
        return Array(out.prefix(length))
    }

    static func compress(_ h: inout [UInt64], _ block: [UInt8], _ counter: UInt64, _ last: Bool) {
        var m = [UInt64](repeating: 0, count: 16)
        for i in 0..<16 { for b in 0..<8 { m[i] |= UInt64(block[i * 8 + b]) << (8 * b) } }
        var v = h + iv
        v[12] ^= counter
        if last { v[14] = ~v[14] }
        func rotr(_ x: UInt64, _ n: UInt64) -> UInt64 { (x >> n) | (x << (64 - n)) }
        func g(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
            v[a] = v[a] &+ v[b] &+ x; v[d] = rotr(v[d] ^ v[a], 32)
            v[c] = v[c] &+ v[d]; v[b] = rotr(v[b] ^ v[c], 24)
            v[a] = v[a] &+ v[b] &+ y; v[d] = rotr(v[d] ^ v[a], 16)
            v[c] = v[c] &+ v[d]; v[b] = rotr(v[b] ^ v[c], 63)
        }
        for round in 0..<12 {
            let s = sigma[round % 10]
            g(0, 4, 8, 12, m[s[0]], m[s[1]]); g(1, 5, 9, 13, m[s[2]], m[s[3]])
            g(2, 6, 10, 14, m[s[4]], m[s[5]]); g(3, 7, 11, 15, m[s[6]], m[s[7]])
            g(0, 5, 10, 15, m[s[8]], m[s[9]]); g(1, 6, 11, 12, m[s[10]], m[s[11]])
            g(2, 7, 8, 13, m[s[12]], m[s[13]]); g(3, 4, 9, 14, m[s[14]], m[s[15]])
        }
        for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
    }
}
