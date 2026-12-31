import Foundation

/// The SearXNG folder shipped with Yeet (built by `Scripts/searxng/bundle.py`): its engines run in a short-lived
/// process per search, with no server, port or API key.
public struct BundledSearXNG: WebSearchBackend {
    public let python: URL
    public let script: URL
    var timeout: TimeInterval = 30

    public init(python: URL, script: URL) { self.python = python; self.script = script }

    /// `$YEET_SEARXNG_DIR`, or `../share/yeet/searxng` beside the executable. Nil when no bundle is there.
    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment,
                              executable: URL? = Bundle.main.executableURL) -> BundledSearXNG? {
        let directory: URL
        if let path = environment["YEET_SEARXNG_DIR"], !path.isEmpty {
            directory = URL(fileURLWithPath: path)
        } else if let executable {
            directory = executable.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("share/yeet/searxng")
        } else {
            return nil
        }
        #if os(Windows)
        let python = directory.appendingPathComponent("python/python.exe")
        #else
        let python = directory.appendingPathComponent("python/bin/python3")
        #endif
        let script = directory.appendingPathComponent("yeet_search.py")
        guard FileManager.default.fileExists(atPath: python.path),
              FileManager.default.fileExists(atPath: script.path) else { return nil }
        return BundledSearXNG(python: python, script: script)
    }

    public func search(_ query: String, _ request: WebSearchRequest) async throws -> [WebHit] {
        var input: [String: Any] = ["query": query, "maxResults": request.maxResults]
        if let v = request.language { input["language"] = v }
        if let v = request.timeRange { input["timeRange"] = v }
        if let v = request.page { input["page"] = v }
        let body = try JSONSerialization.data(withJSONObject: input)

        let process = Process()
        process.executableURL = python
        // -I: ignore PYTHON* variables and keep the working directory off the import path.
        // -B: the installed folder is not written to. -X utf8: queries are not read in the Windows code page.
        process.arguments = ["-I", "-B", "-X", "utf8", script.path]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw WebError("SearXNG did not start: \(error.localizedDescription)") }

        let limit = timeout
        let output = await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Data, Never>) in
                DispatchQueue.global().async {
                    let watchdog = DispatchWorkItem { process.terminate() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: watchdog)
                    try? stdin.fileHandleForWriting.write(contentsOf: body)
                    try? stdin.fileHandleForWriting.close()
                    let data = stdout.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    watchdog.cancel()
                    done.resume(returning: data)
                }
            }
        } onCancel: {
            process.terminate()
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            throw WebError("SearXNG search failed: exit status \(process.terminationStatus)")
        }
        return try Self.parse(output, maxResults: request.maxResults)
    }

    /// No results with blocked engines is a failure to report, not an empty web.
    static func parse(_ data: Data, maxResults: Int) throws -> [WebHit] {
        let hits = try SearXNGSearch.parse(data, maxResults: maxResults)
        if hits.isEmpty, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           let unresponsive = object["unresponsive"] as? [String], !unresponsive.isEmpty {
            let reasons = unresponsive.map { $0.replacingOccurrences(of: "searx.exceptions.", with: "") }
            throw WebError("SearXNG engines did not answer: " + reasons.joined(separator: ", "))
        }
        return hits
    }
}
