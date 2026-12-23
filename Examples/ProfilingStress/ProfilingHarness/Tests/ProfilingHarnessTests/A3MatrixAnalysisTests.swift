//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import XCTest

    @testable import ProfilingHarness
    @testable import ProfilingHarnessSummary

    final class A3MatrixAnalysisTests: XCTestCase {
        private var root: URL!

        override func setUpWithError() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("A3MatrixAnalysisTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        override func tearDownWithError() throws {
            try? FileManager.default.removeItem(at: root)
        }

        // MARK: Helpers

        /// A frameLoad report as A3 writes it: 120 s measured at 120 Hz, the load achieved as asked, nothing excluded.
        private func a3Report(
            engine: EngineMode, interval: UInt32 = 100, load: String = "30", rate: String = "120", hitch: Double = 0, dropped: Int = 0,
            frames: Int = 14_400, p99: Double = 4, minute: Int = 0, achievedPermille: Double? = nil, details: [String: String] = [:]
        ) -> HarnessReport {
            var report = HarnessReport.example
            report.app.architecture = A3Matrix.architecture
            report.app.bundleIdentifier = "io.embrace.profiling.A3"
            report.run.scenario = "frameLoad"
            report.run.scenarioIsBuiltIn = false
            report.run.engine = engine
            report.run.configuration.samplingIntervalMs = interval
            report.run.scenarioOptions = ["loadPercent": load, "rateHz": rate, "warmupSeconds": "10"]
            report.run.startedAt = String(format: "2026-12-20T10:%02d:00.000Z", minute)
            report.run.workerPolicy = nil
            report.device.model = "iPhone18,2"
            report.device.osVersion = "27.0"
            report.device.thermalStateAtEnd = .nominal
            report.thermal = ThermalReport(changes: [ThermalChangeReport(atSeconds: 0, state: .nominal)], changesDropped: 0, secondsInState: ["nominal": 130])
            if engine == .off { report.statistics = nil }
            var all = [
                "hitchRatioMsPerS": String(format: "%.3f", hitch), "droppedFrames": String(dropped), "frames": String(frames), "measuredSeconds": "120.000",
                "callbackP99Ms": String(format: "%.3f", p99), "excludedLongIntervals": "0",
                "loadAchievedPermille": String(format: "%.0f", achievedPermille ?? (Double(load) ?? 0) * 10), "droppedLateLink": String(dropped)
            ]
            all.merge(details) { _, new in new }
            report.scenarioDetails = all
            return report
        }

        private func run(_ report: HarnessReport, source: String) -> SummaryRun {
            SummaryRun(
                architecture: A3Matrix.architecture + (report.run.engine == .off ? " (engine off)" : ""), device: "iPhone18,2 iOS 27.0",
                scenario: report.run.scenario, status: .pass, report: report, reasons: [], source: source)
        }

        /// The manifest `run.sh A3 matrix` would write for `kinds` in order (`off`, or an interval), every run completed with
        /// its report in `attempt-1`.
        private func manifest(_ kinds: [String]) -> A3MatrixManifest {
            let ids = kinds.enumerated().map { index, kind in String(format: "%03d-120hz-load30-%@", index + 1, kind == "off" ? "off" : "\(kind)ms") }
            let options = ["loadPercent": "30", "rateHz": "120", "warmupSeconds": "10"]
            let runs = kinds.enumerated().map { index, kind -> A3MatrixManifest.Run in
                let report = "runs/\(ids[index])/attempt-1/001-frameLoad/reports/r.json"
                guard kind != "off" else {
                    return A3MatrixManifest.Run(id: ids[index], index: index + 1, rateHz: 120, loadPercent: "30", engine: "off", report: report, scenarioOptions: options)
                }
                let before = kinds[..<index].lastIndex(of: "off").map { ids[$0] }
                let after = kinds[(index + 1)...].firstIndex(of: "off").map { ids[$0] }
                return A3MatrixManifest.Run(
                    id: ids[index], index: index + 1, rateHz: 120, loadPercent: "30", engine: "on", intervalMs: Int(kind), offNeighbours: [before, after].compactMap { $0 },
                    report: report, scenarioOptions: options)
            }
            return A3MatrixManifest(runs: runs)
        }

        private func source(_ manifest: A3MatrixManifest, _ index: Int) -> String {
            "runs/\(manifest.runs[index].id)/attempt-1/001-frameLoad/reports/r.json"
        }

        private func cell(_ analysis: A3MatrixAnalysis?, interval: Int, load: Double = 30) throws -> A3MatrixCell {
            let analysis = try XCTUnwrap(analysis)
            return try XCTUnwrap(analysis.cells.first { $0.intervalMs == interval && $0.loadPercent == load }, "no \(interval) ms cell at \(load)%")
        }

        // MARK: Pairing

        func test_pairing_usesTheManifestsNeighbours_sharingTheOffRunBetweenBlocks() throws {
            // off, 100, 10, off, 10, 100, off: the middle off-run is a neighbour of all four engine-on runs.
            let plan = manifest(["off", "100", "10", "off", "10", "100", "off"])
            let hitches = [1.0, 2.0, 1.4, 2.0, 2.6, 3.5, 3.0]
            let runs = plan.runs.enumerated().map { index, planned in
                run(
                    a3Report(engine: planned.engine == "off" ? .off : .on, interval: UInt32(planned.intervalMs ?? 100), hitch: hitches[index], minute: index),
                    source: source(plan, index))
            }

            let analysis = A3Matrix.analyze(runs, manifests: [("", plan)])
            let hundred = try cell(analysis, interval: 100)
            XCTAssertEqual(hundred.pairs.map(\.run), ["runs/002-120hz-load30-100ms", "runs/006-120hz-load30-100ms"])
            XCTAssertEqual(hundred.pairs[0].offRuns, ["runs/001-120hz-load30-off", "runs/004-120hz-load30-off"])
            XCTAssertEqual(hundred.pairs[1].offRuns, ["runs/004-120hz-load30-off", "runs/007-120hz-load30-off"])
            // 2.0 − (1.0 + 2.0) / 2 = 0.5 and 3.5 − (2.0 + 3.0) / 2 = 1.0.
            XCTAssertEqual(hundred.pairs.map(\.hitchCostMsPerS), [0.5, 1.0])
            XCTAssertEqual(try XCTUnwrap(hundred.hitchCostMsPerS).mean, 0.75, accuracy: 1e-9)
            XCTAssertEqual(hundred.offRuns, 3)
            let ten = try cell(analysis, interval: 10)
            // 1.4 − 1.5 = −0.1 and 2.6 − 2.5 = 0.1.
            XCTAssertEqual(ten.pairs.map(\.hitchCostMsPerS)[0], -0.1, accuracy: 1e-9)
            XCTAssertEqual(ten.pairs.map(\.hitchCostMsPerS)[1], 0.1, accuracy: 1e-9)
            XCTAssertEqual(ten.pairs.map(\.offRuns)[1], ["runs/004-120hz-load30-off", "runs/007-120hz-load30-off"])
            XCTAssertEqual(analysis?.plannedRuns, 7)
            XCTAssertEqual(analysis?.completedRuns, 7)
        }

        func test_pairing_withoutAManifest_takesTheNearestOffRunsByStartTime() throws {
            let runs = [
                run(a3Report(engine: .off, hitch: 1, minute: 0), source: "001-frameLoad/reports/a.json"),
                run(a3Report(engine: .on, interval: 100, hitch: 3, minute: 3), source: "002-frameLoad/reports/a.json"),
                run(a3Report(engine: .on, interval: 10, hitch: 4, minute: 6), source: "003-frameLoad/reports/a.json"),
                run(a3Report(engine: .off, hitch: 2, minute: 9), source: "004-frameLoad/reports/a.json"),
                run(a3Report(engine: .on, interval: 100, hitch: 5, minute: 12), source: "005-frameLoad/report.json"),
                // Another load: a group of its own, with no engine-off run.
                run(a3Report(engine: .on, interval: 100, load: "60", hitch: 9, minute: 15), source: "006-frameLoad/report.json")
            ]

            let analysis = try XCTUnwrap(A3Matrix.analyze(runs))
            XCTAssertNil(analysis.plannedRuns)
            let hundred = try cell(analysis, interval: 100)
            XCTAssertEqual(hundred.pairs.map(\.offRuns), [["001-frameLoad", "004-frameLoad"], ["004-frameLoad"]])
            XCTAssertEqual(hundred.pairs.map(\.hitchCostMsPerS), [1.5, 3])
            XCTAssertEqual(try cell(analysis, interval: 10).pairs.map(\.hitchCostMsPerS), [2.5])
            let sixty = try cell(analysis, interval: 100, load: 60)
            XCTAssertEqual(sixty.pairedRuns, 0)
            XCTAssertEqual(sixty.unpairedRuns, ["006-frameLoad"])
        }

        func test_noManifest_andNoEngineOffRun_hasNoAnalysis() {
            let runs = [run(a3Report(engine: .on, hitch: 1), source: "001-frameLoad/report.json")]
            XCTAssertNil(A3Matrix.analyze(runs))
            XCTAssertNil(ReportSummary(runs: runs).a3Matrix)
        }

        // MARK: Exclusions

        func test_exclusionReasons() {
            XCTAssertEqual(A3Matrix.exclusionReasons(a3Report(engine: .on)), [])

            var hot = a3Report(engine: .on)
            hot.thermal?.changes.append(ThermalChangeReport(atSeconds: 83, state: .fair))
            XCTAssertEqual(A3Matrix.exclusionReasons(hot), ["the thermal state changed (nominal at 0 s, fair at 83 s)"])

            let long = a3Report(engine: .off, details: ["excludedLongIntervals": "2"])
            XCTAssertEqual(A3Matrix.exclusionReasons(long), ["2 frame interval(s) over 250 ms were left out of the timing"])

            var lowPower = a3Report(engine: .on)
            lowPower.device.lowPowerModeAtStart = true
            lowPower.device.lowPowerModeAtEnd = true
            XCTAssertEqual(A3Matrix.exclusionReasons(lowPower), ["Low Power Mode was on"])
            lowPower.device.lowPowerModeAtEnd = false
            XCTAssertEqual(A3Matrix.exclusionReasons(lowPower), ["Low Power Mode changed during the run (on at the start, off at the end)"])

            // 34.0% for 30% is 13% off; 32.0% is 6.7%, within 10%.
            XCTAssertEqual(
                A3Matrix.exclusionReasons(a3Report(engine: .on, achievedPermille: 340)), ["the load came out at 34.0% where 30% was asked (+13%, more than 10% off)"])
            XCTAssertEqual(A3Matrix.exclusionReasons(a3Report(engine: .on, achievedPermille: 320)), [])
            XCTAssertEqual(
                A3Matrix.exclusionReasons(a3Report(engine: .off, load: "85", achievedPermille: 760)),
                ["the load came out at 76.0% where 85% was asked (-11%, more than 10% off)"])
        }

        func test_excludedRuns_areLeftOutOfThePairs_andListed() throws {
            // off, 100, off, 100, off, 100, off, 100, off: the second off-run hot, the third in Low Power Mode, the last one failed.
            var plan = manifest(["off", "100", "off", "100", "off", "100", "off", "100", "off"])
            plan.runs[8].status = "failed"
            plan.runs[8].attempts = 2
            plan.runs[8].detail = "ended without a report"
            var runs: [SummaryRun] = []
            for (index, planned) in plan.runs.enumerated() where planned.status == "completed" {
                var report = a3Report(engine: planned.engine == "off" ? .off : .on, hitch: planned.engine == "off" ? 1 : 2, minute: index)
                if index == 2 { report.thermal?.changes.append(ThermalChangeReport(atSeconds: 40, state: .fair)) }
                if index == 4 {
                    report.device.lowPowerModeAtStart = true
                    report.device.lowPowerModeAtEnd = true
                }
                runs.append(run(report, source: source(plan, index)))
            }

            let analysis = try XCTUnwrap(A3Matrix.analyze(runs, manifests: [("", plan)]))
            let hundred = try cell(analysis, interval: 100)
            XCTAssertEqual(hundred.onRuns, 4)
            // 004's neighbours are both excluded; 008's later one never ran.
            XCTAssertEqual(hundred.pairs.map(\.run), ["runs/002-120hz-load30-100ms", "runs/006-120hz-load30-100ms", "runs/008-120hz-load30-100ms"])
            XCTAssertEqual(hundred.pairs.map(\.offRuns), [["runs/001-120hz-load30-off"], ["runs/007-120hz-load30-off"], ["runs/007-120hz-load30-off"]])
            XCTAssertEqual(hundred.pairs.map(\.hitchCostMsPerS), [1, 1, 1])
            XCTAssertEqual(hundred.offRuns, 2)
            XCTAssertEqual(hundred.unpairedRuns, ["runs/004-120hz-load30-100ms"])
            XCTAssertEqual(analysis.exclusions.map(\.run), ["runs/003-120hz-load30-off", "runs/005-120hz-load30-off", "runs/009-120hz-load30-off"])
            XCTAssertEqual(analysis.exclusions.first?.reasons, ["the thermal state changed (nominal at 0 s, fair at 40 s)"])
            XCTAssertEqual(analysis.exclusions.last?.reasons, ["no report after 2 attempt(s): ended without a report"])
            XCTAssertEqual(analysis.failedRuns, 1)
        }

        // MARK: Bootstrap

        func test_bootstrap_isDeterministic_andCoversTheMean() throws {
            let values = [0.1, 0.25, 0.4, 0.55, 0.7]
            let first = try XCTUnwrap(A3Matrix.bootstrapInterval(values))
            let second = try XCTUnwrap(A3Matrix.bootstrapInterval(values))
            XCTAssertEqual(first.low, second.low)
            XCTAssertEqual(first.high, second.high)
            XCTAssertLessThan(first.low, 0.4)
            XCTAssertGreaterThan(first.high, 0.4)
            // Narrower than the data's range: the mean of 5 varies less than one value.
            XCTAssertGreaterThan(first.low, 0.1)
            XCTAssertLessThan(first.high, 0.7)

            // Over many samples of a known distribution, the interval holds the true mean most of the time (the percentile
            // bootstrap under-covers somewhat with few runs, so the bound is loose).
            var generator = ProfilingHarnessSummary.SplitMix64(seed: 7)
            var covered = 0
            let trials = 200
            for _ in 0..<trials {
                let sample = (0..<10).map { _ in Double(generator.next() % 1000) / 1000 }  // uniform on [0, 1), mean 0.4995
                let interval = try XCTUnwrap(A3Matrix.bootstrapInterval(sample, resamples: 2000))
                if interval.low <= 0.4995 && 0.4995 <= interval.high { covered += 1 }
            }
            XCTAssertGreaterThan(covered, trials * 85 / 100, "covered \(covered) of \(trials)")

            XCTAssertNil(A3Matrix.bootstrapInterval([0.3]))
            let flat = try XCTUnwrap(A3Matrix.bootstrapInterval([0.3, 0.3, 0.3]))
            XCTAssertEqual(flat.low, 0.3, accuracy: 1e-12)
            XCTAssertEqual(flat.high, 0.3, accuracy: 1e-12)
        }

        // MARK: Verdicts

        func test_verdict_rule() {
            XCTAssertEqual(A3Matrix.verdict(A3Estimate(mean: 0.2, low: 0.1, high: 0.5, runs: 5), limit: 0.5), .pass)
            XCTAssertEqual(A3Matrix.verdict(A3Estimate(mean: 0.5, low: 0.3, high: 0.7, runs: 5), limit: 0.5), .inconclusive)
            XCTAssertEqual(A3Matrix.verdict(A3Estimate(mean: 0.8, low: 0.6, high: 0.9, runs: 5), limit: 0.5), .fail)
            XCTAssertEqual(A3Matrix.verdict(A3Estimate(mean: 0.1, low: nil, high: nil, runs: 1), limit: 0.5), .inconclusive)
            XCTAssertEqual(A3Matrix.verdict(nil, limit: 0.5), .inconclusive)

            // No increase beyond the noise: only the lower end counts.
            XCTAssertEqual(A3Matrix.verdict(A3Estimate(mean: 0.6, low: 0.1, high: 1.2, runs: 5), limit: 0, noIncrease: true), .fail)
            XCTAssertEqual(A3Matrix.verdict(A3Estimate(mean: 0.2, low: -0.2, high: 0.8, runs: 5), limit: 0, noIncrease: true), .pass)
            XCTAssertEqual(A3Matrix.verdict(A3Estimate(mean: 0, low: 0, high: 0, runs: 5), limit: 0, noIncrease: true), .pass)
            XCTAssertEqual(A3Matrix.verdict(A3Estimate(mean: -0.4, low: -0.6, high: -0.1, runs: 5), limit: 0, noIncrease: true), .pass)
            XCTAssertEqual(A3Matrix.verdict(A3Estimate(mean: 0.4, low: nil, high: nil, runs: 1), limit: 0, noIncrease: true), .inconclusive)
        }

        /// Each cell gets the spec's budgets; the paired differences here are constant per cell, so each interval is a point.
        func test_cells_getTheirVerdicts() throws {
            var runs: [SummaryRun] = []
            var minute = 0
            func add(_ load: String, interval: UInt32, on: [Double], dropped: [Int] = [], frames: Int = 14_400) {
                // off, on, off, on, off, ...: each on-run's neighbours have hitch 1 and no drops.
                runs.append(run(a3Report(engine: .off, load: load, hitch: 1, minute: minute), source: "\(minute)/r.json"))
                minute += 1
                for (index, hitch) in on.enumerated() {
                    let drops = index < dropped.count ? dropped[index] : 0
                    runs.append(run(a3Report(engine: .on, interval: interval, load: load, hitch: hitch, dropped: drops, frames: frames, minute: minute), source: "\(minute)/r.json"))
                    minute += 1
                    runs.append(run(a3Report(engine: .off, load: load, hitch: 1, minute: minute), source: "\(minute)/r.json"))
                    minute += 1
                }
            }
            add("30", interval: 100, on: [1.2, 1.2, 1.2], dropped: [2, 2, 2])  // +0.2 <= 0.5 passes; 1 extra drop per 60 s, all above 0: fail
            add("60", interval: 100, on: [1.1, 1.9, 1.5])  // [+0.1, +0.9] straddles 0.5: inconclusive; no extra drops: pass
            add("85", interval: 100, on: [1.5, 1.5, 1.5], dropped: [4, 4, 4])  // hitch pass, 2 extra drops per 60 s > 1: fail
            add("30", interval: 10, on: [2.5, 2.5])  // +1.5 <= 2 ms/s, no extra drops: pass
            add("60", interval: 10, on: [1.5, 1.5], dropped: [288, 288])  // 2% of frames > 1%: fail
            add("85", interval: 10, on: [9, 9])  // reported, not gated
            add("45", interval: 100, on: [1, 1])  // no budget

            let analysis = try XCTUnwrap(A3Matrix.analyze(runs))
            let light = try cell(analysis, interval: 100, load: 30)
            XCTAssertEqual(light.budgets.map(\.metric), ["hitchCostMsPerS", "extraDroppedPer60s"])
            XCTAssertEqual(light.budgets.map(\.noIncrease), [false, true])
            XCTAssertEqual(light.budgets.map(\.verdict), [.pass, .fail])
            XCTAssertEqual(light.verdict, .fail)
            let medium = try cell(analysis, interval: 100, load: 60)
            XCTAssertEqual(medium.budgets.map(\.verdict), [.inconclusive, .pass])
            XCTAssertEqual(medium.verdict, .inconclusive)
            let heavy = try cell(analysis, interval: 100, load: 85)
            XCTAssertEqual(heavy.budgets.map(\.verdict), [.pass, .fail])
            XCTAssertEqual(heavy.verdict, .fail)
            XCTAssertEqual(try XCTUnwrap(heavy.extraDroppedPer60s).mean, 2, accuracy: 1e-9)
            XCTAssertEqual(try cell(analysis, interval: 10, load: 30).verdict, .pass)
            let share = try cell(analysis, interval: 10, load: 60)
            XCTAssertEqual(try XCTUnwrap(share.extraDroppedPercentOfFrames).mean, 2, accuracy: 1e-9)
            XCTAssertEqual(share.verdict, .fail)
            XCTAssertEqual(try cell(analysis, interval: 10, load: 85).verdict, .notGated)
            XCTAssertEqual(try cell(analysis, interval: 100, load: 45).verdict, .noBudget)
            XCTAssertEqual(analysis.cells.map(\.loadPercent), [30, 30, 45, 60, 60, 85, 85])
            XCTAssertEqual(analysis.cells.map(\.intervalMs), [100, 10, 100, 100, 10, 100, 10])
        }

        // MARK: Attribution

        func test_fisherExact_matchesHandComputation() throws {
            // [[3, 1], [1, 3]]: P(X >= 3) = (C(4,3)C(4,1) + C(4,4)C(4,0)) / C(8,4) = (16 + 1) / 70.
            XCTAssertEqual(try XCTUnwrap(A3Matrix.fisherExactGreater(3, 1, 1, 3)), 17.0 / 70, accuracy: 1e-12)
            // [[2, 0], [10, 30]]: P(X = 2) = C(12,2) / C(42,2) = 66 / 861.
            XCTAssertEqual(try XCTUnwrap(A3Matrix.fisherExactGreater(2, 0, 10, 30)), 66.0 / 861, accuracy: 1e-12)
            XCTAssertEqual(try XCTUnwrap(A3Matrix.fisherExactGreater(0, 5, 10, 10)), 1, accuracy: 1e-12)
            XCTAssertNil(A3Matrix.fisherExactGreater(0, 0, 10, 10))
            // A realistic run's size: 72,000 on-time frames, which the log-gamma terms must not lose.
            let p = try XCTUnwrap(A3Matrix.fisherExactGreater(4, 1, 6_000, 66_000))
            XCTAssertGreaterThan(p, 0)
            XCTAssertLessThan(p, 0.01)
        }

        func test_attribution_poolsTheOnRuns_overallAndByCause() throws {
            let attribution: (Int, Int, Int, Int, [String: String]) -> [String: String] = { dws, dwos, ows, owos, extra in
                [
                    "droppedWithSample": String(dws), "droppedWithoutSample": String(dwos), "onTimeWithSample": String(ows),
                    "onTimeWithoutSample": String(owos)
                ].merging(extra) { _, new in new }
            }
            let runs = [
                run(a3Report(engine: .off, minute: 0), source: "1/r.json"),
                run(
                    a3Report(engine: .on, minute: 1, details: attribution(1, 1, 1, 1, ["droppedWithSampleLateLink": "1", "droppedWithoutSampleSlowUpdate": "1"])),
                    source: "2/r.json"),
                run(a3Report(engine: .off, minute: 2), source: "3/r.json"),
                run(a3Report(engine: .on, minute: 3, details: attribution(2, 0, 0, 2, ["droppedWithSampleLateLink": "2"])), source: "4/r.json"),
                run(a3Report(engine: .off, minute: 4), source: "5/r.json")
            ]

            let pooled = try XCTUnwrap(try cell(A3Matrix.analyze(runs), interval: 100).attribution)
            XCTAssertEqual([pooled.droppedWithSample, pooled.droppedWithoutSample, pooled.onTimeWithSample, pooled.onTimeWithoutSample], [3, 1, 1, 3])
            XCTAssertEqual(try XCTUnwrap(pooled.pValue), 17.0 / 70, accuracy: 1e-12)
            XCTAssertEqual(pooled.droppedShare, 0.75)
            XCTAssertEqual(pooled.onTimeShare, 0.25)
            let byCause = try cell(A3Matrix.analyze(runs), interval: 100).attributionByCause
            let lateLink = try XCTUnwrap(byCause["lateLink"])
            XCTAssertEqual([lateLink.droppedWithSample, lateLink.droppedWithoutSample], [3, 0])
            // [[3, 0], [1, 3]]: P(X = 3) = C(4,3)C(3,0) / C(7,3) = 4 / 35.
            XCTAssertEqual(try XCTUnwrap(lateLink.pValue), 4.0 / 35, accuracy: 1e-12)
            XCTAssertEqual(byCause["slowUpdate"].map { [$0.droppedWithSample, $0.droppedWithoutSample] }, [0, 1])
        }

        // MARK: Summary

        func test_summary_splitsCellsByOptionsAndInterval_andCarriesTheAnalysis() throws {
            let plan = manifest(["off", "100", "10", "off"])
            for (index, planned) in plan.runs.enumerated() {
                let report = a3Report(engine: planned.engine == "off" ? .off : .on, interval: UInt32(planned.intervalMs ?? 100), hitch: 1, minute: index)
                let url = root.appendingPathComponent(source(plan, index))
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try ReportOutput.encode(report, pretty: false).write(to: url)
            }
            // At another load, outside the manifest.
            let other = root.appendingPathComponent("loose/r.json")
            try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ReportOutput.encode(a3Report(engine: .on, interval: 100, load: "60", hitch: 1, minute: 30), pretty: false).write(to: other)
            // matrix.json as run.sh writes it, with fields the analysis doesn't read.
            let encoder = JSONEncoder()
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(plan)) as? [String: Any])
            object["optionsKey"] = "rates=120 loads=30 intervals=100,10 reps=1 duration=130 warmup=10"
            object["runs"] = (object["runs"] as? [[String: Any]])?.map { $0.merging(["position": "block 1 of 1", "excluded": false, "exclusions": [String]()]) { old, _ in old } }
            try JSONSerialization.data(withJSONObject: object).write(to: root.appendingPathComponent(A3MatrixManifest.fileName))

            let summary = try ReportSummary.load(directory: root)
            XCTAssertTrue(summary.warnings.isEmpty, "\(summary.warnings)")
            let labels = summary.groups.map { "\($0.architecture) | \($0.scenarioLabel): \($0.runs)" }
            XCTAssertEqual(
                labels,
                [
                    "uikit-metal-game-loop (engine off) | frameLoad (loadPercent=30, rateHz=120, warmupSeconds=10): 2",
                    "uikit-metal-game-loop (interval 10 ms) | frameLoad (loadPercent=30, rateHz=120, warmupSeconds=10): 1",
                    "uikit-metal-game-loop (interval 100 ms) | frameLoad (loadPercent=30, rateHz=120, warmupSeconds=10): 1",
                    "uikit-metal-game-loop (interval 100 ms) | frameLoad (loadPercent=60, rateHz=120, warmupSeconds=10): 1"
                ])
            let analysis = try XCTUnwrap(summary.a3Matrix)
            XCTAssertEqual(analysis.plannedRuns, 4)
            XCTAssertEqual(try cell(analysis, interval: 100).pairs.map(\.offRuns), [["runs/001-120hz-load30-off", "runs/004-120hz-load30-off"]])

            let markdown = summary.markdown()
            XCTAssertTrue(markdown.contains("| frameLoad (loadPercent=30, rateHz=120, warmupSeconds=10) |"), markdown)
            XCTAssertTrue(markdown.contains("### A3 engine cost"), markdown)
            XCTAssertTrue(markdown.contains("pass when the interval's upper end is within the budget"), markdown)
            XCTAssertTrue(markdown.contains("matrix.json: 4 run(s) planned, 4 completed, 0 failed, 0 not run yet."), markdown)
            let json = try summary.json()
            XCTAssertTrue(json.contains("\"a3Matrix\""))
            XCTAssertTrue(json.contains("\"hitchCostMsPerS\""))
            XCTAssertTrue(json.contains("\"options\""))
        }

        /// Another app's engine-on runs at two intervals share their rows and columns as before: only A3's (or runs with
        /// scenario options) are split by interval.
        func test_otherApps_runsAtTwoIntervals_keepTheirRows() throws {
            var runs: [SummaryRun] = []
            for (index, (scenario, interval)) in [("marker", 10), ("marker", 100), ("idle", 10), ("idle", 100), ("marker", 10)].enumerated() {
                var report = HarnessReport.example
                report.run.scenario = scenario
                report.run.scenarioOptions = nil
                report.run.configuration.samplingIntervalMs = UInt32(interval)
                report.run.startedAt = "2026-12-20T10:0\(index):00.000Z"
                runs.append(
                    SummaryRun(
                        architecture: report.app.architecture, device: "iPhone17,1 iOS 26.2.0", scenario: scenario, status: .pass, report: report, reasons: [],
                        source: "\(index)/r.json"))
            }

            let summary = ReportSummary(runs: runs)
            XCTAssertEqual(summary.runs.map(\.architecture), Array(repeating: "uikit-objc", count: 5))
            XCTAssertEqual(summary.groups.map { "\($0.architecture) | \($0.scenarioLabel): \($0.runs)" }, ["uikit-objc | idle: 2", "uikit-objc | marker: 3"])
            XCTAssertNil(summary.groups.first?.options)
            XCTAssertNil(summary.a3Matrix)
            let markdown = summary.markdown()
            XCTAssertTrue(markdown.contains("| Architecture | Device | idle | marker |"), markdown)
            XCTAssertTrue(markdown.contains("| uikit-objc | iPhone17,1 iOS 26.2.0 | 2/2 pass | 3/3 pass |"), markdown)
            XCTAssertFalse(markdown.contains("interval"), markdown)
        }

        /// A run directory holding two attempts' reports counts once: the report matrix.json names.
        func test_onlyTheReportTheManifestNames_counts() throws {
            var plan = manifest(["off", "100", "off"])
            plan.runs[1].report = "runs/\(plan.runs[1].id)/attempt-2/001-frameLoad/reports/r.json"
            plan.runs[1].attempts = 2
            let runs = [
                run(a3Report(engine: .off, hitch: 1, minute: 0), source: source(plan, 0)),
                // An interrupted invocation's report, which the manifest doesn't name.
                run(a3Report(engine: .on, hitch: 9, minute: 1), source: source(plan, 1)),
                run(a3Report(engine: .on, hitch: 2, minute: 3), source: "runs/\(plan.runs[1].id)/attempt-2/001-frameLoad/reports/r.json"),
                run(a3Report(engine: .off, hitch: 1, minute: 4), source: source(plan, 2))
            ]

            let hundred = try cell(A3Matrix.analyze(runs, manifests: [("", plan)]), interval: 100)
            XCTAssertEqual(hundred.onRuns, 1)
            XCTAssertEqual(hundred.pairs.map(\.hitchCostMsPerS), [1])
            XCTAssertEqual(hundred.unpairedRuns, [])
        }

        func test_simulatorCells_getNoVerdict() throws {
            var runs: [SummaryRun] = []
            for (minute, engine) in [EngineMode.off, .on, .off, .on, .off].enumerated() {
                var report = a3Report(engine: engine, hitch: engine == .on ? 9 : 1, minute: minute)
                report.device.isSimulator = true
                runs.append(run(report, source: "\(minute)/r.json"))
            }

            let analysis = try XCTUnwrap(A3Matrix.analyze(runs))
            let simulated = try cell(analysis, interval: 100)
            XCTAssertEqual(simulated.verdict, .simulator)
            XCTAssertEqual(simulated.budgets, [])
            XCTAssertEqual(try XCTUnwrap(simulated.hitchCostMsPerS).mean, 8, accuracy: 1e-9)
            XCTAssertTrue(analysis.markdown().contains("simulator: no verdict (the spec's budgets need a real panel)"))
        }

        /// A planned run with no report shares the column of the runs of its options.
        func test_runWithoutReport_takesItsPlannedOptions() throws {
            let plan = manifest(["off", "100", "off"])
            let runs = [
                run(a3Report(engine: .off, minute: 0), source: source(plan, 0)),
                SummaryRun(
                    architecture: A3Matrix.architecture, device: "iPhone18,2 iOS 27.0", scenario: "frameLoad", status: .crash, report: nil,
                    reasons: ["ended without a report"], source: "runs/\(plan.runs[1].id)/attempt-1/001-frameLoad/run.json"),
                run(a3Report(engine: .off, minute: 2), source: source(plan, 2))
            ]

            let summary = ReportSummary(runs: runs, manifests: [("", plan)])
            XCTAssertEqual(Set(summary.groups.map(\.scenarioLabel)), ["frameLoad (loadPercent=30, rateHz=120, warmupSeconds=10)"])
        }
    }
#endif
