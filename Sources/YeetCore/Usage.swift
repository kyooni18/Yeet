import Foundation
import GenericAI

/// USD per one million tokens. `cacheRead`/`cacheWrite` default to `input`.
public struct Pricing: Sendable, Codable, Hashable {
    public var input: Double, output: Double
    public var cacheRead: Double?, cacheWrite: Double?
    public init(input: Double, output: Double, cacheRead: Double? = nil, cacheWrite: Double? = nil) {
        self.input = input; self.output = output; self.cacheRead = cacheRead; self.cacheWrite = cacheWrite
    }
    /// `usage.inputTokens` is inclusive of cached and cache-write tokens (Yeet spec Ch01 §8.7).
    public func cost(_ u: Usage) -> Double {
        let cached = min(u.inputTokens, u.cachedInputTokens)
        let write = min(max(0, u.inputTokens - cached), u.cacheWriteTokens)
        let ordinary = max(0, u.inputTokens - cached - write)
        return (Double(ordinary) * input + Double(cached) * (cacheRead ?? input) + Double(write) * (cacheWrite ?? input)
                + Double(u.outputTokens) * output) / 1_000_000
    }
}
