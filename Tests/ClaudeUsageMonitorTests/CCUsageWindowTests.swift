import Foundation
import Testing
@testable import ClaudeUsageMonitor

/// A temporary transcript store and link cache. Nothing here touches ~/.claude.
final class FakeStore {
    let base: URL, root: URL, cache: URL
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("cum-\(UUID().uuidString)")
        root = base.appendingPathComponent("projects")
        cache = base.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: base) }

    func add(_ path: String, hoursAgo: Double, size: Int = 10) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x61, count: size).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: ago(hoursAgo)], ofItemAtPath: url.path)
    }
    func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }

    /// Every file's bytes and modification date.
    func fingerprint() throws -> [String: String] {
        var out: [String: String] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) where path.hasSuffix(".jsonl") {
            let url = root.appendingPathComponent(path)
            let date = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as! Date
            out[path] = "\(try Data(contentsOf: url).base64EncodedString())@\(date.timeIntervalSince1970)"
        }
        return out
    }
    var leftovers: [String] { (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? [] }
}

/// ccusage-shaped JSON; times are hours before `now`.
struct FakeUsage {
    let now: Date
    private func iso(_ hoursAgo: Double) -> String {
        now.addingTimeInterval(-hoursAgo * 3600).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
    private func block(_ start: Double, _ end: Double, active: Bool = false, gap: Bool = false, tokens: Int = 0) -> String {
        #"{"id":"x","startTime":"\#(iso(start))","endTime":"\#(iso(end))","isActive":\#(active),"isGap":\#(gap),"totalTokens":\#(tokens),"costUSD":1,"burnRate":null,"projection":null}"#
    }
    func active(tokens: Int) -> String { block(1, -4, active: true, tokens: tokens) }
    func finished(tokens: Int) -> String { block(30, 25, tokens: tokens) }
    /// As ccusage writes it: from (last entry + 5 h) to the next entry.
    func gap(lastEntry: Double, next: Double) -> String { block(lastEntry - 5, next, gap: true) }
    func json(_ blocks: [String]) -> Data { Data(#"{"blocks":[\#(blocks.joined(separator: ","))]}"#.utf8) }
}

@Suite struct CCUsageWindowTests {
    @Test func selectsOnlyRecentTranscripts() throws {
        let s = try FakeStore()
        try s.add("a/new.jsonl", hoursAgo: 1)
        try s.add("a/b/subagent.jsonl", hoursAgo: 40)
        try s.add("a/old.jsonl", hoursAgo: 49)
        try s.add("a/notes.txt", hoursAgo: 1)
        let w = try CCUsageWindow.select(root: s.root, since: s.ago(48))
        #expect(w.files == ["a/new.jsonl", "a/b/subagent.jsonl"])
        #expect(w.bytes == 20 && w.isWhole && w.start == s.ago(48))
    }

    @Test func byteLimitKeepsTheNewestAndMovesTheStart() throws {
        let s = try FakeStore()
        try s.add("1.jsonl", hoursAgo: 1, size: 60)
        try s.add("2.jsonl", hoursAgo: 2, size: 60)
        try s.add("3.jsonl", hoursAgo: 3, size: 10)
        let w = try CCUsageWindow.select(root: s.root, since: s.ago(48), maxBytes: 100)
        #expect(w.files == ["1.jsonl"])
        #expect(!w.isWhole && w.start == s.ago(2))   // 2.jsonl may hold entries up to its last write
    }

    @Test func missingStoreThrows() {
        #expect(throws: AppError.self) {
            try CCUsageWindow.select(root: URL(fileURLWithPath: "/nonexistent/projects"), since: .distantPast)
        }
    }

    @Test func linkFoldersAreSeparateAndRemovalSparesTheTranscripts() throws {
        let s = try FakeStore()
        try s.add("p/one.jsonl", hoursAgo: 1)
        try s.add("p/sub/two.jsonl", hoursAgo: 2)
        let before = try s.fingerprint()
        let w = try CCUsageWindow.select(root: s.root, since: s.ago(48))
        let a = try w.link(root: s.root, cache: s.cache), b = try w.link(root: s.root, cache: s.cache)
        #expect(a != b)
        let link = a.appendingPathComponent("projects/p/sub/two.jsonl")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
                == s.root.appendingPathComponent("p/sub/two.jsonl").path)
        CCUsageWindow.remove(a)
        CCUsageWindow.remove(b)
        #expect(s.leftovers.isEmpty)
        #expect(try s.fingerprint() == before && before.count == 2)
    }

    @Test func sweepRemovesOnlyOldLinkFolders() throws {
        let s = try FakeStore()
        for (name, hours) in [("window-old", 25.0), ("window-new", 1.0), ("other", 99.0)] {
            let dir = s.cache.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.modificationDate: s.ago(hours)], ofItemAtPath: dir.path)
        }
        CCUsageWindow.sweepStale(cache: s.cache, now: s.now)
        #expect(s.leftovers.sorted() == ["other", "window-new"])
    }
}

@Suite struct CCUsageSourceTests {
    /// Answers each run in turn and records how many transcripts it was shown.
    private func source(_ s: FakeStore, maxBytes: Int = CCUsageWindow.maxInputBytes, seen: Locked<[Int]>,
                        _ answers: [ProcessGroupRunner.Outcome]) -> CCUsageSource {
        CCUsageSource(root: s.root, cache: s.cache, maxBytes: maxBytes, runner: { dir, _ in
            let shown = (try? FileManager.default.subpathsOfDirectory(atPath: dir.path)) ?? []
            seen.mutate { $0.append(shown.filter { $0.hasSuffix(".jsonl") }.count) }
            return answers[min(seen.value.count, answers.count) - 1]
        })
    }

    private func store() throws -> (FakeStore, FakeUsage) {
        let s = try FakeStore()
        try s.add("new.jsonl", hoursAgo: 1)
        try s.add("three-days.jsonl", hoursAgo: 72)
        return (s, FakeUsage(now: s.now))
    }

    @Test func aGapInsideTheWindowIsEnough() async throws {
        let (s, u) = try store(), seen = Locked<[Int]>([])
        let out = u.json([u.finished(tokens: 7), u.gap(lastEntry: 20, next: 1), u.active(tokens: 42)])
        let r = try await source(s, seen: seen, [.exited(0, stdout: out)]).fetch(now: s.now)
        #expect(r.block?.totalTokens == 42 && r.anchored)
        #expect(seen.value == [1])
        #expect(s.leftovers.isEmpty)
    }

    @Test func withoutAGapItLooksFurtherBackOnce() async throws {
        let (s, u) = try store(), seen = Locked<[Int]>([])
        let narrow = u.json([u.active(tokens: 1)]), wide = u.json([u.gap(lastEntry: 80, next: 60), u.active(tokens: 2)])
        let r = try await source(s, seen: seen, [.exited(0, stdout: narrow), .exited(0, stdout: wide)]).fetch(now: s.now)
        #expect(r.block?.totalTokens == 2 && r.anchored)
        #expect(seen.value == [1, 2])
    }

    /// The last entry before this gap is older than the window, where entries can be missing.
    @Test func aGapCrossingTheWindowEdgeDoesNotCount() async throws {
        let (s, u) = try store(), seen = Locked<[Int]>([])
        let out = u.json([u.gap(lastEntry: 50, next: 40), u.active(tokens: 1)])
        _ = try await source(s, seen: seen, [.exited(0, stdout: out)]).fetch(now: s.now)
        #expect(seen.value.count == 2)
    }

    @Test func theByteLimitCoversBothLooks() async throws {
        let (s, u) = try store(), seen = Locked<[Int]>([])
        let out = u.json([u.active(tokens: 1)])
        // 10 bytes for the first look + 20 for the second is over 29.
        let r = try await source(s, maxBytes: 29, seen: seen, [.exited(0, stdout: out)]).fetch(now: s.now)
        #expect(r.block?.totalTokens == 1 && !r.anchored)
        #expect(seen.value == [1])
    }

    @Test func aFailedWiderLookKeepsTheNarrowAnswer() async throws {
        let (s, u) = try store(), seen = Locked<[Int]>([])
        let r = try await source(s, seen: seen, [.exited(0, stdout: u.json([u.active(tokens: 1)])), .timedOut]).fetch(now: s.now)
        #expect(r.block?.totalTokens == 1 && !r.anchored)
    }

    /// Without `--active` the first block is the oldest; it must never stand in for the active one.
    @Test func noActiveBlockIsNil() async throws {
        let (s, u) = try store()
        let out = u.json([u.finished(tokens: 7), u.gap(lastEntry: 20, next: 1)])
        let r = try await source(s, seen: Locked([]), [.exited(0, stdout: out)]).fetch(now: s.now)
        #expect(r.block == nil)
    }

    @Test func anEmptyWindowStartsNothing() async throws {
        let s = try FakeStore(), seen = Locked<[Int]>([])
        try s.add("ancient.jsonl", hoursAgo: 500)
        let r = try await source(s, seen: seen, [.timedOut]).fetch(now: s.now)
        #expect(r.block == nil && seen.value.isEmpty)
    }

    @Test(arguments: [ProcessGroupRunner.Outcome.timedOut, .launchFailed(errno: 2), .exited(127, stdout: Data()),
                      .exited(0, stdout: Data()), .exited(0, stdout: Data("nope".utf8))])
    func failuresThrowAndCleanUp(_ outcome: ProcessGroupRunner.Outcome) async throws {
        let (s, _) = try store()
        await #expect(throws: (any Error).self) {
            try await source(s, seen: Locked([]), [outcome]).fetch(now: s.now)
        }
        #expect(s.leftovers.isEmpty)
    }
}
