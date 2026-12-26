import Foundation
import os

// MARK: - Keychain (reuses the proven `security` CLI path)

/// Reads the current Claude Code OAuth access token from the login keychain.
/// We shell out to `/usr/bin/security` (the exact path that works interactively)
/// rather than SecItem so the app inherits the same ACL prompt/allow flow.
/// Read fresh on every poll — never cached — so the CLI's token refresh (which
/// `CLIRefresher` triggers) is picked up on the next read.
struct Credential: Sendable {
    let accessToken: String
    /// `claudeAiOauth.expiresAt` (epoch ms); nil when the item doesn't carry it.
    let expiresAt: Date?
}

enum Keychain {
    private struct Creds: Decodable {
        let claudeAiOauth: OAuth
        struct OAuth: Decodable { let accessToken: String; let expiresAt: Double? }
    }

    static func claudeCredential() throws -> Credential {
        let out = try Shell.run(
            "/usr/bin/security",
            ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        )
        guard !out.isEmpty else {
            throw AppError.keychain("no Claude Code credentials found")
        }
        do {
            let o = try JSONDecoder().decode(Creds.self, from: Data(out.utf8)).claudeAiOauth
            return Credential(accessToken: o.accessToken,
                              expiresAt: o.expiresAt.map { Date(timeIntervalSince1970: $0 / 1000) })
        } catch {
            throw AppError.keychain("unexpected credential format")
        }
    }
}

// MARK: - Official OAuth endpoints (usage + profile)

/// Shared authenticated GET against api.anthropic.com's OAuth surface. The token is read
/// fresh per call and only ever placed in this request's header.
enum OAuthAPI {
    static let base = URL(string: "https://api.anthropic.com/api/oauth/")!
    private static let beta = "oauth-2025-04-20"

    /// `session` / `credential` / `refresher` are injectable so tests can stub the network, the keychain
    /// and the CLI; production always uses the defaults.
    ///
    /// Auth: refresh first when the token is near expiry, and once more on a 401. When that refresh doesn't
    /// throw (`.refreshed` or `.notNeeded`), the request is re-sent once with a re-read token. A 401 that
    /// survives the retry is `.reauthRequired(.tokenNotExtended)`.
    static func get<T: Decodable>(
        _ path: String,
        as: T.Type,
        session: URLSession = .shared,
        credential: @Sendable @escaping () throws -> Credential = { try Keychain.claudeCredential() },
        refresher: CLIRefresher = .shared
    ) async throws -> T {
        let read = { try await Task.detached { try credential() }.value }
        var cred = try await read()
        if CLIRefresher.needsPreflight(expiresAt: cred.expiresAt) {
            try await refresher.refresh()
            cred = try await read()
        }
        do {
            return try await send(path, as: T.self, session: session, token: cred.accessToken)
        } catch AppError.http(401) {
            try await refresher.refresh()
            cred = try await read()
            do {
                return try await send(path, as: T.self, session: session, token: cred.accessToken)
            } catch AppError.http(401) {
                throw AppError.reauthRequired(.tokenNotExtended)
            }
        }
    }

    /// Token-only overload kept for tests that don't exercise refresh: a credential with no expiry and a
    /// refresher whose CLI run never extends it.
    static func get<T: Decodable>(
        _ path: String,
        as: T.Type,
        session: URLSession = .shared,
        token tokenProvider: @Sendable @escaping () throws -> String
    ) async throws -> T {
        try await get(path, as: T.self, session: session,
                      credential: { Credential(accessToken: try tokenProvider(), expiresAt: nil) },
                      refresher: CLIRefresher(runner: { _, _ in .exited(0) }, expiry: { nil }))
    }

    private static func send<T: Decodable>(
        _ path: String, as: T.Type, session: URLSession, token: String
    ) async throws -> T {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.timeoutInterval = 15
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(beta, forHTTPHeaderField: "anthropic-beta")

        let (data, resp) = try await session.data(for: req)
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? -1
        guard code == 200 else {
            // 429 is transient (shared rolling limit across OAuth clients; common on
            // wake). Surface the server's Retry-After so we back off instead of hammering.
            if code == 429 {
                let ra = http?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                throw AppError.rateLimited(retryAfter: ra)
            }
            throw AppError.http(code)
        }
        return try JSON.decoder.decode(T.self, from: data)
    }
}

enum UsageAPI {
    static func fetch() async throws -> UsageResponse {
        try await OAuthAPI.get("usage", as: UsageResponse.self)
    }
}

/// Plan/tier metadata. Changes rarely, so the Store polls it on a slow cadence.
enum ProfileAPI {
    static func fetch() async throws -> Profile {
        try await OAuthAPI.get("profile", as: Profile.self)
    }
}

// MARK: - ccusage (detail layer)

/// Runs ccusage over a bounded window of transcripts (`CCUsageWindow`) and returns the active block.
struct CCUsageSource: Sendable {
    typealias Runner = @Sendable (_ configDir: URL, _ timeout: TimeInterval) async -> ProcessGroupRunner.Outcome

    /// `block` is nil when ccusage ran and there is no active block; a failure throws instead.
    struct Report: Sendable {
        let block: CCUsage.Block?
        let files: Int
        let bytes: Int
        /// False when no idle gap fixed the block boundaries, so the block's start may differ from a full scan's.
        let anchored: Bool
    }

    /// For the whole refresh, both window attempts included.
    static let defaultTimeout: TimeInterval = 60

    var root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
    var cache = URL.cachesDirectory.appendingPathComponent("codes.bryant.ClaudeUsageMonitor", isDirectory: true)
    var timeout = CCUsageSource.defaultTimeout
    var maxBytes = CCUsageWindow.maxInputBytes
    var runner: Runner = CCUsageSource.loginShellRunner

    private static let log = Logger(subsystem: "codes.bryant.ClaudeUsageMonitor", category: "ccusage")

    /// Through a login shell, so the GUI app gets the terminal's PATH (ccusage and node live in /opt/homebrew/bin).
    /// No `--active`: the idle-gap blocks are needed to check the window.
    static let loginShellRunner: Runner = { configDir, timeout in
        var env = ProcessInfo.processInfo.environment
        env["CLAUDE_CONFIG_DIR"] = configDir.path
        return await ProcessGroupRunner.run("/bin/zsh", ["-lc", "ccusage blocks --json"],
                                            environment: env, timeout: timeout)
    }

    func fetch(now: Date = Date()) async throws -> Report {
        CCUsageWindow.sweepStale(cache: cache, now: now)
        let clock = ContinuousClock(), began = clock.now
        var best: Report?
        var bytesUsed = 0

        for days in CCUsageWindow.daySteps {
            let window = try CCUsageWindow.select(
                root: root, since: now.addingTimeInterval(-Double(days) * 86_400), maxBytes: maxBytes)
            if best != nil, !window.isWhole || bytesUsed + window.bytes > maxBytes { break }
            bytesUsed += window.bytes

            let report: Report
            do {
                let left = timeout - Self.seconds(clock.now - began)
                report = try await run(window, timeout: left)
            } catch {
                Self.log.error("failed over \(window.files.count, privacy: .public) files: \(error.localizedDescription, privacy: .public)")
                if let best { return best }   // a wider look failed; the narrow answer still stands
                throw error
            }
            Self.log.info("""
                \(days, privacy: .public)d window: \(report.files, privacy: .public) files, \
                \(report.bytes / 1_000_000, privacy: .public) MB, anchored \(report.anchored, privacy: .public), \
                \(Self.seconds(clock.now - began), privacy: .public)s
                """)
            best = report
            if report.anchored || !window.isWhole { break }
        }
        guard let best else { throw AppError.ccusage("no window") }
        return best
    }

    private func run(_ window: CCUsageWindow, timeout: TimeInterval) async throws -> Report {
        // Nothing written in the window means no active block; there is nothing to start ccusage for.
        guard !window.files.isEmpty else { return Report(block: nil, files: 0, bytes: 0, anchored: true) }
        guard timeout > 0 else { throw AppError.ccusage("timed out") }
        let configDir = try window.link(root: root, cache: cache)
        defer { CCUsageWindow.remove(configDir) }

        switch await runner(configDir, timeout) {
        case .timedOut: throw AppError.ccusage("timed out")
        case .launchFailed(let code): throw AppError.ccusage("could not start (errno \(code))")
        case .exited(let code, _) where code != 0: throw AppError.ccusage("exit \(code)")
        case .exited(_, let out):
            guard !out.isEmpty else { throw AppError.ccusage("no output") }
            let usage = try JSON.decoder.decode(CCUsage.self, from: out)
            return Report(block: usage.active, files: window.files.count, bytes: window.bytes,
                          anchored: window.isAnchored(by: usage.blocks))
        }
    }

    private static func seconds(_ d: Duration) -> TimeInterval {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}

// MARK: - Process helper

enum Shell {
    /// Runs a command, returns stdout as UTF-8. Throws on non-zero exit.
    static func run(_ launchPath: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launchPath)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()   // discard
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw AppError.ccusage("exit \(p.terminationStatus)")
        }
        return String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
