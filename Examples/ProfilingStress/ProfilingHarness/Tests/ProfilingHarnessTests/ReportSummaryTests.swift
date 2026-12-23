//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import XCTest

    @testable import ProfilingHarness
    @testable import ProfilingHarnessSummary

    final class ReportSummaryTests: XCTestCase {
        private var root: URL!

        override func setUpWithError() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("ReportSummaryTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        override func tearDownWithError() throws {
            try? FileManager.default.removeItem(at: root)
        }

        // MARK: Helpers

        private func report(
            scenario: String, passed: Bool = true, outcome: RunOutcomeKind = .completed, architecture: String = "native-swiftui-sample",
            samples: UInt64 = 300, p99: UInt64 = 32_000, p999: UInt64? = 61_000, max: UInt64 = 61_000, hitRate: Double? = nil, duty: Double? = nil,
            startedAt: String = "2026-12-17T12:00:00.000Z", reasons: [String] = []
        ) -> HarnessReport {
            var report = HarnessReport.example
            report.run.scenario = scenario
            report.run.startedAt = startedAt
            report.run.scenarioOptions = nil
            report.passed = passed
            report.outcome = outcome
            report.failureReasons = reasons
            report.app.architecture = architecture
            report.run.workerPolicy = WorkerPolicyReport(requested: nil, applied: .realtime, realtimeKernReturn: 0)
            report.app.bundleIdentifier = "io.embrace.profiling.SampleApp"
            report.device.model = "iPhone18,1"
            report.device.isSimulator = true
            report.device.osName = "iOS"
            report.device.osVersion = "27.3"
            report.statistics?.samplesWritten = samples
            report.statistics?.suspension.p99Nanoseconds = p99
            report.statistics?.suspension.p999Nanoseconds = p999
            report.statistics?.suspension.maxNanoseconds = max
            report.stackQuality.markerSamples = hitRate == nil ? 0 : Int(samples)
            report.stackQuality.markerHitRate = hitRate
            report.stackQuality.markerDutyCycle = duty
            report.stackQuality.reachesMainShare = 1
            report.statistics?.asyncFramesWalked = 0
            report.stackQuality.asyncFrames = nil
            report.watchdog.stallCount = 0
            report.watchdog.suspendedStallCount = 0
            report.thermal = nil
            report.watchdog.events = []
            return report
        }

        @discardableResult
        private func write(_ report: HarnessReport, to path: String, pretty: Bool = false) throws -> URL {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ReportOutput.encode(report, pretty: pretty).write(to: url)
            return url
        }

        private func write(_ record: DriverRunRecord, to directory: String) throws {
            let url = root.appendingPathComponent(directory).appendingPathComponent(DriverRunRecord.fileName)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(record).write(to: url)
        }

        private func writeText(_ text: String, to path: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        private func record(_ scenario: String, result: String, report: String? = nil, detail: String? = nil) -> DriverRunRecord {
            DriverRunRecord(
                app: "SampleApp", bundleIdentifier: "io.embrace.profiling.SampleApp", scenario: scenario, target: "simulator", deviceId: "SIM-1",
                deviceName: "iPhone 18 Pro", startedAt: "2026-12-17T12:00:00Z", result: result, report: report, detail: detail)
        }

        private func group(_ summary: ReportSummary, _ scenario: String) throws -> SummaryGroup {
            try XCTUnwrap(summary.groups.first { $0.scenario == scenario }, "no group for \(scenario) in \(summary.groups.map(\.scenario))")
        }

        // MARK: Tests

        func test_runDirectory_countsTheConsoleAndContainerCopiesOnce() throws {
            let marker = report(scenario: "marker", hitRate: 0.991, duty: 0.98)
            try write(marker, to: "001-marker/report.json")
            try write(marker, to: "001-marker/reports/20261217-120000-000-marker.json", pretty: true)
            try write(record("marker", result: "pass", report: "report.json"), to: "001-marker")

            let summary = try ReportSummary.load(directory: root)
            XCTAssertEqual(summary.runs.count, 1)
            XCTAssertTrue(summary.allPassed)
            let markerGroup = try group(summary, "marker")
            XCTAssertEqual(markerGroup.cell, "pass")
            XCTAssertEqual(markerGroup.device, "iPhone18,1 simulator iOS 27.3")
            XCTAssertEqual(markerGroup.samplesMin, 300)
            XCTAssertEqual(markerGroup.suspensionP99Microseconds, 32)
            XCTAssertEqual(markerGroup.markerHitRate, 0.991)
        }

        func test_runWithoutReport_borrowsLabelsAndKeepsTheDriverVerdict() throws {
            try write(report(scenario: "idle"), to: "001-idle/report.json")
            try write(record("idle", result: "pass", report: "report.json"), to: "001-idle")
            try write(record("lockStorm", result: "crash", detail: "ended without a report"), to: "002-lockStorm")

            let summary = try ReportSummary.load(directory: root)
            XCTAssertFalse(summary.allPassed)
            let storm = try group(summary, "lockStorm")
            XCTAssertEqual(storm.architecture, "native-swiftui-sample")
            XCTAssertEqual(storm.device, "iPhone18,1 simulator iOS 27.3")
            XCTAssertEqual(storm.cell, "CRASH")
            XCTAssertEqual(storm.failureReasons, ["ended without a report"])
            XCTAssertNil(storm.samplesMin)
        }

        func test_passingReport_withADriverCrash_isACrash() throws {
            try write(report(scenario: "lifecycle"), to: "001-lifecycle/report.json")
            try write(record("lifecycle", result: "crash", report: "report.json", detail: "exited with status 134 after a passing report"), to: "001-lifecycle")

            let run = try XCTUnwrap(try ReportSummary.load(directory: root).runs.first)
            XCTAssertEqual(run.status, .crash)
            XCTAssertEqual(run.reasons.last, "run.sh: exited with status 134 after a passing report")
        }

        func test_deadlockMarker_withoutReport_isADeadlock() throws {
            try write(record("cpuContention", result: "deadlock", detail: "the abort guard reported a deadlock"), to: "001-cpuContention")
            try writeText(
                #"PROFHARNESS_DEADLOCK {"outcome":"deadlock","reason":"watchdogHeartbeatStopped","scenario":"cpuContention"}"# + "\n",
                to: "001-cpuContention/reports/20261217-120000-000-cpuContention.deadlock")
            try writeText(
                #"PROFHARNESS_DEADLOCK {"outcome":"deadlock","reason":"deadlockReportTimedOut","scenario":"lockStorm"}"# + "\n",
                to: "loose/20261217-120000-000-lockStorm.deadlock")

            let summary = try ReportSummary.load(directory: root)
            XCTAssertEqual(summary.runs.count, 2)
            let contention = try group(summary, "cpuContention")
            XCTAssertEqual(contention.cell, "DEADLOCK")
            XCTAssertTrue(contention.failureReasons.contains("deadlock marker: watchdogHeartbeatStopped"), "\(contention.failureReasons)")
            XCTAssertEqual(try group(summary, "lockStorm").cell, "DEADLOCK")
        }

        func test_repeatedRuns_aggregateIntoOneCell() throws {
            try write(report(scenario: "crashMidSession", outcome: .killedOnPurpose, samples: 120, startedAt: "2026-12-17T12:00:00.000Z"), to: "a.json")
            try write(report(scenario: "crashMidSession", outcome: .killedOnPurpose, samples: 180, startedAt: "2026-12-17T12:01:00.000Z"), to: "b.json")
            try write(
                report(
                    scenario: "crashMidSession", passed: false, samples: 90, p99: 512_000, startedAt: "2026-12-17T12:02:00.000Z",
                    reasons: ["criterion 2: p99 512 µs"]), to: "c.json")

            let crash = try group(try ReportSummary.load(directory: root), "crashMidSession")
            XCTAssertEqual(crash.runs, 3)
            XCTAssertEqual(crash.cell, "2/3 pass")
            XCTAssertEqual(crash.samplesMin, 90)
            XCTAssertEqual(crash.samplesMax, 180)
            XCTAssertEqual(crash.suspensionP99Microseconds, 512)
            XCTAssertEqual(crash.failureReasons, ["criterion 2: p99 512 µs"])
        }

        func test_markdown_isAMatrixInBuiltInOrder_withDetails() throws {
            try write(report(scenario: "runtimeMarker", hitRate: 0.78, duty: 0.8), to: "r.json")
            try write(report(scenario: "idle"), to: "i.json")
            try write(report(scenario: "marker", architecture: "uikit-objc", hitRate: 0.99), to: "m.json")
            try write(report(scenario: "scrollStorm", passed: false, reasons: ["criterion 3: 1 stall | suspended"]), to: "s.json")
            try writeText("{\"not\": \"a report\"}", to: "notes.json")

            let summary = try ReportSummary.load(directory: root)
            let markdown = summary.markdown()
            let lines = markdown.components(separatedBy: "\n")
            XCTAssertTrue(lines.contains("| Architecture | Device | idle | marker | runtimeMarker | scrollStorm |"), markdown)
            XCTAssertTrue(lines.contains("| native-swiftui-sample | iPhone18,1 simulator iOS 27.3 | pass | - | pass | FAIL |"), markdown)
            XCTAssertTrue(lines.contains("| uikit-objc | iPhone18,1 simulator iOS 27.3 | - | pass | - | - |"), markdown)
            XCTAssertTrue(
                lines.contains(
                    "| Architecture | Device | Scenario | Result | Samples | Suspension p99 / max | Suspension p99.9 | Marker hit / duty | Reaches main"
                        + " | Async frames | F1 stalls | Failure reasons |"),
                markdown)
            XCTAssertTrue(markdown.contains("| runtimeMarker | pass | 300 | 32 / 61 µs | 61 µs | 78.0% / 80.0% | 100.0% | 0.00/sample | 0 |"), markdown)
            XCTAssertTrue(markdown.contains("criterion 3: 1 stall \\| suspended"), "a | in a reason is escaped: \(markdown)")
            XCTAssertTrue(markdown.contains("- notes.json: not a harness report"), markdown)
            XCTAssertEqual(summary.warnings, ["notes.json: not a harness report"])
        }

        func test_asyncFrames_perSampleFromTheEngine_andTheSplitFromCollectedStacks() throws {
            var collecting = report(scenario: "asyncMarker", samples: 400, startedAt: "2026-12-17T12:00:00.000Z")
            collecting.statistics?.asyncFramesWalked = 360
            collecting.stackQuality.asyncFrames = HarnessReport.example.stackQuality.asyncFrames
            collecting.stackQuality.asyncFrames?.asyncSampleShare = 0.9
            collecting.stackQuality.asyncFrames?.asyncReachesMainShare = 0.995
            collecting.stackQuality.asyncFrames?.syncReachesMainShare = 0.98
            var second = collecting
            second.run.startedAt = "2026-12-17T12:01:00.000Z"
            second.statistics?.asyncFramesWalked = 380
            second.stackQuality.asyncFrames?.asyncSampleShare = 0.95
            second.stackQuality.asyncFrames?.asyncReachesMainShare = 0.97
            second.stackQuality.asyncFrames?.syncReachesMainShare = 1
            second.stackQuality.asyncFrames?.symbolSplitReliable = false
            try write(collecting, to: "a.json")
            try write(second, to: "b.json")
            var plain = report(scenario: "idle")
            plain.statistics?.asyncFramesWalked = 30
            try write(plain, to: "i.json")

            let summary = try ReportSummary.load(directory: root)
            let async = try group(summary, "asyncMarker")
            XCTAssertEqual(async.asyncFramesPerSample, 0.95, "the most over the runs")
            XCTAssertEqual(async.asyncSampleShare, 0.95)
            XCTAssertEqual(async.asyncReachesMainShare, 0.97, "the lowest over the runs")
            XCTAssertEqual(async.syncReachesMainShare, 0.98)
            XCTAssertEqual(async.asyncSplitUnreliableRuns, 1)
            let idle = try group(summary, "idle")
            XCTAssertEqual(idle.asyncFramesPerSample, 0.1)
            XCTAssertNil(idle.asyncSampleShare, "a scenario that doesn't collect its stacks has no split")
            let markdown = summary.markdown()
            XCTAssertTrue(markdown.contains("| 0.95/sample; 95.0% of samples, main 97.0% async / 98.0% other (split unreliable in 1 of 2 runs) |"), markdown)
            XCTAssertTrue(markdown.contains("| 100.0% | 0.10/sample | 0 |"), markdown)
        }

        func test_p999_isTheWorstOverTheRuns_andAbsentFromEarlierReports() throws {
            try write(report(scenario: "cpuContention", p999: 1_024_000, max: 4_000_000, startedAt: "2026-12-17T12:00:00.000Z"), to: "a.json")
            try write(report(scenario: "cpuContention", p999: 16_384_000, max: 40_000_000, startedAt: "2026-12-17T12:01:00.000Z"), to: "b.json")
            try write(report(scenario: "cpuContention", p999: nil, max: 50_000_000, startedAt: "2026-12-17T12:02:00.000Z"), to: "c.json")
            try write(report(scenario: "idle", p999: nil), to: "i.json")

            let summary = try ReportSummary.load(directory: root)
            XCTAssertEqual(try group(summary, "cpuContention").suspensionP999Microseconds, 16_384)
            XCTAssertNil(try group(summary, "idle").suspensionP999Microseconds, "a report from before the field has none")
            let markdown = summary.markdown()
            XCTAssertTrue(markdown.contains("| cpuContention | 3/3 pass | 300 | 32 / 50000 µs | 16384 µs |"), markdown)
            XCTAssertTrue(markdown.contains("| idle | pass | 300 | 32 / 61 µs | - |"), markdown)

            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(summary.json().utf8)) as? [String: Any])
            let groups = try XCTUnwrap(object["groups"] as? [[String: Any]])
            XCTAssertEqual(groups.first { $0["scenario"] as? String == "cpuContention" }?["suspensionP999Microseconds"] as? Double, 16_384)
            XCTAssertNil(groups.first { $0["scenario"] as? String == "idle" }?["suspensionP999Microseconds"])
        }

        func test_workerPolicy_splitsTheCells() throws {
            var engineDefault = report(scenario: "cpuContention", startedAt: "2026-12-17T12:00:00.000Z")
            engineDefault.run.workerPolicy = WorkerPolicyReport(requested: nil, applied: .realtime, realtimeKernReturn: 0)
            var interactive = report(scenario: "cpuContention", startedAt: "2026-12-17T12:01:00.000Z")
            interactive.run.workerPolicy = WorkerPolicyReport(requested: .interactive, applied: .interactive)
            var realtime = report(scenario: "cpuContention", startedAt: "2026-12-17T12:03:00.000Z")
            realtime.run.workerPolicy = WorkerPolicyReport(requested: .realtime, applied: .realtime, realtimeKernReturn: 0)
            var refused = report(scenario: "cpuContention", startedAt: "2026-12-17T12:04:00.000Z")
            refused.run.workerPolicy = WorkerPolicyReport(requested: .realtime, applied: .interactive, realtimeKernReturn: 5)
            var defaultRefused = report(scenario: "cpuContention", startedAt: "2026-12-17T12:05:00.000Z")
            defaultRefused.run.workerPolicy = WorkerPolicyReport(requested: nil, applied: .interactive, realtimeKernReturn: 5)
            var older = report(scenario: "cpuContention", startedAt: "2026-12-17T12:06:00.000Z")
            older.run.workerPolicy = nil
            for (index, entry) in [engineDefault, interactive, realtime, refused, defaultRefused, older].enumerated() {
                try write(entry, to: "\(index).json")
            }

            let summary = try ReportSummary.load(directory: root)
            let cells = summary.groups.map { "\($0.architecture): \($0.runs)" }.sorted()
            XCTAssertEqual(
                cells,
                [
                    "native-swiftui-sample (worker default, applied interactive): 1", "native-swiftui-sample (worker interactive): 1",
                    "native-swiftui-sample (worker realtime, applied interactive): 1", "native-swiftui-sample: 3"
                ])
        }

        func test_engineOff_getsCellsOfItsOwn() throws {
            var on = report(scenario: "frameLoad", startedAt: "2026-12-17T12:00:00.000Z")
            on.run.engine = .on
            var off = report(scenario: "frameLoad", startedAt: "2026-12-17T12:01:00.000Z")
            off.run.engine = .off
            off.run.workerPolicy = WorkerPolicyReport(requested: .interactive)
            var offAgain = report(scenario: "frameLoad", startedAt: "2026-12-17T12:02:00.000Z")
            offAgain.run.engine = .off
            var older = report(scenario: "frameLoad", startedAt: "2026-12-17T12:03:00.000Z")
            older.run.engine = nil
            for (index, entry) in [on, off, offAgain, older].enumerated() {
                try write(entry, to: "\(index).json")
            }

            let summary = try ReportSummary.load(directory: root)
            let cells = summary.groups.map { "\($0.architecture): \($0.runs)" }.sorted()
            XCTAssertEqual(cells, ["native-swiftui-sample (engine off): 2", "native-swiftui-sample: 2"])
        }

        private func thermal(_ seconds: [ThermalStateName: Double]) -> ThermalReport {
            ThermalReport(
                changes: [ThermalChangeReport(atSeconds: 0, state: .nominal)], changesDropped: 0,
                secondsInState: Dictionary(uniqueKeysWithValues: seconds.map { ($0.key.rawValue, $0.value) }))
        }

        private func stall(_ state: ThermalStateName?, suspended: Bool) throws -> WatchdogEventReport {
            var event = try XCTUnwrap(HarnessReport.example.watchdog.events.first)
            event.thermalState = state
            event.mainThreadSuspended = suspended
            return event
        }

        func test_thermal_isTheHottestStateAndTheShareAboveNominal_withHotStalls() throws {
            var cool = report(scenario: "idle")
            cool.thermal = thermal([.nominal: 10])
            var mild = report(scenario: "cpuContention", startedAt: "2026-12-17T12:00:00.000Z")
            mild.thermal = thermal([.nominal: 9, .fair: 1])
            var hot = report(scenario: "cpuContention", startedAt: "2026-12-17T12:01:00.000Z")
            hot.thermal = thermal([.nominal: 62, .fair: 18, .serious: 20])
            hot.watchdog.stallCount = 4
            hot.watchdog.suspendedStallCount = 1
            hot.watchdog.events = [
                try stall(.serious, suspended: true), try stall(.fair, suspended: false), try stall(.nominal, suspended: false),
                try stall(nil, suspended: false)
            ]
            try write(cool, to: "i.json")
            try write(mild, to: "a.json")
            try write(hot, to: "b.json")
            try write(report(scenario: "marker"), to: "m.json")

            let summary = try ReportSummary.load(directory: root)
            let contention = try group(summary, "cpuContention")
            XCTAssertEqual(contention.hottestThermalState, .serious)
            XCTAssertEqual(try XCTUnwrap(contention.thermalAboveNominalShare), 0.38, accuracy: 1e-9, "the largest over the runs")
            XCTAssertEqual(try group(summary, "idle").hottestThermalState, .nominal)
            XCTAssertNil(try group(summary, "marker").hottestThermalState)

            let markdown = summary.markdown()
            XCTAssertTrue(markdown.contains("| F1 stalls | Thermal | Failure reasons |"), markdown)
            XCTAssertTrue(markdown.contains("| 1 of 4 stalls (F1: 1 serious; other: 1 fair) | serious 38% |"), markdown)
            XCTAssertTrue(markdown.contains("| 0 | nominal |"), markdown)
            XCTAssertTrue(markdown.contains("| 0 | - |"), "a report without thermal: \(markdown)")

            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(summary.json().utf8)) as? [String: Any])
            let groups = try XCTUnwrap(object["groups"] as? [[String: Any]])
            XCTAssertEqual(groups.first { $0["scenario"] as? String == "cpuContention" }?["hottestThermalState"] as? String, "serious")
            XCTAssertNil(groups.first { $0["scenario"] as? String == "marker" }?["hottestThermalState"])
        }

        func test_thermal_isLeftOutWhenNoReportHasIt() throws {
            try write(report(scenario: "idle"), to: "i.json")
            let markdown = try ReportSummary.load(directory: root).markdown()
            XCTAssertFalse(markdown.contains("Thermal"), markdown)
        }

        func test_json_carriesTheGroups() throws {
            try write(report(scenario: "idle"), to: "i.json")
            let data = Data(try ReportSummary.load(directory: root).json().utf8)
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["allPassed"] as? Bool, true)
            XCTAssertEqual(object["runs"] as? Int, 1)
            let groups = try XCTUnwrap(object["groups"] as? [[String: Any]])
            XCTAssertEqual(groups.first?["scenario"] as? String, "idle")
            XCTAssertEqual(groups.first?["cell"] as? String, "pass")
        }

        func test_recordWhoseReportDoesNotDecode_usesTheContainerCopy_once() throws {
            try writeText(#"{"app":{"architecture":"native-swiftui-sample","#, to: "001-idle/report.json")
            try write(report(scenario: "idle"), to: "001-idle/reports/20261217-120000-000-idle.json", pretty: true)
            try write(record("idle", result: "pass", report: "report.json"), to: "001-idle")

            let summary = try ReportSummary.load(directory: root)
            XCTAssertEqual(summary.runs.count, 1)
            XCTAssertEqual(summary.runs.first?.status, .pass)
            XCTAssertEqual(summary.runs.first?.source, "001-idle/reports/20261217-120000-000-idle.json")
            XCTAssertEqual(try group(summary, "idle").samplesMin, 300)
        }

        func test_reportsUnderARecordDirectory_areThatRun() throws {
            // A second report in a run's directory, with another identity, is still that run's, not a run of its own.
            try write(report(scenario: "recoverCheck", startedAt: "2026-12-17T12:00:05.000Z"), to: "002-recoverCheck/reports/b.json")
            try write(report(scenario: "recoverCheck", startedAt: "2026-12-17T12:00:01.000Z"), to: "002-recoverCheck/reports/a.json")
            try write(record("recoverCheck", result: "pass", report: "reports/b.json"), to: "002-recoverCheck")

            let summary = try ReportSummary.load(directory: root)
            XCTAssertEqual(summary.runs.count, 1)
            XCTAssertEqual(summary.runs.first?.report?.run.startedAt, "2026-12-17T12:00:05.000Z")
        }

        func test_partialReportInARunsReportsDirectory_isCountedOnce() throws {
            try writeText(
                #"{"encodingFailed":true,"failureReasons":["error: could not encode the report: nan"],"outcome":"harnessError","passed":false,"run":{"scenario":"lockStorm","seed":1}}"#,
                to: "001-lockStorm/reports/20261217-120000-000-lockStorm.json")
            try write(record("lockStorm", result: "fail", report: "reports/20261217-120000-000-lockStorm.json"), to: "001-lockStorm")
            try write(record("idle", result: "crash", detail: "ended without a report"), to: "002-idle")
            try writeText(
                #"{"encodingFailed":true,"failureReasons":["error: could not encode the report: inf"],"outcome":"harnessError","passed":false,"run":{"scenario":"idle","seed":2}}"#,
                to: "002-idle/reports/20261217-120001-000-idle.json")

            let summary = try ReportSummary.load(directory: root)
            XCTAssertEqual(summary.runs.count, 2, "\(summary.runs.map(\.source))")
            XCTAssertEqual(try group(summary, "lockStorm").cell, "FAIL")
            XCTAssertEqual(try group(summary, "idle").failureReasons, ["error: could not encode the report: inf"])
        }

        func test_knownFinding_isShownAndLeftOutOfTheVerdict() throws {
            try write(report(scenario: "idle"), to: "001-idle/report.json")
            try write(record("idle", result: "pass", report: "report.json"), to: "001-idle")
            try write(
                report(scenario: "cpuContention", passed: false, p99: 106_924_000, reasons: ["criterion 2: p99 106924 us"]),
                to: "002-cpuContention/report.json")
            try write(record("cpuContention", result: "fail", report: "report.json"), to: "002-cpuContention")

            let plain = try ReportSummary.load(directory: root)
            XCTAssertFalse(plain.passedExceptKnownFindings)
            XCTAssertEqual(try group(plain, "cpuContention").cell, "FAIL")

            let summary = try ReportSummary.load(directory: root, knownFindings: ["cpuContention"])
            XCTAssertFalse(summary.allPassed)
            XCTAssertTrue(summary.passedExceptKnownFindings)
            XCTAssertEqual(summary.knownFindingRuns.map(\.scenario), ["cpuContention"])
            let contention = try group(summary, "cpuContention")
            XCTAssertEqual(contention.cell, "FAIL (known finding)")
            XCTAssertEqual(contention.knownFindingRuns, 1)
            XCTAssertEqual(contention.suspensionP99Microseconds, 106_924)
            XCTAssertEqual(contention.failureReasons, ["criterion 2: p99 106924 us"])

            let markdown = summary.markdown()
            XCTAssertTrue(markdown.contains("2 run(s): 1 passed, 1 failed as known findings (cpuContention), 0 did not."), markdown)
            XCTAssertTrue(markdown.contains("| native-swiftui-sample | iPhone18,1 simulator iOS 27.3 | pass | FAIL (known finding) |"), markdown)

            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(summary.json().utf8)) as? [String: Any])
            XCTAssertEqual(object["allPassed"] as? Bool, false)
            XCTAssertEqual(object["passedExceptKnownFindings"] as? Bool, true)
            XCTAssertEqual(object["knownFindings"] as? [String], ["cpuContention"])
            XCTAssertEqual(object["knownFindingRuns"] as? Int, 1)
            XCTAssertEqual(object["runs"] as? Int, 2)
            XCTAssertEqual(object["passed"] as? Int, 1)
        }

        func test_knownFinding_coversOnlyAFailingReport() throws {
            try write(record("cpuContention", result: "crash", detail: "ended without a report"), to: "001-cpuContention")
            try write(report(scenario: "lockStorm", passed: false, reasons: ["criterion 3"]), to: "002-lockStorm/report.json")
            try write(record("lockStorm", result: "fail", report: "report.json"), to: "002-lockStorm")

            let summary = try ReportSummary.load(directory: root, knownFindings: ["cpuContention"])
            XCTAssertFalse(summary.passedExceptKnownFindings)
            XCTAssertTrue(summary.knownFindingRuns.isEmpty)
            XCTAssertEqual(try group(summary, "cpuContention").cell, "CRASH")
            XCTAssertEqual(try group(summary, "lockStorm").cell, "FAIL")
        }

        func test_knownFinding_inRepeatedRuns() throws {
            try write(report(scenario: "cpuContention", startedAt: "2026-12-17T12:00:00.000Z"), to: "a.json")
            try write(report(scenario: "cpuContention", passed: false, startedAt: "2026-12-17T12:01:00.000Z", reasons: ["criterion 2"]), to: "b.json")

            let summary = try ReportSummary.load(directory: root, knownFindings: ["cpuContention"])
            XCTAssertTrue(summary.passedExceptKnownFindings)
            XCTAssertEqual(try group(summary, "cpuContention").cell, "1/2 pass (known finding)")
        }

        func test_emptyDirectory_andMissingDirectory_areErrors() {
            XCTAssertThrowsError(try ReportSummary.load(directory: root)) { error in
                XCTAssertEqual(error as? ReportSummaryError, .noRuns(root.path))
            }
            let missing = root.appendingPathComponent("missing")
            XCTAssertThrowsError(try ReportSummary.load(directory: missing)) { error in
                XCTAssertEqual(error as? ReportSummaryError, .notADirectory(missing.path))
            }
        }

        /// run.sh's `all` runs BUILTIN_SCENARIOS, which must name the built-in scenarios in their order.
        func test_runScript_listsTheBuiltInScenarios() throws {
            let script = URL(fileURLWithPath: "\(#filePath)")
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("run.sh")
            let text = try String(contentsOf: script, encoding: .utf8)
            let line = try XCTUnwrap(text.components(separatedBy: "\n").first { $0.hasPrefix("BUILTIN_SCENARIOS=(") })
            let names = line.dropFirst("BUILTIN_SCENARIOS=(".count).dropLast().split(separator: " ").map(String.init)
            XCTAssertEqual(names, BuiltInScenarios.all.map(\.name))
        }
    }
#endif
