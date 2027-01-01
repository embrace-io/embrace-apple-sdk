//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfiling
    import Foundation
    import ProfilingHarnessC

    /// A finished run.
    public struct RunOutcome {
        public let report: HarnessReport
        /// The report as one line of JSON, as printed after `PROFHARNESS_REPORT `.
        public let json: String
        /// Where the report was written; nil if writing failed (the failure is in `report.errors`).
        public let fileURL: URL?
    }

    /// Why a run could not start.
    public enum ScenarioRunnerError: Error, Equatable, CustomStringConvertible {
        case noScenario
        case unknownScenario(String)
        /// Another run is in progress in this process; the engine samples one session at a time.
        case runInProgress

        public var description: String {
            switch self {
            case .noScenario: return "no scenario named"
            case let .unknownScenario(name): return "unknown scenario '\(name)'"
            case .runInProgress: return "a run is already in progress"
            }
        }
    }

    /// What a test replaces to make the runner see a misbehaving engine or scenario, or to survive
    /// crashMidSession. The defaults are the real thing.
    struct RunnerHooks {
        /// `ProfilingEngine.waitUntilInactive(timeout:)`, after the runner's stop.
        var waitUntilInactive: (TimeInterval) -> Bool = { ProfilingEngine.shared.waitUntilInactive(timeout: $0) }
        /// How long the runner waits for the scenario's threads at the end.
        var threadJoinTimeout: TimeInterval = 10
        /// `HarnessEnvironment.thermalState`, which a test can't raise.
        var thermalState: () -> ThermalStateName = { HarnessEnvironment.thermalState }
        /// crashMidSession's way of dying. When a test's returns, the runner delivers the report as for any run.
        var killProcess: (CrashKind) -> Void = { kind in
            switch kind {
            case .sigkill: _ = Darwin.kill(getpid(), SIGKILL)
            case .abort: abort()
            }
        }
    }

    /// Runs one scenario: starts the engine and the watchdog, runs the scenario on the main thread, retrieves
    /// and checks samples once a second, stops everything at the end of the duration, computes stack quality
    /// and the criteria, and writes the report.
    public final class ScenarioRunner {
        /// How often the runner retrieves the session's samples and reads the footprint.
        static let retrieveInterval: TimeInterval = 1

        public let options: HarnessOptions
        public let app: AppInfo
        public let scenarios: [Scenario]
        public let reportRoot: URL
        let policy: WatchdogPolicy
        let symbolResolver: SymbolResolver
        let hooks: RunnerHooks

        /// The run in progress, held strongly until its report is delivered, so a caller need not keep it.
        private static let activeLock = NSLock()
        private static var active: ScenarioRunner?

        private let engine = ProfilingEngine.shared
        private let controlQueue = DispatchQueue(label: "com.embrace.profharness.runner", qos: .userInitiated)
        private let finishOnce = profharness_atomic_create(0)!
        private let doneFlag = profharness_atomic_create(0)!
        private let analysisLock = NSLock()

        // Set at start, on the main thread.
        private var scenario: Scenario?
        private var context: ScenarioContext?
        private var watchdog: Watchdog?
        private var completion: ((RunOutcome) -> Void)?
        private var runStartNs: UInt64 = 0
        private var runStartDate = Date()
        private var device: DeviceInfo?
        /// Set before the watchdog starts; it has a lock of its own.
        private var thermal: ThermalTimeline?
        private var footprintStart: UInt64 = 0
        private var markerBaseline = profharness_marker_totals_t()
        private var configuration = ProfilingConfiguration.default
        private var storageKind: StorageKind = .memory
        private var storage: ProfilingStorage = .inMemory
        private var seed: UInt64 = 0
        private var memorySource: DispatchSourceMemoryPressure?

        // Written under analysisLock (from controlQueue, the memory source and the scenario), and read under it by
        // the report, which the deadlock path builds on the watchdog thread.
        private var timer: DispatchSourceTimer?
        private var sessionStartNs: UInt64?
        private var sessionEndNs: UInt64?
        private var incremental: IncrementalRetrieveChecker?
        private var retrieval = RetrievalTally()
        private var quality = StackQualityAccumulator(markerRange: nil, countsMarker: false)
        /// Every distinct stack, for a scenario that collects them.
        private var stacks: StackCollector?
        /// Every sample's time and thread state, for a scenario that collects them.
        private var sampleTimes: SampleTimeCollector?
        private var subWindows = SubWindowAccumulator(sessionStart: 0)
        private var log = InvariantLog()
        private var errors: [String] = []
        private var footprintPeak: UInt64 = 0
        private var memoryWarnings = 0
        private var engineFault: String?
        /// The run could not start: invalid configuration, or the engine refused.
        private var harnessFailed = false

        /// - Parameters:
        ///   - options: what to run (``HarnessOptions/parse(arguments:environment:defaults:)`` for the contract).
        ///   - app: the app, for the report.
        ///   - scenarios: the app's own scenarios, added to the built-in ones (an app scenario with a built-in
        ///     name replaces it).
        ///   - appGroup: the App Group whose container holds reports inside an app extension.
        public convenience init(options: HarnessOptions, app: AppInfo, scenarios: [Scenario] = [], appGroup: String? = nil) {
            self.init(
                options: options, app: app, scenarios: scenarios, appGroup: appGroup, policy: WatchdogPolicy(), symbolResolver: DladdrResolver(),
                hooks: RunnerHooks())
        }

        init(
            options: HarnessOptions, app: AppInfo, scenarios: [Scenario], appGroup: String?, policy: WatchdogPolicy, symbolResolver: SymbolResolver,
            hooks: RunnerHooks
        ) {
            self.options = options
            self.app = app
            var all = BuiltInScenarios.all.filter { builtIn in !scenarios.contains { $0.name == builtIn.name } }
            all.append(contentsOf: scenarios)
            self.scenarios = all
            self.reportRoot = HarnessEnvironment.writableRoot(appGroup: appGroup, override: options.reportDirectory)
            self.policy = policy
            self.symbolResolver = symbolResolver
            self.hooks = hooks
        }

        deinit {
            profharness_atomic_destroy(finishOnce)
            profharness_atomic_destroy(doneFlag)
        }

        /// True once the run's duration is over: an app-driven loop stops then.
        public var isFinished: Bool { context?.isFinished ?? false }

        /// True once the report is written.
        public var isDone: Bool { profharness_atomic_load(doneFlag) != 0 }

        /// Starts the run. Call on the main thread. `completion` gets the outcome on the main thread.
        ///
        /// Throws, without writing a report, when no scenario is named, the name is unknown, or another run is in
        /// progress. An invalid configuration, or an engine that will not start, ends the run at once with a
        /// failing report instead.
        public func start(completion: @escaping (RunOutcome) -> Void) throws {
            precondition(Thread.isMainThread, "ScenarioRunner.start must be called on the main thread")
            guard let name = options.scenario else { throw ScenarioRunnerError.noScenario }
            guard let scenario = scenarios.first(where: { $0.name == name }) else { throw ScenarioRunnerError.unknownScenario(name) }
            Self.activeLock.lock()
            if let active = Self.active, !active.isDone {
                Self.activeLock.unlock()
                throw ScenarioRunnerError.runInProgress
            }
            Self.active = self
            Self.activeLock.unlock()

            self.scenario = scenario
            self.completion = completion
            runStartNs = profharness_now_ns()
            runStartDate = Date()
            let thermal = ThermalTimeline(runStartNs: runStartNs, sources: ThermalTimeline.Sources(state: hooks.thermalState))
            self.thermal = thermal
            device = HarnessEnvironment.deviceInfo(lowPowerAtStart: HarnessEnvironment.isLowPowerModeEnabled, thermalAtStart: thermal.initialState)
            footprintStart = HarnessEnvironment.footprintBytes()
            footprintPeak = footprintStart
            profharness_marker_totals(&markerBaseline)
            seed = options.seed ?? UInt64.random(in: 0...UInt64.max)
            storageKind = scenario.requiresFileStorage ? .file : options.storage
            let sessionsDirectory = HarnessEnvironment.sessionsDirectory(root: reportRoot)

            // Every reason the run can't start, each its own error.
            var startProblems: [String] = []
            do {
                configuration = try options.configuration()
            } catch {
                startProblems.append("invalid configuration: \(error)")
            }
            let unknownOptions = options.scenarioOptions.keys.sorted().filter { !scenario.optionKeys.contains($0) }
            if !unknownOptions.isEmpty {
                let known = scenario.optionKeys.isEmpty ? "it takes none" : "known: " + scenario.optionKeys.sorted().joined(separator: ", ")
                let names = unknownOptions.map { "'\($0)'" }.joined(separator: ", ")
                startProblems.append("\(name) has no scenario option \(names) (-ProfScenarioOptions); \(known)")
            }
            if options.engine == .off && scenario.engineUse != .runner {
                startProblems.append("-ProfEngine off applies only to a scenario whose engine the runner starts; \(name) drives its own or none")
            } else if options.engine == .off && name == BuiltInScenarios.crashMidSession.name {
                startProblems.append("-ProfEngine off can't run crashMidSession: it kills a sampling session for recoverCheck to recover")
            }
            if !startProblems.isEmpty {
                for problem in startProblems { recordError(problem) }
                harnessFailed = true
                context = ScenarioContext(
                    options: options, configuration: configuration, storage: storageKind, sessionsDirectory: sessionsDirectory, seed: seed, runStartNs: runStartNs)
                context?.runner = self
                requestFinish()
                return
            }

            let context = ScenarioContext(
                options: options, configuration: configuration, storage: storageKind, sessionsDirectory: sessionsDirectory, seed: seed, runStartNs: runStartNs)
            context.runner = self
            self.context = context
            quality = StackQualityAccumulator(markerRange: MarkerRange.current(), countsMarker: scenario.marker != .none)
            stacks = scenario.collectsStacks ? StackCollector() : nil
            // Nil with the engine off, as ScenarioAssessment.sampleTimes says: there are no samples, not an empty run of them.
            sampleTimes = scenario.collectsSampleTimes && options.engine == .on ? SampleTimeCollector() : nil
            if scenario.marker != .none && quality.markerRange == nil {
                recordError("the marker section could not be found; the marker hit rate is 0")
            }

            let memorySource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: controlQueue)
            memorySource.setEventHandler { [weak self] in self?.withAnalysis { $0.memoryWarnings += 1 } }
            memorySource.resume()
            self.memorySource = memorySource

            let watchdog = Watchdog(policy: policy, runStart: runStartNs) { [weak self] in self?.reportDeadlock() }
            self.watchdog = watchdog
            for problem in watchdog.start(marker: guardMarker(scenario: name)) { recordError(problem) }

            controlQueue.async { [self] in
                // With -ProfEngine off the runner never starts the engine; everything else runs as usual.
                if scenario.engineUse == .runner && options.engine == .on && !startEngine(sessionsDirectory: sessionsDirectory) {
                    harnessFailed = true
                    requestFinish()
                    return
                }
                DispatchQueue.main.async { scenario.run(context) }
                let timer = DispatchSource.makeTimerSource(queue: controlQueue)
                timer.schedule(deadline: .now() + Self.retrieveInterval, repeating: Self.retrieveInterval)
                timer.setEventHandler { [weak self] in self?.tick() }
                timer.resume()
                self.timer = timer
                controlQueue.asyncAfter(deadline: .now() + options.durationSeconds) { [weak self] in self?.requestFinish() }
            }
        }

        /// Where the abort guard writes its marker if the run deadlocks with the watchdog stuck.
        private func guardMarker(scenario: String) -> Watchdog.GuardMarker? {
            let directory = HarnessEnvironment.reportsDirectory(root: reportRoot)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                recordError("could not create \(directory.path) for the deadlock marker: \(error)")
                return nil
            }
            let path = directory.appendingPathComponent("\(HarnessClock.fileStamp(runStartDate))-\(ReportOutput.safeName(scenario)).deadlock").path
            return Watchdog.GuardMarker(path: path, scenario: scenario)
        }

        /// Runs `body` under the analysis lock.
        private func withAnalysis<T>(_ body: (ScenarioRunner) -> T) -> T {
            analysisLock.lock()
            defer { analysisLock.unlock() }
            return body(self)
        }

        /// A problem that kept the harness from doing its job. Any one fails the run.
        func recordError(_ message: String) {
            withAnalysis { $0.errors.append(message) }
        }

        // MARK: Engine

        /// On controlQueue.
        private func startEngine(sessionsDirectory: URL) -> Bool {
            if storageKind == .file {
                storage = .file(directory: sessionsDirectory, sessionId: .random())
            }
            let start = profharness_now_ns()
            let result = engine.start(configuration: configuration, storage: storage, paused: false)
            switch result {
            case .started:
                sessionStartNs = start
                incremental = IncrementalRetrieveChecker(sessionStart: start, maxFrames: Int(configuration.maxFramesPerSample))
                subWindows = SubWindowAccumulator(sessionStart: start)
                thermal?.startSuspensions { [engine] in engine.statistics.suspension.histogram }
                return true
            case let .faulted(reason):
                withAnalysis { $0.engineFault = reason }
                recordError("engine start: faulted(\(reason))")
            default:
                recordError("engine start: \(result)")
            }
            return false
        }

        /// Once a second on controlQueue: the footprint, the thermal state, and an incremental retrieve.
        private func tick() {
            thermal?.poll()
            let footprint = HarnessEnvironment.footprintBytes()
            withAnalysis { $0.footprintPeak = max($0.footprintPeak, footprint) }
            if scenario?.engineUse == .runner { retrieveIncrementally(source: "tick") }
        }

        /// On controlQueue.
        private func retrieveIncrementally(source: String) {
            guard var checker = withAnalysis({ $0.incremental }) else { return }
            let readAt = profharness_now_ns()
            let result = engine.retrieveSamples(from: checker.nextFrom, through: readAt)
            let returnedAt = profharness_now_ns()
            analysisLock.lock()
            defer { analysisLock.unlock() }
            switch result {
            case let .success(result, isComplete):
                let samples = [HarnessSample](result)
                checker.ingest(samples, isComplete: isComplete, readAt: readAt, into: &log)
                for sample in samples {
                    quality.add(sample)
                    subWindows.add(sample)
                    stacks?.add(sample)
                    sampleTimes?.add(sample)
                }
                incremental = checker
                retrieval.add(samples: samples.count, engineNs: returnedAt - readAt, harnessNs: profharness_now_ns() - returnedAt)
            case .busy, .notStarted:
                retrieval.skip()  // retried on the next tick
            case let .faulted(reason):
                engineFault = reason
                log.record(.resultAllowed, source: "\(source) retrieve", "retrieveSamples returned faulted(\(reason))")
            case .corrupt:
                log.record(.resultAllowed, source: "\(source) retrieve", "retrieveSamples returned corrupt")
            }
        }

        // MARK: Finishing

        /// Ends the run (the duration passed, or the scenario finished early). Any thread; only the first call
        /// counts.
        func requestFinish() {
            guard profharness_atomic_compare_exchange(finishOnce, 0, 1) else { return }
            context?.markFinished()
            // Through the main queue, so the scenario's current main-thread slice has returned.
            DispatchQueue.main.async { [self] in
                controlQueue.async { [self] in complete() }
            }
        }

        /// On controlQueue.
        private func complete() {
            timer?.cancel()
            timer = nil
            if let context, !context.waitForThreadsAndTearDown(timeout: hooks.threadJoinTimeout) {
                recordError(String(format: "a scenario thread did not end within %.1f s of the run's end", hooks.threadJoinTimeout))
            }

            var statistics: ProfilingEngine.Statistics?
            var samplingDurationNs: UInt64?
            switch scenario?.engineUse {
            case .runner where sessionStartNs != nil:
                engine.stop()
                let inactive = hooks.waitUntilInactive(5)
                if !inactive { recordError("the engine was still active 5 s after stop()") }
                let end = profharness_now_ns()
                sessionEndNs = end
                retrieveIncrementally(source: "final")
                let stats = engine.statistics
                statistics = stats
                if let start = sessionStartNs { samplingDurationNs = end - start }
                withAnalysis { runner in
                    if let checker = runner.incremental, let samplingDurationNs {
                        checker.finish(
                            samplesWritten: stats.samplesWritten, samplingDurationNs: samplingDurationNs, intervalMs: runner.configuration.samplingIntervalMs,
                            into: &runner.log)
                    }
                }
                // An engine still active has not let go of the file; finalizing it would only return stillActive.
                if inactive, case .file = storage { finishFileSession() }
            case .scenario:
                engine.stop()
                if !hooks.waitUntilInactive(5) { recordError("the engine was still active 5 s after stop()") }
                statistics = engine.statistics
            default:
                break
            }
            thermal?.stop()
            noteEngineFault()

            let outcome = buildReport(
                kind: harnessFailed ? .harnessError : .completed, statistics: statistics, samplingDurationNs: samplingDurationNs, watchdogReport: watchdog?.stop())
            memorySource?.cancel()
            deliver(outcome)
        }

        /// A file-backed session ends with a tombstone, so recovery must not offer it again. The engine never
        /// lists or deletes the file of its current session, which a stopped session stays until the next start,
        /// so the runner removes its own finalized file itself (an unlink while the engine still maps it is
        /// harmless). A file that did not finalize is left for recoverCheck.
        private func finishFileSession() {
            guard case let .file(directory, sessionId) = storage else { return }
            let finalize = engine.finalizeStorage()
            guard finalize == .finalized else {
                withAnalysis { $0.log.record(.resultAllowed, source: "finalizeStorage", "finalizeStorage returned \(finalize) after a clean stop") }
                return
            }
            let file = directory.appendingPathComponent(sessionId.hexString + ".embprof")
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                recordError("could not remove the finalized session file: \(error)")
            }
        }

        /// A faulted engine fails criterion 1, whichever call noticed it.
        private func noteEngineFault() {
            if case let .faulted(reason) = engine.state { withAnalysis { $0.engineFault = reason } }
        }

        /// crashMidSession: report, leave the session unfinalized, die.
        func terminate(_ kind: CrashKind) {
            guard profharness_atomic_compare_exchange(finishOnce, 0, 1) else { return }
            context?.markFinished()
            controlQueue.async { [self] in
                timer?.cancel()
                timer = nil
                retrieveIncrementally(source: "before kill")
                let stats = engine.statistics
                // Right after the statistics, so the suspensions by state add up to their count.
                thermal?.stop()
                let killAt = profharness_now_ns()
                if case let .file(directory, sessionId) = storage, let start = sessionStartNs {
                    let expectation = CrashExpectation(
                        sessionId: sessionId.hexString, sessionStartNs: start, killAtNs: killAt, samplingIntervalMs: configuration.samplingIntervalMs,
                        maxFramesPerSample: configuration.maxFramesPerSample, crashKind: kind, samplesWrittenBeforeKill: stats.samplesWritten)
                    do {
                        try expectation.write(in: directory)
                    } catch {
                        recordError("could not write the crash sidecar, so recoverCheck cannot judge this session: \(error)")
                    }
                } else {
                    recordError("no file-backed session was sampling at the kill, so there is nothing for recoverCheck")
                }
                noteEngineFault()
                let outcome = buildReport(
                    kind: .killedOnPurpose, statistics: sessionStartNs == nil ? nil : stats, samplingDurationNs: sessionStartNs.map { killAt - $0 },
                    watchdogReport: watchdog?.stop())
                hooks.killProcess(kind)
                // Only a test's kill returns.
                memorySource?.cancel()
                deliver(outcome)
            }
        }

        /// On the watchdog thread, with the main thread deadlocked: the report with what there is, then the
        /// watchdog aborts.
        private func reportDeadlock() {
            // The report reads the tallies under the analysis lock. If the control queue holds it and is itself
            // stuck behind the suspended main thread, this blocks, and the abort guard the watchdog triggered fires.
            noteEngineFault()
            // No session ran (the engine off, or it never started): the report carries no statistics block. A scenario that
            // drives the engine itself has its statistics either way.
            let statistics = sessionStartNs != nil || scenario?.engineUse == .scenario ? engine.statistics : nil
            let samplingDurationNs = sessionStartNs.map { profharness_now_ns() - $0 }
            buildReport(kind: .deadlock, statistics: statistics, samplingDurationNs: samplingDurationNs, watchdogReport: watchdog?.report(now: profharness_now_ns()))
        }

        /// The report for a run that could not start at all: the C ABI accepted it, then the runner refused
        /// (another run, started through the Swift API, holds the engine). Main thread.
        func reportStartFailure(_ message: String) -> RunOutcome {
            runStartNs = profharness_now_ns()
            runStartDate = Date()
            device = HarnessEnvironment.deviceInfo(lowPowerAtStart: HarnessEnvironment.isLowPowerModeEnabled, thermalAtStart: HarnessEnvironment.thermalState)
            footprintStart = HarnessEnvironment.footprintBytes()
            footprintPeak = footprintStart
            profharness_marker_totals(&markerBaseline)
            recordError(message)
            let outcome = buildReport(kind: .harnessError, statistics: nil, samplingDurationNs: nil, watchdogReport: nil)
            profharness_atomic_store(doneFlag, 1)
            return outcome
        }

        private func deliver(_ outcome: RunOutcome) {
            profharness_atomic_store(doneFlag, 1)
            let completion = self.completion
            self.completion = nil
            Self.activeLock.lock()
            if Self.active === self { Self.active = nil }
            Self.activeLock.unlock()
            DispatchQueue.main.async {
                completion?(outcome)
            }
        }

        // MARK: Report

        /// Builds, writes and prints the report.
        @discardableResult
        private func buildReport(
            kind: RunOutcomeKind, statistics: ProfilingEngine.Statistics?, samplingDurationNs: UInt64?, watchdogReport: WatchdogReport?
        ) -> RunOutcome {
            let end = Date()
            var device = self.device ?? HarnessEnvironment.deviceInfo(lowPowerAtStart: false, thermalAtStart: .unknown)
            device.lowPowerModeAtEnd = HarnessEnvironment.isLowPowerModeEnabled
            device.thermalStateAtEnd = hooks.thermalState()

            var markerNow = profharness_marker_totals_t()
            profharness_marker_totals(&markerNow)
            let markerNs = (markerNow.spin_ns &- markerBaseline.spin_ns) &+ (markerNow.leaf_ns &- markerBaseline.leaf_ns)
            let samplingSeconds = samplingDurationNs.map { Double($0) / 1e9 }

            // A consistent copy of what the control queue, the memory source and the scenario write.
            analysisLock.lock()
            let quality = self.quality
            let subWindows = self.subWindows
            let log = self.log
            let errors = self.errors
            let engineFault = self.engineFault
            let footprintPeak = self.footprintPeak
            let memoryWarnings = self.memoryWarnings
            let incremental = self.incremental
            let retrieval = self.retrieval
            let stackCollector = self.stacks
            let sampleTimes = self.sampleTimes
            analysisLock.unlock()

            let statisticsReport = statistics.map { Self.report($0, subWindows: subWindows.report, largestGap: incremental?.largestGap) }
            var stackQuality = quality.report(
                resolver: symbolResolver, walkEndReasons: statisticsReport?.walkEndReasons ?? [:], markerSeconds: Double(markerNs) / 1e9,
                samplingSeconds: samplingSeconds)
            let collectedStacks = stackCollector.map { CollectedStacks($0, resolver: symbolResolver) }
            if let collectedStacks {
                stackQuality.asyncFrames = AsyncFrameAnalysis.report(
                    collectedStacks, asyncFramesWalked: statisticsReport?.asyncFramesWalked, samplesWritten: statisticsReport?.samplesWritten)
            }
            let footprintEnd = HarnessEnvironment.footprintBytes()
            let footprint = FootprintReport(
                startBytes: footprintStart, endBytes: footprintEnd, peakBytes: max(footprintPeak, footprintEnd), memoryWarnings: memoryWarnings,
                availableBytesAtEnd: HarnessEnvironment.availableMemoryBytes())

            var watchdogReport = watchdogReport ?? Watchdog.notStarted(policy: policy)
            // Looked up here, not by the watchdog, whose loop must not lock or allocate.
            let thermalSnapshot = thermal?.snapshot()
            for index in watchdogReport.events.indices {
                watchdogReport.events[index].thermalState = thermalSnapshot?.state(atSeconds: watchdogReport.events[index].startSeconds)
            }
            // Before the scenario's details and checks are read, so its assessment can still record details.
            var assessed: [ScenarioCheck] = []
            if let scenario, let context, let assess = scenario.assess {
                assessed = assess(
                    ScenarioAssessment(
                        statistics: statisticsReport, stackQuality: stackQuality, footprint: footprint, context: context, stacks: collectedStacks,
                        watchdog: watchdogReport, sampleTimes: sampleTimes))
            }
            let collected = context?.collected ?? (details: [:], checks: [], log: InvariantLog(), errors: [])
            var invariants = log
            invariants.merge(collected.log)
            let checks = collected.checks + assessed
            var allErrors = errors + collected.errors
            if !watchdogReport.stoppedCleanly {
                allErrors.append(String(format: "the watchdog thread did not stop within %.0f s; its events are left out", Watchdog.stopTimeout))
            }
            if watchdogReport.pingSendFailures > 0 {
                allErrors.append("the kernel refused \(watchdogReport.pingSendFailures) of the watchdog's pings")
            }
            var invariantsReport = invariants.report
            if scenario?.engineUse == .runner, let samplingDurationNs, let incremental {
                invariantsReport.expectedSampleCount = ResultInvariants.sampleCountExpectation(
                    durationNs: samplingDurationNs, intervalMs: configuration.samplingIntervalMs, actual: incremental.totalSamples)
            }

            let engineOff = options.engine == .off && scenario?.engineUse == .runner
            let criteria = Criteria.evaluate(
                Criteria.Inputs(
                    outcome: kind, engineFault: engineFault, errors: allErrors, statistics: statisticsReport, watchdog: watchdogReport,
                    invariants: invariantsReport, stackQuality: stackQuality, marker: scenario?.marker ?? .none,
                    sampled: scenario?.engineUse != Scenario.EngineUse.none && !engineOff, budgetApplies: device.suspensionBudgetApplies,
                    isSimulator: device.isSimulator, engineOff: engineOff))
            let verdict = Criteria.verdict(outcome: kind, criteria: criteria, checks: checks, errors: allErrors)

            let report = HarnessReport(
                schemaVersion: HarnessReport.currentSchemaVersion,
                createdAt: HarnessClock.iso8601(end),
                outcome: kind,
                passed: verdict.passed,
                failureReasons: verdict.reasons,
                app: app,
                device: device,
                run: RunInfo(
                    scenario: options.scenario ?? "",
                    scenarioIsBuiltIn: BuiltInScenarios.all.contains { $0.name == options.scenario },
                    storage: storageKind,
                    configuration: ConfigurationReport(
                        samplingIntervalMs: configuration.samplingIntervalMs, minSamplingIntervalMs: configuration.minSamplingIntervalMs,
                        maxFramesPerSample: configuration.maxFramesPerSample, bufferCapacityBytes: configuration.bufferCapacityBytes),
                    requestedDurationSeconds: options.durationSeconds,
                    durationSeconds: Double(profharness_now_ns() - runStartNs) / 1e9,
                    samplingDurationSeconds: samplingSeconds,
                    startedAt: HarnessClock.iso8601(runStartDate),
                    endedAt: HarnessClock.iso8601(end),
                    exitWhenDone: options.exitWhenDone,
                    crashKind: scenario?.name == BuiltInScenarios.crashMidSession.name ? options.crashKind : nil,
                    seed: seed,
                    optionsSource: options.source,
                    workerPolicy: WorkerPolicyReport(
                        requested: options.resolvedWorkerPolicy,
                        statistics: scenario?.engineUse == .scenario || (scenario?.engineUse == .runner && sessionStartNs != nil) ? statistics : nil),
                    engine: options.engine,
                    scenarioOptions: options.scenarioOptions.isEmpty ? nil : options.scenarioOptions),
                statistics: statisticsReport,
                retrieval: incremental != nil && retrieval.retrieves + retrieval.skipped > 0 ? retrieval.report : nil,
                watchdog: watchdogReport,
                invariants: invariantsReport,
                stackQuality: stackQuality,
                footprint: footprint,
                thermal: thermalSnapshot?.report,
                criteria: criteria,
                scenarioChecks: checks,
                scenarioDetails: collected.details,
                errors: allErrors)
            return ReportOutput.publish(report, root: reportRoot)
        }

        static func report(
            _ statistics: ProfilingEngine.Statistics, subWindows: [SubWindowReport], largestGap: SampleGapReport? = nil
        ) -> EngineStatisticsReport {
            let suspension = statistics.suspension
            var reasons: [String: UInt64] = [:]
            for (reason, count) in statistics.walkEndReasons { reasons[String(describing: reason)] = count }
            return EngineStatisticsReport(
                samplesAttempted: statistics.samplesAttempted,
                samplesWritten: statistics.samplesWritten,
                samplesDroppedEmpty: statistics.samplesDroppedEmpty,
                walksTruncated: statistics.walksTruncated,
                walkEndReasons: reasons,
                suspension: SuspensionReport(
                    count: suspension.count, totalNanoseconds: suspension.totalNanoseconds, maxNanoseconds: suspension.maxNanoseconds,
                    meanNanoseconds: suspension.meanNanoseconds, p50Nanoseconds: suspension.p50Nanoseconds, p99Nanoseconds: suspension.p99Nanoseconds,
                    p999Nanoseconds: suspension.estimatedPercentileNanoseconds(0.999), histogram: suspension.histogram),
                intervalOverruns: statistics.intervalOverruns,
                samplesExternallySuspended: statistics.samplesExternallySuspended,
                asyncFramesWalked: statistics.asyncFramesWalked,
                externallySuspendedShare: statistics.samplesWritten > 0 ? Double(statistics.samplesExternallySuspended) / Double(statistics.samplesWritten) : nil,
                subWindowSeconds: SubWindowAccumulator.defaultSeconds,
                externallySuspendedSubWindows: subWindows,
                largestSampleGap: largestGap)
        }
    }

    // MARK: - App entry point

    /// The app contract in one call.
    public enum ProfilingHarness {
        /// Reads the contract (launch arguments, then `PROF_` environment variables, then, inside an app extension,
        /// `appGroup`'s shared `UserDefaults`). With no scenario named it returns false, and the app shows its
        /// menu. Otherwise it runs the scenario and returns true; when the run ends it calls `completion`, then,
        /// with `-ProfExitWhenDone YES`, exits with 0 if every criterion passed and 1 if not.
        ///
        /// Invalid arguments, an unknown scenario, or a run already in progress end the process with status 1 when
        /// any source sets `ExitWhenDone` (``HarnessOptions/exitWhenDoneRequested(arguments:environment:defaults:)``);
        /// otherwise they are printed and the function returns false.
        @discardableResult
        public static func runFromLaunchContract(
            app: AppInfo, scenarios: [Scenario] = [], appGroup: String? = nil,
            arguments: [String] = ProcessInfo.processInfo.arguments, environment: [String: String] = ProcessInfo.processInfo.environment,
            completion: ((RunOutcome) -> Void)? = nil
        ) -> Bool {
            let defaults = HarnessEnvironment.isAppExtension ? appGroup.flatMap { UserDefaults(suiteName: $0) } : nil
            let options: HarnessOptions
            do {
                options = try HarnessOptions.parse(arguments: arguments, environment: environment, defaults: defaults)
            } catch {
                ReportOutput.emitLine("PROFHARNESS_ERROR \(error)")
                if HarnessOptions.exitWhenDoneRequested(arguments: arguments, environment: environment, defaults: defaults) { exit(1) }
                return false
            }
            guard options.scenario != nil else { return false }
            let runner = ScenarioRunner(options: options, app: app, scenarios: scenarios, appGroup: appGroup)
            do {
                try runner.start { outcome in
                    completion?(outcome)
                    if options.exitWhenDone { exit(outcome.report.passed ? 0 : 1) }
                }
            } catch {
                ReportOutput.emitLine("PROFHARNESS_ERROR \(error)")
                if options.exitWhenDone { exit(1) }
                return false
            }
            return true
        }
    }
#endif
