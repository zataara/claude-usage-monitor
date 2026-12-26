import Foundation

/// Runs a command in its own process group, so a timeout ends everything it started.
/// `Process.terminate()` signals only the direct child: a login shell dies and leaves node (and, from
/// ccusage 20, its native child) reading the disk (TLS-0-302).
enum ProcessGroupRunner {
    enum Outcome: Sendable, Equatable {
        case exited(Int32, stdout: Data)
        case timedOut
        case launchFailed(errno: Int32)
    }

    /// Time between SIGTERM and SIGKILL to the group.
    static let defaultGrace: TimeInterval = 2

    static func run(_ path: String, _ args: [String],
                    environment: [String: String] = ProcessInfo.processInfo.environment,
                    timeout: TimeInterval, grace: TimeInterval = defaultGrace) async -> Outcome {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: runBlocking(path, args, environment: environment,
                                                   timeout: timeout, grace: grace))
            }
        }
    }

    private static func runBlocking(_ path: String, _ args: [String], environment: [String: String],
                                    timeout: TimeInterval, grace: TimeInterval) -> Outcome {
        let deadline = DispatchTime.now() + timeout
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return .launchFailed(errno: errno) }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        defer { close(readEnd) }

        let (rc, pid) = spawn(path, args, environment: environment, stdout: writeEnd)
        close(writeEnd)   // the child holds the only other copy, so EOF means every writer is gone
        guard rc == 0 else { return .launchFailed(errno: rc) }

        // Drain while it runs: an unread pipe blocks the child once it fills.
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            var p = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, millisecondsLeft(until: deadline))
            if ready == 0 { return killGroup(pid, grace: grace) }
            if ready < 0 { if errno == EINTR { continue } else { return killGroup(pid, grace: grace) } }
            let n = read(readEnd, &buffer, buffer.count)
            if n > 0 { output.append(contentsOf: buffer[0..<n]) } else if n == 0 { break }
            else if errno != EINTR { return killGroup(pid, grace: grace) }
        }

        // stdout closed; the leader normally exits right after, but still owes that before the deadline.
        var status: Int32 = 0
        while waitpid(pid, &status, WNOHANG) == 0 {
            if DispatchTime.now() >= deadline { return killGroup(pid, grace: grace) }
            usleep(10_000)
        }
        return .exited(exitCode(status), stdout: output)
    }

    private static func spawn(_ path: String, _ args: [String], environment: [String: String],
                              stdout: Int32) -> (rc: Int32, pid: pid_t) {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // CLOEXEC_DEFAULT: the child gets only the three descriptors set below, never the instance lock.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)   // 0: the child leads a new group whose id is its pid

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        let argv = ([path] + args).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &actions, &attr, argv, envp)
        return (rc, pid)
    }

    /// The leader is reaped last: until then its pid, and so the group id, cannot be reused by a stranger.
    private static func killGroup(_ pgid: pid_t, grace: TimeInterval) -> Outcome {
        killpg(pgid, SIGTERM)
        usleep(useconds_t(grace * 1_000_000))
        killpg(pgid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pgid, &status, 0) < 0, errno == EINTR {}
        return .timedOut
    }

    private static func millisecondsLeft(until deadline: DispatchTime) -> Int32 {
        let now = DispatchTime.now()
        guard deadline > now else { return 0 }
        return Int32(clamping: (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1)
    }

    /// Shell convention: 128 + signal when the leader was killed.
    private static func exitCode(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}
