import Foundation
import Testing
@testable import ClaudeUsageMonitor

@Suite struct SingleInstanceTests {
    private let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("cum-lock-\(UUID().uuidString)/instance.lock")

    private func name(_ o: SingleInstance.Outcome) -> String {
        switch o {
        case .acquired: "acquired"
        case .alreadyRunning: "alreadyRunning"
        case .unavailable: "unavailable"
        }
    }

    @Test func secondIsRefusedUntilTheFirstLetsGo() throws {
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var first: SingleInstance.Outcome? = SingleInstance.acquire(at: url)
        #expect(name(try #require(first)) == "acquired")
        #expect(name(SingleInstance.acquire(at: url)) == "alreadyRunning")
        first = nil
        #expect(name(SingleInstance.acquire(at: url)) == "acquired")
    }

    @Test func anUnusablePathIsNotMistakenForARunningCopy() {
        let blocked = URL(fileURLWithPath: "/dev/null/x/instance.lock")
        #expect(name(SingleInstance.acquire(at: blocked)) == "unavailable")
    }
}
