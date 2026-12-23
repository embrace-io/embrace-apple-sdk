//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfiling
    import Foundation
    import ProfilingHarnessC

    /// A scenario: what the main thread (and any helper threads) do while the engine samples.
    ///
    /// An app adds its own by passing them to ``ScenarioRunner``. Every scenario that keeps the main thread
    /// busy must return to the run loop at least every 8 ms, so the watchdog's pings are answered and a
    /// missing reply means something; ``ScenarioContext/loopOnMain(slice:_:)`` does that for you.
    public struct Scenario {
        /// Who drives the engine during the run.
        public enum EngineUse: Sendable {
            /// The runner starts it before the scenario, retrieves incrementally, and stops it at the end.
            case runner
            /// The scenario starts, stops and retrieves itself (lifecycle); the runner only stops it at the end.
            case scenario
            /// No sampling (recoverCheck).
            case none
        }

        /// How the marker check (README criterion 5) applies.
        public enum MarkerExpectation: Sendable {
            case none
            /// The main thread spins in `profharness_marker_spin`; judged like `dutyCycle`, since the run loop still
            /// turns between spins.
            case spin
            /// The app's runtime calls `profharness_marker_leaf` from its own loop: the hit rate is compared with
            /// the measured share of time inside the marker (its duty cycle).
            case dutyCycle
        }

        public let name: String
        public let summary: String
        public var engineUse: EngineUse
        public var marker: MarkerExpectation
        /// The app, not the runner, drives the main thread (runtimeMarker): it loops until
        /// `profharness_is_done()` or ``ScenarioRunner/isFinished``.
        public var appDriven: Bool
        /// Always file-backed, whatever `-ProfStorage` says (crashMidSession).
        public var requiresFileStorage: Bool
        /// The runner keeps every distinct stack of the run (``StackCollector``), so the report gets the async-frame
        /// split (``AsyncFramesReport``) and ``assess`` can read whole stacks (``ScenarioAssessment/stacks``).
        public var collectsStacks: Bool
        /// The runner keeps every retrieved sample's timestamp, flags and thread state (``SampleTimeCollector``), so
        /// ``assess`` can match samples to moments of the run (``ScenarioAssessment/sampleTimes``).
        public var collectsSampleTimes: Bool
        /// The keys of `-ProfScenarioOptions` the scenario reads (``HarnessOptions/scenarioOptions``). Any other key
        /// fails the run before it starts, so a mistyped option is never silently ignored.
        public var optionKeys: Set<String>
        /// Called once on the main thread when the run starts (after the engine started, for `.runner`).
        public var run: (ScenarioContext) -> Void
        /// Called after the run, off the main thread, to add scenario-specific checks from the run's numbers. It may
        /// still record details (``ScenarioContext/setDetail(_:_:)``); the report reads them after it.
        public var assess: ((ScenarioAssessment) -> [ScenarioCheck])?

        public init(
            name: String, summary: String, engineUse: EngineUse = .runner, marker: MarkerExpectation = .none, appDriven: Bool = false,
            requiresFileStorage: Bool = false, collectsStacks: Bool = false, collectsSampleTimes: Bool = false, optionKeys: Set<String> = [],
            assess: ((ScenarioAssessment) -> [ScenarioCheck])? = nil, run: @escaping (ScenarioContext) -> Void
        ) {
            self.name = name
            self.summary = summary
            self.engineUse = engineUse
            self.marker = marker
            self.appDriven = appDriven
            self.requiresFileStorage = requiresFileStorage
            self.collectsStacks = collectsStacks
            self.collectsSampleTimes = collectsSampleTimes
            self.optionKeys = optionKeys
            self.assess = assess
            self.run = run
        }
    }

    /// The run's numbers, for ``Scenario/assess``.
    public struct ScenarioAssessment {
        public let statistics: EngineStatisticsReport?
        public let stackQuality: StackQualityReport
        public let footprint: FootprintReport
        public let context: ScenarioContext
        /// The run's distinct stacks, when the scenario collects them (``Scenario/collectsStacks``).
        public var stacks: CollectedStacks?
        /// The watchdog's pings and events, as the report has them.
        public var watchdog: WatchdogReport?
        /// Every retrieved sample's timestamp, flags and thread state, in order, when the scenario collects them
        /// (``Scenario/collectsSampleTimes``). Nil otherwise, and when the engine was off.
        public var sampleTimes: SampleTimeCollector?
    }

    /// What a scenario can use while it runs. Thread-safe: its state is behind a lock or atomic, so Swift 6 code may
    /// share it across isolation domains.
    public final class ScenarioContext: @unchecked Sendable {
        /// The longest a main-thread slice may run before returning to the run loop.
        public static let maximumMainSlice: TimeInterval = 0.008

        public let options: HarnessOptions
        public let configuration: ProfilingConfiguration
        /// The storage the runner started the engine with, or that a `.scenario` scenario should use (a fresh
        /// session id for each file-backed start: ``newFileStorage()``).
        public let storage: StorageKind
        /// Where file-backed sessions, and crashMidSession's sidecars, live.
        public let sessionsDirectory: URL
        /// The seed of ``random``.
        public let seed: UInt64
        /// The run's start (`profharness_now_ns()`, the clock of the samples' timestamps), from which the report counts
        /// its seconds (watchdog events, the thermal timeline).
        public let runStartNs: UInt64

        let finishedFlag = profharness_atomic_create(0)!
        private let lock = NSLock()
        private var generator: SplitMix64
        private var teardowns: [() -> Void] = []
        private let threads = DispatchGroup()
        private var details: [String: String] = [:]
        private var checks: [ScenarioCheck] = []
        private var log = InvariantLog()
        private var errors: [String] = []
        private var notes: [String: Double] = [:]
        weak var runner: ScenarioRunner?

        init(
            options: HarnessOptions, configuration: ProfilingConfiguration, storage: StorageKind, sessionsDirectory: URL, seed: UInt64,
            runStartNs: UInt64 = profharness_now_ns()
        ) {
            self.options = options
            self.configuration = configuration
            self.storage = storage
            self.sessionsDirectory = sessionsDirectory
            self.seed = seed
            self.runStartNs = runStartNs
            self.generator = SplitMix64(seed: seed)
        }

        /// The engine samples this run: false with `-ProfEngine off`, where the runner never starts it.
        public var engineIsOn: Bool { options.engine == .on }

        deinit {
            profharness_atomic_destroy(finishedFlag)
        }

        /// True once the run's duration is over or ``finish()`` was called: every loop stops.
        public var isFinished: Bool { profharness_atomic_load(finishedFlag) != 0 }

        /// Ends the run now, before its duration (recoverCheck, when it has nothing left to do).
        public func finish() {
            runner?.requestFinish()
        }

        /// Ends the run by killing the process (crashMidSession): the runner writes the report, leaves the
        /// file-backed session unfinalized, then sends `SIGKILL` or calls `abort()`.
        public func terminate(_ kind: CrashKind) {
            runner?.terminate(kind)
        }

        /// A uniformly distributed integer in `range`, from the run's seeded generator.
        public func random(in range: ClosedRange<UInt64>) -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            let span = range.upperBound &- range.lowerBound
            if span == UInt64.max { return generator.next() }
            return range.lowerBound + generator.next() % (span + 1)
        }

        /// A uniformly distributed number in `range`.
        public func random(in range: ClosedRange<Double>) -> Double {
            let unit = Double(random(in: 0...(UInt64(1) << 53))) / Double(UInt64(1) << 53)
            return range.lowerBound + unit * (range.upperBound - range.lowerBound)
        }

        /// A file-backed storage with a fresh session id in ``sessionsDirectory``.
        public func newFileStorage() -> ProfilingStorage {
            .file(directory: sessionsDirectory, sessionId: .random())
        }

        // MARK: Work

        /// Runs `body` on the main thread over and over until the run finishes, returning to the run loop
        /// between calls. `body` gets the monotonic deadline (`profharness_now_ns()`) its slice must end by;
        /// `slice` is capped at 8 ms.
        public func loopOnMain(slice: TimeInterval = 0.006, _ body: @escaping (_ deadlineNs: UInt64) -> Void) {
            let sliceNs = UInt64(min(slice, Self.maximumMainSlice) * 1e9)
            func step() {
                guard !isFinished else { return }
                body(profharness_now_ns() + sliceNs)
                DispatchQueue.main.async(execute: step)
            }
            DispatchQueue.main.async(execute: step)
        }

        /// Runs `body` on a new thread; the runner waits for it (up to 10 s) before it stops the engine.
        /// `body` should return soon after ``isFinished`` turns true.
        public func startThread(name: String, qos: QualityOfService = .default, _ body: @escaping (ScenarioContext) -> Void) {
            threads.enter()
            let thread = Thread { [self] in
                body(self)
                self.threads.leave()
            }
            thread.name = "com.embrace.profharness.\(name)"
            thread.qualityOfService = qos
            thread.start()
        }

        /// Runs `body` after the run's threads finished and before the engine stops, off the main thread.
        public func addTeardown(_ body: @escaping () -> Void) {
            lock.lock()
            teardowns.append(body)
            lock.unlock()
        }

        // MARK: Recording

        /// A fact for the report's `scenarioDetails`.
        public func setDetail(_ key: String, _ value: String) {
            lock.lock()
            details[key] = value
            lock.unlock()
        }

        /// A scenario-specific check for the report.
        public func addCheck(_ name: String, _ status: CheckStatus, _ detail: String) {
            lock.lock()
            checks.append(ScenarioCheck(name: name, status: status, detail: detail))
            lock.unlock()
        }

        /// An invariant violation the scenario found itself.
        public func recordViolation(_ check: InvariantCheck, source: String, _ detail: String) {
            lock.lock()
            log.record(check, source: source, detail)
            lock.unlock()
        }

        /// A problem that kept the scenario from doing its job.
        public func recordError(_ message: String) {
            lock.lock()
            errors.append(message)
            lock.unlock()
        }

        /// Runs the per-result invariants on a result the scenario retrieved or recovered itself.
        public func checkSamples(_ samples: [HarnessSample], isComplete: Bool, expectComplete: Bool?, window: ClosedRange<UInt64>, maxFrames: Int, source: String) {
            var local = InvariantLog()
            ResultInvariants.check(samples, isComplete: isComplete, expectComplete: expectComplete, window: window, maxFrames: maxFrames, source: source, into: &local)
            lock.lock()
            log.merge(local)
            lock.unlock()
        }

        /// A named moment (seconds from the run's start), for the runner's own checks.
        func setNote(_ key: String, _ value: Double) {
            lock.lock()
            notes[key] = value
            lock.unlock()
        }

        func note(_ key: String) -> Double? {
            lock.lock()
            defer { lock.unlock() }
            return notes[key]
        }

        // MARK: Runner

        func markFinished() {
            profharness_atomic_store(finishedFlag, 1)
        }

        /// Waits for the scenario's threads, then runs its teardowns. Returns false if a thread did not end.
        func waitForThreadsAndTearDown(timeout: TimeInterval = 10) -> Bool {
            let ended = threads.wait(timeout: .now() + timeout) == .success
            lock.lock()
            let pending = teardowns
            teardowns = []
            lock.unlock()
            for teardown in pending { teardown() }
            return ended
        }

        var collected: (details: [String: String], checks: [ScenarioCheck], log: InvariantLog, errors: [String]) {
            lock.lock()
            defer { lock.unlock() }
            return (details, checks, log, errors)
        }
    }

    /// A small, fast, seedable generator (SplitMix64), so a run's random choices repeat with its seed.
    struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
#endif
