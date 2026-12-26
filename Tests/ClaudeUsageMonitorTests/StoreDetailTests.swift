import Foundation
import Testing
@testable import ClaudeUsageMonitor

/// TLS-0-302: ccusage runs on its own, slower schedule and can never hold up the usage numbers.
@MainActor @Suite struct StoreDetailTests {
    private struct Boom: Error {}

    /// Counts runs; the clock moves only when a test moves it.
    private struct Rig {
        let clock = Locked(Date(timeIntervalSince1970: 1_800_000_000))
        let usageRuns = Locked(0), detailRuns = Locked(0)
        let detail: Locked<Result<CCUsage.Block?, Error>>
        init(_ detail: Result<CCUsage.Block?, Error> = .success(nil)) { self.detail = Locked(detail) }

        func sources(detail override: (@Sendable () async throws -> CCUsage.Block?)? = nil) -> Store.Sources {
            Store.Sources(
                usage: { [usageRuns] in
                    usageRuns.mutate { $0 += 1 }
                    return try JSON.decoder.decode(UsageResponse.self, from: Data(#"{"limits":[]}"#.utf8))
                },
                profile: { throw Boom() },
                detail: { [detailRuns, detail] in
                    detailRuns.mutate { $0 += 1 }
                    if let override { return try await override() }
                    return try detail.value.get()
                },
                now: { [clock] in clock.value })
        }
        func advance(minutes: Double) { clock.mutate { $0 += minutes * 60 } }
    }

    private nonisolated static func block(tokens: Int) throws -> CCUsage.Block {
        try #require(try JSON.decoder.decode(
            CCUsage.self, from: Data(#"{"blocks":[{"isActive":true,"totalTokens":\#(tokens)}]}"#.utf8)).active)
    }

    @Test func timerTicksRunItEveryThirtyMinutes() async {
        let rig = Rig(), store = Store(autostart: false, sources: rig.sources())
        var runsAt: [Int] = []
        for minute in stride(from: 0, through: 60, by: 5) {
            let before = rig.detailRuns.value
            await store.refresh(manual: false)
            await store.waitForDetail()
            if rig.detailRuns.value > before { runsAt.append(minute) }
            rig.advance(minutes: 5)
        }
        #expect(runsAt == [0, 30, 60])
        #expect(rig.usageRuns.value == 13)
    }

    @Test func aTickJustEarlyStillCounts() async {
        let rig = Rig(), store = Store(autostart: false, sources: rig.sources())
        await store.refresh(manual: false); await store.waitForDetail()
        rig.advance(minutes: 29.9)
        await store.refresh(manual: false); await store.waitForDetail()
        #expect(rig.detailRuns.value == 2)
    }

    @Test func manualRefreshAlwaysRunsIt() async {
        let rig = Rig(), store = Store(autostart: false, sources: rig.sources())
        for _ in 0..<3 { await store.refresh(manual: true); await store.waitForDetail() }
        #expect(rig.detailRuns.value == 3)
    }

    @Test func aHungRunBlocksNeitherUsageNorStartsTwice() async {
        let gate = AsyncStream<Void>.makeStream()
        let rig = Rig()
        let store = Store(autostart: false, sources: rig.sources(detail: { for await _ in gate.stream {}; return nil }))
        await store.refresh(manual: true)
        await store.refresh(manual: true)
        #expect(rig.usageRuns.value == 2 && !store.isRefreshing && store.lastRefresh != nil)
        #expect(rig.detailRuns.value <= 1)
        gate.continuation.finish()
        await store.waitForDetail()
        #expect(rig.detailRuns.value == 1)
    }

    @Test func failureKeepsTheLastBlockAndNoActiveBlockClearsIt() async throws {
        let rig = Rig(.success(try Self.block(tokens: 42)))
        let store = Store(autostart: false, sources: rig.sources())
        func run() async { await store.refresh(manual: true); await store.waitForDetail() }
        await run()
        #expect(store.block?.totalTokens == 42 && store.detailError == nil)

        rig.detail.mutate { $0 = .failure(AppError.ccusage("timed out")) }
        await run()
        #expect(store.block?.totalTokens == 42)
        #expect(store.detailError != nil && store.usageError == nil)

        rig.detail.mutate { $0 = .success(nil) }
        await run()
        #expect(store.block == nil && store.detailError == nil)
    }
}
