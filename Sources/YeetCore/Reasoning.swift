import Foundation
import GenericAI

/// Provider-aware reasoning normalization (ports Yeet `request-policy.ts` rules; see spec Ch01 §5.5).
/// `level`: low | medium | high | xhigh | max. Explicit `ChatRequest.reasoning/reasoningBudget` are never overridden.
public enum ReasoningPolicy {
    static let levels = ["low", "medium", "high", "xhigh", "max"]

    /// The choices offered for `model`, `auto` first, as Rust's `reasoning_levels_for_model`. A nil or empty model gets
    /// the standard set. Only the model families Rust marks extended get xhigh and max.
    public static func choices(for model: String?) -> [String] {
        let standard = ["auto", "low", "medium", "high"]
        let extended = ["auto", "low", "medium", "high", "xhigh", "max"]
        guard let model, !model.isEmpty else { return standard }
        let parts = model.split(separator: "/", maxSplits: 1).map(String.init)
        let provider = parts.count == 2 ? parts[0] : ""
        var routed = parts.count == 2 ? parts[1] : model
        if ["openrouter", "opencode", "opencode-go"].contains(provider), let slash = routed.firstIndex(of: "/") {
            routed = String(routed[routed.index(after: slash)...])
        }
        // Go's catalog lists each model's efforts, and the provider fits the chosen one to them.
        if ["exaone", ClaudeCode.providerID, OpenCodeGo.providerID].contains(provider) { return extended }
        if provider == GrokCLI.providerID { return GrokCLI.takesXHigh(routed) ? standard + ["xhigh"] : standard }
        if routed.lowercased().hasPrefix("gpt-") {
            let numeric = routed.dropFirst(4).prefix { $0.isNumber || $0 == "." }
            let pieces = numeric.split(separator: ".", omittingEmptySubsequences: false)
            let major = pieces.first.flatMap { Int($0) } ?? 0
            let minor = pieces.count > 1 ? (Int(pieces[1]) ?? 0) : 0
            if major > 5 || (major == 5 && minor >= 6) { return extended }
        }
        let lower = routed.lowercased()
        let extendedPrefixes = [
            "claude-fable-5", "claude-mythos-5", "claude-opus-5", "claude-sonnet-5",
            "claude-opus-4.7", "claude-opus-4-7", "claude-opus-4.8", "claude-opus-4-8",
        ]
        if extendedPrefixes.contains(where: { lower.hasPrefix($0) }) { return extended }
        return standard
    }

    public static func apply(_ req: inout ChatRequest, provider: String, model: String, level: String?) {
        guard req.reasoning == nil, req.reasoningBudget == nil else { return }
        let want = level.map { $0.lowercased() }.flatMap { levels.contains($0) ? $0 : nil }
        let routed = model.contains("/") ? String(model[model.index(after: model.firstIndex(of: "/")!)...]) : model
        let openCode = provider.hasPrefix("opencode")
        if ["openai", "codex-cli"].contains(provider) || (openCode && routed.range(of: #"^(gpt-|o\d)"#, options: .regularExpression) != nil) {
            req.reasoning = ReasoningEffort(openAIEffort(routed, want ?? "low"))
        } else if ["anthropic", "claude", "claude-api"].contains(provider) || (openCode && routed.hasPrefix("claude-")) {
            anthropic(&req, routed, want)
        } else if provider == "gemini" || routed.hasPrefix("gemini-") && openCode {
            gemini(&req, routed, want)
        } else if provider == "openrouter" {
            let vendor = model.split(separator: "/").first.map(String.init)
            let m = model.split(separator: "/", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
            let base = want ?? "low"
            req.reasoning = ReasoningEffort(vendor == "openai" ? openAIEffort(m, base) : base)
        } else if provider == GrokCLI.providerID {
            if let e = want.flatMap({ GrokCLI.effort(routed, $0) }) { req.reasoning = ReasoningEffort(e) }
        } else if let want {
            req.reasoning = ReasoningEffort(want)     // custom OpenAI-compatible: send only when asked
        }
    }

    static func gptVersion(_ m: String) -> (Int, Int)? {
        guard let r = m.range(of: #"^gpt-(\d+)(?:\.(\d+))?"#, options: .regularExpression) else { return nil }
        let p = m[r].dropFirst(4).split(separator: ".").compactMap { Int($0) }
        return (p.first ?? 0, p.count > 1 ? p[1] : 0)
    }

    static func openAIEffort(_ model: String, _ level: String) -> String {
        if level == "xhigh" || level == "max" {
            if let v = gptVersion(model), v.0 > 5 || (v.0 == 5 && v.1 >= 6) { return level }
            return "high"
        }
        return level
    }

    static func claude(_ m: String) -> (family: String, major: Int, minor: Int)? {
        guard let r = m.range(of: #"^claude-(fable|mythos|opus|sonnet|haiku)-(\d{1,2})(?:[.-](\d{1,2}))?(?!\d)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let parts = m[r].lowercased().split(whereSeparator: { $0 == "-" || $0 == "." }).dropFirst()
        let nums = parts.dropFirst().compactMap { Int($0) }
        return (String(parts.first ?? ""), nums.first ?? 0, nums.count > 1 ? nums[1] : 0)
    }

    static func anthropic(_ req: inout ChatRequest, _ model: String, _ want: String?) {
        // Forced tool use or a non-default temperature cannot be combined with thinking.
        var forced = false
        if case .required? = req.toolChoice { forced = true }
        if case .tool? = req.toolChoice { forced = true }
        if forced || (req.temperature != nil && req.temperature != 1) { return }
        let level = want ?? "high"
        if let v = claude(model), v.major >= 5 || (v.major == 4 && v.minor >= 6 && v.family != "haiku") {
            // xhigh and max exist for 5.x and for Opus 4.7 and later (Yeet's `reasoning_levels_for_model`); other 4.x
            // models get high.
            let extended = v.major >= 5 || (v.family == "opus" && v.minor >= 7)
            req.reasoning = ReasoningEffort((level == "xhigh" || level == "max") && !extended ? "high" : level)
        } else if model.range(of: #"^claude-(?:sonnet|opus|haiku)-4(?:[.-](?:1|5))?(?:-|$)|^claude-3[.-]7-sonnet"#, options: .regularExpression) != nil {
            let desired = level == "low" ? 1_024 : level == "medium" ? 8_192 : 24_576
            let budget = min(desired, (req.maxTokens ?? 32_000) / 2)
            if budget >= 1_024 { req.reasoningBudget = budget }
        }
    }

    static func gemini(_ req: inout ChatRequest, _ model: String, _ want: String?) {
        let level = want ?? "low"
        if model.range(of: #"^gemini-3(?:\.|-|$)"#, options: .regularExpression) != nil {
            var l = (level == "xhigh" || level == "max") ? "high" : level
            if model.hasPrefix("gemini-3-pro-preview") && l == "medium" { l = "high" }
            req.reasoning = ReasoningEffort(l)
        } else if model.range(of: #"^gemini-2\.5-(?:pro|flash|flash-lite)(?:-|$)"#, options: .regularExpression) != nil {
            req.reasoningBudget = level == "low" ? 1_024 : level == "medium" ? 8_192 : 24_576
        }
    }
}
