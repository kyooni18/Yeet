import Foundation
import Testing
@testable import YeetCore

@Suite struct WebToolsTests {
    @Test func backendsNormalizeResults() throws {
        let exa = """
        Title: Swift 6 release notes
        URL: https://www.swift.org/blog/swift-6/
        Published Date: 2024-09-17
        Highlights:
        Swift 6 adds <b>strict</b> concurrency checking.
        ---
        Title: Not a web page
        URL: ftp://example.com/x
        """
        let hits = ExaSearch.parse(text: exa, maxResults: 5)
        #expect(hits.map(\.url) == ["https://www.swift.org/blog/swift-6/"])
        #expect(hits.first?.snippet == "Swift 6 adds strict concurrency checking.")
        #expect(hits.first?.publishedAt == "2024-09-17")

        let searx = #"{"results":[{"title":"Swift.org","url":"https://swift.org/","content":"The <em>Swift</em> language"},{"title":"skip","url":"javascript:alert(1)"}]}"#
        let parsed = try SearXNGSearch.parse(Data(searx.utf8), maxResults: 5)
        #expect(parsed.map(\.url) == ["https://swift.org/"])
        #expect(parsed.first?.snippet == "The Swift language")
    }

    @Test func exaRateLimitIsReported() {
        let result: [String: Any] = ["_meta": ["ai.exa/rateLimited": true],
                                     "content": [["type": "text", "text": "You've hit Exa's free MCP rate limit."]]]
        #expect { try ExaSearch.text(of: result) } throws: { "\($0)".contains("EXA_API_KEY") }
    }

    @Test func blockedEnginesAreAFailureNotAnEmptyWeb() throws {
        let blocked = #"{"results":[],"unresponsive":["brave: searx.exceptions.SearxEngineCaptchaException"]}"#
        #expect { try BundledSearXNG.parse(Data(blocked.utf8), maxResults: 5) } throws: { "\($0)".contains("brave") }
        #expect(try BundledSearXNG.parse(Data(#"{"results":[],"unresponsive":[]}"#.utf8), maxResults: 5).isEmpty)
    }

    @Test func webReadPolicyRefusesNonPublicHosts() {
        for bad in ["file:///etc/passwd", "http://localhost:8080/", "http://127.0.0.1/", "http://10.1.2.3/",
                    "http://192.168.0.1/", "http://169.254.169.254/latest", "http://[::1]/",
                    "http://user:pw@example.com/", "http://2130706433/", "http://0x7f.0.0.1/"] {
            #expect(throws: WebError.self) { _ = try WebURLPolicy.check(bad) }
        }
        #expect((try? WebURLPolicy.check("https://www.swift.org/blog/")) != nil)
        // A trailing-dot name bypasses the name check; the DNS check must still refuse it (localhost resolves to 127.0.0.1).
        #expect(throws: WebError.self) { try WebURLPolicy.checkResolved(URL(string: "http://localhost./")!) }
    }
}
