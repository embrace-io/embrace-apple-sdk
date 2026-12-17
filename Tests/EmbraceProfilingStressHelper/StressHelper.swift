//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if os(macOS)

    import Darwin
    import EmbraceProfiling
    import EmbraceProfilingStressMarker
    import EmbraceProfilingTestSupport
    import Foundation

    /// `EmbraceProfilingStressHelper --dir <path> --mode steady|churn --interval-ms <n> --buffer-bytes <n> --depth <n> [--seed <n>]
    /// [--kill-at after-eviction|before-publish|version-unprotected --kill-after <n>]`
    ///
    /// Samples its own main thread file-backed, through the engine's public API, until the S1 test kills
    /// it with `SIGKILL`, or until it kills itself: with `--kill-at`, it installs a test-only kill-point
    /// hook (DECISIONS TS-8; `emb_profiling_set_test_point_hook_for_testing` from
    /// EmbraceProfilingTestSupport, the one thing it uses beyond the public API) that raises `SIGKILL` on
    /// the n-th hit of that point: a ring write's after-eviction or before-publish point, or the
    /// finalize's version-unprotected point. The main thread recurses `--depth` frames into the C marker function and spins
    /// there, so it never blocks; the engine runs on a background queue (USAGE section 7.1). The module is
    /// linked statically, so its constructor cached the main thread's port at load (USAGE section 8).
    ///
    /// Events go to the parent on file descriptor 3, one `write` per line, unbuffered. A stage line is
    /// written just before its stage begins, so a kill that follows it landed in that stage or later:
    ///
    ///     marker lo=0x<hex> hi=0x<hex> pid=<pid>                 at launch: the marker function's range
    ///     hook-armed point=<point> n=<n>                         at launch, with --kill-at: the armed hook
    ///     stage=<stage> t=<ns> sid=<hex>                         pre-start, post-start, pre-stop, pre-wait,
    ///                                                            pre-retrieve, pre-finalize, post-finalize
    ///     witness sid=<hex> t=<ns> count=<n> first=<ns> oldest=<ns> wrapped=0|1 samples=<ns>:<hash>,...
    ///     fault t=<ns> sid=<hex> reason=<text>                   something the helper did not expect
    ///
    /// `t` is `CLOCK_MONOTONIC_RAW`, the engine's own clock. A witness lists the timestamps and an FNV-1a
    /// hash of the frames (``StressHelper/framesHash(_:)``, which the test computes the same way) of the
    /// last 8 retrieved samples. `first` is the oldest timestamp of the first non-empty retrieve, and
    /// `wrapped=1` says the oldest retrieved sample is newer than it: the ring has overwritten samples.
    ///
    /// - `steady`: one session, sampling until killed, with a witness every 250 ms.
    /// - `churn`: sessions in a loop, each with a fresh id: start, run 40 to 200 ms, `stop`,
    ///   `waitUntilInactive`, retrieve (and a witness), `finalizeStorage`, then 2 ms idle. Every third
    ///   session skips the finalize, so its file stays recoverable.
    enum StressHelper {

        enum Mode: String {
            case steady
            case churn
        }

        struct Options {
            var directory: URL
            var mode: Mode
            var intervalMs: UInt32 = 10
            var bufferBytes: UInt32 = 131_073
            var depth: Int = 200
            var seed: UInt64 = 0
            var killAt: KillPoint?
            var killAfter: Int64 = 1
        }

        /// The kill points `--kill-at` names, and their `emb_test_point_t` values.
        enum KillPoint: String {
            case afterEviction = "after-eviction"
            case beforePublish = "before-publish"
            case versionUnprotected = "version-unprotected"

            var testPoint: emb_test_point_t {
                switch self {
                case .afterEviction: return EMB_TEST_POINT_RING_AFTER_EVICTION
                case .beforePublish: return EMB_TEST_POINT_RING_BEFORE_PUBLISH
                case .versionUnprotected: return EMB_TEST_POINT_STORE_VERSION_UNPROTECTED
                }
            }
        }

        /// How many of the newest samples a witness lists.
        static let witnessSampleCount = 8
        /// The parent's event pipe.
        static let eventsFD: Int32 = 3

        static func main() {
            // A parent that closed its end of the pipe early must not turn into a SIGPIPE death, which
            // the test would report as the helper dying by itself.
            signal(SIGPIPE, SIG_IGN)
            guard let options = parse(Array(CommandLine.arguments.dropFirst())) else {
                FileHandle.standardError.write(
                    Data(
                        ("usage: EmbraceProfilingStressHelper --dir <path> --mode steady|churn --interval-ms <n> --buffer-bytes <n> --depth <n> [--seed <n>]"
                            + " [--kill-at after-eviction|before-publish|version-unprotected --kill-after <n>]\n").utf8))
                exit(64)
            }

            let lo = emb_stress_marker_lo()
            let hi = emb_stress_marker_hi()
            emit("marker lo=0x\(String(lo, radix: 16)) hi=0x\(String(hi, radix: 16)) pid=\(getpid())")
            if hi <= lo {
                fault(sid: nil, "the marker's end symbol is not after the marker function")
            }
            if let point = options.killAt {
                emb_stress_kill_arm(Int32(point.testPoint.rawValue), options.killAfter)
                emb_profiling_set_test_point_hook_for_testing(emb_stress_kill_hook)
                emit("hook-armed point=\(point.rawValue) n=\(options.killAfter)")
            }

            let configuration: ProfilingConfiguration
            do {
                configuration = try ProfilingConfiguration(samplingIntervalMs: options.intervalMs, bufferCapacityBytes: options.bufferBytes)
            } catch {
                fault(sid: nil, "invalid configuration: \(error)")
            }

            DispatchQueue.global(qos: .utility).async {
                waitForMainThreadToSpin()
                var rng = HelperRandom(seed: options.seed)
                switch options.mode {
                case .steady: runSteady(options: options, configuration: configuration, rng: &rng)
                case .churn: runChurn(options: options, configuration: configuration, rng: &rng)
                }
            }

            emb_stress_marker_spin(options.depth)
        }

        // MARK: - Modes

        private static func runSteady(options: Options, configuration: ProfilingConfiguration, rng: inout HelperRandom) {
            let engine = ProfilingEngine.shared
            let sid = rng.sessionID()
            stage("pre-start", sid)
            let result = engine.start(configuration: configuration, storage: .file(directory: options.directory, sessionId: sid))
            guard result == .started else {
                fault(sid: sid, "start returned \(result)")
            }
            stage("post-start", sid)

            var first: UInt64?
            while true {
                // timed-wait: the witness cadence the spec sets (every 250 ms); the parent kills the process.
                usleep(250_000)
                witness(sid: sid, engine: engine, first: &first)
            }
        }

        private static func runChurn(options: Options, configuration: ProfilingConfiguration, rng: inout HelperRandom) {
            let engine = ProfilingEngine.shared
            var sessionNumber = 0
            while true {
                sessionNumber += 1
                let sid = rng.sessionID()
                stage("pre-start", sid)
                let result = engine.start(configuration: configuration, storage: .file(directory: options.directory, sessionId: sid))
                guard result == .started else {
                    fault(sid: sid, "start returned \(result)")
                }
                stage("post-start", sid)
                let runUs = 40_000 + UInt32(rng.next(below: 160_001))
                // timed-wait: how long this session samples (40 to 200 ms) before the helper stops it.
                usleep(runUs)

                stage("pre-stop", sid)
                engine.stop()
                stage("pre-wait", sid)
                guard engine.waitUntilInactive(timeout: 5) else {
                    fault(sid: sid, "waitUntilInactive timed out")
                }
                stage("pre-retrieve", sid)
                var first: UInt64?
                witness(sid: sid, engine: engine, first: &first)

                if sessionNumber % 3 == 0 { continue }  // left recoverable
                stage("pre-finalize", sid)
                let finalized = engine.finalizeStorage()
                guard finalized == .finalized else {
                    fault(sid: sid, "finalizeStorage returned \(finalized)")
                }
                stage("post-finalize", sid)
                // The finalize itself and the step to the next session's start take microseconds, so without
                // a pause an anchored kill almost never lands after the tombstone, and the rule that a
                // post-finalize file recovers as finalized goes unchecked.
                // timed-wait: holds the finalized state for 2 ms so kills land in it.
                usleep(2_000)
            }
        }

        // MARK: - Witness

        /// Retrieves every sample in the ring and writes a witness line for its newest samples.
        private static func witness(sid: ProfilingSessionID, engine: ProfilingEngine, first: inout UInt64?) {
            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            // An incomplete result is legal here: in steady mode the writer evicts the oldest samples while
            // the read runs, and what comes back is still valid.
            guard case let .success(samples, _) = result else {
                fault(sid: sid, "retrieveSamples returned \(result)")
            }
            let all = samples.samples
            if first == nil, let oldest = all.first?.timestamp {
                first = oldest
            }
            let oldest = all.first?.timestamp ?? 0
            let wrapped = (first.map { oldest > $0 } ?? false) ? 1 : 0
            let newest = all.suffix(witnessSampleCount).map { "\($0.timestamp):\(String(framesHash($0.frames), radix: 16))" }
            emit(
                "witness sid=\(sid.hexString) t=\(now()) count=\(all.count) first=\(first ?? 0) oldest=\(oldest) wrapped=\(wrapped) samples=\(newest.joined(separator: ","))"
            )
        }

        /// FNV-1a over each frame's 8 bytes, least significant first. The test computes the same hash.
        static func framesHash<C: Collection>(_ frames: C) -> UInt64 where C.Element == UInt {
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

        // MARK: - Events

        private static func now() -> UInt64 {
            clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        }

        private static func stage(_ name: String, _ sid: ProfilingSessionID) {
            emit("stage=\(name) t=\(now()) sid=\(sid.hexString)")
        }

        /// Reports something the helper did not expect, then parks the calling thread so the process
        /// lives on until the test kills it; the test fails the iteration on any `fault` line. A run by
        /// hand, with no parent pipe, parks until killed as well.
        private static func fault(sid: ProfilingSessionID?, _ reason: String) -> Never {
            let flat = reason.replacingOccurrences(of: "\n", with: " ")
            emit("fault t=\(now()) sid=\(sid?.hexString ?? "-") reason=\(flat)")
            while true {
                // An orphan (the parent died after the fault line) is reparented to launchd; exit then rather
                // than spin the main thread forever.
                if getppid() == 1 { _exit(1) }
                // timed-wait: parks the faulted thread until the parent kills the process, checking each second for an orphan.
                sleep(1)
            }
        }

        /// Writes one line to the parent with a single `write`, retrying only a partial write.
        private static func emit(_ line: String) {
            let bytes = Array((line + "\n").utf8)
            var offset = 0
            while offset < bytes.count {
                let written = bytes.withUnsafeBytes { buffer in
                    write(eventsFD, buffer.baseAddress! + offset, buffer.count - offset)
                }
                if written < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    // The parent died (SIGPIPE is ignored, so the write fails instead): exit rather than spin
                    // a core forever as an orphan.
                    if code == EPIPE { _exit(1) }
                    return  // EBADF: no parent pipe (run by hand); nothing to report to
                }
                offset += written
            }
        }

        private static func waitForMainThreadToSpin() {
            let deadline = now() + 5_000_000_000
            while !emb_stress_marker_is_spinning() {
                if now() > deadline {
                    fault(sid: nil, "the main thread did not reach the marker within 5 s")
                }
                // timed-wait: polls a flag the main thread sets once it is inside the marker, with a deadline.
                usleep(1_000)
            }
        }

        // MARK: - Arguments

        private static func parse(_ arguments: [String]) -> Options? {
            var values: [String: String] = [:]
            var index = 0
            while index + 1 < arguments.count {
                values[arguments[index]] = arguments[index + 1]
                index += 2
            }
            guard index == arguments.count,
                let dir = values["--dir"],
                let mode = values["--mode"].flatMap(Mode.init(rawValue:))
            else { return nil }
            var options = Options(directory: URL(fileURLWithPath: dir, isDirectory: true), mode: mode)
            if let value = values["--interval-ms"] {
                guard let parsed = UInt32(value) else { return nil }
                options.intervalMs = parsed
            }
            if let value = values["--buffer-bytes"] {
                guard let parsed = UInt32(value) else { return nil }
                options.bufferBytes = parsed
            }
            if let value = values["--depth"] {
                guard let parsed = Int(value), parsed >= 0 else { return nil }
                options.depth = parsed
            }
            if let value = values["--seed"] {
                guard let parsed = UInt64(value) else { return nil }
                options.seed = parsed
            }
            if let value = values["--kill-at"] {
                guard let point = KillPoint(rawValue: value) else { return nil }
                options.killAt = point
            }
            if let value = values["--kill-after"] {
                guard let parsed = Int64(value), parsed >= 1 else { return nil }
                options.killAfter = parsed
            }
            return options
        }
    }

    /// SplitMix64, for the helper's own draws: session ids and churn run lengths.
    struct HelperRandom {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next() -> UInt64 {
            state = state &+ 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }

        mutating func next(below bound: UInt64) -> UInt64 {
            next() % bound
        }

        mutating func sessionID() -> ProfilingSessionID {
            let a = next()
            let b = next()
            let bytes = (0..<16).map { UInt8(truncatingIfNeeded: ($0 < 8 ? a : b) >> (8 * UInt64($0 % 8))) }
            let uuid = UUID(
                uuid: (
                    bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                    bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
                ))
            return ProfilingSessionID(uuid)
        }
    }

#endif
