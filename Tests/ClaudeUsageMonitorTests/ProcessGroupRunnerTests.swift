import Foundation
import Testing
@testable import ClaudeUsageMonitor

/// TLS-0-302: a timeout must end everything the command started, not just the shell.
@Suite struct ProcessGroupRunnerTests {
    private func sh(_ script: String, env: [String: String] = [:], timeout: TimeInterval = 10,
                    grace: TimeInterval = 0.3) async -> ProcessGroupRunner.Outcome {
        await ProcessGroupRunner.run("/bin/sh", ["-c", script],
                                     environment: ["PATH": "/usr/bin:/bin"].merging(env) { $1 },
                                     timeout: timeout, grace: grace)
    }

    @Test func returnsStdoutAndExitCode() async {
        #expect(await sh("printf hello; exit 3") == .exited(3, stdout: Data("hello".utf8)))
    }

    @Test func passesTheEnvironment() async {
        let out = await sh("printf %s \"$CLAUDE_CONFIG_DIR\"", env: ["CLAUDE_CONFIG_DIR": "/a b/c"])
        #expect(out == .exited(0, stdout: Data("/a b/c".utf8)))
    }

    /// Both streams carry more than a 64 KB pipe holds; an undrained pipe would block the child until the timeout.
    @Test func largeOutputOnBothStreamsDoesNotHang() async {
        let out = await sh("head -c 300000 /dev/zero >&2; head -c 300000 /dev/zero")
        #expect(out == .exited(0, stdout: Data(count: 300_000)))
    }

    @Test func missingProgramIsALaunchFailure() async {
        let out = await ProcessGroupRunner.run("/nonexistent/tool", [], timeout: 5)
        #expect(out == .launchFailed(errno: ENOENT))
    }

    @Test func timeoutKillsTheWholeTree() async throws {
        let pids = FileManager.default.temporaryDirectory.appendingPathComponent("pids-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pids) }
        let clock = ContinuousClock(), began = clock.now
        // One plain child, one that ignores SIGTERM, and the shell itself.
        let out = await sh("""
            sleep 60 & echo $! >> "$PIDS"
            (trap '' TERM; echo ready >> "$PIDS.trap"; while :; do sleep 0.1; done) & echo $! >> "$PIDS"
            echo $$ >> "$PIDS"; wait
            """, env: ["PIDS": pids.path], timeout: 1)
        defer { try? FileManager.default.removeItem(atPath: pids.path + ".trap") }
        #expect(out == .timedOut)
        #expect(clock.now - began < .seconds(4))
        #expect(FileManager.default.fileExists(atPath: pids.path + ".trap"))   // the trap was armed before the kill

        let started = try String(contentsOf: pids, encoding: .utf8).split(separator: "\n").compactMap { pid_t($0) }
        #expect(started.count == 3)
        // Killed orphans stay visible until launchd reaps them, so allow a moment.
        for pid in started {
            var alive = true
            for _ in 0..<100 where alive { alive = kill(pid, 0) == 0; if alive { try await Task.sleep(for: .milliseconds(20)) } }
            #expect(!alive, "pid \(pid) survived the timeout")
        }
    }

    /// A child that closes stdout but keeps running is still held to the deadline.
    @Test func closedStdoutDoesNotEscapeTheTimeout() async {
        #expect(await sh("exec >&-; sleep 60", timeout: 0.5) == .timedOut)
    }
}
