import AppKit
import Foundation

// MARK: - helpers

private let home = FileManager.default.homeDirectoryForCurrentUser

/// Apps launched from Finder get a bare PATH; CLIs we start may look for helpers in these places.
private let cliEnvironment: [String: String] = {
    var env = ProcessInfo.processInfo.environment
    let extra = ["\(home.path)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
    env["PATH"] = (extra + [env["PATH"] ?? ""]).filter { !$0.isEmpty }.joined(separator: ":")
    return env
}()

private func parseISO(_ s: String?) -> Date? {
    guard let s else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}

private func num(_ v: Any?) -> Double? {
    switch v {
    case let n as NSNumber: return n.doubleValue
    case let d as Double: return d
    case let i as Int: return Double(i)
    case let s as String: return Double(s)
    default: return nil
    }
}

private func firstExecutable(_ paths: [String]) -> String? {
    paths.first { FileManager.default.isExecutableFile(atPath: $0) }
}

private func runProcess(_ path: String, _ args: [String], timeout: TimeInterval = 15) async -> (out: String, status: Int32) {
    await Task.detached {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.environment = cliEnvironment
        p.currentDirectoryURL = FileManager.default.temporaryDirectory   // no project settings get picked up
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return ("", -1) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                p.terminationStatus)
    }.value
}

/// No URL cache: every response is read once and dropped.
private let session: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.urlCache = nil
    c.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: c)
}()

private func getJSON(_ req: URLRequest) async throws -> [String: Any] {
    let (data, resp) = try await session.data(for: req)
    if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
        switch http.statusCode {
        case 429:
            // Retry-After is either a number of seconds or an HTTP date.
            let header = http.value(forHTTPHeaderField: "Retry-After")
            var after = header.flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
            if after == nil, let header {
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                after = f.date(from: header).map { $0.timeIntervalSinceNow }
            }
            throw ProviderError.rateLimited(retryAfter: after)
        case 401, 403: throw ProviderError.unauthorized
        default: throw ProviderError.message("HTTP \(http.statusCode)")
        }
    }
    return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

private func request(_ url: String, headers: [String: String], body: Data? = nil, timeout: TimeInterval = 10) -> URLRequest {
    var r = URLRequest(url: URL(string: url)!, timeoutInterval: timeout)
    if let body { r.httpMethod = "POST"; r.httpBody = body }
    for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
    return r
}

/// "5-hour limit" for windows up to a day long, "Weekly · all models" for longer ones.
private func limitLabel(minutes: Double) -> String {
    minutes <= 1440 ? "\(Int((minutes / 60).rounded()))-hour limit" : "Weekly · all models"
}

// MARK: - Is the provider's app open?

/// True when the provider's desktop app or its CLI is running. Used to poll less often while
/// nothing can be using the quota from this Mac.
@MainActor
func isProviderActive(_ name: String) async -> Bool {
    let (bundleIDs, process): ([String], String)
    switch name {
    case "Claude": (bundleIDs, process) = (["com.anthropic.claudefordesktop"], "claude")
    case "ChatGPT": (bundleIDs, process) = (["com.openai.codex", "com.openai.chat"], "codex")
    default: return true
    }
    if NSWorkspace.shared.runningApplications.contains(where: { bundleIDs.contains($0.bundleIdentifier ?? "") }) {
        return true
    }
    return await runProcess("/usr/bin/pgrep", ["-x", process], timeout: 3).status == 0
}

// MARK: - Claude

/// The access token Claude Code keeps in the Keychain. Read once and kept until the API rejects it,
/// so the `security` tool doesn't run on every poll.
private var claudeToken: String?

private func readClaudeToken() async throws -> String {
    if let claudeToken { return claudeToken }
    let (raw, _) = await runProcess("/usr/bin/security",
        ["find-generic-password", "-s", "Claude Code-credentials", "-w"])
    guard !raw.isEmpty,
          let creds = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
          let oauth = creds["claudeAiOauth"] as? [String: Any],
          let token = oauth["accessToken"] as? String
    else { throw ProviderError.message("No Claude Code login in Keychain") }
    claudeToken = token
    return token
}

private func claudeUsage(_ token: String) async throws -> [String: Any] {
    try await getJSON(request("https://api.anthropic.com/api/oauth/usage", headers: [
        "Authorization": "Bearer \(token)",
        "anthropic-beta": "oauth-2025-04-20",
        "User-Agent": "quotaper/1.0",
    ]))
}

private func fetchClaudeAPI() async throws -> FetchResult {
    let d: [String: Any]
    do {
        d = try await claudeUsage(try await readClaudeToken())
    } catch ProviderError.unauthorized {
        claudeToken = nil   // Claude Code may have refreshed it since we read it
        d = try await claudeUsage(try await readClaudeToken())
    }

    var out: [QuotaWindow] = []
    for (key, label) in [("five_hour", "5-hour limit"), ("seven_day", "Weekly · all models")] {
        if let w = d[key] as? [String: Any], let u = num(w["utilization"]) {
            out.append(QuotaWindow(label: label, pct: u, reset: parseISO(w["resets_at"] as? String)))
        }
    }
    for lim in (d["limits"] as? [[String: Any]]) ?? [] where lim["kind"] as? String == "weekly_scoped" {
        let model = ((lim["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
        if let model, let p = num(lim["percent"]) {
            out.append(QuotaWindow(label: "Weekly · \(model)", pct: p, reset: parseISO(lim["resets_at"] as? String)))
        }
    }
    return FetchResult(windows: out)
}

// Fallback: `claude -p /usage`, a local command (no tokens used) that refreshes an expired login by itself.

private var lastClaudeCLI: Date?
private let claudeCLIInterval: TimeInterval = 300   // ~1 s of CPU per run, and it only backs up the API

private func claudePath() -> String? {
    firstExecutable([home.appendingPathComponent(".local/bin/claude").path,
                     "/usr/local/bin/claude", "/opt/homebrew/bin/claude",
                     home.appendingPathComponent(".claude/local/claude").path])
}

/// Reads a reset time like "Nov 15 at 6:50am (Asia/Riyadh)" or "10am (Asia/Riyadh)". The text has no
/// year, so the next matching moment is used.
func parseClaudeReset(_ text: String, now: Date = Date()) -> Date? {
    var s = text.trimmingCharacters(in: .whitespaces)
    var tz = TimeZone.current
    if let open = s.lastIndex(of: "("), let close = s.lastIndex(of: ")"), open < close {
        if let zone = TimeZone(identifier: String(s[s.index(after: open)..<close])) { tz = zone }
        s = String(s[..<open]).trimmingCharacters(in: .whitespaces)
    }
    s = s.replacingOccurrences(of: " at ", with: " ")

    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = tz
    f.amSymbol = "am"
    f.pmSymbol = "pm"
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = tz

    for (format, hasDate) in [("MMM d h:mma", true), ("MMM d ha", true), ("h:mma", false), ("ha", false)] {
        f.dateFormat = format
        guard let parsed = f.date(from: s) else { continue }
        let p = cal.dateComponents([.month, .day, .hour, .minute], from: parsed)
        var c = cal.dateComponents([.year, .month, .day], from: now)
        c.hour = p.hour; c.minute = p.minute
        if hasDate { c.month = p.month; c.day = p.day }
        guard var d = cal.date(from: c) else { return nil }
        if hasDate, d < now.addingTimeInterval(-86400) { d = cal.date(byAdding: .year, value: 1, to: d) ?? d }
        if !hasDate, d < now { d = cal.date(byAdding: .day, value: 1, to: d) ?? d }
        return d
    }
    return nil
}

/// Turns the text of `/usage` into windows:
/// "Current session: 9% used · resets Nov 15 at 6:50am (Asia/Riyadh)"
/// "Current week (all models): 58% used · resets ..."   "Current week (Fable): 74% used · resets ..."
func parseClaudeUsageText(_ text: String, now: Date = Date()) -> [QuotaWindow] {
    let pattern = #"^\s*Current (session|week \(([^)]+)\)):\s*([\d.]+)%\s*used(?:\s*·\s*resets\s+(.+))?\s*$"#
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return [] }
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
        func group(_ i: Int) -> String? {
            m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i))
        }
        guard let pct = group(3).flatMap(Double.init) else { return nil }
        let scope = group(2)
        let label = scope == nil ? "5-hour limit"
            : scope == "all models" ? "Weekly · all models" : "Weekly · \(scope!)"
        return QuotaWindow(label: label, pct: pct, reset: group(4).flatMap { parseClaudeReset($0, now: now) })
    }
}

private func fetchClaudeCLI() async -> FetchResult? {
    if let t = lastClaudeCLI, Date().timeIntervalSince(t) < claudeCLIInterval { return nil }
    guard let claude = claudePath() else { return nil }
    lastClaudeCLI = Date()
    let (out, status) = await runProcess(claude, ["-p", "/usage", "--output-format", "json",
                                                  "--tools", "", "--no-session-persistence"], timeout: 30)
    guard status == 0,
          let root = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
          root["is_error"] as? Bool != true,
          let text = root["result"] as? String else { return nil }
    let windows = parseClaudeUsageText(text)
    claudeToken = nil   // the CLI may have refreshed the login; read the new token next time
    return windows.isEmpty ? nil : FetchResult(windows: windows)
}

func fetchClaude() async throws -> FetchResult {
    do {
        return try await fetchClaudeAPI()
    } catch let e as ProviderError {
        // Expired login or rate limit: ask Claude Code itself (throttled), else report the API's error.
        switch e {
        case .unauthorized, .rateLimited:
            if let r = await fetchClaudeCLI() { return r }
            if case .unauthorized = e {
                throw ProviderError.message("Token expired - open Claude Code once to refresh")
            }
            throw e
        default: throw e
        }
    }
}

// MARK: - ChatGPT (Codex login)

private func codexPath() -> String? {
    firstExecutable(["/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                     home.appendingPathComponent(".local/bin/codex").path,
                     "/Applications/Codex.app/Contents/Resources/codex"])
}

/// Asks `codex app-server` (JSON-RPC over stdin/stdout) for `account/rateLimits/read`. Codex
/// refreshes its own login, uses no tokens, and answers in about a second.
private func codexRateLimits(_ codex: String, timeout: TimeInterval = 12) async -> [String: Any]? {
    await Task.detached { () -> [String: Any]? in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: codex)
        p.arguments = ["app-server"]
        p.environment = cliEnvironment
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
        defer {
            try? input.fileHandleForWriting.close()
            if p.isRunning { p.terminate() }
            p.waitUntilExit()
        }

        let messages: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize",
             "params": ["clientInfo": ["name": "quotaper", "version": "1.0"]]],
            ["jsonrpc": "2.0", "method": "initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "account/rateLimits/read"],
        ]
        for m in messages {
            guard let data = try? JSONSerialization.data(withJSONObject: m),
                  (try? input.fileHandleForWriting.write(contentsOf: data + Data("\n".utf8))) != nil
            else { return nil }
        }

        var buffer = Data()
        let reader = output.fileHandleForReading
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { return nil }   // exited or timed out
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      num(msg["id"]) == 2 else { continue }
                return msg["result"] as? [String: Any]   // nil when Codex answered with an error
            }
        }
    }.value
}

/// Windows from one rate-limit snapshot ({primary, secondary} with usedPercent, windowDurationMins, resetsAt).
private func codexWindows(_ snap: [String: Any], group: String? = nil) -> [QuotaWindow] {
    ["primary", "secondary"].compactMap { key in
        guard let w = snap[key] as? [String: Any],
              let used = num(w["usedPercent"]), let mins = num(w["windowDurationMins"]) else { return nil }
        let reset = num(w["resetsAt"]).map { Date(timeIntervalSince1970: $0) }
        let label = group == nil ? limitLabel(minutes: mins) : (mins <= 1440 ? "\(Int((mins / 60).rounded()))-hour" : "Weekly")
        return QuotaWindow(label: label, pct: used, reset: reset, group: group)
    }
}

private func fetchChatGPTCLI() async -> FetchResult? {
    guard let codex = codexPath(), let result = await codexRateLimits(codex),
          let main = result["rateLimits"] as? [String: Any] else { return nil }
    var out = codexWindows(main)
    // Separate limits (for example one model with its own quota) show as their own group.
    let mainID = main["limitId"] as? String
    let others = ((result["rateLimitsByLimitId"] as? [String: Any]) ?? [:])
        .filter { $0.key != mainID }.sorted { $0.key < $1.key }
    for (id, value) in others {
        guard let snap = value as? [String: Any] else { continue }
        out += codexWindows(snap, group: (snap["limitName"] as? String) ?? id)
    }
    return out.isEmpty ? nil : FetchResult(windows: out)
}

private func fetchChatGPTAPI() async throws -> FetchResult {
    let url = home.appendingPathComponent(".codex/auth.json")
    guard let data = try? Data(contentsOf: url),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let t = json["tokens"] as? [String: Any],
          let access = t["access_token"] as? String,
          let account = t["account_id"] as? String
    else { throw ProviderError.message("No Codex login found (~/.codex/auth.json)") }

    let d: [String: Any]
    do {
        d = try await getJSON(request("https://chatgpt.com/backend-api/wham/usage", headers: [
            "Authorization": "Bearer \(access)",
            "ChatGPT-Account-Id": account,
            "User-Agent": "quotaper/1.0",
        ]))
    } catch ProviderError.unauthorized {
        throw ProviderError.message("Token expired - open Codex once to refresh")
    }

    var out: [QuotaWindow] = []
    let rl = d["rate_limit"] as? [String: Any]
    for key in ["primary_window", "secondary_window"] {
        guard let w = rl?[key] as? [String: Any],
              let secs = num(w["limit_window_seconds"]),
              let used = num(w["used_percent"]) else { continue }
        let reset = num(w["reset_at"]).map { Date(timeIntervalSince1970: $0) }
        out.append(QuotaWindow(label: limitLabel(minutes: secs / 60), pct: used, reset: reset))
    }
    return FetchResult(windows: out)
}

func fetchChatGPT() async throws -> FetchResult {
    // The Codex CLI first (it keeps its own login fresh); the web endpoint if it isn't installed or fails.
    if let r = await fetchChatGPTCLI() { return r }
    return try await fetchChatGPTAPI()
}

// MARK: - Antigravity

/// Turns Antigravity's quota groups into windows: one group per heading ("Gemini", "Claude and GPT",
/// "Gemini 4 Argon"), the models it covers as its note, 5-hour before weekly, and the most used group
/// first. The local server and the `agy` CLI return the same structure with different key names.
private func windows(from groups: [[String: Any]], nameKey: String, idKey: String,
                     remainingKey: String, resetKey: String) -> [QuotaWindow] {
    var result: [[QuotaWindow]] = []
    for g in groups {
        var name = (g[nameKey] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if name.lowercased().hasSuffix(" models") { name = String(name.dropLast(" models".count)) }

        var note: String?
        if let desc = g["description"] as? String, let r = desc.range(of: "Models within this group:") {
            note = desc[r.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " .\n"))
        }

        var rows: [(order: Int, window: QuotaWindow)] = []
        for b in (g["buckets"] as? [[String: Any]]) ?? [] {
            if b["disabled"] as? Bool == true { continue }
            guard let remaining = num(b[remainingKey]) else { continue }
            let win = ((b["window"] as? String) ?? (b[idKey] as? String) ?? "?").lowercased()
            let (order, label): (Int, String) =
                win.contains("5h") || win.contains("hour") ? (0, "5-hour")
                : win.contains("day") ? (1, "Daily")
                : win.contains("week") ? (2, "Weekly")
                : (3, win.capitalized)
            rows.append((order, QuotaWindow(label: label, pct: (1 - remaining) * 100,
                                            reset: parseISO(b[resetKey] as? String),
                                            group: name.isEmpty ? "Other" : name, note: note)))
        }
        if !rows.isEmpty { result.append(rows.sorted { $0.order < $1.order }.map(\.window)) }
    }
    let maxPct = { (ws: [QuotaWindow]) in ws.map(\.pct).max() ?? 0 }
    return result.sorted { maxPct($0) > maxPct($1) }.flatMap { $0 }
}

// Open: the local language server (written by the Antigravity app or Gemini's helper).

private struct Hub { let port: Int; let csrf: String }

/// Newest hub file whose process is still alive.
private func findHub() -> Hub? {
    let dir = home.appendingPathComponent(".gemini/antigravity/daemon")
    let files = (try? FileManager.default.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    let hubs = files
        .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
        .sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
    for f in hubs {
        guard let data = try? Data(contentsOf: f),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = info["pid"] as? Int,
              let port = info["httpPort"] as? Int,
              let csrf = info["csrfToken"] as? String else { continue }
        if kill(pid_t(pid), 0) == 0 { return Hub(port: port, csrf: csrf) }
    }
    return nil
}

private func queryHub(_ hub: Hub) async -> FetchResult? {
    guard let d = try? await getJSON(request(
        "http://127.0.0.1:\(hub.port)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary",
        headers: ["Content-Type": "application/json", "x-codeium-csrf-token": hub.csrf],
        body: Data("{}".utf8), timeout: 5)) else { return nil }   // stale hub file / dead port

    let root = (d["response"] as? [String: Any]) ?? d
    let out = windows(from: (root["groups"] as? [[String: Any]]) ?? [], nameKey: "displayName",
                      idKey: "bucketId", remainingKey: "remainingFraction", resetKey: "resetTime")
    return out.isEmpty ? nil : FetchResult(windows: out)
}

// Closed: ask the `agy` CLI.

private var lastCLI: (date: Date, result: FetchResult)?
private let cliInterval: TimeInterval = 60   // spawning agy costs ~0.5 s of CPU; once per poll at most

private func agyPath() -> String? {
    firstExecutable([home.appendingPathComponent(".local/bin/agy").path,
                     home.appendingPathComponent(".gemini/antigravity-cli/bin/agy").path,
                     "/opt/homebrew/bin/agy", "/usr/local/bin/agy"])
}

/// Parses the output of `agy --print /usage --output-format json`.
func parseAgyUsage(_ text: String) -> FetchResult? {
    guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          root["status"] as? String == "SUCCESS",
          let data = (root["command"] as? [String: Any])?["data"] as? [String: Any],
          let groups = data["groups"] as? [[String: Any]] else { return nil }
    let out = windows(from: groups, nameKey: "name", idKey: "id",
                      remainingKey: "remaining_fraction", resetKey: "reset_time")
    return out.isEmpty ? nil : FetchResult(windows: out)
}

func fetchAntigravity() async throws -> FetchResult {
    // 1. Antigravity (or Gemini) is open: ask its local server directly - instant.
    if let hub = findHub(), let live = await queryHub(hub) { return live }

    // 2. Closed: ask the `agy` CLI, which reads the same account quota online (a few seconds, no app).
    if let c = lastCLI, Date().timeIntervalSince(c.date) < cliInterval { return c.result }
    guard let agy = agyPath() else { throw ProviderError.notRunning }
    let (out, status) = await runProcess(agy, ["--print", "/usage", "--output-format", "json"], timeout: 25)
    guard status == 0, let result = parseAgyUsage(out) else {
        throw ProviderError.message("Couldn't read Antigravity usage (agy)")
    }
    lastCLI = (Date(), result)
    return result
}
