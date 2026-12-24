import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import YeetCore

/// Plan-usage windows reported by a provider's own server, as `providerUsage` in the old TypeScript runtime
/// (`RuntimeSource/src/auth.ts`, `provider-usage.ts`). Codex (ChatGPT sign-in), Claude (subscription OAuth) and Mistral
/// (Vibe billing) have adapters; other providers report that none is available.
public struct ProviderUsage: Sendable {
    public struct Window: Sendable {
        public var id: String, label: String, usedPercent: Int, resetsAt: String?
        public var remainingPercent: Int { max(0, 100 - usedPercent) }
    }

    public var provider: String
    public var source: String
    public var plan: String?
    public var windows: [Window] = []
    public var message: String?

    static func unavailable(_ provider: String, _ source: String, _ message: String, plan: String? = nil) -> ProviderUsage {
        ProviderUsage(provider: provider, source: source, plan: plan, message: message)
    }

    public static func fetch(_ raw: String, configDirectory: URL, session: URLSession = .shared) async -> ProviderUsage {
        let provider = raw.trimmingCharacters(in: .whitespaces).lowercased()
        do {
            switch provider {
            case "openai", "codex-cli": return try await codex(provider, configDirectory, session)
            case "claude": return try await claude(session)
            case "mistral": return try await mistral(configDirectory, session)
            case "gemini-web": return try await geminiWeb(configDirectory, session)
            case "exaone": return exaone(configDirectory)
            default: return unavailable(raw, "none", "No plan-usage adapter is available for this provider.")
            }
        } catch {
            let source = ["openai": "codex-usage-api", "codex-cli": "codex-usage-api", "claude": "anthropic-oauth-api",
                          "gemini-web": "gemini-code-assist-api"][provider] ?? provider
            return unavailable(raw, source, String(describing: error))
        }
    }

    // MARK: Adapters

    private static func codex(_ provider: String, _ dir: URL, _ session: URLSession) async throws -> ProviderUsage {
        let source = "codex-usage-api"
        guard let credential = try await CodexLogin.validCredential(directory: dir, session: session) else {
            return unavailable(provider, source,
                               "Codex plan usage requires Yeet's Codex CLI sign-in; API-key billing has no fixed remaining plan percentage.")
        }
        let env = ProcessInfo.processInfo.environment["YEET_CODEX_USAGE_URL"]?.trimmingCharacters(in: .whitespaces)
        let url = URL(string: env.flatMap { $0.isEmpty ? nil : $0 } ?? "https://chatgpt.com/backend-api/wham/usage")!
        let (status, payload, _) = try await get(url, session, [
            "authorization": "Bearer \(credential.accessToken)", "chatgpt-account-id": credential.accountId,
            "accept": "application/json", "user-agent": "yeet/\(CLICommands.version)",
        ])
        guard (200..<300).contains(status) else {
            return unavailable(provider, source, "Codex server usage API returned HTTP \(status).")
        }
        let rateLimit = object(payload["rate_limit"] ?? payload["rateLimit"] ?? payload["rate_limits"])
        var windows: [Window] = []
        func appendWindow(_ id: String, _ raw: Any?, _ fallback: String) {
            let value = object(raw)
            guard let used = percent(value["used_percent"] ?? value["usedPercent"]) else { return }
            let duration = durationLabel(value["limit_window_seconds"] ?? value["window_seconds"], fallback)
            let label = fallback == "primary" || fallback == "secondary" ? duration
                : duration == fallback ? fallback : "\(fallback) \(duration)"
            let reset = resetISO(value["reset_at"] ?? value["resets_at"])
                ?? numeric(value["reset_after_seconds"]).map { iso(Date().addingTimeInterval($0)) }
            windows.append(Window(id: id, label: label, usedPercent: used, resetsAt: reset))
        }
        func appendRateLimit(_ id: String, _ raw: Any?, _ label: String) {
            let value = object(raw)
            appendWindow("\(id):primary", value["primary_window"] ?? value["primary"], label == "codex" ? "primary" : label)
            appendWindow("\(id):secondary", value["secondary_window"] ?? value["secondary"], label == "codex" ? "secondary" : label)
        }
        appendRateLimit("codex", rateLimit, "codex")
        if let additional = (payload["additional_rate_limits"] ?? payload["additionalRateLimits"]) as? [Any] {
            for (index, raw) in additional.enumerated() {
                let item = object(raw)
                let id = (item["metered_feature"] as? String) ?? (item["limit_id"] as? String) ?? "additional-\(index + 1)"
                let name = (item["limit_name"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } ?? id
                appendRateLimit(id, item["rate_limit"] ?? item["rateLimit"], name)
            }
        }
        windows.sort { ($0.remainingPercent, $0.label) < ($1.remainingPercent, $1.label) }
        return ProviderUsage(provider: provider, source: source,
                             plan: (payload["plan_type"] as? String) ?? (payload["planType"] as? String), windows: windows,
                             message: windows.isEmpty ? "Codex server usage API did not report active rate-limit windows." : nil)
    }

    private static func claude(_ session: URLSession) async throws -> ProviderUsage {
        let source = "anthropic-oauth-api"
        guard let token = claudeOAuthToken() else {
            return unavailable("claude", source,
                               "Claude subscription usage requires Claude OAuth authentication (CLAUDE_CODE_OAUTH_TOKEN or a Claude subscription login). API keys do not expose subscription headroom.")
        }
        let (status, payload, headers) = try await get(URL(string: "https://api.anthropic.com/api/oauth/usage")!, session, [
            "authorization": "Bearer \(token)", "anthropic-beta": "oauth-2025-04-20",
            "accept": "application/json", "user-agent": "yeet/\(CLICommands.version)",
        ])
        guard (200..<300).contains(status) else {
            let retry = headers?.value(forHTTPHeaderField: "retry-after").map { " Retry after \($0)s." } ?? ""
            return unavailable("claude", source, "Anthropic usage API returned HTTP \(status).\(retry)")
        }
        var windows: [Window] = []
        for (id, label) in [("seven_day", "Week"), ("five_hour", "5h")] {
            let value = object(payload[id])
            guard let used = percent(value["utilization"] ?? value["used_percentage"] ?? value["usedPercent"] ?? value["percent"],
                                     fraction: true) else { continue }
            windows.append(Window(id: id, label: label, usedPercent: used, resetsAt: resetISO(value["resets_at"] ?? value["resetsAt"])))
        }
        return ProviderUsage(provider: "claude", source: source, plan: payload["subscription_type"] as? String, windows: windows,
                             message: windows.isEmpty ? "Anthropic usage API returned no weekly or 5h subscription limits." : nil)
    }

    private static func mistral(_ dir: URL, _ session: URLSession) async throws -> ProviderUsage {
        let source = "mistral-billing-api"
        guard let key = apiKey("mistral", dir, env: "MISTRAL_API_KEY") else {
            return unavailable("mistral", source, "Sign in to Mistral Vibe to view plan usage.")
        }
        func billing(_ path: String) async -> [String: Any]? {
            guard let (status, payload, _) = try? await get(URL(string: "https://api.mistral.ai/v1/billing/\(path)")!, session,
                                                           ["authorization": "Bearer \(key)"], timeout: 3),
                  (200..<300).contains(status) else { return nil }
            return payload
        }
        let subscription = await billing("subscription"), budget = await billing("budget")
        let plan = subscription?["plan_name"] as? String
        let vibe = object(budget?["vibe_budget"])
        guard let used = percent(vibe["usage_percentage"]) else {
            return unavailable("mistral", source,
                               "Vibe usage is unavailable for this key or account; organization usage permission may be required.", plan: plan)
        }
        let payg = (vibe["payg_enabled"] ?? subscription?["vibe_payg_enabled"]) as? Bool
        return ProviderUsage(provider: "mistral", source: source, plan: plan,
                             windows: [Window(id: "vibe_monthly", label: "Vibe monthly", usedPercent: used, resetsAt: resetISO(vibe["reset_at"]))],
                             message: payg == true ? "Pay-as-you-go is enabled; usage beyond the allowance is billed." : nil)
    }

    private static func geminiWeb(_ dir: URL, _ session: URLSession) async throws -> ProviderUsage {
        let source = "gemini-code-assist-api"
        guard let credential = try await GeminiOAuth.validCredential(directory: dir, session: session) else {
            return unavailable("gemini-web", source,
                               "Gemini plan usage requires Google browser sign-in; API-key quota is not a single subscription headroom percentage.")
        }
        var request = URLRequest(url: URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota")!, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "authorization")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: credential.projectId.map { ["project": $0] } ?? [:])
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            return unavailable("gemini-web", source, "Gemini quota endpoint returned HTTP \(status).")
        }
        return geminiQuota(object(try? JSONSerialization.jsonObject(with: data)))
    }

    /// Windows from a `retrieveUserQuota` payload: one per model bucket, from its remaining fraction.
    static func geminiQuota(_ payload: [String: Any]) -> ProviderUsage {
        var windows: [Window] = []
        for (index, raw) in ((payload["buckets"] as? [Any]) ?? []).enumerated() {
            let bucket = object(raw)
            guard let remaining = percent(bucket["remainingFraction"] ?? bucket["remaining_fraction"], fraction: true) else { continue }
            let model = (bucket["modelId"] as? String) ?? (bucket["model_id"] as? String) ?? "bucket-\(index + 1)"
            let label = model.hasPrefix("models/") ? String(model.dropFirst(7)) : model
            windows.append(Window(id: model, label: label, usedPercent: max(0, 100 - remaining),
                                  resetsAt: resetISO(bucket["resetTime"] ?? bucket["reset_time"])))
        }
        windows.sort { ($0.remainingPercent, $0.label) < ($1.remainingPercent, $1.label) }
        return ProviderUsage(provider: "gemini-web", source: "gemini-code-assist-api", plan: nil, windows: windows,
                             message: windows.isEmpty ? "Gemini did not report quota buckets for this account." : nil)
    }

    /// EXAONE has no usage endpoint: its limits come from response headers seen by this process (see `ExaoneRateLimits`).
    static func exaone(_ dir: URL, snapshot: ExaoneRateLimits.Snapshot? = ExaoneRateLimits.latest) -> ProviderUsage {
        let source = "exaone-rate-limit-headers"
        guard apiKey("exaone", dir, env: "EXAONE_API_KEY") != nil else {
            return unavailable("exaone", source, "Add an EXAONE API key to view rate limits.")
        }
        guard let snapshot else {
            return unavailable("exaone", source, "EXAONE reports rate limits on API responses; they appear after the first request.")
        }
        let labels = ["second": "Per second", "minute": "Per minute", "day": "Daily"]
        func n(_ d: Double) -> String { d == d.rounded() ? String(Int(d)) : String(d) }
        let windows = snapshot.windows.map { w in
            Window(id: "exaone_\(w.window)", label: "\(labels[w.window] ?? w.window) (\(n(w.remaining))/\(n(w.limit)) requests left)",
                   usedPercent: Int(max(0, min(100, ((w.limit - w.remaining) / w.limit * 100).rounded(.toNearestOrAwayFromZero)))),
                   resetsAt: nil)
        }
        return ProviderUsage(provider: "exaone", source: source, plan: nil, windows: windows)
    }

    // MARK: Credentials

    /// The Claude subscription OAuth token: the environment first, then Claude Code's credential file, then (macOS) its
    /// Keychain item. Usage is only read from Anthropic's server, never from Claude Code state.
    static func claudeOAuthToken() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let token = env["CLAUDE_CODE_OAUTH_TOKEN"]?.trimmingCharacters(in: .whitespaces), !token.isEmpty { return token }
        let path = env["CLAUDE_CREDENTIALS_PATH"].flatMap { $0.isEmpty ? nil : $0 }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/.credentials.json").path
        if let data = FileManager.default.contents(atPath: path), let token = claudeToken(data) { return token }
        #if os(macOS)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        task.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        if (try? task.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            if task.terminationStatus == 0, let token = claudeToken(data) { return token }
        }
        #endif
        return nil
    }

    private static func claudeToken(_ data: Data) -> String? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let oauth = object(payload["claudeAiOauth"])
        let token = ((oauth["accessToken"] as? String) ?? (payload["accessToken"] as? String) ?? "")
            .trimmingCharacters(in: .whitespaces)
        guard !token.isEmpty else { return nil }
        // A token expiring within a minute is not used.
        if let expiry = numeric(oauth["expiresAt"] ?? payload["expiresAt"]), expiry <= (Date().timeIntervalSince1970 + 60) * 1000 {
            return nil
        }
        return token
    }

    private static func apiKey(_ provider: String, _ dir: URL, env key: String) -> String? {
        if let data = try? Data(contentsOf: dir.appendingPathComponent("credentials.json")),
           let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let record = (o["providers"] as? [String: Any])?[provider] as? [String: Any],
           record["type"] as? String == "api-key", let value = record["value"] as? String, !value.isEmpty {
            return value
        }
        return ProcessInfo.processInfo.environment[key].flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: Parsing

    private static func get(_ url: URL, _ session: URLSession, _ headers: [String: String],
                            timeout: TimeInterval = 4) async throws -> (Int, [String: Any], HTTPURLResponse?) {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        return (http?.statusCode ?? 0, object(try? JSONSerialization.jsonObject(with: data)), http)
    }

    static func object(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }

    static func numeric(_ value: Any?) -> Double? {
        if let n = value as? NSNumber, !(value is Bool) { return n.doubleValue.isFinite ? n.doubleValue : nil }
        if let s = value as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty, let d = Double(s), d.isFinite { return d }
        return nil
    }

    /// A 0–100 percentage, rounded and clamped. With `fraction`, a value in 0…1 is scaled to a percentage first.
    static func percent(_ value: Any?, fraction: Bool = false) -> Int? {
        guard let parsed = numeric(value) else { return nil }
        let scaled = fraction && parsed >= 0 && parsed <= 1 ? parsed * 100 : parsed
        return Int(max(0, min(100, scaled.rounded(.toNearestOrAwayFromZero))))
    }

    static func resetISO(_ value: Any?) -> String? {
        if let s = value as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty, Double(s) == nil {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) ?? ISO8601DateFormatter().date(from: s) { return iso(d) }
            return nil
        }
        guard let n = numeric(value), n > 0 else { return nil }
        return iso(Date(timeIntervalSince1970: n > 10_000_000_000 ? n / 1000 : n))
    }

    static func durationLabel(_ seconds: Any?, _ fallback: String) -> String {
        guard let s = numeric(seconds), s > 0 else { return fallback }
        for (unit, suffix) in [(604_800.0, "w"), (86_400.0, "d"), (3_600.0, "h")] where s.truncatingRemainder(dividingBy: unit) == 0 {
            return "\(Int(s / unit))\(suffix)"
        }
        return fallback
    }

    /// JavaScript's `Date.toISOString()`: UTC with milliseconds.
    static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }
}
