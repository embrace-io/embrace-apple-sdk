//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfiling
    import ProfilingHarnessC
    import XCTest

    @testable import ProfilingHarness

    /// Short real runs, through the runner and through the C ABI: the engine samples this test process's main
    /// thread while XCTest's wait spins the main run loop.
    final class RealRunTests: XCTestCase {
        private var root: URL!

        override func setUpWithError() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("profharness-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        override func tearDownWithError() throws {
            // A test may have made the sessions directory read-only.
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: HarnessEnvironment.sessionsDirectory(root: root).path)
            try? FileManager.default.removeItem(at: root)
        }

        private func run(
            _ scenario: String, seconds: Double = 3, storage: StorageKind = .memory, scenarios: [Scenario] = [], hooks: RunnerHooks = RunnerHooks(),
            slack: TimeInterval = 30, workerPolicy: WorkerPolicy? = nil, engine: EngineMode = .on, scenarioOptions: [String: String] = [:]
        ) throws -> RunOutcome {
            let options = HarnessOptions(
                scenario: scenario, durationSeconds: seconds, samplingIntervalMs: 10, storage: storage, reportDirectory: root.path, seed: 1,
                workerPolicy: workerPolicy, engine: engine, scenarioOptions: scenarioOptions)
            let runner = ScenarioRunner(
                options: options, app: AppInfo(name: "ProfilingHarnessTests", architecture: "xctest"), scenarios: scenarios, appGroup: nil,
                policy: WatchdogPolicy(), symbolResolver: DladdrResolver(), hooks: hooks)
            let finished = expectation(description: "\(scenario) report")
            var outcome: RunOutcome?
            try runner.start { result in
                outcome = result
                finished.fulfill()
            }
            wait(for: [finished], timeout: seconds + slack)
            let result = try XCTUnwrap(outcome)
            Self.printSummary(result.report)
            return result
        }

        /// The run failed, and `error` (a prefix) is among its errors and its failure reasons.
        private func assertFailed(_ report: HarnessReport, error prefix: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertFalse(report.passed, file: file, line: line)
            XCTAssertTrue(report.errors.contains { $0.contains(prefix) }, "\(report.errors)", file: file, line: line)
            XCTAssertTrue(report.failureReasons.contains { $0.hasPrefix("error: ") && $0.contains(prefix) }, "\(report.failureReasons)", file: file, line: line)
        }

        private func criterion(_ number: Int, _ report: HarnessReport) -> CriterionResult? {
            report.criteria.first { $0.number == number }
        }

        /// What every completed run must show.
        private func assertSane(_ report: HarnessReport, file: StaticString = #filePath, line: UInt = #line) throws {
            XCTAssertEqual(report.outcome, .completed, file: file, line: line)
            XCTAssertEqual(report.errors, [], file: file, line: line)
            let statistics = try XCTUnwrap(report.statistics, file: file, line: line)
            XCTAssertGreaterThan(statistics.samplesWritten, 0, file: file, line: line)
            XCTAssertGreaterThan(statistics.suspension.count, 0, file: file, line: line)
            XCTAssertGreaterThan(statistics.suspension.maxNanoseconds, 0, file: file, line: line)
            try assertPercentiles(statistics.suspension, file: file, line: line)
            XCTAssertEqual(report.invariants.violationCount, 0, "\(report.invariants.violations)", file: file, line: line)
            XCTAssertEqual(criterion(1, report)?.status, .pass, file: file, line: line)
            XCTAssertEqual(criterion(3, report)?.status, .pass, file: file, line: line)
            XCTAssertEqual(criterion(4, report)?.status, .pass, file: file, line: line)
            XCTAssertGreaterThan(report.watchdog.pingsAnswered, 0, file: file, line: line)
            XCTAssertTrue(report.watchdog.abortGuardArmed, file: file, line: line)
            XCTAssertTrue(report.watchdog.stoppedCleanly, file: file, line: line)
            XCTAssertEqual(report.watchdog.pingSendFailures, 0, file: file, line: line)
            XCTAssertEqual(report.watchdog.suspendedStallCount, 0, file: file, line: line)
            XCTAssertLessThan(report.watchdog.maxReplyLatencyMs, 250, file: file, line: line)
            XCTAssertGreaterThan(report.footprint.peakBytes, 0, file: file, line: line)
            XCTAssertEqual(report.stackQuality.samplesAnalyzed, Int(statistics.samplesWritten), file: file, line: line)
            let retrieval = try XCTUnwrap(report.retrieval, file: file, line: line)
            XCTAssertGreaterThan(retrieval.retrieves, 0, file: file, line: line)
            XCTAssertEqual(UInt64(retrieval.samples), statistics.samplesWritten, file: file, line: line)
            XCTAssertLessThanOrEqual(retrieval.engineMaxMs, retrieval.engineTotalMs, file: file, line: line)
            XCTAssertLessThanOrEqual(retrieval.harnessMaxMs, retrieval.harnessTotalMs, file: file, line: line)
            let expected = try XCTUnwrap(report.invariants.expectedSampleCount, file: file, line: line)
            XCTAssertEqual(expected.actual, Int(statistics.samplesWritten), file: file, line: line)
            XCTAssertEqual(expected.minimum, Int((expected.nominal * 0.5).rounded(.down)), "the 50% floor", file: file, line: line)
            let gap = try XCTUnwrap(statistics.largestSampleGap, file: file, line: line)
            XCTAssertGreaterThan(gap.nanoseconds, 0, file: file, line: line)
            XCTAssertLessThanOrEqual(gap.startSeconds, report.run.samplingDurationSeconds ?? 0, file: file, line: line)

            let thermal = try XCTUnwrap(report.thermal, file: file, line: line)
            XCTAssertEqual(thermal.changes.first, ThermalChangeReport(atSeconds: 0, state: report.device.thermalStateAtStart), file: file, line: line)
            let byState = try XCTUnwrap(thermal.suspensionsByState, file: file, line: line)
            XCTAssertEqual(byState.values.reduce(0) { $0 + $1.count }, statistics.suspension.count, file: file, line: line)

            let data = try ReportOutput.encode(report, pretty: false)
            let problems = SchemaValidator.validate(try JSONSerialization.jsonObject(with: data), against: try SchemaValidator.committedSchema())
            XCTAssertEqual(problems, [], file: file, line: line)
        }

        /// The percentiles are the histogram's nearest-rank estimates (the holding bucket's upper bound, capped at
        /// the max), and ordered.
        private func assertPercentiles(_ suspension: SuspensionReport, file: StaticString = #filePath, line: UInt = #line) throws {
            let p50 = try XCTUnwrap(suspension.p50Nanoseconds, file: file, line: line)
            let p99 = try XCTUnwrap(suspension.p99Nanoseconds, file: file, line: line)
            let p999 = try XCTUnwrap(suspension.p999Nanoseconds, file: file, line: line)
            XCTAssertLessThanOrEqual(p50, p99, file: file, line: line)
            XCTAssertLessThanOrEqual(p99, p999, file: file, line: line)
            XCTAssertLessThanOrEqual(p999, suspension.maxNanoseconds, file: file, line: line)
            for (percentile, value) in [(0.5, p50), (0.99, p99), (0.999, p999)] {
                XCTAssertEqual(
                    value, Self.histogramPercentile(suspension.histogram, max: suspension.maxNanoseconds, percentile), "p\(percentile * 100)",
                    file: file, line: line)
            }
        }

        /// The engine's estimate, written out again: the upper bound of the log2 bucket holding the nearest-rank
        /// suspension, capped at the max (the last bucket is open-ended, so it is the max).
        static func histogramPercentile(_ histogram: [UInt64], max: UInt64, _ percentile: Double) -> UInt64? {
            let count = histogram.reduce(0, +)
            guard count > 0 else { return nil }
            let rank = Swift.max(1, UInt64((percentile * Double(count) - 1e-9).rounded(.up)))
            var seen: UInt64 = 0
            for (index, inBucket) in histogram.enumerated() {
                seen += inBucket
                if seen >= rank {
                    return index == histogram.count - 1 ? max : Swift.min((UInt64(1) << UInt64(index)) * 1_000, max)
                }
            }
            return max
        }

        func test_histogramPercentile_oracle() {
            // 1,000 suspensions: 990 under 1 us, 9 in 16-32 us, 1 in 256-512 us (max 300 us).
            var histogram = [UInt64](repeating: 0, count: 16)
            histogram[0] = 990
            histogram[5] = 9
            histogram[9] = 1
            XCTAssertEqual(Self.histogramPercentile(histogram, max: 300_000, 0.99), 1_000)
            XCTAssertEqual(Self.histogramPercentile(histogram, max: 300_000, 0.999), 32_000, "rank 999 is the last of the 16-32 us bucket")
            XCTAssertEqual(Self.histogramPercentile(histogram, max: 300_000, 1), 300_000, "capped at the max")
            histogram[15] = 1
            XCTAssertEqual(Self.histogramPercentile(histogram, max: 40_000_000, 1), 40_000_000, "the open-ended bucket is the max")
            XCTAssertNil(Self.histogramPercentile([UInt64](repeating: 0, count: 16), max: 0, 0.999))
        }

        static func printSummary(_ report: HarnessReport) {
            let suspension = report.statistics?.suspension
            let quality = report.stackQuality
            print(
                String(
                    format: "PROFHARNESS_TEST_SUMMARY %@ samples=%llu p50<=%.1fus p99<=%.1fus p99.9<=%.1fus max=%.1fus markerHit=%@ duty=%@ reachesMain=%@ pings=%llu maxReply=%.2fms passed=%@",
                    report.run.scenario, report.statistics?.samplesWritten ?? 0, Double(suspension?.p50Nanoseconds ?? 0) / 1000,
                    Double(suspension?.p99Nanoseconds ?? 0) / 1000, Double(suspension?.p999Nanoseconds ?? 0) / 1000,
                    Double(suspension?.maxNanoseconds ?? 0) / 1000,
                    quality.markerHitRate.map { String(format: "%.4f", $0) } ?? "-", quality.markerDutyCycle.map { String(format: "%.4f", $0) } ?? "-",
                    quality.reachesMainShare.map { String(format: "%.4f", $0) } ?? "-", report.watchdog.pingsAnswered, report.watchdog.maxReplyLatencyMs,
                    report.passed ? "yes" : "no"))
            print("PROFHARNESS_TEST_DEEPEST \(report.run.scenario) \(quality.deepestSymbols) terminal=\(quality.terminalImages) states=\(quality.threadStates)")
        }

        // MARK: Through the runner

        func test_idle_runsAndReports() throws {
            // Pinned, so the thermal assertions don't depend on how warm the host is.
            var hooks = RunnerHooks()
            hooks.thermalState = { .nominal }
            let outcome = try run("idle", hooks: hooks)
            let report = outcome.report
            try assertSane(report)
            XCTAssertEqual(report.run.scenario, "idle")
            XCTAssertEqual(report.run.configuration.samplingIntervalMs, 10)
            XCTAssertEqual(report.run.seed, 1)
            XCTAssertEqual(report.thermal?.changes, [ThermalChangeReport(atSeconds: 0, state: .nominal)])
            XCTAssertEqual(report.thermal?.changesDropped, 0)
            XCTAssertEqual(report.thermal?.secondsInState.keys.sorted(), ["nominal"])
            XCTAssertEqual(report.thermal?.suspensionsByState?.keys.sorted(), ["nominal"])
            XCTAssertNil(report.stackQuality.markerHitRate)
            XCTAssertEqual(criterion(5, report)?.status, .informational)
            XCTAssertEqual(report.scenarioChecks.map(\.name), ["idleMainThread"])
            XCTAssertEqual(report.failureReasons, [])
            XCTAssertTrue(report.passed)
            try assertRealtimeReported(report.run.workerPolicy, requested: nil)
            // 3 s at 10 ms: the invariants already hold the count to 150...332.
            XCTAssertGreaterThanOrEqual(report.statistics?.samplesWritten ?? 0, 150)
            XCTAssertFalse(report.statistics?.externallySuspendedSubWindows.isEmpty ?? true)

            let url = try XCTUnwrap(outcome.fileURL)
            XCTAssertTrue(url.path.hasPrefix(root.path))
            XCTAssertTrue(url.lastPathComponent.hasSuffix("-idle.json"))
            XCTAssertEqual(try JSONDecoder().decode(HarnessReport.self, from: Data(contentsOf: url)), report)
        }

        /// A realtime worker policy, asked for or the engine's default, as the report records it. The kernel may refuse
        /// realtime; the worker then runs USER_INTERACTIVE, and the report says why.
        private func assertRealtimeReported(_ report: WorkerPolicyReport?, requested: WorkerPolicy?, file: StaticString = #filePath, line: UInt = #line) throws {
            let policy = try XCTUnwrap(report, file: file, line: line)
            print("PROFHARNESS_TEST_WORKER_POLICY \(policy)")
            XCTAssertEqual(policy.requested, requested, file: file, line: line)
            XCTAssertEqual(policy.applied, policy.realtimeKernReturn == 0 ? .realtime : .interactive, file: file, line: line)
            XCTAssertEqual(policy.realtimePeriodNanoseconds, 10_000_000, file: file, line: line)
            XCTAssertEqual(policy.realtimeComputationNanoseconds, 500_000, file: file, line: line)
            XCTAssertEqual(policy.realtimeConstraintNanoseconds, 1_000_000, file: file, line: line)
            if policy.applied == .realtime {
                XCTAssertNotNil(policy.realtimeAtExit, file: file, line: line)
                XCTAssertNotNil(policy.realtimeDemotedSamples, file: file, line: line)
            } else {
                XCTAssertNil(policy.realtimeDemotedSamples, file: file, line: line)
            }
        }

        /// Each worker policy reaches the engine in the configuration it starts with, and the report says what the
        /// worker applied. Without a request the engine runs realtime, its default; interactive is no longer the
        /// default.
        func test_workerPolicy_isAppliedAndReported() throws {
            let interactive = try run("idle", seconds: 2, workerPolicy: .interactive).report
            try assertSane(interactive)
            XCTAssertEqual(interactive.run.workerPolicy, WorkerPolicyReport(requested: .interactive, applied: .interactive))

            // The next run without a policy is back to the engine's default, whatever the run before it asked for.
            let standard = try run("idle", seconds: 2).report
            try assertSane(standard)
            try assertRealtimeReported(standard.run.workerPolicy, requested: nil)

            let realtime = try run("idle", seconds: 2, workerPolicy: .realtime).report
            try assertSane(realtime)
            try assertRealtimeReported(realtime.run.workerPolicy, requested: .realtime)
        }

        // MARK: Engine off, scenario options, sample times

        /// `-ProfEngine off`: the scenario, the watchdog and the report run as usual, the engine never starts, and the
        /// criteria that need samples are not applicable rather than failed.
        func test_engineOff_runsTheScenarioWithoutStartingTheEngine() throws {
            var hooks = RunnerHooks()
            hooks.thermalState = { .nominal }
            let spinning = Scenario(name: "offSpin", summary: "marker's spin, noting whether the engine runs.", marker: .spin) { context in
                context.setDetail("engineActiveAtStart", ProfilingEngine.shared.isActive ? "yes" : "no")
                context.setDetail("engineIsOn", context.engineIsOn ? "yes" : "no")
                context.loopOnMain { _ in profharness_marker_spin(6) }
            }
            let report = try run("offSpin", seconds: 2, scenarios: [spinning], hooks: hooks, engine: .off).report
            XCTAssertEqual(report.outcome, .completed)
            XCTAssertEqual(report.errors, [])
            XCTAssertEqual(report.run.engine, .off)
            XCTAssertEqual(report.scenarioDetails["engineActiveAtStart"], "no")
            XCTAssertEqual(report.scenarioDetails["engineIsOn"], "no")
            XCTAssertNil(report.statistics)
            XCTAssertNil(report.retrieval)
            XCTAssertNil(report.run.samplingDurationSeconds)
            XCTAssertNil(report.invariants.expectedSampleCount)
            XCTAssertNil(report.run.workerPolicy?.applied, "no worker ran")
            XCTAssertNil(report.thermal?.suspensionsByState)
            XCTAssertEqual(report.stackQuality.samplesAnalyzed, 0)
            XCTAssertGreaterThan(report.watchdog.pingsAnswered, 0, "the watchdog still runs")
            XCTAssertEqual(report.criteria.map(\.status), [.pass, .notApplicable, .pass, .notApplicable, .notApplicable, .notApplicable])
            XCTAssertEqual(report.failureReasons, [])
            XCTAssertTrue(report.passed)
            let data = try ReportOutput.encode(report, pretty: false)
            XCTAssertEqual(SchemaValidator.validate(try JSONSerialization.jsonObject(with: data), against: try SchemaValidator.committedSchema()), [])

            // The next run samples as usual.
            let on = try run("idle", seconds: 1).report
            try assertSane(on)
            XCTAssertEqual(on.run.engine, .on)
        }

        func test_engineOff_withAScenarioThatDrivesTheEngineItself_failsTheRun() throws {
            let report = try run("lifecycle", seconds: 1, engine: .off).report
            XCTAssertEqual(report.outcome, .harnessError)
            assertFailed(report, error: "-ProfEngine off applies only to a scenario whose engine the runner starts")
        }

        func test_engineOff_withCrashMidSession_failsTheRun_beforeItStarts() throws {
            let report = try run("crashMidSession", seconds: 1, hooks: survivableKill, engine: .off).report
            XCTAssertEqual(report.outcome, .harnessError)
            assertFailed(report, error: "-ProfEngine off can't run crashMidSession")
            XCTAssertNil(report.statistics)
        }

        /// Every reason a run can't start is its own error; none hides another.
        func test_startProblems_areAllRecorded() throws {
            let report = try run("lifecycle", seconds: 1, engine: .off, scenarioOptions: ["load": "1", "rate": "2"]).report
            XCTAssertEqual(report.outcome, .harnessError)
            assertFailed(report, error: "lifecycle has no scenario option 'load', 'rate' (-ProfScenarioOptions); it takes none")
            assertFailed(report, error: "-ProfEngine off applies only to a scenario whose engine the runner starts")
        }

        /// With the engine off, a scenario that collects sample times gets none (nil, not an empty collector), and a
        /// scenario's own kill reports no statistics, since no session ran.
        func test_engineOff_noSampleTimes_andAKillReportsNoStatistics() throws {
            let killing = Scenario(
                name: "offKill", summary: "Spins, then kills itself, with sample times.", marker: .spin, collectsSampleTimes: true,
                assess: { assessment in
                    assessment.context.setDetail("sampleTimes", assessment.sampleTimes == nil ? "nil" : "collector")
                    return []
                },
                run: { context in
                    context.loopOnMain { _ in profharness_marker_spin(5) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { context.terminate(.sigkill) }
                })
            let killed = try run("offKill", seconds: 3, scenarios: [killing], hooks: survivableKill, engine: .off).report
            XCTAssertEqual(killed.outcome, .killedOnPurpose)
            XCTAssertNil(killed.statistics)
            XCTAssertEqual(killed.scenarioDetails["sampleTimes"], "nil")

            let timed = Scenario(
                name: "offTimed", summary: "Spins, with sample times.", marker: .spin, collectsSampleTimes: true,
                assess: { assessment in
                    assessment.context.setDetail("sampleTimes", assessment.sampleTimes == nil ? "nil" : "collector")
                    return []
                },
                run: { context in context.loopOnMain { _ in profharness_marker_spin(5) } })
            let completed = try run("offTimed", seconds: 1, scenarios: [timed], engine: .off).report
            XCTAssertEqual(completed.outcome, .completed)
            XCTAssertEqual(completed.scenarioDetails["sampleTimes"], "nil")
        }

        func test_scenarioOptions_reachTheScenario_andAnUnknownOneFailsTheRun() throws {
            let reading = Scenario(name: "withOptions", summary: "Records its option.", optionKeys: ["loadPercent", "rateHz"]) { context in
                context.setDetail("loadPercent", context.options.scenarioOptions["loadPercent"] ?? "-")
            }
            let report = try run("withOptions", seconds: 1, scenarios: [reading], scenarioOptions: ["loadPercent": "30"]).report
            try assertSane(report)
            XCTAssertEqual(report.scenarioDetails["loadPercent"], "30")
            XCTAssertEqual(report.run.scenarioOptions, ["loadPercent": "30"])
            XCTAssertNil(try run("idle", seconds: 1).report.run.scenarioOptions, "none passed, none recorded")

            let unknown = try run("withOptions", seconds: 1, scenarios: [reading], scenarioOptions: ["loadPercent": "30", "load": "30"]).report
            XCTAssertEqual(unknown.outcome, .harnessError)
            assertFailed(unknown, error: "withOptions has no scenario option 'load' (-ProfScenarioOptions); known: loadPercent, rateHz")
            assertFailed(try run("idle", seconds: 1, scenarioOptions: ["rateHz": "60"]).report, error: "idle has no scenario option 'rateHz'")
        }

        /// A scenario that collects sample times gets every retrieved sample's time and state in its assessment, on the
        /// clock of `runStartNs`, and details it records there reach the report.
        func test_sampleTimes_reachTheAssessment_whichCanRecordDetails() throws {
            let timed = Scenario(
                name: "timed", summary: "marker's spin, with sample times.", marker: .spin, collectsSampleTimes: true,
                assess: { assessment in
                    let times = assessment.sampleTimes?.times ?? []
                    let context = assessment.context
                    context.setDetail("sampleTimes", String(times.count))
                    context.setDetail("ordered", zip(times, times.dropFirst()).allSatisfy { $0.timestamp <= $1.timestamp } ? "yes" : "no")
                    context.setDetail("afterRunStart", times.allSatisfy { $0.timestamp >= context.runStartNs } ? "yes" : "no")
                    context.setDetail("running", String(times.filter(\.isRunning).count))
                    return [ScenarioCheck(name: "timed", status: .pass, detail: "\(times.count) sample times")]
                },
                run: { context in
                    context.loopOnMain { _ in profharness_marker_spin(6) }
                })
            let report = try run("timed", seconds: 2, scenarios: [timed]).report
            try assertSane(report)
            let samples = try XCTUnwrap(report.statistics?.samplesWritten)
            XCTAssertEqual(report.scenarioDetails["sampleTimes"], String(samples))
            XCTAssertEqual(report.scenarioDetails["ordered"], "yes")
            XCTAssertEqual(report.scenarioDetails["afterRunStart"], "yes")
            XCTAssertGreaterThan(Int(report.scenarioDetails["running"] ?? "") ?? 0, Int(samples) / 2, "the main thread spins")
            XCTAssertEqual(report.scenarioChecks.map(\.name), ["timed"])
        }

        func test_sampleTimeCollector_keepsUpToItsLimit() {
            var collector = SampleTimeCollector(limit: 2)
            for index in 0..<5 {
                collector.add(HarnessSample(timestamp: UInt64(index), frames: [1], flags: 0, threadState: ProfilingSample.ThreadState.waiting.rawValue))
            }
            XCTAssertEqual(collector.times.map(\.timestamp), [0, 1])
            XCTAssertEqual(collector.notKept, 3)
            XCTAssertFalse(collector.times[0].isRunning)
            XCTAssertTrue(collector.times[0].isStateKnown)
            XCTAssertFalse(SampleTime(timestamp: 0, threadState: 255).isStateKnown)
        }

        /// The state turns serious mid-run, then the main thread stalls: the tick records the change, the session's
        /// suspensions split at it, and the stall carries the state.
        func test_injectedThermalChange_splitsTheSuspensions_andLabelsTheStall() throws {
            let hot = profharness_atomic_create(0)!
            defer { profharness_atomic_destroy(hot) }
            var hooks = RunnerHooks()
            hooks.thermalState = { profharness_atomic_load(hot) == 0 ? .nominal : .serious }
            let heating = Scenario(name: "heating", summary: "Turns serious, then stalls.") { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { profharness_atomic_store(hot, 1) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Thread.sleep(forTimeInterval: 0.6) }
            }
            let report = try run("heating", scenarios: [heating], hooks: hooks).report
            let thermal = try XCTUnwrap(report.thermal)
            XCTAssertEqual(thermal.changes.map(\.state), [.nominal, .serious])
            XCTAssertEqual(thermal.secondsInState.keys.sorted(), ["nominal", "serious"])
            XCTAssertGreaterThan(thermal.suspensionsByState?["nominal"]?.count ?? 0, 0)
            XCTAssertGreaterThan(thermal.suspensionsByState?["serious"]?.count ?? 0, 0)
            // The stall starts at 2 s; an unrelated stall before the change can be nominal.
            let late = report.watchdog.events.filter { $0.startSeconds >= 1.5 }
            XCTAssertFalse(late.isEmpty, "\(report.watchdog.events)")
            XCTAssertTrue(late.allSatisfy { $0.thermalState == .serious }, "\(report.watchdog.events)")
            XCTAssertEqual(report.device.thermalStateAtEnd, .serious)
        }

        func test_marker_hitRateMeetsTheBudget() throws {
            let report = try run("marker").report
            try assertSane(report)
            let quality = report.stackQuality
            XCTAssertEqual(quality.markerSamples, quality.samplesAnalyzed)
            XCTAssertGreaterThanOrEqual(quality.markerHitRate ?? 0, Criteria.markerHitRateBudget)
            XCTAssertGreaterThan(quality.markerDutyCycle ?? 0, 0.8, "the main thread spins in the marker almost all the time")
            XCTAssertEqual(criterion(5, report)?.status, .pass)
            XCTAssertGreaterThan(quality.reachesMainShare ?? 0, 0.9, "\(quality.deepestSymbols)")
            XCTAssertLessThan(report.watchdog.maxReplyLatencyMs, 50, "6 ms slices answer pings within a slice or two")
            XCTAssertEqual(report.failureReasons, [])
            XCTAssertTrue(report.passed)
        }

        func test_marker_fileBacked_finalizesAndDeletesItsSession() throws {
            let report = try run("marker", seconds: 2, storage: .file).report
            try assertSane(report)
            XCTAssertEqual(report.run.storage, .file)
            let sessions = HarnessEnvironment.sessionsDirectory(root: root)
            let left = (try? FileManager.default.contentsOfDirectory(atPath: sessions.path)) ?? []
            XCTAssertEqual(left.filter { $0.hasSuffix(".embprof") }, [], "the run deletes its finalized session")
        }

        func test_lockStorm_short() throws {
            let report = try run("lockStorm", seconds: 2).report
            try assertSane(report)
            XCTAssertGreaterThan(Int(report.scenarioDetails["mainIterations"] ?? "0") ?? 0, 0)
            XCTAssertGreaterThan(Int(report.scenarioDetails["helperIterations"] ?? "0") ?? 0, 0)
        }

        func test_lifecycle_short() throws {
            let options = HarnessOptions(scenario: "lifecycle", durationSeconds: 2, samplingIntervalMs: 10, reportDirectory: root.path, seed: 3)
            let runner = ScenarioRunner(options: options, app: AppInfo(name: "ProfilingHarnessTests", architecture: "xctest"))
            let finished = expectation(description: "lifecycle report")
            var outcome: RunOutcome?
            try runner.start { result in
                outcome = result
                finished.fulfill()
            }
            wait(for: [finished], timeout: 40)
            let report = try XCTUnwrap(outcome).report
            Self.printSummary(report)
            XCTAssertEqual(report.outcome, .completed)
            XCTAssertEqual(report.errors, [])
            XCTAssertEqual(report.invariants.violationCount, 0, "\(report.invariants.violations)")
            XCTAssertEqual(criterion(1, report)?.status, .pass)
            XCTAssertTrue(report.scenarioDetails["calls"]?.contains("start:started") ?? false, report.scenarioDetails["calls"] ?? "")
        }

        func test_lifecycle_fileBacked_short() throws {
            let report = try run("lifecycle", seconds: 2, storage: .file).report
            XCTAssertEqual(report.outcome, .completed)
            XCTAssertEqual(report.errors, [])
            XCTAssertEqual(report.invariants.violationCount, 0, "\(report.invariants.violations)")
            let calls = report.scenarioDetails["calls"] ?? ""
            XCTAssertTrue(calls.contains("finalize:finalized"), calls)
            XCTAssertTrue(calls.contains("flush:flushed"), calls)
            let sessions = HarnessEnvironment.sessionsDirectory(root: root)
            let left = (try? FileManager.default.contentsOfDirectory(atPath: sessions.path)) ?? []
            XCTAssertEqual(left.filter { $0.hasSuffix(".embprof") }, [], "lifecycle deletes every session it created")
        }

        func test_cpuContention_short() throws {
            // Under contention the suspension budget and the sample count may legitimately suffer (F1 is what
            // this scenario looks for), so only what must hold regardless is asserted.
            let report = try run("cpuContention", seconds: 2).report
            XCTAssertEqual(report.outcome, .completed)
            XCTAssertEqual(report.errors, [])
            XCTAssertEqual(criterion(1, report)?.status, .pass)
            XCTAssertGreaterThan(report.statistics?.samplesWritten ?? 0, 0)
            XCTAssertEqual(Int(report.scenarioDetails["burnerThreads"] ?? "0"), 2 * ProcessInfo.processInfo.activeProcessorCount)
        }

        func test_recoverCheck_emptyDirectory_andAMissingExpectedSession() throws {
            let clean = try run("recoverCheck", seconds: 10).report
            XCTAssertEqual(clean.outcome, .completed)
            XCTAssertNil(clean.statistics, "recoverCheck does not sample")
            XCTAssertLessThan(clean.run.durationSeconds, 9, "it finishes as soon as it is done")
            XCTAssertEqual(clean.scenarioDetails["listedSessions"], "0")
            XCTAssertEqual(clean.invariants.violationCount, 0)
            XCTAssertEqual(clean.errors, [])
            XCTAssertEqual(criterion(2, clean)?.status, .notApplicable)
            XCTAssertTrue(clean.passed)

            // A sidecar for a session that is not there: crashMidSession's session was lost.
            let sessions = HarnessEnvironment.sessionsDirectory(root: root)
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            let expectation = CrashExpectation(
                sessionId: ProfilingSessionID.random().hexString, sessionStartNs: 1, killAtNs: 2, samplingIntervalMs: 10, maxFramesPerSample: 500,
                crashKind: .sigkill, samplesWrittenBeforeKill: 10)
            try JSONEncoder().encode(expectation).write(to: sessions.appendingPathComponent(expectation.sessionId + CrashExpectation.suffix))
            let missing = try run("recoverCheck", seconds: 10).report
            XCTAssertEqual(missing.invariants.violations.map(\.check), [.sessionFiles])
            XCTAssertEqual(criterion(4, missing)?.status, .fail)
            XCTAssertFalse(missing.passed)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sessions.path), [], "the sidecar is removed")
        }

        // MARK: Errors fail the run

        func test_engineStillActiveAfterStop_failsTheRun() throws {
            var hooks = RunnerHooks()
            hooks.waitUntilInactive = { timeout in
                _ = ProfilingEngine.shared.waitUntilInactive(timeout: timeout)  // leave the engine clean for the next test
                return false
            }
            assertFailed(try run("idle", seconds: 1, hooks: hooks).report, error: "the engine was still active 5 s after stop()")
        }

        func test_engineStillActiveAfterStop_inLifecycle_failsTheRun() throws {
            var hooks = RunnerHooks()
            hooks.waitUntilInactive = { timeout in
                _ = ProfilingEngine.shared.waitUntilInactive(timeout: timeout)
                return false
            }
            assertFailed(try run("lifecycle", seconds: 1, hooks: hooks).report, error: "the engine was still active 5 s after stop()")
        }

        func test_scenarioThreadThatDoesNotEnd_failsTheRun() throws {
            let stuck = Scenario(name: "stuckThread", summary: "A helper thread that ignores the end of the run.") { context in
                context.startThread(name: "stuck") { _ in
                    // timed-wait: outlives the runner's 0.5 s wait for scenario threads, on purpose.
                    profharness_sleep_ns(2_000_000_000)
                }
            }
            var hooks = RunnerHooks()
            hooks.threadJoinTimeout = 0.5
            assertFailed(try run("stuckThread", seconds: 1, scenarios: [stuck], hooks: hooks).report, error: "a scenario thread did not end")
        }

        func test_cpuContention_withTooFewBurners_failsTheRun() throws {
            let starved = BuiltInScenarios.makeCPUContention { _ in profharness_burners_start(1) }
            let report = try run("cpuContention", seconds: 1, scenarios: [starved]).report
            XCTAssertEqual(report.scenarioDetails["burnerThreads"], "1")
            assertFailed(report, error: "only 1 of \(2 * ProcessInfo.processInfo.activeProcessorCount) burner threads started")
        }

        /// recoverCheck as the built-in runs it, with the check a test configures.
        private func recoverCheck(_ make: @escaping (ScenarioContext) -> RecoveryCheck) -> Scenario {
            Scenario(name: "recoverCheck", summary: "recoverCheck with a test's file system.", engineUse: .none) { context in
                context.startThread(name: "recover") { context in
                    make(context).run()
                    context.finish()
                }
            }
        }

        func test_recoverCheck_sessionsPathIsAFile_failsTheRun() throws {
            let sessions = HarnessEnvironment.sessionsDirectory(root: root)
            try Data("not a directory".utf8).write(to: sessions)
            assertFailed(try run("recoverCheck", seconds: 10).report, error: "could not read")
        }

        func test_recoverCheck_listingThrows_failsTheRun() throws {
            let scenario = recoverCheck { context in
                RecoveryCheck(context: context, listSessions: { _ in throw RecoveryListError.ioError(errno: EACCES) })
            }
            assertFailed(try run("recoverCheck", seconds: 10, scenarios: [scenario]).report, error: "recoverableSessions failed")
        }

        func test_recoverCheck_listingStaysBusy_failsTheRun() throws {
            let scenario = recoverCheck { context in
                RecoveryCheck(context: context, listSessions: { _ in throw RecoveryListError.busy }, busyRetryDelayNs: 1_000_000)
            }
            assertFailed(try run("recoverCheck", seconds: 10, scenarios: [scenario]).report, error: "recoverableSessions stayed busy")
        }

        func test_recoverCheck_sweepFails_failsTheRun() throws {
            final class Reads {
                var count = 0
            }
            let reads = Reads()
            let scenario = recoverCheck { context in
                RecoveryCheck(
                    context: context,
                    listDirectory: { _ in
                        reads.count += 1
                        if reads.count > 1 { throw CocoaError(.fileReadNoPermission) }
                        return []
                    })
            }
            let report = try run("recoverCheck", seconds: 10, scenarios: [scenario]).report
            XCTAssertEqual(reads.count, 2)
            assertFailed(report, error: "could not sweep")
        }

        // MARK: crashMidSession (with a kill that returns)

        /// Stops the engine instead of killing the test process, so the run delivers its report.
        private var survivableKill: RunnerHooks {
            var hooks = RunnerHooks()
            hooks.killProcess = { _ in
                ProfilingEngine.shared.stop()
                _ = ProfilingEngine.shared.waitUntilInactive(timeout: 2)
            }
            return hooks
        }

        func test_crashMidSession_reportsKilledOnPurpose_andLeavesItsSidecar() throws {
            let report = try run("crashMidSession", seconds: 2, hooks: survivableKill).report
            XCTAssertEqual(report.outcome, .killedOnPurpose)
            XCTAssertEqual(report.run.storage, .file)
            XCTAssertEqual(report.errors, [])
            XCTAssertEqual(criterion(1, report)?.status, .pass)
            XCTAssertTrue(report.passed, "\(report.failureReasons)")
            let sessions = try FileManager.default.contentsOfDirectory(atPath: HarnessEnvironment.sessionsDirectory(root: root).path)
            XCTAssertEqual(sessions.filter { $0.hasSuffix(CrashExpectation.suffix) }.count, 1, "\(sessions)")
            XCTAssertEqual(sessions.filter { $0.hasSuffix(".embprof") }.count, 1, "the session is left unfinalized for recoverCheck")
        }

        func test_crashMidSession_sidecarWriteFailure_failsTheRun() throws {
            // The sessions directory turns read-only once the engine has its file open: the sidecar cannot be written.
            let readOnly = Scenario(name: "crashMidSession", summary: "crashMidSession, unable to write its sidecar.", requiresFileStorage: true) {
                context in
                try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: context.sessionsDirectory.path)
                context.loopOnMain { _ in profharness_marker_spin(5) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { context.terminate(.sigkill) }
            }
            let report = try run("crashMidSession", seconds: 3, scenarios: [readOnly], hooks: survivableKill).report
            XCTAssertEqual(report.outcome, .killedOnPurpose)
            assertFailed(report, error: "could not write the crash sidecar")
        }

        func test_unknownScenario_andRunInProgress_throw() throws {
            let app = AppInfo(name: "ProfilingHarnessTests", architecture: "xctest")
            XCTAssertThrowsError(try ScenarioRunner(options: HarnessOptions(scenario: "nope"), app: app).start { _ in }) { error in
                XCTAssertEqual(error as? ScenarioRunnerError, .unknownScenario("nope"))
            }
            XCTAssertThrowsError(try ScenarioRunner(options: HarnessOptions(), app: app).start { _ in }) { error in
                XCTAssertEqual(error as? ScenarioRunnerError, .noScenario)
            }

            let first = ScenarioRunner(options: HarnessOptions(scenario: "idle", durationSeconds: 1, reportDirectory: root.path), app: app)
            let finished = expectation(description: "first run")
            try first.start { _ in finished.fulfill() }
            XCTAssertThrowsError(try ScenarioRunner(options: HarnessOptions(scenario: "idle", reportDirectory: root.path), app: app).start { _ in }) { error in
                XCTAssertEqual(error as? ScenarioRunnerError, .runInProgress)
            }
            wait(for: [finished], timeout: 30)
        }

        func test_appScenario_replacesOrAddsToTheBuiltIns() throws {
            var ran = false
            let custom = Scenario(name: "appOwn", summary: "An app's own scenario.") { context in
                ran = true
                context.loopOnMain { _ in profharness_marker_spin(2) }
            }
            let options = HarnessOptions(scenario: "appOwn", durationSeconds: 1, samplingIntervalMs: 10, reportDirectory: root.path)
            let runner = ScenarioRunner(options: options, app: AppInfo(name: "ProfilingHarnessTests", architecture: "xctest"), scenarios: [custom])
            XCTAssertEqual(runner.scenarios.count, BuiltInScenarios.all.count + 1)
            let finished = expectation(description: "app scenario report")
            var outcome: RunOutcome?
            try runner.start { result in
                outcome = result
                finished.fulfill()
            }
            wait(for: [finished], timeout: 30)
            XCTAssertTrue(ran)
            let report = try XCTUnwrap(outcome).report
            XCTAssertFalse(report.run.scenarioIsBuiltIn)
            XCTAssertGreaterThan(report.statistics?.samplesWritten ?? 0, 0)
        }

        // MARK: Through the C ABI

        /// What the C callback fills in.
        final class CallbackBox {
            var json: String?
            var callbacks = 0
            let expectation: XCTestExpectation

            init(_ expectation: XCTestExpectation) {
                self.expectation = expectation
            }
        }

        func test_cABI_marker_reportArrivesThroughTheCallbackAndTheQueue() throws {
            let box = CallbackBox(expectation(description: "C callback"))
            let callback: profharness_report_cb = { json, context in
                guard let json, let context else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
                box.json = String(cString: json)
                box.callbacks += 1
                box.expectation.fulfill()
            }
            let request = """
                {"scenario": "marker", "duration": 3, "intervalMs": 10, "architecture": "c-abi-test", "appName": "CABITests",
                 "runtimeVersions": {"c": "11"}, "engineCommit": "test", "reportDir": "\(root.path)"}
                """
            XCTAssertNil(profharness_take_report())
            XCTAssertEqual(profharness_run(request, callback, Unmanaged.passUnretained(box).toOpaque()), PROFHARNESS_RUN_STARTED)
            XCTAssertFalse(profharness_is_done())
            XCTAssertEqual(profharness_run(request, nil, nil), PROFHARNESS_RUN_IN_PROGRESS)
            wait(for: [box.expectation], timeout: 40)
            XCTAssertTrue(profharness_is_done())
            XCTAssertEqual(box.callbacks, 1)

            let taken = try XCTUnwrap(profharness_take_report())
            let json = String(cString: taken)
            free(taken)
            XCTAssertEqual(json, box.json)
            XCTAssertNil(profharness_take_report(), "taken once")

            let report = try JSONDecoder().decode(HarnessReport.self, from: Data(json.utf8))
            Self.printSummary(report)
            try assertSane(report)
            XCTAssertEqual(report.app.architecture, "c-abi-test")
            XCTAssertEqual(report.app.name, "CABITests")
            XCTAssertEqual(report.app.runtimeVersions, ["c": "11"])
            XCTAssertEqual(report.app.engineCommit, "test")
            XCTAssertEqual(report.run.optionsSource, "json")
            XCTAssertGreaterThanOrEqual(report.stackQuality.markerHitRate ?? 0, Criteria.markerHitRateBudget)
        }

        func test_cABI_runtimeMarker_appDrivenLoop_pollsForTheReport() throws {
            let request = #"{"scenario": "runtimeMarker", "duration": 3, "intervalMs": 10, "architecture": "c-abi-loop", "reportDir": "\#(root.path)"}"#
            XCTAssertEqual(profharness_run(request, nil, nil), PROFHARNESS_RUN_STARTED)

            // The "runtime": a loop on the main thread that calls the leaf marker each iteration and does work
            // of its own between calls, returning to the run loop every 6 ms, until the harness says done; then
            // it polls for the report, as a runtime without a callback would.
            let received = expectation(description: "report polled")
            var json: String?
            var iterations = 0
            func slice() {
                if !profharness_is_done() {
                    let deadline = profharness_now_ns() + 6_000_000
                    repeat {
                        profharness_marker_leaf(800)
                        let ownWork = profharness_now_ns() + 200_000
                        var accumulator = 0
                        while profharness_now_ns() < ownWork { accumulator &+= 1 }
                        iterations += accumulator > 0 ? 1 : 0
                    } while profharness_now_ns() < deadline
                } else if let taken = profharness_take_report() {
                    json = String(cString: taken)
                    free(taken)
                    received.fulfill()
                    return
                }
                DispatchQueue.main.async(execute: slice)
            }
            DispatchQueue.main.async(execute: slice)
            wait(for: [received], timeout: 40)

            let report = try JSONDecoder().decode(HarnessReport.self, from: Data(try XCTUnwrap(json).utf8))
            Self.printSummary(report)
            try assertSane(report)
            XCTAssertGreaterThan(iterations, 0)
            let quality = report.stackQuality
            let duty = try XCTUnwrap(quality.markerDutyCycle)
            XCTAssertEqual(duty, 0.8, accuracy: 0.15, "800 us in the leaf for every 200 us outside it")
            XCTAssertEqual(criterion(5, report)?.status, .pass, criterion(5, report)?.detail ?? "")
        }

        func test_cABI_runAcceptedThenRefused_stillDeliversAFailingReport() throws {
            // A run started through the Swift API holds the engine; the C ABI accepts its request, then the runner
            // refuses it. The caller must still get a report, not a done flag with nothing to take.
            let app = AppInfo(name: "ProfilingHarnessTests", architecture: "xctest")
            let swiftRun = expectation(description: "Swift API run")
            try ScenarioRunner(options: HarnessOptions(scenario: "idle", durationSeconds: 1, reportDirectory: root.path), app: app).start { _ in
                swiftRun.fulfill()
            }

            let box = CallbackBox(expectation(description: "C callback"))
            let callback: profharness_report_cb = { json, context in
                guard let json, let context else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
                box.json = String(cString: json)
                box.callbacks += 1
                box.expectation.fulfill()
            }
            let request = #"{"scenario": "idle", "duration": 1, "reportDir": "\#(root.path)"}"#
            XCTAssertEqual(profharness_run(request, callback, Unmanaged.passUnretained(box).toOpaque()), PROFHARNESS_RUN_STARTED)
            wait(for: [box.expectation], timeout: 10)
            XCTAssertTrue(profharness_is_done())
            let taken = try XCTUnwrap(profharness_take_report())
            let json = String(cString: taken)
            free(taken)
            XCTAssertEqual(json, box.json)
            let report = try JSONDecoder().decode(HarnessReport.self, from: Data(json.utf8))
            XCTAssertEqual(report.outcome, .harnessError)
            assertFailed(report, error: "the run was accepted but could not start")
            wait(for: [swiftRun], timeout: 30)
        }

        // MARK: Long runs (opt-in)

        /// Whether the long runs are on: `PROFHARNESS_LONG_RUN=1` in the environment (`swift test`), or a build with
        /// `-DPROFHARNESS_LONG_RUN` (`xcodebuild test` on a simulator, whose test runner gets no environment from the
        /// command line: pass `OTHER_SWIFT_FLAGS='$(inherited) -DPROFHARNESS_LONG_RUN'`).
        static var longRunsEnabled: Bool {
            #if PROFHARNESS_LONG_RUN
                return true
            #else
                return ProcessInfo.processInfo.environment["PROFHARNESS_LONG_RUN"] == "1"
            #endif
        }

        /// 1,000 s, about 100,000 samples at 10 ms, unless `PROFHARNESS_LONG_RUN_SECONDS` says otherwise.
        static var longRunSeconds: Double {
            ProcessInfo.processInfo.environment["PROFHARNESS_LONG_RUN_SECONDS"].flatMap(Double.init) ?? 1000
        }

        func test_longRun_idle() throws {
            try longRun("idle")
        }

        func test_longRun_marker() throws {
            let report = try longRun("marker")
            XCTAssertEqual(criterion(5, report)?.status, .pass, criterion(5, report)?.detail ?? "")
        }

        /// A run as long as a long device run, at 10 ms: what must hold at that scale (no cap reached, no sample skipped
        /// or retrieved twice, a bounded footprint and report), and one line with the numbers to compare.
        @discardableResult
        private func longRun(_ scenario: String) throws -> HarnessReport {
            try XCTSkipUnless(Self.longRunsEnabled, "long runs run only with PROFHARNESS_LONG_RUN=1 or a build with -DPROFHARNESS_LONG_RUN")
            let seconds = Self.longRunSeconds
            let outcome = try run(scenario, seconds: seconds, slack: 120)
            let report = outcome.report
            let statistics = try XCTUnwrap(report.statistics)
            let retrieval = try XCTUnwrap(report.retrieval)
            let expected = try XCTUnwrap(report.invariants.expectedSampleCount)
            let footprint = report.footprint
            let reportBytes = outcome.json.utf8.count
            let tailSeconds = report.run.durationSeconds - report.run.requestedDurationSeconds
            print(
                String(
                    format:
                        "PROFHARNESS_LONG_RUN %@ seconds=%.0f samples=%llu expected=%d...%d nominal=%.0f overruns=%llu p99.9<=%.1fus max=%.1fus "
                        + "footprintMB start=%.1f peak=%.1f end=%.1f retrieves=%d skipped=%d maxSamples=%d engineMs total=%.1f max=%.2f "
                        + "harnessMs total=%.1f max=%.2f reportBytes=%d subWindows=%d stalls=%d eventsDropped=%d maxReply=%.1fms tail=%.2fs",
                    scenario, seconds, statistics.samplesWritten, expected.minimum, expected.maximum, expected.nominal, statistics.intervalOverruns,
                    Double(statistics.suspension.p999Nanoseconds ?? 0) / 1000, Double(statistics.suspension.maxNanoseconds) / 1000,
                    Double(footprint.startBytes) / 1_048_576, Double(footprint.peakBytes) / 1_048_576, Double(footprint.endBytes) / 1_048_576,
                    retrieval.retrieves, retrieval.skipped, retrieval.maxSamples, retrieval.engineTotalMs, retrieval.engineMaxMs,
                    retrieval.harnessTotalMs, retrieval.harnessMaxMs, reportBytes, statistics.externallySuspendedSubWindows.count,
                    report.watchdog.stallCount, report.watchdog.eventsDropped, report.watchdog.maxReplyLatencyMs, tailSeconds))

            try assertSane(report)
            XCTAssertEqual(report.failureReasons, [])
            // Every sample was retrieved exactly once (assertSane: no incrementalSkip or incrementalOverlap), once a
            // second.
            XCTAssertEqual(report.invariants.samplesChecked, Int(statistics.samplesWritten))
            XCTAssertGreaterThanOrEqual(retrieval.retrieves, Int(seconds * 0.9))
            XCTAssertEqual(report.watchdog.eventsDropped, 0, "the watchdog's event cap (\(Watchdog.eventCapacity))")
            XCTAssertLessThan(report.invariants.violations.count, InvariantLog.limit)
            XCTAssertEqual(
                Double(statistics.externallySuspendedSubWindows.count), (report.run.samplingDurationSeconds ?? 0) / SubWindowAccumulator.defaultSeconds,
                accuracy: 1.5, "one sub-window per 3 s")
            // Nothing the runner keeps grows with the run: the footprint stays within 64 MiB of the start, and the
            // report (one sub-window per 3 s) under 1 MiB.
            XCTAssertLessThan(footprint.peakBytes, footprint.startBytes + 64 * 1_048_576)
            XCTAssertLessThan(reportBytes, 1_048_576)
            // The report follows the duration by the teardown's seconds, not by an amount that grows with the run.
            XCTAssertLessThan(tailSeconds, 30)
            return report
        }

        // MARK: Worker policy comparison (opt-in)

        /// Whether the worker-policy comparison runs: `PROFHARNESS_POLICY_COMPARISON=1`, or a build with
        /// `-DPROFHARNESS_POLICY_COMPARISON`.
        static var policyComparisonEnabled: Bool {
            #if PROFHARNESS_POLICY_COMPARISON
                return true
            #else
                return ProcessInfo.processInfo.environment["PROFHARNESS_POLICY_COMPARISON"] == "1"
            #endif
        }

        static let policyComparisonSkip =
            "the worker policy comparison runs only with PROFHARNESS_POLICY_COMPARISON=1 or a build with -DPROFHARNESS_POLICY_COMPARISON"

        /// One line per run for the comparison: the policy asked for and applied, the sample count against the
        /// nominal, the suspension's mean, p99, p99.9 and max, the histogram's counts over 1 ms (buckets from
        /// 1.024 ms) and over 16 ms (the last bucket, from 16.4 ms), interval overruns and the watchdog's worst reply.
        static func printPolicyComparison(_ report: HarnessReport) {
            let statistics = report.statistics
            let suspension = statistics?.suspension
            let histogram = suspension?.histogram ?? []
            let over1ms = histogram.count == 16 ? histogram[11...].reduce(0, +) : 0
            let over16ms = histogram.last ?? 0
            let policy = report.run.workerPolicy
            print(
                String(
                    format:
                        "PROFHARNESS_POLICY_COMPARISON %@ requested=%@ applied=%@ kr=%@ atExit=%@ demoted=%@ samples=%llu nominal=%.0f meanUs=%.1f p99Us=%.0f p999Us=%.0f "
                        + "maxUs=%.1f over1ms=%llu over16ms=%llu suspensions=%llu overruns=%llu maxReplyMs=%.1f stalls=%d f1=%d passed=%@",
                    report.run.scenario, policy?.requested?.rawValue ?? "default", policy?.applied?.rawValue ?? "-",
                    policy?.realtimeKernReturn.map { "\($0)" } ?? "-", policy?.realtimeAtExit.map { "\($0)" } ?? "-",
                    policy?.realtimeDemotedSamples.map { "\($0)" } ?? "-",
                    statistics?.samplesWritten ?? 0, report.invariants.expectedSampleCount?.nominal ?? 0,
                    Double(suspension?.meanNanoseconds ?? 0) / 1000, Double(suspension?.p99Nanoseconds ?? 0) / 1000,
                    Double(suspension?.p999Nanoseconds ?? 0) / 1000, Double(suspension?.maxNanoseconds ?? 0) / 1000, over1ms, over16ms,
                    suspension?.count ?? 0, statistics?.intervalOverruns ?? 0, report.watchdog.maxReplyLatencyMs, report.watchdog.stallCount,
                    report.watchdog.suspendedStallCount, report.passed ? "yes" : "no"))
        }

        /// cpuContention for 10 s at 10 ms at the engine's default (no request, realtime) and under each worker policy,
        /// `PROFHARNESS_POLICY_COMPARISON_REPEATS` times (default 2). Only what must hold whatever the policy is
        /// asserted; the numbers are the result.
        func test_policyComparison_cpuContention_underEachPolicy() throws {
            try XCTSkipUnless(Self.policyComparisonEnabled, Self.policyComparisonSkip)
            let repeats = ProcessInfo.processInfo.environment["PROFHARNESS_POLICY_COMPARISON_REPEATS"].flatMap(Int.init) ?? 2
            for policy in [WorkerPolicy?.none, .interactive, .realtime] {
                for _ in 0..<repeats {
                    let report = try run("cpuContention", seconds: 10, workerPolicy: policy).report
                    Self.printPolicyComparison(report)
                    XCTAssertEqual(report.outcome, .completed)
                    XCTAssertEqual(report.errors, [])
                    XCTAssertEqual(criterion(1, report)?.status, .pass)
                    XCTAssertEqual(report.run.workerPolicy?.requested, policy)
                    XCTAssertNotNil(report.run.workerPolicy?.applied)
                }
            }
        }

        /// idle and lockStorm under realtime (the engine's default) and under interactive: no fault, no deadlock, every
        /// invariant.
        func test_policyComparison_realtime_idleAndLockStorm() throws {
            try XCTSkipUnless(Self.policyComparisonEnabled, Self.policyComparisonSkip)
            for scenario in ["idle", "lockStorm"] {
                for policy in [WorkerPolicy.interactive, .realtime] {
                    let report = try run(scenario, seconds: 10, workerPolicy: policy).report
                    Self.printPolicyComparison(report)
                    try assertSane(report)
                    XCTAssertEqual(report.run.workerPolicy?.requested, policy)
                }
            }
        }

        func test_cABI_rejectsBadRequests() throws {
            XCTAssertEqual(profharness_run(nil, nil, nil), PROFHARNESS_RUN_INVALID_JSON)
            XCTAssertEqual(profharness_run("{", nil, nil), PROFHARNESS_RUN_INVALID_JSON)
            XCTAssertEqual(profharness_run(#"{"scenario": "idle", "intervalMs": 1}"#, nil, nil), PROFHARNESS_RUN_INVALID_JSON)
            XCTAssertEqual(profharness_run(#"{"scenario": "nope"}"#, nil, nil), PROFHARNESS_RUN_UNKNOWN_SCENARIO)
            XCTAssertEqual(profharness_run(#"{"duration": 1}"#, nil, nil), PROFHARNESS_RUN_UNKNOWN_SCENARIO)
        }

        func test_cABI_scenariosJSON_listsTheBuiltIns() throws {
            let text = String(cString: profharness_scenarios_json())
            let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
            XCTAssertEqual(entries.compactMap { $0["name"] as? String }, BuiltInScenarios.all.map(\.name))
            XCTAssertEqual(entries.first { $0["name"] as? String == "runtimeMarker" }?["appDriven"] as? Bool, true)
            XCTAssertEqual(profharness_scenarios_json(), profharness_scenarios_json(), "the same harness-owned string")
        }
    }
#endif
