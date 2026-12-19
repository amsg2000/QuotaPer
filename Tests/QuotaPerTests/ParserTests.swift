import XCTest
@testable import QuotaPer

final class ParserTests: XCTestCase {
    private let iso = ISO8601DateFormatter()
    private func date(_ s: String) -> Date { iso.date(from: s)! }

    // MARK: - Claude

    private let claudeNow = ISO8601DateFormatter().date(from: "2026-12-18T12:00:00Z")!

    func testClaudeUsageText() {
        let text = """
        Current session: 36% used · 1h 50m of 5h · resets Dec 18 at 4:10pm (UTC)
        Current week (all models): 87% used · day 6 of 7 · resets Dec 20 at 7am (UTC)
        """
        let ws = parseClaudeUsageText(text, now: claudeNow)
        XCTAssertEqual(ws.count, 2)
        XCTAssertEqual(ws[0].label, "5-hour limit")
        XCTAssertEqual(ws[0].pct, 36)
        XCTAssertEqual(ws[0].reset, date("2026-12-18T16:10:00Z"))
        XCTAssertEqual(ws[1].label, "Weekly · all models")
        XCTAssertEqual(ws[1].pct, 87)
        XCTAssertEqual(ws[1].reset, date("2026-12-20T07:00:00Z"))
    }

    func testClaudeNoCurrentLines() {
        XCTAssertTrue(parseClaudeUsageText("Usage is unavailable right now.\nTry again later.", now: claudeNow).isEmpty)
        XCTAssertTrue(parseClaudeUsageText("", now: claudeNow).isEmpty)
    }

    func testClaudeUnknownScopeIsSkipped() {
        let text = "Current extra: 10% used · resets Dec 20 at 7am (UTC)"
        XCTAssertTrue(parseClaudeUsageText(text, now: claudeNow).isEmpty)
    }

    /// Records the current behaviour for a per-model weekly line.
    func testClaudeWeekOpusLabel() {
        let text = "Current week (Opus): 12% used · day 6 of 7 · resets Dec 20 at 7am (UTC)"
        let ws = parseClaudeUsageText(text, now: claudeNow)
        XCTAssertEqual(ws.count, 1)
        XCTAssertEqual(ws[0].label, "Weekly · Opus")
        XCTAssertEqual(ws[0].pct, 12)
        XCTAssertEqual(ws[0].reset, date("2026-12-20T07:00:00Z"))
    }

    // MARK: - Codex

    func testCodexRateLimits() throws {
        let text = """
        {"jsonrpc":"2.0","id":1,"result":{"userAgent":"codex"}}
        {"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"limitId":"codex","limitName":null,"primary":{"usedPercent":0,"windowDurationMins":300,"resetsAt":1797620007},"secondary":{"usedPercent":97,"windowDurationMins":10080,"resetsAt":1797772426}},"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"primary":{"usedPercent":0,"windowDurationMins":300,"resetsAt":1797620007},"secondary":{"usedPercent":97,"windowDurationMins":10080,"resetsAt":1797772426}}}}}
        """
        let ws = try parseCodexRateLimits(text)
        XCTAssertEqual(ws.count, 2)
        XCTAssertEqual(ws[0].label, "5-hour limit")
        XCTAssertEqual(ws[0].pct, 0)
        XCTAssertEqual(ws[0].reset, Date(timeIntervalSince1970: 1797620007))
        XCTAssertNil(ws[0].group)
        XCTAssertEqual(ws[1].label, "Weekly · all models")
        XCTAssertEqual(ws[1].pct, 97)
        XCTAssertEqual(ws[1].reset, Date(timeIntervalSince1970: 1797772426))
        XCTAssertNil(ws[1].group)
    }

    func testCodexNoId2Line() throws {
        XCTAssertTrue(try parseCodexRateLimits(#"{"jsonrpc":"2.0","id":1,"result":{}}"#).isEmpty)
        XCTAssertTrue(try parseCodexRateLimits("").isEmpty)
    }

    func testCodexNonJSON() throws {
        XCTAssertTrue(try parseCodexRateLimits(#"error: "id":2 not json"#).isEmpty)
    }

    /// A line that only mentions "id":2 (here nested in params) is not the id 2 response.
    func testCodexNestedId2IsIgnored() throws {
        let text = """
        {"jsonrpc":"2.0","method":"note","params":{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":50,"windowDurationMins":300}}}}}
        {"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"primary":{"usedPercent":7,"windowDurationMins":300}}}}
        """
        let ws = try parseCodexRateLimits(text)
        XCTAssertEqual(ws.map(\.pct), [7])
    }

    // MARK: - Antigravity (agy)

    func testAgyUsageGroupsAndOrder() throws {
        let text = """
        {"status":"SUCCESS","command":{"data":{"groups":[
          {"name":"Claude and GPT models","description":"Models within this group: Claude Sonnet, GPT-OSS.",
           "buckets":[
             {"window":"weekly","remaining_fraction":0.875,"reset_time":"2026-12-20T07:00:00Z"},
             {"window":"5h","remaining_fraction":0.875,"reset_time":"2026-12-18T16:10:00Z"}]},
          {"name":"Gemini models","description":"Models within this group: Gemini Pro.",
           "buckets":[
             {"window":"weekly","remaining_fraction":0.5,"reset_time":"2026-12-20T07:00:00Z"},
             {"window":"5h","remaining_fraction":0.25,"reset_time":"2026-12-18T16:10:00Z"}]}
        ]}}}
        """
        let ws = try XCTUnwrap(parseAgyUsage(text))
        XCTAssertEqual(ws.map { $0.group }, ["Gemini", "Gemini", "Claude and GPT", "Claude and GPT"])
        XCTAssertEqual(ws.map { $0.label }, ["5-hour", "Weekly", "5-hour", "Weekly"])
        XCTAssertEqual(ws.map { $0.pct }, [75, 50, 12.5, 12.5])
        XCTAssertEqual(ws[0].reset, date("2026-12-18T16:10:00Z"))
        XCTAssertEqual(ws[1].reset, date("2026-12-20T07:00:00Z"))
        XCTAssertEqual(ws[0].note, "Gemini Pro")
        XCTAssertEqual(ws[2].note, "Claude Sonnet, GPT-OSS")
    }

    func testAgyStatusNotSuccess() {
        let text = #"{"status":"ERROR","command":{"data":{"groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_fraction":0.5}]}]}}}"#
        XCTAssertNil(parseAgyUsage(text))
    }

    func testAgyDisabledBucketSkipped() throws {
        let text = #"{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_fraction":0.5,"disabled":true},{"window":"weekly","remaining_fraction":0.5}]}]}}}"#
        let ws = try XCTUnwrap(parseAgyUsage(text))
        XCTAssertEqual(ws.map { $0.label }, ["Weekly"])
    }

    func testAgyOnlyDisabledBucketsIsNil() {
        let text = #"{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_fraction":0.5,"disabled":true}]}]}}}"#
        XCTAssertNil(parseAgyUsage(text))
    }

    func testAgyNonJSON() {
        XCTAssertNil(parseAgyUsage("not json"))
    }

    // MARK: - Claude CLI envelope (is_error / non-JSON) — fetchClaude is not testable offline,
    // so these pin the pieces it relies on.

    func testClaudeIsErrorEnvelopeYieldsNoWindows() {
        // An is_error envelope's "result" is an error message, which must not parse into windows.
        let result = "You've hit your limit · resets 3pm"
        XCTAssertTrue(parseClaudeUsageText(result, now: claudeNow).isEmpty)
    }

    func testClaudeNonJSONYieldsNoWindows() {
        XCTAssertTrue(parseClaudeUsageText("<html>502 Bad Gateway</html>", now: claudeNow).isEmpty)
    }
}
