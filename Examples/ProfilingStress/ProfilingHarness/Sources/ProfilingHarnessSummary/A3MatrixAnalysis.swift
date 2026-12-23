//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// A3's engine-cost analysis, the matrix section of `run.sh summarize`: for each A3 run with the engine on, its frame
// timing minus that of the engine-off runs either side of it, pooled per (rate, load, interval) cell with a bootstrap
// interval and judged against the A3 spec's budgets (specs .../apps/a03-game-loop.md, "Pass criteria"). It reads a
// directory `run.sh A3 matrix` wrote (`matrix.json` gives the order and each run's neighbours), or any directory with A3
// runs at a constant load with the engine both on and off (the order is then the runs' start times).

#if !os(watchOS)
    import Foundation
    import ProfilingHarness

    /// `matrix.json`, the plan `run.sh A3 matrix` runs and its progress, as far as the analysis reads it.
    public struct A3MatrixManifest: Codable, Equatable, Sendable {
        public static let fileName = "matrix.json"

        public struct Run: Codable, Equatable, Sendable {
            /// The run's directory under `runs/`: `002-120hz-load30-100ms`.
            public var id: String
            /// 1-based, in run order.
            public var index: Int
            public var rateHz: Int
            public var loadPercent: String
            /// `on` or `off`.
            public var engine: String
            /// The sampling interval of an engine-on run.
            public var intervalMs: Int?
            /// An engine-on run's engine-off neighbours (the off-runs just before and after its block), by id.
            public var offNeighbours: [String]
            /// `pending`, `completed` (a report was collected) or `failed` (none, after a retry).
            public var status: String
            public var attempts: Int
            /// The report, relative to the manifest's directory.
            public var report: String?
            public var detail: String?
            /// The `-ProfScenarioOptions` the run gets, as the harness records them (`run.scenarioOptions`).
            public var scenarioOptions: [String: String]?

            public init(
                id: String, index: Int, rateHz: Int, loadPercent: String, engine: String, intervalMs: Int? = nil, offNeighbours: [String] = [],
                status: String = "completed", attempts: Int = 1, report: String? = nil, detail: String? = nil, scenarioOptions: [String: String]? = nil
            ) {
                self.id = id
                self.index = index
                self.rateHz = rateHz
                self.loadPercent = loadPercent
                self.engine = engine
                self.intervalMs = intervalMs
                self.offNeighbours = offNeighbours
                self.status = status
                self.attempts = attempts
                self.report = report
                self.detail = detail
                self.scenarioOptions = scenarioOptions
            }
        }

        public var schemaVersion: Int
        public var runs: [Run]

        public init(schemaVersion: Int = 1, runs: [Run]) {
            self.schemaVersion = schemaVersion
            self.runs = runs
        }
    }

    /// A paired difference pooled over a cell's runs: the mean, and its 95% bootstrap interval (nil with fewer than 2 runs).
    public struct A3Estimate: Codable, Equatable, Sendable {
        public var mean: Double
        public var low: Double?
        public var high: Double?
        public var runs: Int
    }

    /// pass, inconclusive or fail against a budget (``A3Matrix/rule``); 10 ms at 85% is reported, not gated, a cell the
    /// spec gives no budget has none, and a simulator's cell gets no verdict (its display link follows no real panel).
    public enum A3Verdict: String, Codable, Sendable {
        case pass, inconclusive, fail, notGated, noBudget, simulator
    }

    public struct A3BudgetCheck: Codable, Equatable, Sendable {
        /// `hitchCostMsPerS`, `extraDroppedPer60s` or `extraDroppedPercentOfFrames`.
        public var metric: String
        public var limit: Double
        /// The spec's "no increase beyond the repetition noise": fail when the interval's lower end is above `limit` (0),
        /// pass otherwise, rather than asking its upper end to be within it.
        public var noIncrease: Bool
        public var verdict: A3Verdict
    }

    /// Dropped and on-time frames with and without a sample in their first `expected`, pooled over runs, and a one-sided
    /// Fisher's exact test of dropped frames having a sample more often than on-time ones.
    public struct A3Attribution: Codable, Equatable, Sendable {
        public var droppedWithSample: Int
        public var droppedWithoutSample: Int
        public var onTimeWithSample: Int
        public var onTimeWithoutSample: Int
        public var droppedShare: Double?
        public var onTimeShare: Double?
        public var pValue: Double?

        init(droppedWithSample: Int, droppedWithoutSample: Int, onTimeWithSample: Int, onTimeWithoutSample: Int) {
            self.droppedWithSample = droppedWithSample
            self.droppedWithoutSample = droppedWithoutSample
            self.onTimeWithSample = onTimeWithSample
            self.onTimeWithoutSample = onTimeWithoutSample
            let dropped = droppedWithSample + droppedWithoutSample
            let onTime = onTimeWithSample + onTimeWithoutSample
            droppedShare = dropped > 0 ? Double(droppedWithSample) / Double(dropped) : nil
            onTimeShare = onTime > 0 ? Double(onTimeWithSample) / Double(onTime) : nil
            pValue = A3Matrix.fisherExactGreater(droppedWithSample, droppedWithoutSample, onTimeWithSample, onTimeWithoutSample)
        }
    }

    /// One engine-on run's differences from its neighbours.
    public struct A3Pair: Codable, Equatable, Sendable {
        public var run: String
        public var offRuns: [String]
        public var hitchCostMsPerS: Double
        public var extraDroppedPer60s: Double
        public var extraDroppedPercentOfFrames: Double
        public var callbackP99DeltaMs: Double
    }

    /// One (device, scenario, options, interval) cell.
    public struct A3MatrixCell: Codable, Equatable, Sendable {
        public var device: String
        public var scenario: String
        /// The scenario options other than the rate and the load (`warmupSeconds`, `sprites`).
        public var otherOptions: [String: String]
        public var rateHz: Int?
        public var loadPercent: Double?
        public var intervalMs: Int
        /// The valid engine-on runs, and those of them with a valid engine-off neighbour.
        public var onRuns: Int
        public var pairedRuns: Int
        /// The valid engine-off runs the pairs used.
        public var offRuns: Int
        public var hitchCostMsPerS: A3Estimate?
        public var extraDroppedPer60s: A3Estimate?
        public var extraDroppedPercentOfFrames: A3Estimate?
        public var callbackP99DeltaMs: A3Estimate?
        public var pairs: [A3Pair]
        /// Engine-on runs with no valid neighbour, left out of the cost.
        public var unpairedRuns: [String]
        /// Dropped frames per 60 s by cause, over the paired engine-on runs and over the off-runs they used.
        public var droppedPer60sByCauseOn: [String: Double]
        public var droppedPer60sByCauseOff: [String: Double]
        /// Pooled over the valid engine-on runs, overall and by cause (the on-time frames are the same for every cause).
        public var attribution: A3Attribution?
        public var attributionByCause: [String: A3Attribution]
        /// The worst over the valid engine-on runs, in microseconds.
        public var suspensionP99Microseconds: Double?
        public var suspensionMaxMicroseconds: Double?
        public var budgets: [A3BudgetCheck]
        public var verdict: A3Verdict
    }

    public struct A3Exclusion: Codable, Equatable, Sendable {
        public var run: String
        public var reasons: [String]
    }

    /// The analysis `run.sh summarize` prints as its A3 section and carries in `--json` as `a3Matrix`.
    public struct A3MatrixAnalysis: Codable, Equatable, Sendable {
        public var rule: String
        public var cells: [A3MatrixCell]
        /// Runs left out (kept on disk), with why: an exclusion, or a planned run that failed or hasn't run.
        public var exclusions: [A3Exclusion]
        /// From `matrix.json`, when there is one.
        public var plannedRuns: Int?
        public var completedRuns: Int?
        public var failedRuns: Int?
        public var pendingRuns: Int?
    }

    public enum A3Matrix {
        /// A3's `AppInfo.architecture` (A3Scenarios.architecture), which the test runner's reports extend.
        public static let architecture = "uikit-metal-game-loop"
        /// A run whose achieved load is further than this from the asked load, relative to it, is excluded (A3's own
        /// `AchievedLoad.tolerance`).
        public static let loadTolerance = 0.1
        /// frameLoad's load when the run asked for none (A3's `FrameLoopScenarios.defaultLoadPercent`).
        public static let defaultLoadPercent = 60.0
        public static let bootstrapResamples = 10_000
        public static let bootstrapSeed: UInt64 = 0xA3_C057
        public static let causes = ["lateLink", "slowUpdate", "drawableWait", "unknown"]

        public static let rule =
            "Engine cost: each engine-on run minus the mean of its valid engine-off neighbours (the off-runs just before and after it in the run order), "
            + "averaged over the cell's runs, with a 95% percentile bootstrap interval (\(bootstrapResamples) resamples of the runs' differences, fixed seed). "
            + "Verdict: pass when the interval's upper end is within the budget, fail when its lower end is above it, inconclusive when it straddles the budget "
            + "or the cell has fewer than 2 paired runs; a cell passes when every budget it has passes and fails when one fails. "
            + "For the spec's \"no increase in dropped frames beyond the repetition noise\", the extra drops per 60 s fail when the interval's lower end "
            + "is above 0 and pass when the interval includes 0 or lies below it. "
            + "Budgets: 100 ms at 30% and 60% load, hitch cost <= 0.5 ms/s and no increase in drops beyond the noise; "
            + "100 ms at 85%, <= 1 ms/s and <= 1 extra dropped frame per 60 s; "
            + "10 ms at 30% and 60%, <= 2 ms/s and extra dropped frames <= 1% of frames; 10 ms at 85% is reported, not gated. "
            + "A simulator's cells get no verdict: the budgets need a real panel."

        // MARK: Exclusions

        /// Why a run's timing is not used: the run did not complete, the thermal state or Low Power Mode changed or Low
        /// Power Mode was on, a frame interval over 250 ms was left out, or the load came out more than 10% off. Empty
        /// for a usable run.
        public static func exclusionReasons(_ report: HarnessReport) -> [String] {
            var reasons: [String] = []
            let details = report.scenarioDetails
            if report.outcome != .completed { reasons.append("the run ended \(report.outcome.rawValue)") }
            if details["hitchRatioMsPerS"] == nil { reasons.append("no frame timing in the report") }
            if let thermal = report.thermal {
                if thermal.changes.count > 1 || thermal.changesDropped > 0 {
                    let states = thermal.changes.map { "\($0.state.rawValue) at \(String(format: "%.0f", $0.atSeconds)) s" }.joined(separator: ", ")
                    reasons.append("the thermal state changed (\(states))")
                }
            } else if report.device.thermalStateAtStart != report.device.thermalStateAtEnd {
                reasons.append("the thermal state changed (\(report.device.thermalStateAtStart.rawValue) to \(report.device.thermalStateAtEnd.rawValue))")
            }
            if let long = details["excludedLongIntervals"].flatMap(Int.init), long > 0 {
                reasons.append("\(long) frame interval(s) over 250 ms were left out of the timing")
            }
            let lowPower = (report.device.lowPowerModeAtStart, report.device.lowPowerModeAtEnd)
            if lowPower.0 != lowPower.1 {
                reasons.append("Low Power Mode changed during the run (\(lowPower.0 ? "on" : "off") at the start, \(lowPower.1 ? "on" : "off") at the end)")
            } else if lowPower.0 {
                reasons.append("Low Power Mode was on")
            }
            let asked = report.run.scenarioOptions?["loadPercent"].flatMap(Double.init) ?? defaultLoadPercent
            if let achieved = details["loadAchievedPermille"].flatMap(Double.init).map({ $0 / 10 }) {
                let error = asked > 0 ? achieved / asked - 1 : 0
                if abs(error) > loadTolerance {
                    reasons.append(
                        String(
                            format: "the load came out at %.1f%% where %@%% was asked (%+.0f%%, more than %.0f%% off)", achieved, number(asked), error * 100,
                            loadTolerance * 100))
                }
            } else if details["hitchRatioMsPerS"] != nil {
                reasons.append("no achieved load in the report (loadAchievedPermille)")
            }
            return reasons
        }

        // MARK: Statistics

        /// A 95% percentile bootstrap interval for the mean of `values`: `resamples` resamples with replacement, the
        /// 2.5th and 97.5th percentiles of their means (the 251st and the 9,750th of 10,000, sorted). Deterministic for a
        /// seed. Nil with fewer than 2 values.
        public static func bootstrapInterval(_ values: [Double], resamples: Int = bootstrapResamples, seed: UInt64 = bootstrapSeed) -> (low: Double, high: Double)? {
            guard values.count >= 2, resamples > 0 else { return nil }
            var generator = SplitMix64(seed: seed)
            let count = UInt64(values.count)
            var means: [Double] = []
            means.reserveCapacity(resamples)
            for _ in 0..<resamples {
                var sum = 0.0
                for _ in 0..<values.count { sum += values[Int(generator.next() % count)] }
                means.append(sum / Double(values.count))
            }
            means.sort()
            let low = means[Int(Double(resamples) * 0.025)]
            let high = means[max(0, min(resamples - 1, Int((Double(resamples) * 0.975).rounded(.up)) - 1))]
            return (low, high)
        }

        static func estimate(_ values: [Double]) -> A3Estimate? {
            guard !values.isEmpty else { return nil }
            let interval = bootstrapInterval(values)
            return A3Estimate(mean: values.reduce(0, +) / Double(values.count), low: interval?.low, high: interval?.high, runs: values.count)
        }

        /// The one-sided p-value of Fisher's exact test on [[a, b], [c, d]]: the chance, with the margins fixed, of `a` or
        /// more in the top-left cell (rows dropped and on-time frames, columns with and without a sample: of dropped frames
        /// having a sample at least as often as observed, if samples fell on frames regardless of whether they dropped).
        /// Nil when either row is empty.
        public static func fisherExactGreater(_ a: Int, _ b: Int, _ c: Int, _ d: Int) -> Double? {
            let row = a + b
            let column = a + c
            let total = a + b + c + d
            guard row > 0, c + d > 0, min(a, b, c, d) >= 0 else { return nil }
            func logChoose(_ n: Int, _ k: Int) -> Double { lgamma(Double(n + 1)) - lgamma(Double(k + 1)) - lgamma(Double(n - k + 1)) }
            let denominator = logChoose(total, row)
            var p = 0.0
            for x in a...min(row, column) where row - x <= total - column {
                p += exp(logChoose(column, x) + logChoose(total - column, row - x) - denominator)
            }
            return min(1, p)
        }

        // MARK: Budgets

        /// The spec's budgets for a cell: (metric, limit, no increase), nil for 10 ms at 85% (reported, not gated), empty
        /// for a cell it gives none.
        static func budgets(intervalMs: Int, loadPercent: Double?) -> [(metric: String, limit: Double, noIncrease: Bool)]? {
            guard let load = loadPercent else { return [] }
            func near(_ value: Double) -> Bool { abs(load - value) < 0.5 }
            switch intervalMs {
            case 100 where near(30) || near(60): return [("hitchCostMsPerS", 0.5, false), ("extraDroppedPer60s", 0, true)]
            case 100 where near(85): return [("hitchCostMsPerS", 1, false), ("extraDroppedPer60s", 1, false)]
            case 10 where near(30) || near(60): return [("hitchCostMsPerS", 2, false), ("extraDroppedPercentOfFrames", 1, false)]
            case 10 where near(85): return nil
            default: return []
            }
        }

        /// A budget's verdict (``rule``); with `noIncrease`, only the interval's lower end counts.
        static func verdict(_ estimate: A3Estimate?, limit: Double, noIncrease: Bool = false) -> A3Verdict {
            guard let low = estimate?.low, let high = estimate?.high else { return .inconclusive }
            if noIncrease { return low > limit ? .fail : .pass }
            if high <= limit { return .pass }
            if low > limit { return .fail }
            return .inconclusive
        }

        static func combined(_ checks: [A3BudgetCheck]) -> A3Verdict {
            if checks.contains(where: { $0.verdict == .fail }) { return .fail }
            return checks.allSatisfy { $0.verdict == .pass } ? .pass : .inconclusive
        }

        // MARK: Runs

        /// One A3 run's frame timing, from its report's scenario details.
        struct Metrics {
            var hitchRatioMsPerS: Double
            var droppedFrames: Int
            var frames: Int
            var measuredSeconds: Double
            var callbackP99Ms: Double
            var droppedByCause: [String: Int]
            var attribution: [String: Int]

            var droppedPer60s: Double { measuredSeconds > 0 ? Double(droppedFrames) / measuredSeconds * 60 : 0 }
            var droppedPercentOfFrames: Double { frames > 0 ? Double(droppedFrames) / Double(frames) * 100 : 0 }

            init?(_ details: [String: String]) {
                guard let hitch = details["hitchRatioMsPerS"].flatMap(Double.init), let dropped = details["droppedFrames"].flatMap(Int.init),
                    let frames = details["frames"].flatMap(Int.init), let seconds = details["measuredSeconds"].flatMap(Double.init)
                else { return nil }
                hitchRatioMsPerS = hitch
                droppedFrames = dropped
                self.frames = frames
                measuredSeconds = seconds
                callbackP99Ms = details["callbackP99Ms"].flatMap(Double.init) ?? 0
                droppedByCause = Dictionary(uniqueKeysWithValues: causes.map { ($0, details[causeKey("dropped", $0)].flatMap(Int.init) ?? 0) })
                var attribution: [String: Int] = [:]
                var keys = ["droppedWithSample", "droppedWithoutSample", "onTimeWithSample", "onTimeWithoutSample"]
                for cause in causes { keys += [causeKey("droppedWithSample", cause), causeKey("droppedWithoutSample", cause)] }
                for key in keys { if let value = details[key].flatMap(Int.init) { attribution[key] = value } }
                self.attribution = attribution
            }
        }

        /// `droppedLateLink`, as A3's `FrameLoopChecks.causeKey` writes it.
        static func causeKey(_ prefix: String, _ cause: String) -> String {
            prefix + cause.prefix(1).uppercased() + cause.dropFirst()
        }

        struct Entry {
            var name: String
            var manifestKey: String?
            var run: SummaryRun
            var report: HarnessReport
            var group: String
            var engineOn: Bool
            var intervalMs: Int
            var metrics: Metrics?
            var exclusions: [String]
            var offNeighbourKeys: [String]?

            var isValid: Bool { metrics != nil && exclusions.isEmpty }
        }

        /// A run's directory, from its report's path: `001-frameLoad` for `001-frameLoad/reports/x.json` or `001-frameLoad/report.json`.
        static func runName(_ source: String) -> String {
            var parts = source.split(separator: "/").dropLast()
            if parts.last == "reports" { parts = parts.dropLast() }
            return parts.isEmpty ? source : parts.joined(separator: "/")
        }

        static func number(_ value: Double) -> String {
            value == value.rounded() ? String(format: "%.0f", value) : String(format: "%g", value)
        }

        // MARK: Analysis

        /// The analysis of `runs`, with each manifest's directory relative to the summarized one (empty for itself). Nil
        /// when there is no manifest and no group of A3 runs with the engine both on and off.
        public static func analyze(_ runs: [SummaryRun], manifests: [(directory: String, manifest: A3MatrixManifest)] = []) -> A3MatrixAnalysis? {
            func prefix(_ directory: String) -> String { directory.isEmpty ? "" : directory + "/" }
            var entries: [Entry] = []
            for run in runs {
                // The app's runs and the test runner's (`uikit-metal-game-loop-xctest`).
                guard let report = run.report, report.app.architecture.hasPrefix(architecture) else { continue }
                var manifestKey: String?
                var name = runName(run.source)
                var neighbours: [String]?
                // A run of a matrix is the report its matrix.json names; any other report under the matrix's runs/ (an
                // attempt the manifest doesn't name) is left out, so no run counts twice.
                var unnamed = false
                for (directory, manifest) in manifests {
                    if let planned = manifest.runs.first(where: { $0.report.map { prefix(directory) + $0 } == run.source }) {
                        manifestKey = prefix(directory) + planned.id
                        name = prefix(directory) + "runs/" + planned.id
                        neighbours = planned.offNeighbours.map { prefix(directory) + $0 }
                    } else if run.source.hasPrefix(prefix(directory) + "runs/") {
                        unnamed = true
                    }
                }
                if unnamed && manifestKey == nil { continue }
                // Outside a matrix, A3's constant-load runs only: burstLoad's two loads have no single one to pair on.
                let details = report.scenarioDetails
                guard manifestKey != nil || (details["hitchRatioMsPerS"] != nil && details["loadAchievedPermille"] != nil) else { continue }
                let options = report.run.scenarioOptions ?? [:]
                let group = ([run.device, report.run.scenario] + options.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }).joined(separator: "\u{0}")
                entries.append(
                    Entry(
                        name: name, manifestKey: manifestKey, run: run, report: report, group: group, engineOn: report.run.engine != .off,
                        intervalMs: Int(report.run.configuration.samplingIntervalMs), metrics: Metrics(details), exclusions: exclusionReasons(report),
                        offNeighbourKeys: neighbours))
            }

            // Without a manifest, a run's neighbours are the nearest engine-off runs of its group before and after it by
            // start time.
            var neighbourIndices: [Int: [Int]] = [:]
            let byManifestKey = Dictionary(entries.enumerated().compactMap { index, entry in entry.manifestKey.map { ($0, index) } }, uniquingKeysWith: { first, _ in first })
            let loose = Dictionary(grouping: entries.indices.filter { entries[$0].manifestKey == nil }) { entries[$0].group }
            for (_, members) in loose {
                let ordered = members.sorted { entries[$0].report.run.startedAt < entries[$1].report.run.startedAt }
                for (position, index) in ordered.enumerated() where entries[index].engineOn {
                    let before = ordered[..<position].last { !entries[$0].engineOn }
                    let after = ordered[(position + 1)...].first { !entries[$0].engineOn }
                    neighbourIndices[index] = [before, after].compactMap { $0 }
                }
            }
            for index in entries.indices {
                if let keys = entries[index].offNeighbourKeys { neighbourIndices[index] = keys.compactMap { byManifestKey[$0] } }
            }

            let hasPairs = entries.indices.contains { entries[$0].engineOn && !(neighbourIndices[$0] ?? []).isEmpty }
            guard !manifests.isEmpty || hasPairs else { return nil }

            // Cells: the engine-on runs by group and interval.
            var cellKeys: [String] = []
            var cellMembers: [String: [Int]] = [:]
            for index in entries.indices where entries[index].engineOn {
                let key = "\(entries[index].group)\u{0}\(entries[index].intervalMs)"
                if cellMembers[key] == nil { cellKeys.append(key) }
                cellMembers[key, default: []].append(index)
            }
            var cells = cellKeys.map { makeCell(cellMembers[$0] ?? [], entries: entries, neighbours: neighbourIndices) }
            cells.sort { lhs, rhs in
                if lhs.device != rhs.device { return lhs.device < rhs.device }
                if lhs.scenario != rhs.scenario { return lhs.scenario < rhs.scenario }
                if lhs.rateHz != rhs.rateHz { return (lhs.rateHz ?? 0) > (rhs.rateHz ?? 0) }
                if lhs.loadPercent != rhs.loadPercent { return (lhs.loadPercent ?? 0) < (rhs.loadPercent ?? 0) }
                return lhs.intervalMs > rhs.intervalMs
            }

            var exclusions = entries.filter { !$0.exclusions.isEmpty }.map { A3Exclusion(run: $0.name, reasons: $0.exclusions) }
            var counts: (planned: Int, completed: Int, failed: Int, pending: Int) = (0, 0, 0, 0)
            for (directory, manifest) in manifests {
                counts.planned += manifest.runs.count
                for run in manifest.runs {
                    let name = prefix(directory) + "runs/" + run.id
                    switch run.status {
                    case "completed":
                        counts.completed += 1
                        if byManifestKey[prefix(directory) + run.id] == nil {
                            exclusions.append(A3Exclusion(run: name, reasons: ["its report is missing or not an A3 report"]))
                        }
                    case "failed":
                        counts.failed += 1
                        exclusions.append(A3Exclusion(run: name, reasons: ["no report after \(run.attempts) attempt(s)" + (run.detail.map { ": \($0)" } ?? "")]))
                    default:
                        counts.pending += 1
                    }
                }
            }
            exclusions.sort { $0.run < $1.run }
            let fromManifest = !manifests.isEmpty
            return A3MatrixAnalysis(
                rule: rule, cells: cells, exclusions: exclusions, plannedRuns: fromManifest ? counts.planned : nil,
                completedRuns: fromManifest ? counts.completed : nil, failedRuns: fromManifest ? counts.failed : nil, pendingRuns: fromManifest ? counts.pending : nil)
        }

        static func makeCell(_ members: [Int], entries: [Entry], neighbours: [Int: [Int]]) -> A3MatrixCell {
            let first = entries[members[0]]
            var options = first.report.run.scenarioOptions ?? [:]
            let rate = options.removeValue(forKey: "rateHz").flatMap(Int.init) ?? first.report.scenarioDetails["requestedRateHz"].flatMap(Int.init)
            let load = options.removeValue(forKey: "loadPercent").flatMap(Double.init) ?? defaultLoadPercent
            let valid = members.filter { entries[$0].isValid }

            var pairs: [A3Pair] = []
            var unpaired: [String] = []
            var offUsed: [Int] = []
            var paired: [Int] = []
            for index in valid {
                let offs = (neighbours[index] ?? []).filter { entries[$0].isValid }
                guard !offs.isEmpty, let on = entries[index].metrics else {
                    unpaired.append(entries[index].name)
                    continue
                }
                paired.append(index)
                for off in offs where !offUsed.contains(off) { offUsed.append(off) }
                let offMetrics = offs.compactMap { entries[$0].metrics }
                func baseline(_ value: (Metrics) -> Double) -> Double { offMetrics.map(value).reduce(0, +) / Double(offMetrics.count) }
                pairs.append(
                    A3Pair(
                        run: entries[index].name, offRuns: offs.map { entries[$0].name }, hitchCostMsPerS: on.hitchRatioMsPerS - baseline(\.hitchRatioMsPerS),
                        extraDroppedPer60s: on.droppedPer60s - baseline(\.droppedPer60s),
                        extraDroppedPercentOfFrames: on.droppedPercentOfFrames - baseline(\.droppedPercentOfFrames),
                        callbackP99DeltaMs: on.callbackP99Ms - baseline(\.callbackP99Ms)))
            }

            func perMinuteByCause(_ indices: [Int]) -> [String: Double] {
                let metrics = indices.compactMap { entries[$0].metrics }
                let seconds = metrics.reduce(0) { $0 + $1.measuredSeconds }
                guard seconds > 0 else { return [:] }
                return Dictionary(uniqueKeysWithValues: causes.map { cause in (cause, Double(metrics.reduce(0) { $0 + ($1.droppedByCause[cause] ?? 0) }) / seconds * 60) })
            }

            let onMetrics = valid.compactMap { entries[$0].metrics }.filter { $0.attribution["droppedWithSample"] != nil }
            func total(_ key: String) -> Int { onMetrics.reduce(0) { $0 + ($1.attribution[key] ?? 0) } }
            let attribution =
                onMetrics.isEmpty
                ? nil
                : A3Attribution(
                    droppedWithSample: total("droppedWithSample"), droppedWithoutSample: total("droppedWithoutSample"), onTimeWithSample: total("onTimeWithSample"),
                    onTimeWithoutSample: total("onTimeWithoutSample"))
            var byCause: [String: A3Attribution] = [:]
            if let attribution {
                for cause in causes {
                    byCause[cause] = A3Attribution(
                        droppedWithSample: total(causeKey("droppedWithSample", cause)), droppedWithoutSample: total(causeKey("droppedWithoutSample", cause)),
                        onTimeWithSample: attribution.onTimeWithSample, onTimeWithoutSample: attribution.onTimeWithoutSample)
                }
            }

            var p99: Double?
            var maxSuspension: Double?
            for index in valid {
                guard let suspension = entries[index].report.statistics?.suspension else { continue }
                if let value = suspension.p99Nanoseconds.map({ Double($0) / 1000 }) { p99 = max(p99 ?? value, value) }
                let value = Double(suspension.maxNanoseconds) / 1000
                maxSuspension = max(maxSuspension ?? value, value)
            }

            let hitch = estimate(pairs.map(\.hitchCostMsPerS))
            let drops = estimate(pairs.map(\.extraDroppedPer60s))
            let dropShare = estimate(pairs.map(\.extraDroppedPercentOfFrames))
            let estimates = ["hitchCostMsPerS": hitch, "extraDroppedPer60s": drops, "extraDroppedPercentOfFrames": dropShare]
            var checks: [A3BudgetCheck] = []
            var cellVerdict = A3Verdict.noBudget
            if first.report.device.isSimulator {
                cellVerdict = .simulator
            } else if let budgets = budgets(intervalMs: first.intervalMs, loadPercent: load) {
                checks = budgets.map {
                    A3BudgetCheck(
                        metric: $0.metric, limit: $0.limit, noIncrease: $0.noIncrease,
                        verdict: verdict(estimates[$0.metric] ?? nil, limit: $0.limit, noIncrease: $0.noIncrease))
                }
                if !checks.isEmpty { cellVerdict = combined(checks) }
            } else {
                cellVerdict = .notGated
            }
            return A3MatrixCell(
                device: first.run.device, scenario: first.report.run.scenario, otherOptions: options, rateHz: rate, loadPercent: load, intervalMs: first.intervalMs,
                onRuns: valid.count, pairedRuns: pairs.count, offRuns: offUsed.count, hitchCostMsPerS: hitch, extraDroppedPer60s: drops,
                extraDroppedPercentOfFrames: dropShare, callbackP99DeltaMs: estimate(pairs.map(\.callbackP99DeltaMs)), pairs: pairs, unpairedRuns: unpaired,
                droppedPer60sByCauseOn: perMinuteByCause(paired), droppedPer60sByCauseOff: perMinuteByCause(offUsed), attribution: attribution,
                attributionByCause: byCause, suspensionP99Microseconds: p99, suspensionMaxMicroseconds: maxSuspension, budgets: checks, verdict: cellVerdict)
        }
    }

    // MARK: - Output

    extension A3MatrixAnalysis {
        static let metricLabels = [
            "hitchCostMsPerS": "hitch <= %@ ms/s", "extraDroppedPer60s": "drops <= %@ per 60 s", "extraDroppedPercentOfFrames": "drops <= %@%% of frames"
        ]

        /// The matrix section of `run.sh summarize`'s Markdown.
        public func markdown() -> String {
            var lines = ["", "### A3 engine cost", "", rule, ""]
            if let plannedRuns {
                lines += [
                    "matrix.json: \(plannedRuns) run(s) planned, \(completedRuns ?? 0) completed, \(failedRuns ?? 0) failed, \(pendingRuns ?? 0) not run yet.", ""
                ]
            }
            let label = ["Device", "Scenario", "Rate", "Load", "Interval"]
            func key(_ cell: A3MatrixCell) -> [String] {
                let others = cell.otherOptions.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
                return [
                    cell.device, others.isEmpty ? cell.scenario : "\(cell.scenario) (\(others))", cell.rateHz.map { "\($0) Hz" } ?? "-",
                    cell.loadPercent.map { "\(A3Matrix.number($0))%" } ?? "-", "\(cell.intervalMs) ms"
                ]
            }
            let columns = [
                "Paired / on-runs", "Hitch cost, ms/s", "Extra drops per 60 s", "Extra drops, % of frames", "Callback p99 change, ms", "Suspension p99 / max", "Verdict"
            ]
            let header = label + columns
            lines.append(ReportSummary.row(header))
            lines.append(ReportSummary.row(Array(repeating: "---", count: header.count)))
            for cell in cells {
                let suspension = cell.suspensionMaxMicroseconds.map { "\(cell.suspensionP99Microseconds.map { String(format: "%.0f", $0) } ?? "-") / \(String(format: "%.0f µs", $0))" } ?? "-"
                lines.append(
                    ReportSummary.row(
                        key(cell) + [
                            "\(cell.pairedRuns)/\(cell.onRuns)", Self.estimate(cell.hitchCostMsPerS), Self.estimate(cell.extraDroppedPer60s),
                            Self.estimate(cell.extraDroppedPercentOfFrames, decimals: 3), Self.estimate(cell.callbackP99DeltaMs), suspension, Self.verdict(cell)
                        ]))
            }

            lines += ["", "Dropped frames per 60 s by cause, engine on / its engine-off neighbours:", ""]
            let causeHeader = label + A3Matrix.causes
            lines.append(ReportSummary.row(causeHeader))
            lines.append(ReportSummary.row(Array(repeating: "---", count: causeHeader.count)))
            for cell in cells {
                let values = A3Matrix.causes.map { cause in
                    let on = cell.droppedPer60sByCauseOn[cause].map { String(format: "%.2f", $0) } ?? "-"
                    let off = cell.droppedPer60sByCauseOff[cause].map { String(format: "%.2f", $0) } ?? "-"
                    return "\(on) / \(off)"
                }
                lines.append(ReportSummary.row(key(cell) + values))
            }

            lines += [
                "",
                "Attribution, pooled over each cell's engine-on runs: the dropped frames with a sample in their first expected frame length, against the on-time "
                    + "frames with one; p is a one-sided Fisher's exact test of dropped frames having a sample more often than on-time frames (a small p says "
                    + "samples go with the drops, not that they cause them). By cause: the dropped frames of that cause with a sample, and p against the same on-time frames.",
                ""
            ]
            let attributionHeader = label + ["Dropped with sample", "On-time with sample", "p"] + A3Matrix.causes
            lines.append(ReportSummary.row(attributionHeader))
            lines.append(ReportSummary.row(Array(repeating: "---", count: attributionHeader.count)))
            for cell in cells {
                guard let attribution = cell.attribution else {
                    lines.append(ReportSummary.row(key(cell) + Array(repeating: "-", count: 3 + A3Matrix.causes.count)))
                    continue
                }
                let byCause = A3Matrix.causes.map { cause -> String in
                    guard let split = cell.attributionByCause[cause] else { return "-" }
                    let dropped = split.droppedWithSample + split.droppedWithoutSample
                    return dropped == 0 ? "0" : "\(split.droppedWithSample) of \(dropped), p \(Self.p(split.pValue))"
                }
                lines.append(
                    ReportSummary.row(
                        key(cell) + [
                            Self.share(attribution.droppedWithSample, attribution.droppedWithSample + attribution.droppedWithoutSample),
                            Self.share(attribution.onTimeWithSample, attribution.onTimeWithSample + attribution.onTimeWithoutSample), Self.p(attribution.pValue)
                        ] + byCause))
            }

            let unpaired = cells.flatMap(\.unpairedRuns)
            if !unpaired.isEmpty {
                lines += ["", "Engine-on runs with no valid engine-off neighbour, left out of the cost:", ""]
                lines += unpaired.map { "- `\($0)`" }
            }
            lines += ["", "Excluded runs (left out of the analysis, kept on disk):", ""]
            lines += exclusions.isEmpty ? ["- none"] : exclusions.map { "- `\($0.run)`: \($0.reasons.joined(separator: "; "))" }
            return lines.joined(separator: "\n") + "\n"
        }

        static func signed(_ value: Double, _ decimals: Int) -> String { String(format: "%+.\(decimals)f", value) }

        /// `+0.12 [-0.05, +0.31]`, or `+0.12 (1 run)` with no interval.
        static func estimate(_ estimate: A3Estimate?, decimals: Int = 2) -> String {
            guard let estimate else { return "-" }
            guard let low = estimate.low, let high = estimate.high else { return "\(signed(estimate.mean, decimals)) (\(estimate.runs) run)" }
            return "\(signed(estimate.mean, decimals)) [\(signed(low, decimals)), \(signed(high, decimals))]"
        }

        /// `pass`, or with several budgets `inconclusive (hitch <= 1 ms/s pass; drops <= 1 per 60 s inconclusive)`.
        static func verdict(_ cell: A3MatrixCell) -> String {
            switch cell.verdict {
            case .notGated: return "reported, not gated"
            case .noBudget: return "no budget"
            case .simulator: return "simulator: no verdict (the spec's budgets need a real panel)"
            default: break
            }
            let parts = cell.budgets.map { check in
                let label =
                    check.noIncrease
                    ? "drops no increase" : String(format: metricLabels[check.metric] ?? "\(check.metric) <= %@", A3Matrix.number(check.limit))
                return label + " " + check.verdict.rawValue
            }
            return "\(cell.verdict.rawValue) (\(parts.joined(separator: "; ")))"
        }

        static func share(_ part: Int, _ whole: Int) -> String {
            whole > 0 ? "\(part) of \(whole) (\(ReportSummary.percent(Double(part) / Double(whole))))" : "0"
        }

        static func p(_ value: Double?) -> String {
            guard let value else { return "-" }
            return value < 0.001 ? "<0.001" : String(format: "%.3f", value)
        }
    }

    /// SplitMix64: a small seeded generator, so the bootstrap gives the same interval every time.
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
