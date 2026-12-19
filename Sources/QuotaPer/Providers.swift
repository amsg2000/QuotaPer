import AppKit
import Foundation

// MARK: - One shell runner for every provider

/// Every reading comes from the CLI that already owns the login. QuotaPer never talks to an HTTP
/// endpoint or reads stored credentials itself: all three providers share one code path — run a
/// command, read its stdout, parse it.
struct ShellCommand: Sendable {
    /// Executable paths tried in order; the first one that exists is used.
    let candidates: [String]
    let args: [String]
    /// Text written to the process's stdin. The pipe is closed only after the run ends, so a
    /// command that answers over stdin/stdout stays alive long enough to answer.
    var stdin: String?
    /// Stop reading as soon as stdout contains this marker, then terminate the process early.
    var stopAt: String?
    var timeout: TimeInterval = 20
}

struct ShellOutput: Sendable {
    let text: String
    /// True when the command exited cleanly or `stopAt` was seen.
    let ok: Bool
}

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

func firstExecutable(_ paths: [String]) -> String? {
    paths.first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// Runs a command and returns its stdout. The run ends at the first of: a complete stdout line
/// containing `stopAt`; stdout reaching EOF after the process exited; or the deadline. The deadline
/// returns whatever was read so far even when the process ignores SIGTERM or a grandchild still
/// holds stdout open, so a poll can never hang. `onLaunch` lets tests watch the process object.
func runShell(_ c: ShellCommand, onLaunch: ((Process) -> Void)? = nil) async -> ShellOutput {
    guard let path = firstExecutable(c.candidates) else { return ShellOutput(text: "", ok: false) }
    let run = ShellRun(c, path: path)
    run.onLaunch = onLaunch
    return await withCheckedContinuation { cont in run.start(cont) }
}

/// One `runShell` invocation. Every piece of mutable state is touched only on `queue`, so the
/// stdout reader, the process's exit, and the deadline can race without locks.
private final class ShellRun: @unchecked Sendable {
    var onLaunch: ((Process) -> Void)?
    private let command: ShellCommand
    private let process = Process()
    private let output = Pipe()
    private let input: Pipe?
    private let marker: Data?
    private let queue = DispatchQueue(label: "QuotaPer.runShell")

    private var continuation: CheckedContinuation<ShellOutput, Never>?
    /// Holds the run alive from launch until `finish`; every callback captures it weakly or is torn down there.
    private var keepAlive: ShellRun?
    private var source: DispatchSourceRead?
    private var deadline: DispatchWorkItem?
    private var buffer = Data()
    private var lineStart = 0     // first byte of the line not yet terminated by "\n"
    private var matched = false
    private var timedOut = false
    private var reachedEOF = false
    private var exited = false

    /// How long a process gets after SIGTERM before it is sent SIGKILL.
    private static let killGrace: TimeInterval = 1

    init(_ c: ShellCommand, path: String) {
        command = c
        input = c.stdin == nil ? nil : Pipe()
        marker = c.stopAt.map { Data($0.utf8) }
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = c.args
        process.environment = cliEnvironment
        process.currentDirectoryURL = FileManager.default.temporaryDirectory   // no project settings get picked up
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = input ?? FileHandle.nullDevice
    }

    func start(_ cont: CheckedContinuation<ShellOutput, Never>) {
        queue.async { self.launch(cont) }
    }

    private func launch(_ cont: CheckedContinuation<ShellOutput, Never>) {
        continuation = cont
        keepAlive = self
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                self.exited = true
                if self.reachedEOF { self.finish() }
            }
        }
        do {
            try process.run()
            onLaunch?(process)
        } catch {
            process.terminationHandler = nil
            continuation = nil
            keepAlive = nil
            cont.resume(returning: ShellOutput(text: "", ok: false))
            return
        }

        // The request is a few hundred bytes, far below the pipe buffer, so this write cannot block
        // the queue. The pipe stays open until the run ends (see `ShellCommand.stdin`).
        if let stdin = command.stdin, let input {
            try? input.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
        }

        let reader = output.fileHandleForReading
        let fd = reader.fileDescriptor
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.readAvailable(fd) }
        // Runs after any in-flight event handler, so the descriptor is never closed under a read.
        src.setCancelHandler { try? reader.close() }
        source = src
        src.resume()

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.timedOut = true
            self.finish()
        }
        deadline = item
        queue.asyncAfter(deadline: .now() + command.timeout, execute: item)
    }

    private func readAvailable(_ fd: Int32) {
        guard continuation != nil else { return }
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let n = read(fd, &chunk, chunk.count)
        if n < 0, errno == EINTR || errno == EAGAIN { return }
        guard n > 0 else {   // EOF (or a read error): no more output will come
            reachedEOF = true
            source?.cancel()
            if exited { finish() }
            return
        }
        buffer.append(contentsOf: chunk[0..<n])
        guard let marker else { return }
        // Only complete lines count, so a long answer line split across reads is never cut short.
        let newline = UInt8(ascii: "\n")
        while let end = buffer[lineStart...].firstIndex(of: newline) {
            if buffer.range(of: marker, in: lineStart..<end) != nil {
                matched = true
                finish()
                return
            }
            lineStart = end + 1
        }
    }

    /// Ends the run once: stops reading, stops the process (escalating to SIGKILL), and returns.
    private func finish() {
        guard let cont = continuation else { return }
        continuation = nil
        defer { keepAlive = nil }
        deadline?.cancel()
        source?.cancel()
        // terminationHandler stays set (it only holds self weakly): without one, Process queues its exit
        // notification on this worker thread's run loop, which never runs, and the object is never freed.
        try? input?.fileHandleForWriting.close()

        let p = process
        if p.isRunning {
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.killGrace) {
                // Only the child itself: never its process group, which may include QuotaPer.
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
        }

        let ok: Bool
        if timedOut {
            ok = false
        } else {
            ok = matched || (exited && p.terminationReason == .exit && p.terminationStatus == 0)
        }
        cont.resume(returning: ShellOutput(text: String(decoding: buffer, as: UTF8.self), ok: ok))
    }
}

// MARK: - Is the provider's app open?

/// True when the provider's desktop app or its CLI is running. Used to poll less often while
/// nothing on this Mac is using the quota.
@MainActor
func isProviderActive(_ name: String) async -> Bool {
    let (bundleIDs, process): ([String], String?)
    switch name {
    case "Claude": (bundleIDs, process) = (["com.anthropic.claudefordesktop"], "claude")
    case "ChatGPT": (bundleIDs, process) = (["com.openai.codex", "com.openai.chat"], "codex")
    default: return true   // agy runs on demand, so there is no long-lived process to watch
    }
    if NSWorkspace.shared.runningApplications.contains(where: { bundleIDs.contains($0.bundleIdentifier ?? "") }) {
        return true
    }
    guard let process else { return false }
    let out = await runShell(ShellCommand(candidates: ["/usr/bin/pgrep"], args: ["-x", process], timeout: 3))
    return out.ok
}

// MARK: - Claude

private let claudeCommand = ShellCommand(
    candidates: [
        home.appendingPathComponent(".local/bin/claude").path,
        "/opt/homebrew/bin/claude",
        "/usr/local/bin/claude",
        home.appendingPathComponent(".claude/local/claude").path,
    ],
    // Strict MCP config and no setting sources: the probe must not start MCP servers or run
    // hooks and plugins from the user's settings.
    args: ["-p", "/usage", "--output-format", "json", "--tools", "", "--no-session-persistence",
           "--strict-mcp-config", "--setting-sources", ""],
    timeout: 30)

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

/// Turns `/usage` text into windows. Lines look like:
/// "Current session: 22% used · 2h 7m of 5h · resets Dec 18 at 7:10pm (Asia/Riyadh)"
/// "Current week (all models): 85% used · day 6 of 7 · resets Dec 20 at 10am (Asia/Riyadh)"
/// The middle part changes between CLI versions, so only the parts we need are fixed: the scope,
/// the percentage, and a trailing "resets <when>".
func parseClaudeUsageText(_ text: String, now: Date = Date()) -> [QuotaWindow] {
    var out: [QuotaWindow] = []
    for raw in text.components(separatedBy: .newlines) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("Current "), let colon = line.firstIndex(of: ":"),
              let pctMark = line.range(of: "% used") else { continue }

        let scope = line[line.index(line.startIndex, offsetBy: 8)..<colon]
            .trimmingCharacters(in: .whitespaces)
        let pctText = line[line.index(after: colon)..<pctMark.lowerBound]
            .trimmingCharacters(in: CharacterSet(charactersIn: " ·"))
        guard let pct = Double(pctText) else { continue }

        let label: String
        if scope == "session" {
            label = "5-hour limit"
        } else if scope.hasPrefix("week") {
            let model = scope.dropFirst(4).trimmingCharacters(in: CharacterSet(charactersIn: " ()"))
            label = model.isEmpty || model == "all models" ? "Weekly · all models" : "Weekly · \(model)"
        } else {
            continue
        }

        var reset: Date?
        if let r = line.range(of: "resets ") {
            reset = parseClaudeReset(String(line[r.upperBound...]), now: now)
        }
        out.append(QuotaWindow(label: label, pct: pct, reset: reset))
    }
    return out
}

func fetchClaude() async throws -> FetchResult {
    guard firstExecutable(claudeCommand.candidates) != nil else { throw ProviderError.notRunning }
    let out = await runShell(claudeCommand)
    guard let root = try? JSONSerialization.jsonObject(with: Data(out.text.utf8)) as? [String: Any] else {
        throw ProviderError.message("claude -p /usage returned no JSON")
    }
    if root["is_error"] as? Bool == true {
        let msg = (root["result"] as? String).map { String($0.prefix(80)) }
        throw ProviderError.message(msg ?? "claude -p /usage failed")
    }
    guard out.ok, let text = root["result"] as? String else {
        throw ProviderError.message("claude -p /usage failed")
    }
    let windows = parseClaudeUsageText(text)
    guard !windows.isEmpty else { throw ProviderError.message("Unexpected /usage output") }
    return FetchResult(windows: windows)
}

// MARK: - ChatGPT (Codex login)

/// `codex app-server` speaks JSON-RPC over stdin/stdout. The three requests are sent at once and
/// the run stops as soon as the answer to id 2 arrives.
private let codexCommand = ShellCommand(
    candidates: [
        "/opt/homebrew/bin/codex",
        "/usr/local/bin/codex",
        home.appendingPathComponent(".local/bin/codex").path,
        "/Applications/Codex.app/Contents/Resources/codex",
    ],
    args: ["app-server"],
    stdin: [
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"quotaper","version":"1.0"}}}"#,
        #"{"jsonrpc":"2.0","method":"initialized"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}"#,
    ].joined(separator: "\n") + "\n",
    stopAt: #""id":2"#,
    timeout: 15)

/// "5-hour limit" for windows up to a day long, "Weekly · all models" for longer ones.
private func limitLabel(minutes: Double) -> String {
    minutes <= 1440 ? "\(Int((minutes / 60).rounded()))-hour limit" : "Weekly · all models"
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

/// Pulls the id:2 response out of the app-server's stdout and turns it into windows. Only a line
/// whose top-level "id" is 2 counts; an error answer to it is thrown with the server's message.
func parseCodexRateLimits(_ text: String) throws -> [QuotaWindow] {
    for line in text.split(separator: "\n") {
        guard let root = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              root["id"] as? Int == 2 else { continue }
        if let error = root["error"] {
            let message = (error as? [String: Any])?["message"] as? String
            throw ProviderError.message(message ?? "codex app-server returned an error")
        }
        guard let result = root["result"] as? [String: Any],
              let main = result["rateLimits"] as? [String: Any] else { return [] }
        var out = codexWindows(main)
        // Separate limits (for example one model with its own quota) show as their own group.
        let mainID = main["limitId"] as? String
        let others = ((result["rateLimitsByLimitId"] as? [String: Any]) ?? [:])
            .filter { $0.key != mainID }.sorted { $0.key < $1.key }
        for (id, value) in others {
            guard let snap = value as? [String: Any] else { continue }
            out += codexWindows(snap, group: (snap["limitName"] as? String) ?? id)
        }
        return out
    }
    return []
}

func fetchChatGPT() async throws -> FetchResult {
    guard firstExecutable(codexCommand.candidates) != nil else { throw ProviderError.notRunning }
    let out = await runShell(codexCommand)
    let windows = try parseCodexRateLimits(out.text)
    guard !windows.isEmpty else { throw ProviderError.message("Couldn't read Codex usage") }
    return FetchResult(windows: windows)
}

// MARK: - Antigravity

/// Turns Antigravity's quota groups into windows: one group per heading ("Gemini", "Claude and GPT"),
/// the models it covers as its note, 5-hour before weekly, and the most used group first.
private func windows(from groups: [[String: Any]]) -> [QuotaWindow] {
    var result: [[QuotaWindow]] = []
    for g in groups {
        var name = (g["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if name.lowercased().hasSuffix(" models") { name = String(name.dropLast(" models".count)) }

        var note: String?
        if let desc = g["description"] as? String, let r = desc.range(of: "Models within this group:") {
            note = desc[r.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " .\n"))
        }

        var rows: [(order: Int, window: QuotaWindow)] = []
        for b in (g["buckets"] as? [[String: Any]]) ?? [] {
            if b["disabled"] as? Bool == true { continue }
            guard let remaining = num(b["remaining_fraction"]) else { continue }
            let win = ((b["window"] as? String) ?? (b["id"] as? String) ?? "?").lowercased()
            let (order, label): (Int, String) =
                win.contains("5h") || win.contains("hour") ? (0, "5-hour")
                : win.contains("day") ? (1, "Daily")
                : win.contains("week") ? (2, "Weekly")
                : (3, win.capitalized)
            rows.append((order, QuotaWindow(label: label, pct: (1 - remaining) * 100,
                                            reset: parseISO(b["reset_time"] as? String),
                                            group: name.isEmpty ? "Other" : name, note: note)))
        }
        if !rows.isEmpty { result.append(rows.sorted { $0.order < $1.order }.map(\.window)) }
    }
    let maxPct = { (ws: [QuotaWindow]) in ws.map(\.pct).max() ?? 0 }
    return result.sorted { maxPct($0) > maxPct($1) }.flatMap { $0 }
}

private let agyCommand = ShellCommand(
    candidates: [
        home.appendingPathComponent(".local/bin/agy").path,
        home.appendingPathComponent(".gemini/antigravity-cli/bin/agy").path,
        "/opt/homebrew/bin/agy",
        "/usr/local/bin/agy",
    ],
    args: ["--print", "/usage", "--output-format", "json"],
    timeout: 25)

/// Parses the output of `agy --print /usage --output-format json`.
func parseAgyUsage(_ text: String) -> [QuotaWindow]? {
    guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          root["status"] as? String == "SUCCESS",
          let data = (root["command"] as? [String: Any])?["data"] as? [String: Any],
          let groups = data["groups"] as? [[String: Any]] else { return nil }
    let out = windows(from: groups)
    return out.isEmpty ? nil : out
}

func fetchAntigravity() async throws -> FetchResult {
    guard firstExecutable(agyCommand.candidates) != nil else { throw ProviderError.notRunning }
    let out = await runShell(agyCommand)
    guard out.ok, let windows = parseAgyUsage(out.text) else {
        throw ProviderError.message("Couldn't read Antigravity usage (agy)")
    }
    return FetchResult(windows: windows)
}
