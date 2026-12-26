import Foundation
import Observation

@MainActor
@Observable
final class Store {
    var usage: UsageResponse?
    /// The active ccusage block; kept on failure, cleared when ccusage reports none.
    var block: CCUsage.Block?
    /// Why the last ccusage run failed; nil after a success.
    var detailError: String?
    var lastRefresh: Date?
    var usageError: String?
    var isRefreshing = false

    /// Subscription plan badge ("Ultra", "Team · Premium"); nil until a profile fetch succeeds.
    var plan: String?
    var planError: String?
    private var planFetchedAt: Date?
    /// Plan metadata changes rarely; refetch at most this often outside manual refresh.
    private static let planMaxAge: TimeInterval = 6 * 3600

    /// Background auto-refresh cadence in minutes (persisted).
    var intervalMinutes: Int {
        didSet {
            UserDefaults.standard.set(intervalMinutes, forKey: Self.intervalKey)
            scheduleTimer()
        }
    }

    /// ccusage reads far more than an API call, so it runs less often than the usage refresh.
    static let detailInterval: TimeInterval = 30 * 60
    /// Timers drift: without this a tick a moment early would push the run out by a whole refresh interval.
    static let detailTolerance: TimeInterval = 30
    private var detailTask: Task<Void, Never>?
    private var detailAttemptedAt: Date?

    /// What the Store calls; tests replace it.
    struct Sources: Sendable {
        var usage: @Sendable () async throws -> UsageResponse = { try await UsageAPI.fetch() }
        var profile: @Sendable () async throws -> Profile = { try await ProfileAPI.fetch() }
        var detail: @Sendable () async throws -> CCUsage.Block? = { try await CCUsageSource().fetch().block }
        var now: @Sendable () -> Date = { Date() }
    }
    private let sources: Sources

    private var timer: Timer?
    private var retryTimer: Timer?
    private static let intervalKey = "refreshIntervalMinutes"

    /// Bounds for honoring a 429 `Retry-After` (seconds): don't retry faster than
    /// this, don't wait absurdly long before the next attempt.
    private static let retryBounds: ClosedRange<TimeInterval> = 30...300

    /// `autostart: false` gives tests a Store with no network fetch and no timers.
    init(autostart: Bool = true, sources: Sources = Sources()) {
        self.sources = sources
        let saved = UserDefaults.standard.integer(forKey: Self.intervalKey)
        intervalMinutes = saved == 0 ? 5 : saved
        guard autostart else { return }
        Task { await refresh() }
        scheduleTimer()
    }

    // MARK: Derived values for the compact menu-bar label

    /// Text beside the Claude mark in the menu bar — see `MenuBarText` for the rules.
    var menuBarText: String {
        MenuBarText.make(usage: usage, hasError: usageError != nil).text
    }

    /// Limits sorted for display: session first, then weekly windows.
    var sortedLimits: [UsageLimit] {
        (usage?.limits ?? []).sorted { a, b in
            func rank(_ l: UsageLimit) -> Int {
                switch l.kind {
                case "session": return 0
                case "weekly_all": return 1
                case "weekly_scoped": return 2
                default: return 3
                }
            }
            return rank(a) < rank(b)
        }
    }

    // MARK: Refresh

    /// `manual` (the popover button / first launch) also refetches the plan badge;
    /// timer ticks refetch it only once it's older than `planMaxAge`.
    /// Starts the ccusage detail when due but never waits for it: a slow run must not hold up the usage numbers.
    func refresh(manual: Bool = true) async {
        if manual || detailIsDue { startDetail() }
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        async let usageResult = sources.usage()
        let wantPlan = manual || planFetchedAt.map { Date().timeIntervalSince($0) > Self.planMaxAge } ?? true
        async let planResult: Result<Profile, Error>? = wantPlan ? Self.fetchPlan(sources.profile) : nil

        do {
            usage = try await usageResult
            usageError = nil
            retryTimer?.invalidate()   // recovered
        } catch let AppError.rateLimited(retryAfter) {
            // Transient: keep last-good data on screen. Only surface a message when we
            // have nothing to show yet. Either way, back off and retry once.
            if usage == nil {
                usageError = AppError.rateLimited(retryAfter: retryAfter).errorDescription
            }
            scheduleRetry(after: retryAfter)
        } catch {
            usageError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        if let r = await planResult { applyPlan(r) }
        lastRefresh = Date()
    }

    private var detailIsDue: Bool {
        guard let last = detailAttemptedAt else { return true }
        return sources.now().timeIntervalSince(last) >= Self.detailInterval - Self.detailTolerance
    }

    /// One run at a time; a request during a run joins it. Failures count as attempts, so a broken ccusage is not
    /// retried on every tick.
    @discardableResult
    private func startDetail() -> Task<Void, Never> {
        if let running = detailTask { return running }
        detailAttemptedAt = sources.now()
        let task = Task {
            do {
                block = try await sources.detail()
                detailError = nil
            } catch {
                detailError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            detailTask = nil
        }
        detailTask = task
        return task
    }

    /// Waits for the running detail refresh, if any (`--snapshot`, tests).
    func waitForDetail() async { await detailTask?.value }

    private nonisolated static func fetchPlan(
        _ fetch: @Sendable () async throws -> Profile
    ) async -> Result<Profile, Error> {
        do { return .success(try await fetch()) } catch { return .failure(error) }
    }

    /// Plan failures never touch `usageError`: the badge is decoration, usage is the job.
    /// Keep the last good badge on failure; record why for --selftest / debugging.
    func applyPlan(_ result: Result<Profile, Error>) {
        switch result {
        case .success(let profile):
            plan = PlanBadge.text(for: profile.organization)
            planError = plan == nil ? "profile has no plan fields" : nil
            planFetchedAt = Date()
        case .failure(let error):
            planError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// One-shot retry after a 429, honoring `Retry-After` clamped to `retryBounds`.
    /// Separate from the repeating timer so it doesn't disturb the normal cadence.
    private func scheduleRetry(after retryAfter: TimeInterval?) {
        let delay = min(max(retryAfter ?? Self.retryBounds.lowerBound,
                            Self.retryBounds.lowerBound), Self.retryBounds.upperBound)
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in await self?.refresh(manual: false) }
        }
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let seconds = TimeInterval(max(1, intervalMinutes) * 60)
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh(manual: false) }
        }
    }
}
