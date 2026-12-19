import Darwin
import XCTest
@testable import QuotaPer

final class ShellTests: XCTestCase {
    private func sh(_ script: String, stopAt: String? = nil, stdin: String? = nil,
                    timeout: TimeInterval) async -> (out: ShellOutput, elapsed: TimeInterval) {
        let start = Date()
        let out = await runShell(ShellCommand(candidates: ["/bin/sh"], args: ["-c", script],
                                              stdin: stdin, stopAt: stopAt, timeout: timeout))
        return (out, Date().timeIntervalSince(start))
    }

    func testCleanExitIsOK() async {
        let (out, _) = await sh("echo hi", timeout: 5)
        XCTAssertTrue(out.ok)
        XCTAssertEqual(out.text, "hi\n")
    }

    func testNonZeroExitIsNotOK() async {
        let (out, _) = await sh("echo hi; exit 3", timeout: 5)
        XCTAssertFalse(out.ok)
        XCTAssertEqual(out.text, "hi\n")
    }

    /// The marker arrives a second before the rest of its line: the run must wait for the newline
    /// and return the whole line, then stop without waiting for the process to exit.
    func testStopAtWaitsForCompleteLine() async {
        let script = #"printf '{"id":2,"result":'; sleep 1; printf '"ok"}\n'; exec sleep 30"#
        let (out, elapsed) = await sh(script, stopAt: #""id":2"#, timeout: 10)
        XCTAssertTrue(out.ok)
        XCTAssertTrue(out.text.contains(#"{"id":2,"result":"ok"}"#), out.text)
        XCTAssertGreaterThanOrEqual(elapsed, 0.9)
        XCTAssertLessThan(elapsed, 3)
    }

    /// A command stopped before it exits (how ChatGPT is read on every poll) must not leave its Process behind.
    func testStoppedProcessIsFreed() async throws {
        final class Box: @unchecked Sendable { weak var process: Process? ; var launched = false }
        let box = Box()
        let command = ShellCommand(candidates: ["/bin/sh"], args: ["-c", "echo hi; exec sleep 5"], stopAt: "hi", timeout: 3)
        _ = await runShell(command, onLaunch: { box.process = $0; box.launched = true })
        XCTAssertTrue(box.launched)
        for _ in 0..<30 where box.process != nil { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertNil(box.process)
    }

    /// stdin reaches the process and the run ends on the echoed answer, with the pipe still open.
    func testStdinWithStopAt() async {
        let (out, elapsed) = await sh("exec /bin/cat", stopAt: "pong", stdin: "ping\npong\n", timeout: 5)
        XCTAssertTrue(out.ok)
        XCTAssertEqual(out.text, "ping\npong\n")
        XCTAssertLessThan(elapsed, 3)
    }

    /// sh exits at once, but a grandchild keeps stdout open: the deadline must still end the run.
    func testGrandchildHoldingStdoutTimesOut() async {
        let (out, elapsed) = await sh("(sleep 30 &); echo hi", timeout: 2)
        XCTAssertFalse(out.ok)
        XCTAssertEqual(out.text, "hi\n")
        XCTAssertLessThan(elapsed, 4)
    }

    func testDeadlineTerminatesSlowCommand() async {
        let (out, elapsed) = await sh("sleep 30", timeout: 1)
        XCTAssertFalse(out.ok)
        XCTAssertLessThan(elapsed, 3)
    }

    /// The child ignores SIGTERM: the run returns at the deadline and the child is then SIGKILLed.
    func testSIGTERMIgnoringChildIsKilled() async throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotaper-shelltest-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let script = #"echo $$ > '\#(pidFile.path)'; trap "" TERM; exec /bin/sleep 10"#
        let (out, elapsed) = await sh(script, timeout: 1)
        XCTAssertFalse(out.ok)
        XCTAssertLessThan(elapsed, 4)

        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
        let pid = try XCTUnwrap(pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        var gone = false
        for _ in 0..<40 where !gone {   // up to 4s for SIGKILL after the 1s grace
            gone = kill(pid, 0) != 0 && errno == ESRCH
            if !gone { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertTrue(gone, "child \(pid) still alive after the kill grace")
    }

    func testMissingExecutableIsNotOK() async {
        let out = await runShell(ShellCommand(candidates: ["/nonexistent/quotaper-test"], args: []))
        XCTAssertFalse(out.ok)
        XCTAssertEqual(out.text, "")
    }

    // MARK: - Codex id 2 error

    func testCodexId2ErrorIsThrown() {
        let text = """
        {"jsonrpc":"2.0","id":1,"result":{"userAgent":"codex"}}
        {"jsonrpc":"2.0","id":2,"error":{"code":-32600,"message":"codex account: not logged in"}}
        """
        XCTAssertThrowsError(try parseCodexRateLimits(text)) { error in
            XCTAssertTrue((error.localizedDescription).contains("not logged in"), "\(error)")
        }
    }
}
