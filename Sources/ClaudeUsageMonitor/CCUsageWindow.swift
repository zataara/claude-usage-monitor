import Foundation

/// The recent slice of Claude Code's transcripts that ccusage gets to see.
///
/// ccusage has no flag that limits what it reads: `--since`, `--recent` and `--active` all filter after it has read
/// every transcript (80-128 GB of disk reads a run, measured 2026-12-26). It does honour `CLAUDE_CONFIG_DIR`, so we
/// hand it a folder of symlinks to the recent files only. Transcripts are append-only, so a file untouched since the
/// window's start holds nothing from inside the window.
struct CCUsageWindow: Sendable {
    /// Days to look back: the first value normally, the next only when no idle gap anchors the block (see `isAnchored`).
    static let daySteps = [2, 4]
    /// ccusage 18 reads each file twice, so this keeps one whole refresh under 2 GB.
    static let maxInputBytes = 900_000_000
    /// ccusage's block length, and the idle time after which it starts a new block.
    static let blockLength: TimeInterval = 5 * 3600
    /// Link folders older than this were left by a crash.
    static let staleAfter: TimeInterval = 24 * 3600

    /// Paths relative to the transcript root.
    let files: [String]
    let bytes: Int
    /// From here on the window holds every entry.
    let start: Date
    /// False when the byte limit, not the age, decided `start`.
    let isWhole: Bool

    /// Files modified since `since`, newest first, stopping before `maxBytes` is passed (the newest always counts).
    static func select(root: URL, since: Date, maxBytes: Int = maxInputBytes) throws -> CCUsageWindow {
        guard let walk = FileManager.default.enumerator(atPath: root.path) else {
            throw AppError.ccusage("no transcripts at \(root.path)")
        }
        var recent: [(path: String, modified: Date, size: Int)] = []
        while let path = walk.nextObject() as? String {
            guard path.hasSuffix(".jsonl"), let attrs = walk.fileAttributes,
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  let modified = attrs[.modificationDate] as? Date, modified >= since else { continue }
            recent.append((path, modified, (attrs[.size] as? NSNumber)?.intValue ?? 0))
        }
        recent.sort { $0.modified > $1.modified }

        var files: [String] = [], bytes = 0
        for f in recent {
            if !files.isEmpty, bytes + f.size > maxBytes {
                // Entries up to this file's last write may be missing.
                return CCUsageWindow(files: files, bytes: bytes, start: f.modified, isWhole: false)
            }
            files.append(f.path)
            bytes += f.size
        }
        return CCUsageWindow(files: files, bytes: bytes, start: since, isWhole: true)
    }

    /// Builds `<cache>/<unique>/projects/…` as symlinks and returns `<cache>/<unique>`, the `CLAUDE_CONFIG_DIR` value.
    /// Unique per run: the app and a `--selftest` may run at the same time.
    func link(root: URL, cache: URL) throws -> URL {
        let fm = FileManager.default
        let dir = cache.appendingPathComponent("window-\(UUID().uuidString)", isDirectory: true)
        let projects = dir.appendingPathComponent("projects", isDirectory: true)
        do {
            try fm.createDirectory(at: projects, withIntermediateDirectories: true)
            for file in files {
                let link = projects.appendingPathComponent(file)
                try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent(file))
            }
        } catch {
            Self.remove(dir)
            throw error
        }
        return dir
    }

    /// Deletes a link folder. `removeItem` removes symlinks themselves and never follows them.
    static func remove(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    static func sweepStale(cache: URL, now: Date = Date()) {
        let dirs = (try? FileManager.default.contentsOfDirectory(
            at: cache, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for dir in dirs where dir.lastPathComponent.hasPrefix("window-") {
            let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, now.timeIntervalSince(modified) > staleAfter { remove(dir) }
        }
    }

    /// True when the block boundaries after some point in this window equal those of a full scan.
    ///
    /// A block starts at the first entry more than 5 h after the previous block's start or last entry, so boundaries
    /// chain back through history until an idle gap resets them. One such gap wholly inside the window is enough.
    /// ccusage reports a gap from (last entry + 5 h) to the next entry.
    func isAnchored(by blocks: [CCUsage.Block]) -> Bool {
        blocks.contains { block in
            guard block.isGap == true, let gapStart = block.startTime else { return false }
            return gapStart.addingTimeInterval(-Self.blockLength) >= start
        }
    }
}
