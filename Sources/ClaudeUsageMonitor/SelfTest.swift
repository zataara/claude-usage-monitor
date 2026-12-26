import Foundation

/// Headless diagnostic: exercises the real data pipeline (keychain → usage endpoint →
/// decode → ccusage) and prints a summary. Run: `ClaudeUsageMonitor --selftest [--refresh]`;
/// `--refresh` forces one headless CLI refresh first and fails the run only if the token ends up unusable
/// (a still-valid token the CLI keeps reads "not needed"). Never prints the OAuth token.
enum SelfTest {
    private static func minutesLeft(_ expiry: Date??) -> String? {
        (expiry ?? nil).map { "\(Int($0.timeIntervalSinceNow / 60))m" }
    }

    static func run(forceRefresh: Bool = false) -> Never {
        setbuf(stdout, nil)   // unbuffered so progress shows even when piped
        Task {
            var code: Int32 = 0

            // 1. Keychain
            do {
                let c = try await Task.detached { try Keychain.claudeCredential() }.value
                print("✓ keychain token: \(c.accessToken.count) chars (redacted)")
                print("• token expires in \(minutesLeft(c.expiresAt) ?? "? (no expiresAt)")")
            } catch {
                print("✗ keychain: \(error.localizedDescription)")
                exit(1)
            }

            // 1b. Forced CLI refresh
            if forceRefresh {
                do {
                    let outcome = try await CLIRefresher.shared.refresh()
                    let left = minutesLeft(try? Keychain.claudeCredential().expiresAt) ?? "?"
                    switch outcome {
                    case .refreshed: print("✓ refresh: renewed, token expires in \(left)")
                    case .notNeeded: print("✓ refresh: CLI ran, token still valid (expires in \(left)) — not needed")
                    }
                } catch {
                    print("✗ refresh: \(error.localizedDescription)")
                    exit(1)
                }
            }

            // 2. Official usage endpoint
            do {
                let u = try await UsageAPI.fetch()
                print("✓ usage endpoint: \(u.limits.count) limit window(s)")
                for l in u.limits {
                    let bar = String(format: "%-22@ %5.0f%%  %@  [%@]",
                                     l.title as NSString, l.percent,
                                     Fmt.resetsIn(l.resetsAt), l.severity)
                    print("    \(bar)")
                }
                if let e = u.extraUsage {
                    print("    overage: enabled=\(e.isEnabled) used=\(e.usedCredits ?? 0)")
                }
                let label = MenuBarText.make(usage: u, hasError: false)
                print("• label: \"\(label.text)\" (driver: \(label.driver))")
            } catch {
                print("✗ usage endpoint: \(error.localizedDescription)")
                code = 1
            }

            // 3. Profile → plan badge (decoration — non-fatal)
            do {
                let org = try await ProfileAPI.fetch().organization
                if let badge = PlanBadge.text(for: org) {
                    print("✓ plan: \(badge) (\(org?.organizationType ?? "?"), \(org?.rateLimitTier ?? "?"))")
                } else {
                    print("• plan: profile has no plan fields")
                }
            } catch {
                print("• plan unavailable: \(error.localizedDescription)")
            }

            // 4. ccusage (detail — non-fatal)
            do {
                let began = Date()
                let r = try await CCUsageSource().fetch()
                print("• ccusage window: \(r.files) files, \(r.bytes / 1_000_000) MB, "
                    + "\(String(format: "%.1f", Date().timeIntervalSince(began)))s, "
                    + (r.anchored ? "anchored" : "unanchored (block start may differ from a full scan)"))
                if let b = r.block {
                    print("✓ ccusage: \(Fmt.compactCount(b.totalTokens ?? 0)) tok, "
                        + "\(Fmt.dollars(b.costUSD ?? 0)) API-equiv, "
                        + "burn \(Fmt.compactCount(b.burnRate?.tokensPerMinute ?? 0))/min")
                } else {
                    print("✓ ccusage: no active block")
                }
            } catch {
                print("• ccusage unavailable: \(error.localizedDescription)")
            }

            exit(code)
        }
        dispatchMain()   // park the main thread; the Task above owns termination via exit()
    }
}
