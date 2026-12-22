//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfiling
    import Foundation
    import ProfilingHarnessC

    /// The scenarios every app gets (harness.md, "Built-in scenarios"). `fileBacked` is not one of them: it
    /// is `-ProfStorage file` on any scenario.
    public enum BuiltInScenarios {
        public static var all: [Scenario] {
            [idle, marker, runtimeMarker, lockStorm, cpuContention, lifecycle, crashMidSession, recoverCheck, memoryPressure]
        }

        /// The main thread's slice between returns to the run loop.
        static let slice: TimeInterval = 0.006

        // MARK: idle

        public static let idle = Scenario(
            name: "idle",
            summary: "Nothing on the main thread: an idle run loop. Baseline cost.",
            assess: { assessment in
                let quality = assessment.stackQuality
                let total = max(1, quality.samplesAnalyzed)
                let waiting = Double(quality.threadStates["waiting"] ?? 0) / Double(total)
                let idleShare = quality.idleFlagShare ?? 0
                // harness.md expects TH_FLAGS_IDLE on most samples. Mach sets that flag on the kernel's idle
                // threads, so a main thread blocked in mach_msg is more likely `waiting` without it. Reported, not
                // gated, until a device run settles which one an idle main thread shows.
                return [
                    ScenarioCheck(
                        name: "idleMainThread", status: .informational,
                        detail: String(format: "idle flag on %.1f%% of samples, waiting state on %.1f%%", idleShare * 100, waiting * 100))
                ]
            },
            run: { _ in })

        // MARK: marker

        public static let marker = Scenario(
            name: "marker",
            summary: "The main thread spins in profharness_marker_spin, in 6 ms slices, for the whole run.",
            marker: .spin,
            run: { context in
                context.loopOnMain(slice: slice) { _ in
                    profharness_marker_spin(UInt32(slice * 1000))
                }
            })

        // MARK: runtimeMarker

        public static let runtimeMarker = Scenario(
            name: "runtimeMarker",
            summary: "App-driven: the app's own runtime loops on the main thread, calling profharness_marker_leaf each iteration, until profharness_is_done().",
            marker: .dutyCycle,
            appDriven: true,
            run: { _ in })

        // MARK: lockStorm

        public static let lockStorm = Scenario(
            name: "lockStorm",
            summary: "malloc/free, os_log, ObjC sends in autorelease pools, dlopen RTLD_NOLOAD, NSLock, pthread_mutex, Swift generic metadata and dispatch_sync, on main and one helper thread.",
            run: { context in startLockStorm(context) })

        // MARK: cpuContention

        public static let cpuContention = makeCPUContention { profharness_burners_start($0) }

        /// cpuContention, with the burners' start a test can replace. Fewer burners than 2x the active cores is an
        /// error: the run would not have the contention it claims.
        static func makeCPUContention(startBurners: @escaping (UInt32) -> OpaquePointer?) -> Scenario {
            Scenario(
                name: "cpuContention",
                summary: "lockStorm, while 2x the active core count threads burn CPU at USER_INTERACTIVE.",
                run: { context in
                    let requested = UInt32(2 * ProcessInfo.processInfo.activeProcessorCount)
                    let burners = startBurners(requested)
                    let started = profharness_burners_count(burners)
                    context.setDetail("burnerThreads", String(started))
                    if started < requested {
                        context.recordError("only \(started) of \(requested) burner threads started, so the CPU was not contended as the scenario requires")
                    }
                    context.addTeardown { profharness_burners_stop(burners) }
                    startLockStorm(context)
                })
        }

        // MARK: lifecycle

        public static let lifecycle = Scenario(
            name: "lifecycle",
            summary: "Busy main thread, while other threads loop through start, pause, resume, retrieve, flush, stop, waitUntilInactive and finalize.",
            engineUse: .scenario,
            run: { context in LifecycleScenario(context: context).start() })

        // MARK: crashMidSession

        public static let crashMidSession = Scenario(
            name: "crashMidSession",
            summary: "Samples file-backed, then kills itself at a random moment (SIGKILL, or abort() with -ProfCrashKind abort). Run recoverCheck next.",
            requiresFileStorage: true,
            run: { context in
                context.loopOnMain(slice: slice) { _ in
                    profharness_marker_spin(UInt32(slice * 1000))
                }
                let delay = context.random(in: 0.2...0.9) * context.options.durationSeconds
                context.setDetail("killAfterSeconds", String(format: "%.3f", delay))
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    context.terminate(context.options.crashKind)
                }
            })

        // MARK: recoverCheck

        public static let recoverCheck = Scenario(
            name: "recoverCheck",
            summary: "Lists, recovers and deletes previous sessions, checks recovery invariants, and sweeps the directory for files left behind.",
            engineUse: .none,
            run: { context in
                context.startThread(name: "recover", qos: .utility) { context in
                    RecoveryCheck(context: context).run()
                    context.finish()
                }
            })

        // MARK: memoryPressure

        public static let memoryPressure = Scenario(
            name: "memoryPressure",
            summary: "Allocates and touches memory on the main thread until the first memory warning (or a cap), then holds it.",
            run: { context in MemoryPressureScenario(context: context).start() })

        // MARK: - Workloads

        /// Generic types whose metadata the storm asks the Swift runtime for.
        struct StormBox<T> {
            let value: T
        }

        /// One round of the Swift half of lockStorm, then the C half.
        static func lockStormStep(_ iteration: UInt64, lock: NSLock) {
            autoreleasepool {
                let text = NSString(format: "storm %llu", iteration)
                let array = NSMutableArray()
                array.add(text)
                array.add(NSNumber(value: iteration))
                array.add(NSDate())
                _ = array.componentsJoined(by: ",")
                _ = (text.mutableCopy() as? NSMutableString)?.appending("!")
            }
            lock.lock()
            lock.unlock()
            switch iteration % 3 {
            case 0: _ = String(describing: StormBox<[Int: String]>.self)
            case 1: _ = String(describing: StormBox<Set<UInt64>>.self)
            default: _ = String(describing: StormBox<(Int, [Double])>.self)
            }
            profharness_lock_storm_step(iteration)
        }

        static func startLockStorm(_ context: ScenarioContext) {
            let lock = NSLock()
            var mainIterations: UInt64 = 0
            context.loopOnMain(slice: slice) { deadline in
                repeat {
                    lockStormStep(mainIterations, lock: lock)
                    mainIterations += 1
                } while profharness_now_ns() < deadline
            }
            context.startThread(name: "storm") { context in
                var iteration: UInt64 = 0
                while !context.isFinished {
                    lockStormStep(iteration, lock: lock)
                    iteration += 1
                }
                context.setDetail("helperIterations", String(iteration))
            }
            context.addTeardown {
                DispatchQueue.main.sync { context.setDetail("mainIterations", String(mainIterations)) }
            }
        }
    }

    // MARK: - lifecycle

    /// lifecycle: the engine's whole API from several threads at once, every result checked against the ones
    /// `USAGE.md` allows in the state the engine was in.
    ///
    /// Only the cycle thread starts and stops the engine, so it knows when the engine is certainly up (between a
    /// `start` that returned `.started` and its `stop`) and certainly down (between a `waitUntilInactive` that
    /// returned true and the next `start`). It publishes that as a phase with a sequence number; another thread
    /// reads the phase before and after a call, and judges the result only when the same phase held throughout.
    final class LifecycleScenario {
        /// What the cycle thread knows of the engine.
        enum Phase: UInt64 {
            /// Between calls whose outcome decides it: nothing is judged.
            case changing = 0
            /// A session this scenario started is starting or running.
            case up = 1
            /// The engine is inactive and nothing will start it until the cycle thread does.
            case down = 2
        }

        let context: ScenarioContext
        let engine = ProfilingEngine.shared
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        private var sessionIds: Set<ProfilingSessionID> = []
        private var finalizedIds: Set<ProfilingSessionID> = []
        /// `sequence << 2 | Phase.rawValue`, written by the cycle thread only.
        private let phase = profharness_atomic_create(0)!
        private var sequence: UInt64 = 0
        private let everStarted = profharness_atomic_create(0)!

        init(context: ScenarioContext) {
            self.context = context
        }

        deinit {
            profharness_atomic_destroy(phase)
            profharness_atomic_destroy(everStarted)
        }

        func start() {
            var mainWork: UInt64 = 0
            context.loopOnMain(slice: BuiltInScenarios.slice) { deadline in
                repeat {
                    var values = [UInt64](repeating: mainWork, count: 64)
                    for index in values.indices { values[index] = values[index] &* 31 &+ UInt64(index) }
                    mainWork &+= values.reduce(0, &+) & 1
                } while profharness_now_ns() < deadline
            }
            context.startThread(name: "lifecycle.cycle") { [self] context in
                while !context.isFinished { cycle() }
                setPhase(.changing)
            }
            context.startThread(name: "lifecycle.toggle") { [self] context in
                while !context.isFinished {
                    let pausing = context.random(in: 0...1) == 0
                    let (result, held) = during { pausing ? engine.pause() : engine.resume() }
                    let name = pausing ? "pause" : "resume"
                    count("\(name):\(result)")
                    if let held, !Self.isAllowed(pauseOrResume: result, phase: held) {
                        context.recordViolation(.resultAllowed, source: "lifecycle \(name)", "\(name)() returned \(result) with the engine \(held)")
                    }
                    profharness_sleep_ns(context.random(in: 1_000_000...5_000_000))
                }
            }
            context.startThread(name: "lifecycle.reader") { [self] context in
                while !context.isFinished {
                    retrieve(source: "reader")
                    let flush = engine.flush()
                    count("flush:\(flush)")
                    let started = profharness_atomic_load(everStarted) != 0
                    if !Self.isAllowed(flush: flush, storage: context.storage, afterAStart: started) {
                        context.recordViolation(.resultAllowed, source: "lifecycle flush", "flush() returned \(flush) with \(context.storage) storage")
                    }
                    _ = engine.state
                    _ = engine.isActive
                    _ = engine.isCapturing
                    _ = engine.statistics
                    profharness_sleep_ns(context.random(in: 5_000_000...30_000_000))
                }
            }
            context.addTeardown { [self] in tearDown() }
        }

        private func setPhase(_ value: Phase) {
            sequence += 1
            profharness_atomic_store(phase, sequence << 2 | value.rawValue)
        }

        /// Runs `call`, and returns its result with the phase that held from before it to after it (nil when the
        /// phase changed or was `changing`).
        private func during<T>(_ call: () -> T) -> (T, Phase?) {
            let before = profharness_atomic_load(phase)
            let result = call()
            let after = profharness_atomic_load(phase)
            guard before == after, let held = Phase(rawValue: before & 3), held != .changing else { return (result, nil) }
            return (result, held)
        }

        private func cycle() {
            let storage: ProfilingStorage = context.storage == .file ? context.newFileStorage() : .inMemory
            if case let .file(_, sessionId) = storage { record(sessionId: sessionId, finalized: false) }
            setPhase(.changing)
            let result = engine.start(configuration: context.configuration, storage: storage, paused: context.random(in: 0...1) == 0)
            count("start:\(Self.name(result))")
            if !Self.isAllowed(result) {
                context.recordViolation(.resultAllowed, source: "lifecycle start", "start returned \(result)")
            }
            let started: Bool
            if case .started = result {
                started = true
                profharness_atomic_store(everStarted, 1)
                setPhase(.up)
            } else {
                started = false
            }
            let busyUntil = profharness_now_ns() + context.random(in: 5_000_000...100_000_000)
            while profharness_now_ns() < busyUntil && !context.isFinished {
                profharness_sleep_ns(2_000_000)
            }
            retrieve(source: "cycle")
            setPhase(.changing)
            engine.stop()
            let inactive = engine.waitUntilInactive(timeout: 2)
            count("waitUntilInactive:\(inactive)")
            if inactive {
                setPhase(.down)
            } else {
                context.recordViolation(.resultAllowed, source: "lifecycle waitUntilInactive", "the engine was still active 2 s after stop()")
            }
            if context.storage == .file {
                let finalize = engine.finalizeStorage()
                count("finalize:\(finalize)")
                if !Self.isAllowed(finalize: finalize, started: started, inactive: inactive) {
                    context.recordViolation(
                        .resultAllowed, source: "lifecycle finalize", "finalizeStorage returned \(finalize) (started: \(started), inactive: \(inactive))")
                }
                if started, finalize == .finalized, case let .file(_, sessionId) = storage { record(sessionId: sessionId, finalized: true) }
            }
        }

        private func retrieve(source: String) {
            let readAt = profharness_now_ns()
            let result = engine.retrieveSamples(from: 0, through: readAt)
            switch result {
            case let .success(samples, isComplete):
                count("retrieve:success")
                context.checkSamples(
                    [HarnessSample](samples), isComplete: isComplete, expectComplete: nil, window: 0...readAt,
                    maxFrames: Int(context.configuration.maxFramesPerSample), source: "lifecycle \(source) retrieve")
            case .busy: count("retrieve:busy")
            case .notStarted: count("retrieve:notStarted")
            case .faulted, .corrupt:
                count("retrieve:\(result)")
                context.recordViolation(.resultAllowed, source: "lifecycle \(source) retrieve", "retrieveSamples returned \(result)")
            }
        }

        private func tearDown() {
            engine.stop()
            let inactive = engine.waitUntilInactive(timeout: 5)
            if !inactive { context.recordError("lifecycle: the engine was still active 5 s after its last stop()") }
            if context.storage == .file {
                let finalize = engine.finalizeStorage()
                count("finalize:\(finalize)")
                if !Self.isAllowed(finalizeAtTeardown: finalize, inactive: inactive) {
                    context.recordViolation(.resultAllowed, source: "lifecycle teardown finalize", "finalizeStorage returned \(finalize)")
                }
                // Delete every session this run created; a finalized one must not be listed as recoverable. The
                // engine never lists its current session's file, so that one is removed directly.
                lock.lock()
                let ours = sessionIds
                let finalized = finalizedIds
                lock.unlock()
                if let handles = RecoveryCheck.listSessions(in: context.sessionsDirectory, context: context, source: "lifecycle teardown") {
                    for handle in handles where ours.contains(handle.sessionId) {
                        if handle.status == .recoverable && finalized.contains(handle.sessionId) {
                            context.recordViolation(.sessionFiles, source: "lifecycle", "session \(handle.sessionId) was finalized but is listed recoverable")
                        }
                        let deleted = engine.delete(handle)
                        if deleted != .deleted && deleted != .alreadyGone {
                            context.recordViolation(.sessionFiles, source: "lifecycle teardown", "delete returned \(deleted)")
                        }
                    }
                }
                for id in ours {
                    RecoveryCheck.removeIfPresent(context.sessionsDirectory.appendingPathComponent(id.hexString + ".embprof"), context: context)
                }
            }
            lock.lock()
            let summary = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            lock.unlock()
            context.setDetail("calls", summary)
        }

        private func count(_ key: String) {
            lock.lock()
            counts[key, default: 0] += 1
            lock.unlock()
        }

        private func record(sessionId: ProfilingSessionID, finalized: Bool) {
            lock.lock()
            if finalized { finalizedIds.insert(sessionId) } else { sessionIds.insert(sessionId) }
            lock.unlock()
        }

        // MARK: What USAGE.md allows

        /// The start results `USAGE.md` section 4 allows while other threads drive the engine; the rest mean a
        /// fault, a resource problem or a bug.
        static func isAllowed(_ result: ProfilingEngine.StartResult) -> Bool {
            switch result {
            case .started, .alreadyActive, .busy, .previousSessionStopping, .configMismatch: return true
            case .resourceAllocationFailed, .storageSetupFailed, .samplerStartFailed, .faulted, .notSupported: return false
            }
        }

        /// `pause()` and `resume()` return true exactly when the engine is starting or running (section 5).
        static func isAllowed(pauseOrResume result: Bool, phase: Phase) -> Bool {
            switch phase {
            case .up: return result
            case .down: return !result
            case .changing: return true
            }
        }

        /// `flush()` (section 7.2): `.busy` whenever the gate is contended; otherwise `.notFileBacked` in memory
        /// and `.flushed` with a file. Before the scenario's first start an earlier run's store may still be
        /// there, or none, so anything goes.
        static func isAllowed(flush result: ProfilingEngine.FlushResult, storage: StorageKind, afterAStart: Bool) -> Bool {
            guard afterAStart else { return true }
            switch result {
            case .busy: return true
            case .notFileBacked: return storage == .memory
            case .flushed: return storage == .file
            }
        }

        /// `finalizeStorage()` in a cycle (section 7.3). After a start that returned `.started` and a wait that
        /// saw the engine inactive: `.finalized`, or `.busy`. If the wait timed out, `.stillActive` too, or
        /// `.finalized` if the worker exited since. Without a start of its own it finalizes the previous
        /// session's store again, or finds none. `.faulted` and `.writeFailed` are never allowed.
        static func isAllowed(finalize result: ProfilingEngine.FinalizeResult, started: Bool, inactive: Bool) -> Bool {
            switch result {
            case .finalized, .busy: return true
            case .stillActive: return !inactive
            case .notFileBacked: return !started
            case .faulted, .writeFailed: return false
            }
        }

        /// The last `finalizeStorage()`, after every thread has ended.
        static func isAllowed(finalizeAtTeardown result: ProfilingEngine.FinalizeResult, inactive: Bool) -> Bool {
            switch result {
            case .finalized, .notFileBacked, .busy: return true
            case .stillActive: return !inactive
            case .faulted, .writeFailed: return false
            }
        }

        static func name(_ result: ProfilingEngine.StartResult) -> String {
            switch result {
            case .started: return "started"
            case .alreadyActive: return "alreadyActive"
            case .busy: return "busy"
            case .previousSessionStopping: return "previousSessionStopping"
            case .configMismatch: return "configMismatch"
            case .resourceAllocationFailed: return "resourceAllocationFailed"
            case .storageSetupFailed: return "storageSetupFailed"
            case .samplerStartFailed: return "samplerStartFailed"
            case .faulted: return "faulted"
            case .notSupported: return "notSupported"
            }
        }
    }

    // MARK: - crashMidSession / recoverCheck

    /// What crashMidSession leaves beside its session file for recoverCheck: `<session id>.expect.json`.
    struct CrashExpectation: Codable, Equatable {
        static let suffix = ".expect.json"

        var sessionId: String
        var sessionStartNs: UInt64
        var killAtNs: UInt64
        var samplingIntervalMs: UInt32
        var maxFramesPerSample: UInt32
        var crashKind: CrashKind
        /// Samples the engine had written when the report was taken, just before the kill.
        var samplesWrittenBeforeKill: UInt64

        /// Writes `<session id>.expect.json` into `directory`.
        func write(in directory: URL) throws {
            try JSONEncoder().encode(self).write(to: directory.appendingPathComponent(sessionId + Self.suffix), options: .atomic)
        }
    }

    /// recoverCheck: lists, recovers and deletes previous sessions, then sweeps the directory. A listing or a
    /// directory read that fails is an error, which fails the run: a check that could not look must not pass.
    struct RecoveryCheck {
        let context: ScenarioContext
        let engine = ProfilingEngine.shared
        /// `ProfilingEngine.recoverableSessions(in:)`; a test replaces it.
        var listSessions: (URL) throws -> [RecoverableSession] = { try ProfilingEngine.shared.recoverableSessions(in: $0) }
        /// The directory's entries, nil when it does not exist; a test replaces it.
        var listDirectory: (URL) throws -> [String]? = RecoveryCheck.contentsIfPresent
        var busyRetryDelayNs: UInt64 = 100_000_000

        func run() {
            let directory = context.sessionsDirectory
            var expectations: [String: CrashExpectation] = [:]
            let before: [String]
            do {
                before = try listDirectory(directory) ?? []
            } catch {
                context.recordError("could not read \(directory.path) for crashMidSession's sidecars: \(error)")
                return
            }
            for name in before where name.hasSuffix(CrashExpectation.suffix) {
                let url = directory.appendingPathComponent(name)
                do {
                    let expectation = try JSONDecoder().decode(CrashExpectation.self, from: Data(contentsOf: url))
                    expectations[expectation.sessionId] = expectation
                } catch {
                    context.recordError("unreadable sidecar \(name): \(error)")
                }
            }

            guard
                let handles = Self.listSessions(
                    in: directory, context: context, source: "recoverCheck", retryDelayNs: busyRetryDelayNs, list: listSessions)
            else { return }

            var recovered = 0
            var finalized = 0
            var samples = 0
            for handle in handles {
                let id = handle.sessionId.hexString
                let source = "recovery \(id)"
                let expectation = expectations.removeValue(forKey: id)
                switch engine.recover(handle) {
                case let .recovered(result, isComplete):
                    recovered += 1
                    samples += result.samples.count
                    check(result: [HarnessSample](result), isComplete: isComplete, expectation: expectation, source: source)
                case .finalized:
                    finalized += 1
                    if expectation != nil {
                        context.recordViolation(.sessionFiles, source: source, "crashMidSession's session is finalized, expected recoverable")
                    }
                case let .unreadable(failure):
                    context.recordViolation(.resultAllowed, source: source, "recover returned unreadable(\(failure))")
                }
                let deleted = engine.delete(handle)
                if deleted != .deleted && deleted != .alreadyGone {
                    context.recordViolation(.sessionFiles, source: source, "delete returned \(deleted)")
                }
            }
            for (id, _) in expectations {
                context.recordViolation(.sessionFiles, source: "recovery \(id)", "crashMidSession left this session, but it was not listed")
            }

            // The raw sweep: anything still here was hidden from the API (README, "Findings from planning").
            let after: [String]
            do {
                after = try listDirectory(directory) ?? []
            } catch {
                context.recordError("could not sweep \(directory.path) for files the API did not list: \(error)")
                return
            }
            var leftBehind: [String] = []
            for name in after {
                if name.hasSuffix(CrashExpectation.suffix) {
                    Self.removeIfPresent(directory.appendingPathComponent(name), context: context)
                } else {
                    leftBehind.append(name)
                }
            }
            let unlistedSessions = leftBehind.filter { $0.hasSuffix(".embprof") }
            if !unlistedSessions.isEmpty {
                let names = unlistedSessions.prefix(5).joined(separator: ", ")
                context.recordViolation(.sessionFiles, source: "directory sweep", "\(unlistedSessions.count) .embprof file(s) the API did not list: \(names)")
            }
            context.setDetail("listedSessions", String(handles.count))
            context.setDetail("recoveredSessions", String(recovered))
            context.setDetail("finalizedSessions", String(finalized))
            context.setDetail("recoveredSamples", String(samples))
            context.setDetail("unlistedFiles", String(leftBehind.count))
        }

        /// The sessions in `directory`, retrying while the engine's gate is busy (10 tries). A listing that
        /// throws, or stays busy, is recorded as an error and returns nil.
        static func listSessions(
            in directory: URL, context: ScenarioContext, source: String, attempts: Int = 10, retryDelayNs: UInt64 = 100_000_000,
            list: (URL) throws -> [RecoverableSession] = { try ProfilingEngine.shared.recoverableSessions(in: $0) }
        ) -> [RecoverableSession]? {
            for attempt in 1...max(1, attempts) {
                do {
                    return try list(directory)
                } catch RecoveryListError.busy {
                    if attempt < attempts { profharness_sleep_ns(retryDelayNs) }
                } catch {
                    context.recordError("\(source): recoverableSessions failed: \(error)")
                    return nil
                }
            }
            context.recordError("\(source): recoverableSessions stayed busy for \(attempts) tries")
            return nil
        }

        /// The names in `directory`; nil when it does not exist (nothing was ever written there). Throws when it
        /// cannot be read, or is not a directory.
        static func contentsIfPresent(_ directory: URL) throws -> [String]? {
            var isDirectory: ObjCBool = false
            if !FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) { return nil }
            return try FileManager.default.contentsOfDirectory(atPath: directory.path)
        }

        /// Removes `url`; a file already gone is fine, any other failure is an error (a file left behind confuses
        /// the next recoverCheck).
        static func removeIfPresent(_ url: URL, context: ScenarioContext) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch CocoaError.fileNoSuchFile {
                return
            } catch {
                context.recordError("could not remove \(url.lastPathComponent): \(error)")
            }
        }

        private func check(result: [HarnessSample], isComplete: Bool, expectation: CrashExpectation?, source: String) {
            guard let expectation else {
                // A session nobody described: only the invariants that need no expectation.
                context.checkSamples(result, isComplete: isComplete, expectComplete: nil, window: 0...UInt64.max, maxFrames: 1024, source: source)
                return
            }
            // A kill lands after the last committed record, so an ordinary crash recovers completely
            // (USAGE.md 7.4). The window allows one second past the kill for the time the report took.
            context.checkSamples(
                result, isComplete: isComplete, expectComplete: true,
                window: expectation.sessionStartNs...(expectation.killAtNs + 1_000_000_000),
                maxFrames: Int(expectation.maxFramesPerSample), source: source)
            // Without a wrap, everything written before the report must be there.
            let intervalNs = UInt64(expectation.samplingIntervalMs) * 1_000_000
            let wrapped = (result.first?.timestamp ?? 0) > expectation.sessionStartNs + 3 * intervalNs
            if !wrapped && UInt64(result.count) < expectation.samplesWrittenBeforeKill {
                context.recordViolation(
                    .sampleCount, source: source, "recovered \(result.count) samples, the engine had written \(expectation.samplesWrittenBeforeKill) before the kill")
            }
        }
    }

    // MARK: - memoryPressure

    /// memoryPressure: allocates and touches memory on the main thread until the first memory warning, then
    /// holds it while sampling goes on.
    final class MemoryPressureScenario {
        static let chunkBytes = 4 << 20
        /// Where there's no memory warning to wait for (simulators, macOS), stop here.
        static let capBytes = 1 << 30
        /// On a device, stop once this little is left, warning or not, so the run ends with a report.
        static let deviceFloorBytes: UInt64 = 96 << 20

        let context: ScenarioContext
        private var chunks: [UnsafeMutableRawPointer] = []
        private var holding = false
        private var source: DispatchSourceMemoryPressure?
        private var samplesAtHold: UInt64 = 0

        init(context: ScenarioContext) {
            self.context = context
        }

        func start() {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler { [self] in hold(reason: "memory warning") }
            source.resume()
            self.source = source

            context.loopOnMain(slice: BuiltInScenarios.slice) { [self] deadline in
                while !holding && profharness_now_ns() < deadline {
                    guard let chunk = malloc(Self.chunkBytes) else {
                        hold(reason: "malloc failed")
                        break
                    }
                    memset(chunk, 0xA5, Self.chunkBytes)
                    chunks.append(chunk)
                    if chunks.count * Self.chunkBytes >= Self.capBytes {
                        hold(reason: "cap")
                    } else if let available = HarnessEnvironment.availableMemoryBytes(), available < Self.deviceFloorBytes {
                        hold(reason: "available memory floor")
                    }
                }
            }
            context.addTeardown { [self] in
                let samplesAtEnd = ProfilingEngine.shared.statistics.samplesWritten
                DispatchQueue.main.sync {
                    self.source?.cancel()
                    let allocated = chunks.count * Self.chunkBytes
                    for chunk in chunks { free(chunk) }
                    chunks = []
                    context.setDetail("allocatedMB", String(allocated >> 20))
                    if holding {
                        let grew = samplesAtEnd > samplesAtHold
                        context.addCheck(
                            "samplingContinues", grew ? .pass : .fail,
                            "\(samplesAtHold) samples written at the hold, \(samplesAtEnd) at the end")
                    } else {
                        context.addCheck("samplingContinues", .informational, "the run ended before the allocation stopped")
                    }
                }
            }
        }

        /// Main thread only.
        private func hold(reason: String) {
            guard !holding else { return }
            holding = true
            samplesAtHold = ProfilingEngine.shared.statistics.samplesWritten
            context.setDetail("holdReason", reason)
            context.setDetail("footprintAtHoldMB", String(HarnessEnvironment.footprintBytes() >> 20))
        }
    }
#endif
