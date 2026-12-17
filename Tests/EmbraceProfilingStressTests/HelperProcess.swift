//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if os(macOS)

    import Darwin
    import Foundation

    /// `CLOCK_MONOTONIC_RAW` in nanoseconds: the engine's clock, and the helper's.
    func monotonicNow() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    }

    /// FNV-1a over each frame's 8 bytes, least significant first: the hash the helper writes in a witness
    /// (`StressHelper.framesHash`). The two must stay the same.
    func framesHash<C: Collection>(_ frames: C) -> UInt64 where C.Element == UInt {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for frame in frames {
            var value = UInt64(frame)
            for _ in 0..<8 {
                hash ^= value & 0xff
                hash = hash &* 0x0000_0100_0000_01b3
                value >>= 8
            }
        }
        return hash
    }

    /// How a child process ended, decoded from a `waitpid` status (the `WIFSIGNALED` family are macros
    /// Swift does not import).
    struct ExitStatus: CustomStringConvertible {
        let raw: Int32

        var terminationSignal: Int32? {
            let signal = raw & 0x7f
            return signal != 0 && signal != 0x7f ? signal : nil
        }

        var exitCode: Int32? {
            raw & 0x7f == 0 ? (raw >> 8) & 0xff : nil
        }

        var diedOfSIGKILL: Bool { terminationSignal == SIGKILL }

        var description: String {
            if let signal = terminationSignal { return "signal \(signal) (\(String(cString: strsignal(signal))))" }
            if let code = exitCode { return "exit \(code)" }
            return "status 0x\(String(raw, radix: 16))"
        }
    }

    enum HelperProcessError: Error, CustomStringConvertible {
        case pipe(errno: Int32)
        case spawn(errno: Int32)

        var description: String {
            switch self {
            case .pipe(let code): return "pipe failed: \(String(cString: strerror(code)))"
            case .spawn(let code): return "posix_spawn failed: \(String(cString: strerror(code)))"
            }
        }
    }

    /// One run of the stress helper: its stdout and stderr go to a log file, and its events arrive on a
    /// pipe the child sees as descriptor 3.
    final class HelperProcess {
        let pid: pid_t
        /// When `posix_spawn` returned, on the monotonic clock.
        let spawnedAt: UInt64
        private(set) var events = HelperEvents()
        private(set) var reachedEOF = false
        /// The errno of a failed `read` of the event pipe, which ends the stream early.
        private var readErrno: Int32?
        private let readFD: Int32
        private var pending: [UInt8] = []

        private init(pid: pid_t, readFD: Int32, spawnedAt: UInt64) {
            self.pid = pid
            self.readFD = readFD
            self.spawnedAt = spawnedAt
        }

        deinit {
            if readFD >= 0 { close(readFD) }
        }

        static func spawn(executable: URL, arguments: [String], logURL: URL) throws -> HelperProcess {
            var ends: [Int32] = [-1, -1]
            guard pipe(&ends) == 0 else { throw HelperProcessError.pipe(errno: errno) }
            // Both ends move above descriptor 3, so the dup2 onto 3 below never maps a descriptor onto itself
            // (which would keep its close-on-exec flag), and both are close-on-exec in this process.
            var dupErrno: Int32 = 0
            let readFD = fcntl(ends[0], F_DUPFD_CLOEXEC, 10)
            if readFD < 0 { dupErrno = errno }
            let writeFD = readFD < 0 ? -1 : fcntl(ends[1], F_DUPFD_CLOEXEC, 10)
            if readFD >= 0 && writeFD < 0 { dupErrno = errno }
            close(ends[0])
            close(ends[1])
            guard readFD >= 0, writeFD >= 0 else {
                if readFD >= 0 { close(readFD) }
                throw HelperProcessError.pipe(errno: dupErrno)
            }

            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_addopen(&actions, 1, logURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            posix_spawn_file_actions_adddup2(&actions, 1, 2)
            posix_spawn_file_actions_adddup2(&actions, writeFD, 3)

            // Only the descriptors set up above reach the child; nothing else of the test process leaks in.
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

            let argv: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) } + [nil]
            let envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer {
                argv.forEach { free($0) }
                envp.forEach { free($0) }
            }

            var pid: pid_t = 0
            let result = posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
            let spawnedAt = monotonicNow()
            close(writeFD)  // the child holds the only write end, so its death ends the stream
            guard result == 0 else {
                close(readFD)
                throw HelperProcessError.spawn(errno: result)
            }
            return HelperProcess(pid: pid, readFD: readFD, spawnedAt: spawnedAt)
        }

        /// Reads events until the monotonic clock reaches `deadline`, the stream ends, or `stop` holds for
        /// the events read so far. Returns whether `stop` held.
        @discardableResult
        func pump(until deadline: UInt64, stop: ((HelperEvents) -> Bool)? = nil) -> Bool {
            while true {
                if let stop, stop(events) { return true }
                let now = monotonicNow()
                if now >= deadline || reachedEOF { return false }
                let remainingMs = (deadline - now + 999_999) / 1_000_000
                readAvailable(timeoutMs: Int32(min(remainingMs, 1_000)))
            }
        }

        struct Reap {
            /// How the child ended; `nil` when `waitpid` failed, so nothing is known.
            let status: ExitStatus?
            /// The monotonic time once the child was reaped, which no sample of it can be newer than.
            let reapedAt: UInt64
            /// What went wrong reaping it or reading its last events: each is an iteration failure.
            let problems: [String]
        }

        /// The child's status once ``waitForExit(until:)`` saw it die by itself, and when.
        private var exitedOnItsOwn: (status: ExitStatus, at: UInt64)?
        /// The errno of a failed `waitpid` in ``waitForExit(until:)``.
        private var waitErrno: Int32?

        /// Reads events until the child dies by itself, without killing it, or the deadline passes.
        /// Returns whether it died.
        func waitForExit(until deadline: UInt64) -> Bool {
            while monotonicNow() < deadline {
                var raw: Int32 = 0
                let result = waitpid(pid, &raw, WNOHANG)
                if result == pid {
                    exitedOnItsOwn = (ExitStatus(raw: raw), monotonicNow())
                    return true
                }
                if result < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    waitErrno = code
                    return false
                }
                if reachedEOF {
                    // timed-wait: the stream has ended, so the child is dying; poll waitpid until it is reaped.
                    usleep(1_000)
                } else {
                    readAvailable(timeoutMs: 5)
                }
            }
            return false
        }

        /// Sends `SIGKILL` unless the child already died, reaps it and reads what it wrote before it died.
        func killAndReap() -> Reap {
            var problems: [String] = []
            if let waitErrno {
                problems.append("I1: waitpid(\(pid), WNOHANG) failed: \(String(cString: strerror(waitErrno)))")
            }
            var status: ExitStatus?
            let reapedAt: UInt64
            if let exitedOnItsOwn {
                status = exitedOnItsOwn.status
                reapedAt = exitedOnItsOwn.at
            } else {
                kill(pid, SIGKILL)
                var raw: Int32 = 0
                while true {
                    if waitpid(pid, &raw, 0) >= 0 {
                        status = ExitStatus(raw: raw)
                        break
                    }
                    let code = errno
                    if code == EINTR { continue }
                    problems.append("I1: waitpid(\(pid)) failed: \(String(cString: strerror(code))), so how the helper ended is unknown")
                    break
                }
                reapedAt = monotonicNow()
            }
            let deadline = monotonicNow() + 5_000_000_000
            while !reachedEOF && monotonicNow() < deadline {
                readAvailable(timeoutMs: 100)
            }
            if let readErrno {
                problems.append("reading the helper's event pipe failed: \(String(cString: strerror(readErrno))), so its last events may be missing")
            } else if !reachedEOF {
                problems.append("the helper's event pipe did not reach end of file within 5 s of the kill, so its last events may be missing")
            }
            if !pending.isEmpty {
                events.append(line: String(decoding: pending, as: UTF8.self))
                pending.removeAll()
            }
            return Reap(status: status, reapedAt: reapedAt, problems: problems)
        }

        private func readAvailable(timeoutMs: Int32) {
            var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, timeoutMs)
            guard ready > 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 16_384)
            let count = buffer.withUnsafeMutableBytes { read(readFD, $0.baseAddress, $0.count) }
            if count == 0 {
                reachedEOF = true
                return
            }
            guard count > 0 else {
                let code = errno
                if code != EINTR && code != EAGAIN {
                    readErrno = code
                    reachedEOF = true
                }
                return
            }
            pending.append(contentsOf: buffer[0..<count])
            while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                pending.removeSubrange(pending.startIndex...newline)
                events.append(line: line)
            }
        }
    }

#endif
