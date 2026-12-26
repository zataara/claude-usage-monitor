import Foundation

/// Allows one running menu-bar app. A second one doubles every poll, and the token refresh with it.
///
/// An exclusive `flock`, not a look at the running apps: at login two launch mechanisms start the app in the same
/// second (seen 2026-12-26), and two copies that each look for the other can both stay or both quit. The kernel
/// drops the lock when the process ends, crash included, so it can never go stale.
enum SingleInstance {
    final class Lock: Sendable {
        private let fd: Int32
        fileprivate init(fd: Int32) { self.fd = fd }
        deinit { close(fd) }
    }

    enum Outcome {
        case acquired(Lock)
        case alreadyRunning
        /// The lock file could not be used. The caller starts anyway: two copies beat none.
        case unavailable(errno: Int32)
    }

    static var defaultURL: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("codes.bryant.ClaudeUsageMonitor", isDirectory: true)
            .appendingPathComponent("instance.lock")
    }

    static func acquire(at url: URL = defaultURL) -> Outcome {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .unavailable(errno: errno) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return .acquired(Lock(fd: fd)) }
        let code = errno
        close(fd)
        return code == EWOULDBLOCK ? .alreadyRunning : .unavailable(errno: code)
    }
}
