//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// `run.sh summarize <dir>`: one table from a directory of reports, architecture × scenario × device. It decodes the
// reports with Report.swift's own types, so it reads exactly what the harness writes.

#if !os(watchOS)
    import Foundation
    import ProfilingHarness

    /// What `run.sh` writes beside each run's files as `run.json`: how the process ended, which the report alone
    /// can't say (a crash or a deadlock before the report, or instead of it).
    public struct DriverRunRecord: Codable, Equatable, Sendable {
        public static let fileName = "run.json"

        /// The app as given to `run.sh`: a known name or a path.
        public var app: String
        public var bundleIdentifier: String?
        public var scenario: String
        /// `simulator`, `device` or `macos`.
        public var target: String
        public var deviceId: String?
        public var deviceName: String?
        /// ISO 8601, UTC.
        public var startedAt: String
        /// The process's exit status where the launcher reports it (128 + the signal for a signal); absent when
        /// it doesn't.
        public var exitStatus: Int?
        /// `run.sh`'s verdict: a ``RunStatus`` raw value.
        public var result: String
        /// The report, relative to this file's directory; absent when none was found.
        public var report: String?
        /// Why the run did not pass, in `run.sh`'s words.
        public var detail: String?

        public init(
            app: String, bundleIdentifier: String? = nil, scenario: String, target: String, deviceId: String? = nil, deviceName: String? = nil,
            startedAt: String, exitStatus: Int? = nil, result: String, report: String? = nil, detail: String? = nil
        ) {
            self.app = app
            self.bundleIdentifier = bundleIdentifier
            self.scenario = scenario
            self.target = target
            self.deviceId = deviceId
            self.deviceName = deviceName
            self.startedAt = startedAt
            self.exitStatus = exitStatus
            self.result = result
            self.report = report
            self.detail = detail
        }
    }

    /// How one run ended.
    public enum RunStatus: String, Codable, CaseIterable, Sendable {
        case pass
        /// The report says it failed.
        case fail
        /// The watchdog detected a deadlock (the report's outcome, or a `.deadlock` marker).
        case deadlock
        /// The process died without a report, or after a passing one.
        case crash
        /// `run.sh` stopped the process after its timeout.
        case timeout
        /// The process ended without a report and `run.sh` could not say why.
        case noReport

        /// The matrix cell for a single run.
        var cell: String {
            switch self {
            case .pass: return "pass"
            case .fail: return "FAIL"
            case .deadlock: return "DEADLOCK"
            case .crash: return "CRASH"
            case .timeout: return "TIMEOUT"
            case .noReport: return "NO REPORT"
            }
        }
    }

    /// One run, from its report, its `run.json`, or both.
    public struct SummaryRun: Sendable {
        public var architecture: String
        public var device: String
        public var scenario: String
        public var status: RunStatus
        public var report: HarnessReport?
        public var reasons: [String]
        /// The file the run was read from, relative to the summarized directory.
        public var source: String
        /// For a run of a `run.sh A3 matrix` with no report, the scenario options its `matrix.json` planned, so it shares
        /// its column with the runs that have one.
        public var plannedOptions: [String: String]? = nil

        /// The scenario options its cell goes by: the report's, or for a run without one those planned for it.
        var options: [String: String]? {
            (report?.run.scenarioOptions ?? (report == nil ? plannedOptions : nil)).flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    /// The runs of one scenario by one architecture on one device: one cell of the table.
    public struct SummaryGroup: Codable, Equatable, Sendable {
        public var architecture: String
        public var device: String
        public var scenario: String
        /// The runs' scenario options (`-ProfScenarioOptions`), absent when they gave none: runs with different options
        /// get groups of their own.
        public var options: [String: String]?
        public var runs: Int
        public var passed: Int
        /// Runs by ``RunStatus`` raw value.
        public var statuses: [String: Int]
        /// `pass`, `FAIL`, ... for one run; `2/3 pass` for several.
        public var cell: String
        /// The engine's samples written, the smallest and largest over the runs that sampled.
        public var samplesMin: UInt64?
        public var samplesMax: UInt64?
        /// The worst suspension p99 (the histogram's estimate) and max over the runs, in microseconds.
        public var suspensionP99Microseconds: Double?
        public var suspensionMaxMicroseconds: Double?
        /// The worst suspension p99.9 (the histogram's estimate) over the runs that report one, in microseconds.
        public var suspensionP999Microseconds: Double?
        /// The lowest marker hit rate over the runs with marker samples, and that run's duty cycle.
        public var markerHitRate: Double?
        public var markerDutyCycle: Double?
        /// The lowest share of walks reaching main.
        public var reachesMainShare: Double?
        /// The most async frames per sample over the runs (the engine's `asyncFramesWalked ÷ samplesWritten`).
        public var asyncFramesPerSample: Double?
        /// From the runs that collect their stacks: the largest share of samples with an async frame, and the lowest
        /// share of async and of other samples reaching main.
        public var asyncSampleShare: Double?
        public var asyncReachesMainShare: Double?
        public var syncReachesMainShare: Double?
        /// The runs whose symbol split is unreliable (``AsyncFramesReport/symbolSplitReliable`` false): the symbols
        /// found far fewer, or more, async frames than the engine counted, so their split is not to be read as is.
        public var asyncSplitUnreliableRuns: Int
        public var stalls: Int
        /// Stalls with the main thread suspended (README criterion 3).
        public var suspendedStalls: Int
        /// The hottest thermal state any run reached, and the largest share of a run's time above nominal. Nil when
        /// no run reports its thermal state over time.
        public var hottestThermalState: ThermalStateName?
        public var thermalAboveNominalShare: Double?
        /// The F1 stalls, and the other stalls, that began in a state known and not nominal, by
        /// ``ThermalStateName`` raw value. Nil when there are none.
        public var suspendedStallThermalStates: [String: Int]?
        public var otherStallThermalStates: [String: Int]?
        /// Every distinct failure reason, in the order first seen.
        public var failureReasons: [String]
        /// Runs whose report failed in a scenario given as a known finding: shown as they are, with
        /// `(known finding)` in the cell, and left out of the verdict.
        public var knownFindingRuns: Int

        /// The scenario and its options: `frameLoad (loadPercent=30, rateHz=120)`.
        public var scenarioLabel: String { ReportSummary.scenarioLabel(scenario, options) }
    }

    /// Why a directory could not be summarized.
    public enum ReportSummaryError: Error, Equatable, CustomStringConvertible {
        case notADirectory(String)
        case noRuns(String)

        public var description: String {
            switch self {
            case let .notADirectory(path): return "\(path) is not a directory"
            case let .noRuns(path): return "no reports or run.json files under \(path)"
            }
        }
    }

    /// A directory of reports, summarized.
    public struct ReportSummary {
        public var runs: [SummaryRun]
        public var groups: [SummaryGroup]
        /// Files that looked like reports but could not be read.
        public var warnings: [String]
        /// Scenarios whose failure is a known finding, not a regression (an open question): a run of one whose
        /// report failed still shows its result and numbers, but is left out of ``passedExceptKnownFindings``.
        /// A crash, deadlock, timeout or missing report in such a scenario is not the known finding and still counts.
        public var knownFindings: Set<String>
        /// A3's engine-cost analysis, when the directory holds a `run.sh A3 matrix` manifest or A3 runs with the engine
        /// both on and off (A3MatrixAnalysis.swift).
        public var a3Matrix: A3MatrixAnalysis?

        public var allPassed: Bool { runs.allSatisfy { $0.status == .pass } }

        /// The verdict `profharness-summarize` exits with: every run passed or is a known finding.
        public var passedExceptKnownFindings: Bool { runs.allSatisfy { $0.status == .pass || isKnownFinding($0) } }

        /// The runs left out of the verdict as known findings.
        public var knownFindingRuns: [SummaryRun] { runs.filter { isKnownFinding($0) } }

        public func isKnownFinding(_ run: SummaryRun) -> Bool {
            Self.isKnownFinding(run, knownFindings: knownFindings)
        }

        static func isKnownFinding(_ run: SummaryRun, knownFindings: Set<String>) -> Bool {
            run.status == .fail && knownFindings.contains(run.scenario)
        }

        // MARK: Loading

        /// Reads every report (`*.json`), `run.json` and `.deadlock` marker under `directory`, at any depth. A
        /// report is counted once however many copies there are (the console line and the file from the app's
        /// container are the same run). `knownFindings` names the scenarios whose failure is a known finding.
        public static func load(directory: URL, knownFindings: Set<String> = [], fileManager: FileManager = .default) throws -> ReportSummary {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw ReportSummaryError.notADirectory(directory.path)
            }
            let root = directory.standardizedFileURL.resolvingSymlinksInPath()
            var files: [URL] = []
            if let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) {
                for case let url as URL in enumerator where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                    files.append(url.standardizedFileURL.resolvingSymlinksInPath())
                }
            }
            files.sort { $0.path < $1.path }

            var loader = Loader(root: root)
            for file in files { loader.read(file) }
            let summary = loader.assemble(knownFindings: knownFindings)
            guard !summary.runs.isEmpty else { throw ReportSummaryError.noRuns(directory.path) }
            return summary
        }

        /// `manifests` are the `matrix.json` files found, each with its directory relative to the summarized one.
        public init(runs: [SummaryRun], warnings: [String] = [], knownFindings: Set<String> = [], manifests: [(directory: String, manifest: A3MatrixManifest)] = []) {
            let runs = Self.labelingIntervals(Self.plannedOptions(runs, manifests: manifests))
            self.runs = runs
            self.warnings = warnings
            self.knownFindings = knownFindings
            self.groups = Self.group(runs, knownFindings: knownFindings)
            self.a3Matrix = A3Matrix.analyze(runs, manifests: manifests)
        }

        // MARK: Grouping

        static func scenarioOrder(_ name: String) -> (Int, String) {
            (BuiltInScenarios.all.firstIndex { $0.name == name } ?? Int.max, name)
        }

        /// `marker`, or with options `frameLoad (loadPercent=30, rateHz=120)`.
        static func scenarioLabel(_ scenario: String, _ options: [String: String]?) -> String {
            guard let options, !options.isEmpty else { return scenario }
            return "\(scenario) (\(options.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")))"
        }

        /// Scenario labels in table order: the scenarios in BuiltInScenarios.all's order, then by name; the same scenario's
        /// options in numeric order (`loadPercent=30` before `loadPercent=100`).
        static func labelOrder(_ lhs: (scenario: String, label: String), _ rhs: (scenario: String, label: String)) -> Bool {
            if lhs.scenario != rhs.scenario { return scenarioOrder(lhs.scenario) < scenarioOrder(rhs.scenario) }
            return lhs.label.compare(rhs.label, options: .numeric) == .orderedAscending
        }

        /// Gives each run of a matrix that has no report the options its `matrix.json` planned.
        static func plannedOptions(_ runs: [SummaryRun], manifests: [(directory: String, manifest: A3MatrixManifest)]) -> [SummaryRun] {
            guard !manifests.isEmpty else { return runs }
            return runs.map { run in
                guard run.report == nil else { return run }
                for (directory, manifest) in manifests {
                    let runs = (directory.isEmpty ? "" : directory + "/") + "runs/"
                    guard let planned = manifest.runs.first(where: { run.source.hasPrefix(runs + $0.id + "/") }), let options = planned.scenarioOptions else { continue }
                    var withOptions = run
                    withOptions.plannedOptions = options
                    return withOptions
                }
                return run
            }
        }

        /// A3's engine-on runs (the app's, or any report with scenario options) of one architecture on one device at
        /// different sampling intervals (the matrix's 100 and 10 ms) get the interval in their architecture,
        /// `uikit-metal-game-loop (interval 10 ms)`, so each interval gets rows of its own; runs all at one interval keep the
        /// label they had, and so do every other app's, whatever their intervals.
        static func labelingIntervals(_ runs: [SummaryRun]) -> [SummaryRun] {
            func interval(_ run: SummaryRun) -> UInt32? {
                guard let report = run.report, report.run.engine != .off, report.statistics != nil else { return nil }
                guard report.app.architecture.hasPrefix(A3Matrix.architecture) || !(report.run.scenarioOptions ?? [:]).isEmpty else { return nil }
                return report.run.configuration.samplingIntervalMs
            }
            var intervals: [String: Set<UInt32>] = [:]
            for run in runs {
                if let value = interval(run) { intervals["\(run.architecture)\u{0}\(run.device)", default: []].insert(value) }
            }
            return runs.map { run in
                guard let value = interval(run), (intervals["\(run.architecture)\u{0}\(run.device)"]?.count ?? 0) > 1 else { return run }
                var labeled = run
                labeled.architecture += " (interval \(value) ms)"
                return labeled
            }
        }

        static func group(_ runs: [SummaryRun], knownFindings: Set<String> = []) -> [SummaryGroup] {
            var buckets: [String: [SummaryRun]] = [:]
            var keys: [(architecture: String, device: String, scenario: String, options: [String: String]?)] = []
            func key(_ architecture: String, _ device: String, _ scenario: String, _ options: [String: String]?) -> String {
                "\(architecture)\u{0}\(device)\u{0}\(scenarioLabel(scenario, options))"
            }
            for run in runs {
                let options = run.options
                let bucket = key(run.architecture, run.device, run.scenario, options)
                if buckets[bucket] == nil { keys.append((run.architecture, run.device, run.scenario, options)) }
                buckets[bucket, default: []].append(run)
            }
            keys.sort { lhs, rhs in
                if lhs.architecture != rhs.architecture { return lhs.architecture < rhs.architecture }
                if lhs.device != rhs.device { return lhs.device < rhs.device }
                return labelOrder((lhs.scenario, scenarioLabel(lhs.scenario, lhs.options)), (rhs.scenario, scenarioLabel(rhs.scenario, rhs.options)))
            }
            return keys.map { entry in
                makeGroup(
                    architecture: entry.architecture, device: entry.device, scenario: entry.scenario, options: entry.options,
                    runs: buckets[key(entry.architecture, entry.device, entry.scenario, entry.options)] ?? [], knownFindings: knownFindings)
            }
        }

        static func makeGroup(
            architecture: String, device: String, scenario: String, options: [String: String]? = nil, runs: [SummaryRun], knownFindings: Set<String> = []
        ) -> SummaryGroup {
            var statuses: [String: Int] = [:]
            var reasons: [String] = []
            var samples: [UInt64] = []
            var p99: Double?
            var p999: Double?
            var maxSuspension: Double?
            var marker: (hit: Double, duty: Double?)?
            var reachesMain: Double?
            var asyncPerSample: Double?
            var asyncShare: Double?
            var asyncReach: Double?
            var syncReach: Double?
            var unreliableSplits = 0
            var stalls = 0
            var suspendedStalls = 0
            var hottest: ThermalStateName?
            var aboveNominal: Double?
            var suspendedStallStates: [String: Int] = [:]
            var otherStallStates: [String: Int] = [:]
            for run in runs {
                statuses[run.status.rawValue, default: 0] += 1
                for reason in run.reasons where !reasons.contains(reason) { reasons.append(reason) }
                guard let report = run.report else { continue }
                if let statistics = report.statistics {
                    samples.append(statistics.samplesWritten)
                    if let value = statistics.suspension.p99Nanoseconds.map({ Double($0) / 1000 }) { p99 = max(p99 ?? value, value) }
                    if let value = statistics.suspension.p999Nanoseconds.map({ Double($0) / 1000 }) { p999 = max(p999 ?? value, value) }
                    let value = Double(statistics.suspension.maxNanoseconds) / 1000
                    maxSuspension = max(maxSuspension ?? value, value)
                    if statistics.samplesWritten > 0 {
                        let perSample = Double(statistics.asyncFramesWalked) / Double(statistics.samplesWritten)
                        asyncPerSample = max(asyncPerSample ?? perSample, perSample)
                    }
                }
                let quality = report.stackQuality
                if quality.markerSamples > 0, let hit = quality.markerHitRate, hit < (marker?.hit ?? .infinity) {
                    marker = (hit, quality.markerDutyCycle)
                }
                if let share = quality.reachesMainShare { reachesMain = min(reachesMain ?? share, share) }
                if let async = quality.asyncFrames {
                    if let share = async.asyncSampleShare { asyncShare = max(asyncShare ?? share, share) }
                    if let share = async.asyncReachesMainShare { asyncReach = min(asyncReach ?? share, share) }
                    if let share = async.syncReachesMainShare { syncReach = min(syncReach ?? share, share) }
                    if async.symbolSplitReliable == false { unreliableSplits += 1 }
                }
                stalls += report.watchdog.stallCount
                suspendedStalls += report.watchdog.suspendedStallCount
                if let thermal = report.thermal {
                    let seen = thermal.changes.map(\.state) + thermal.secondsInState.keys.compactMap(ThermalStateName.init(rawValue:))
                    for state in seen where hottest.map({ heat(state) > heat($0) }) ?? true { hottest = state }
                    let total = thermal.secondsInState.values.reduce(0, +)
                    let above = thermal.secondsInState.reduce(0) { sum, entry in
                        sum + (ThermalStateName(rawValue: entry.key).map(heat) ?? 0 > heat(.nominal) ? entry.value : 0)
                    }
                    if total > 0 { aboveNominal = max(aboveNominal ?? 0, above / total) }
                }
                for event in report.watchdog.events where event.kind == .stall {
                    guard let state = event.thermalState, heat(state) > heat(.nominal) else { continue }
                    if event.mainThreadSuspended {
                        suspendedStallStates[state.rawValue, default: 0] += 1
                    } else {
                        otherStallStates[state.rawValue, default: 0] += 1
                    }
                }
            }
            let passed = statuses[RunStatus.pass.rawValue] ?? 0
            let known = runs.filter { isKnownFinding($0, knownFindings: knownFindings) }.count
            var cell: String
            if runs.count == 1, let only = runs.first {
                cell = only.status.cell
            } else {
                cell = "\(passed)/\(runs.count) pass"
            }
            if known > 0 { cell += " (known finding)" }
            return SummaryGroup(
                architecture: architecture, device: device, scenario: scenario, options: options, runs: runs.count, passed: passed, statuses: statuses, cell: cell,
                samplesMin: samples.min(), samplesMax: samples.max(), suspensionP99Microseconds: p99, suspensionMaxMicroseconds: maxSuspension,
                suspensionP999Microseconds: p999,
                markerHitRate: marker?.hit, markerDutyCycle: marker?.duty, reachesMainShare: reachesMain, asyncFramesPerSample: asyncPerSample,
                asyncSampleShare: asyncShare, asyncReachesMainShare: asyncReach, syncReachesMainShare: syncReach,
                asyncSplitUnreliableRuns: unreliableSplits, stalls: stalls, suspendedStalls: suspendedStalls,
                hottestThermalState: hottest, thermalAboveNominalShare: aboveNominal,
                suspendedStallThermalStates: suspendedStallStates.isEmpty ? nil : suspendedStallStates,
                otherStallThermalStates: otherStallStates.isEmpty ? nil : otherStallStates,
                failureReasons: reasons, knownFindingRuns: known)
        }

        /// How hot a state is; `unknown` ranks below nominal, so any known state wins over it.
        static func heat(_ state: ThermalStateName) -> Int {
            switch state {
            case .unknown: return 0
            case .nominal: return 1
            case .fair: return 2
            case .serious: return 3
            case .critical: return 4
            }
        }

        // MARK: Output

        /// The matrix (architecture and device by scenario, one cell per group) and a detail row per group.
        public func markdown(title: String = "Profiling harness summary") -> String {
            let passedRuns = runs.filter { $0.status == .pass }.count
            let known = knownFindingRuns.count
            var counts = "\(runs.count) run(s): \(passedRuns) passed, "
            if known > 0 { counts += "\(known) failed as known findings (\(knownFindings.sorted().joined(separator: ", "))), " }
            counts += "\(runs.count - passedRuns - known) did not."
            var lines = ["## \(title)", "", counts, ""]

            var columns: [(scenario: String, label: String)] = []
            for group in groups where !columns.contains(where: { $0.label == group.scenarioLabel }) { columns.append((group.scenario, group.scenarioLabel)) }
            columns.sort(by: Self.labelOrder)
            let scenarios = columns.map(\.label)
            var rows: [(String, String)] = []
            for group in groups where !rows.contains(where: { $0 == (group.architecture, group.device) }) { rows.append((group.architecture, group.device)) }

            lines.append(Self.row(["Architecture", "Device"] + scenarios))
            lines.append(Self.row(Array(repeating: "---", count: scenarios.count + 2)))
            for (architecture, device) in rows {
                let cells = scenarios.map { scenario in
                    groups.first { $0.architecture == architecture && $0.device == device && $0.scenarioLabel == scenario }?.cell ?? "-"
                }
                lines.append(Self.row([architecture, device] + cells))
            }

            lines += ["", "### Details", ""]
            // Only when some report has it, so older reports summarize as before.
            let showsThermal = groups.contains { $0.hottestThermalState != nil }
            var header = [
                "Architecture", "Device", "Scenario", "Result", "Samples", "Suspension p99 / max", "Suspension p99.9", "Marker hit / duty", "Reaches main",
                "Async frames", "F1 stalls"
            ]
            if showsThermal { header.append("Thermal") }
            header.append("Failure reasons")
            lines.append(Self.row(header))
            lines.append(Self.row(Array(repeating: "---", count: header.count)))
            for group in groups {
                var cells = [
                    group.architecture, group.device, group.scenarioLabel, group.cell, Self.samples(group), Self.suspension(group),
                    group.suspensionP999Microseconds.map { String(format: "%.0f µs", $0) } ?? "-", Self.marker(group),
                    group.reachesMainShare.map(Self.percent) ?? "-", Self.async(group), Self.stalls(group)
                ]
                if showsThermal { cells.append(Self.thermal(group)) }
                cells.append(group.failureReasons.isEmpty ? "" : group.failureReasons.map { Self.truncate($0, to: 160) }.joined(separator: "; "))
                lines.append(Self.row(cells))
            }
            var text = lines.joined(separator: "\n") + "\n"
            if let a3Matrix { text += a3Matrix.markdown() }
            if !warnings.isEmpty {
                text += (["", "Skipped:", ""] + warnings.map { "- \($0)" }).joined(separator: "\n") + "\n"
            }
            return text
        }

        /// The groups and the runs' sources as JSON.
        public func json() throws -> String {
            struct Output: Encodable {
                var allPassed: Bool
                /// The verdict: every run passed or is a known finding.
                var passedExceptKnownFindings: Bool
                var runs: Int
                var passed: Int
                var knownFindings: [String]
                var knownFindingRuns: Int
                var groups: [SummaryGroup]
                var warnings: [String]
                /// A3's engine-cost analysis (A3MatrixAnalysis.swift), when there is one.
                var a3Matrix: A3MatrixAnalysis?
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let output = Output(
                allPassed: allPassed, passedExceptKnownFindings: passedExceptKnownFindings, runs: runs.count, passed: runs.filter { $0.status == .pass }.count,
                knownFindings: knownFindings.sorted(), knownFindingRuns: knownFindingRuns.count, groups: groups, warnings: warnings,
                a3Matrix: a3Matrix)
            let data = try encoder.encode(output)
            return String(decoding: data, as: UTF8.self) + "\n"
        }

        static func row(_ cells: [String]) -> String {
            "| " + cells.map { $0.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ") }.joined(separator: " | ") + " |"
        }

        static func percent(_ value: Double) -> String { String(format: "%.1f%%", value * 100) }

        static func truncate(_ text: String, to length: Int) -> String {
            text.count <= length ? text : String(text.prefix(length - 3)) + "..."
        }

        static func samples(_ group: SummaryGroup) -> String {
            guard let low = group.samplesMin, let high = group.samplesMax else { return "-" }
            return low == high ? "\(low)" : "\(low)-\(high)"
        }

        static func suspension(_ group: SummaryGroup) -> String {
            guard let maxValue = group.suspensionMaxMicroseconds else { return "-" }
            let p99 = group.suspensionP99Microseconds.map { String(format: "%.0f", $0) } ?? "-"
            return "\(p99) / \(String(format: "%.0f", maxValue)) µs"
        }

        /// `0.98/sample`, and from runs that collect their stacks `; 98.0% of samples, main 99.9% async / 100.0% other`,
        /// followed by `(split unreliable in 1 of 2 runs)` when the symbols disagree with the engine's count.
        static func async(_ group: SummaryGroup) -> String {
            guard let perSample = group.asyncFramesPerSample else { return "-" }
            var text = String(format: "%.2f/sample", perSample)
            if let share = group.asyncSampleShare {
                text += "; \(percent(share)) of samples, main \(group.asyncReachesMainShare.map(percent) ?? "-") async / \(group.syncReachesMainShare.map(percent) ?? "-") other"
            }
            if group.asyncSplitUnreliableRuns > 0 { text += " (split unreliable in \(group.asyncSplitUnreliableRuns) of \(group.runs) runs)" }
            return text
        }

        /// `0`, `1 of 3 stalls`, and for stalls that began above nominal `(F1: 1 serious; other: 1 fair)`.
        static func stalls(_ group: SummaryGroup) -> String {
            guard group.stalls > 0 else { return "0" }
            var hot: [String] = []
            for (label, states) in [("F1", group.suspendedStallThermalStates), ("other", group.otherStallThermalStates)] {
                guard let states else { continue }
                let counts = states.sorted { stallHeat($0.key) < stallHeat($1.key) }.map { "\($0.value) \($0.key)" }
                hot.append("\(label): \(counts.joined(separator: ", "))")
            }
            let text = "\(group.suspendedStalls) of \(group.stalls) stalls"
            return hot.isEmpty ? text : "\(text) (\(hot.joined(separator: "; ")))"
        }

        /// A stall state's key by heat, coolest first; a key no state has sorts last.
        static func stallHeat(_ key: String) -> Int {
            ThermalStateName(rawValue: key).map(heat) ?? Int.max
        }

        /// The hottest state and, when it is above nominal, the share of time in any state above nominal:
        /// `nominal`, `serious 38%`.
        static func thermal(_ group: SummaryGroup) -> String {
            guard let hottest = group.hottestThermalState else { return "-" }
            guard heat(hottest) > heat(.nominal), let share = group.thermalAboveNominalShare else { return hottest.rawValue }
            return share > 0 && share < 0.01 ? "\(hottest.rawValue) <1%" : "\(hottest.rawValue) \(String(format: "%.0f%%", share * 100))"
        }

        static func marker(_ group: SummaryGroup) -> String {
            guard let hit = group.markerHitRate else { return "-" }
            guard let duty = group.markerDutyCycle else { return percent(hit) }
            return "\(percent(hit)) / \(percent(duty))"
        }
    }

    // MARK: - Loader

    /// Reads the files and pairs reports with their `run.json`.
    private struct Loader {
        /// What a report the harness could not encode in full carries (`ReportOutput.minimalErrorReport`).
        struct PartialReport: Decodable {
            struct Run: Decodable { var scenario: String }
            var encodingFailed: Bool
            var run: Run
            var failureReasons: [String]?
        }

        /// A `.deadlock` marker: `PROFHARNESS_DEADLOCK {"outcome":"deadlock","reason":...,"scenario":...}`.
        struct DeadlockMarker: Decodable {
            var scenario: String?
            var reason: String?
        }

        let root: URL
        var reports: [(url: URL, report: HarnessReport)] = []
        var partials: [(url: URL, report: PartialReport)] = []
        var records: [(url: URL, record: DriverRunRecord)] = []
        var markers: [(url: URL, marker: DeadlockMarker)] = []
        var manifests: [(directory: String, manifest: A3MatrixManifest)] = []
        var warnings: [String] = []

        init(root: URL) {
            self.root = root
        }

        func relative(_ url: URL) -> String {
            let path = url.path
            return path.hasPrefix(root.path + "/") ? String(path.dropFirst(root.path.count + 1)) : path
        }

        mutating func read(_ url: URL) {
            let name = url.lastPathComponent
            let decoder = JSONDecoder()
            if url.pathExtension == "deadlock" {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                    warnings.append("\(relative(url)): unreadable")
                    return
                }
                let json = text.components(separatedBy: "PROFHARNESS_DEADLOCK ").last ?? text
                let marker = (try? decoder.decode(DeadlockMarker.self, from: Data(json.utf8))) ?? DeadlockMarker(scenario: nil, reason: nil)
                markers.append((url, marker))
                return
            }
            guard url.pathExtension == "json", let data = try? Data(contentsOf: url) else { return }
            if name == DriverRunRecord.fileName {
                do {
                    records.append((url, try decoder.decode(DriverRunRecord.self, from: data)))
                } catch {
                    warnings.append("\(relative(url)): not a run.json run.sh wrote (\(error))")
                }
                return
            }
            if name == A3MatrixManifest.fileName {
                do {
                    let directory = relative(url.deletingLastPathComponent())
                    manifests.append((directory == url.deletingLastPathComponent().path ? "" : directory, try decoder.decode(A3MatrixManifest.self, from: data)))
                } catch {
                    warnings.append("\(relative(url)): not a matrix.json run.sh A3 matrix wrote (\(error))")
                }
                return
            }
            if let report = try? decoder.decode(HarnessReport.self, from: data) {
                reports.append((url, report))
            } else if let partial = try? decoder.decode(PartialReport.self, from: data), partial.encodingFailed {
                partials.append((url, partial))
            } else {
                warnings.append("\(relative(url)): not a harness report")
            }
        }

        static func identity(_ report: HarnessReport) -> String {
            "\(report.app.bundleIdentifier ?? report.app.name)|\(report.run.scenario)|\(report.run.startedAt)|\(report.run.seed)"
        }

        /// The engine's default worker policy (its DECISIONS.md SA-17), which a run gets when it asks for none.
        static let engineDefaultWorkerPolicy = WorkerPolicy.realtime

        /// The architecture, with the engine worker's scheduling when the run asked for a policy other than the engine's
        /// default or did not get the one it asked for (realtime refused, so the worker ran `interactive`), so runs under
        /// different policies get cells of their own. A run at the engine's default, asked for or not, gets none. A run with
        /// the engine off (`-ProfEngine off`) is `(engine off)`, whatever policy it asked for, since no worker ran.
        static func architectureLabel(_ report: HarnessReport) -> String {
            if report.run.engine == .off { return "\(report.app.architecture) (engine off)" }
            guard let policy = report.run.workerPolicy else { return report.app.architecture }
            let expected = policy.requested ?? engineDefaultWorkerPolicy
            if let applied = policy.applied, applied.rawValue != expected.rawValue {
                let asked = policy.requested?.rawValue ?? "default"
                return "\(report.app.architecture) (worker \(asked), applied \(applied.rawValue))"
            }
            return expected == engineDefaultWorkerPolicy ? report.app.architecture : "\(report.app.architecture) (worker \(expected.rawValue))"
        }

        static func deviceLabel(_ device: DeviceInfo) -> String {
            "\(device.model)\(device.isSimulator ? " simulator" : "") \(device.osName) \(device.osVersion)"
        }

        static func status(of report: HarnessReport) -> RunStatus {
            if report.passed { return .pass }
            return report.outcome == .deadlock ? .deadlock : .fail
        }

        func run(from report: HarnessReport, url: URL) -> SummaryRun {
            SummaryRun(
                architecture: Self.architectureLabel(report), device: Self.deviceLabel(report.device), scenario: report.run.scenario, status: Self.status(of: report),
                report: report, reasons: report.failureReasons, source: relative(url))
        }

        func assemble(knownFindings: Set<String>) -> ReportSummary {
            var runs: [SummaryRun] = []
            var used = Set<String>()
            let reportsByPath = Dictionary(reports.map { ($0.url.path, $0.report) }, uniquingKeysWith: { first, _ in first })
            let partialsByPath = Dictionary(partials.map { ($0.url.path, $0.report) }, uniquingKeysWith: { first, _ in first })
            func reportPath(_ entry: (url: URL, record: DriverRunRecord)) -> String? {
                entry.record.report.map { entry.url.deletingLastPathComponent().appendingPathComponent($0).standardizedFileURL.resolvingSymlinksInPath().path }
            }
            func labelKey(_ record: DriverRunRecord) -> String { "\(record.bundleIdentifier ?? record.app)|\(record.deviceId ?? record.target)" }
            func isUnder(_ url: URL, _ directory: String) -> Bool { url.path.hasPrefix(directory + "/") }

            // A record's report, or, when that one is missing or doesn't decode, the newest decodable report of the
            // record's scenario under its directory (the copy from the app's container, say). Every report under a
            // record's directory is that run's, so none of them is counted again on its own.
            func recordReport(_ entry: (url: URL, record: DriverRunRecord)) -> (path: String, report: HarnessReport)? {
                if let path = reportPath(entry), let report = reportsByPath[path] { return (path, report) }
                let directory = entry.url.deletingLastPathComponent().path
                let candidate = reports.filter { isUnder($0.url, directory) && $0.report.run.scenario == entry.record.scenario }
                    .max { $0.report.run.startedAt < $1.report.run.startedAt }
                return candidate.map { ($0.url.path, $0.report) }
            }

            // A run with no report borrows its architecture and device label from a run of the same app on the same
            // device that has one.
            var labels: [String: (architecture: String, device: String)] = [:]
            for entry in records {
                if let found = recordReport(entry) {
                    labels[labelKey(entry.record)] = (Self.architectureLabel(found.report), Self.deviceLabel(found.report.device))
                }
            }

            var directoriesWithRecords: [String] = []
            for entry in records {
                let record = entry.record
                let directory = entry.url.deletingLastPathComponent().path
                directoriesWithRecords.append(directory)
                for report in reports where isUnder(report.url, directory) { used.insert(Self.identity(report.report)) }
                let directoryMarkers = markers.filter { isUnder($0.url, directory) }
                let markerReasons = directoryMarkers.map { "deadlock marker: \($0.marker.reason ?? "no reason given")" }
                if let found = recordReport(entry) {
                    used.insert(Self.identity(found.report))
                    var run = run(from: found.report, url: URL(fileURLWithPath: found.path))
                    if run.status == .pass, let driverStatus = RunStatus(rawValue: record.result), [.crash, .timeout, .deadlock].contains(driverStatus) {
                        run.status = driverStatus
                        run.reasons.append("run.sh: \(record.detail ?? record.result)")
                    }
                    runs.append(run)
                    continue
                }
                let label = labels[labelKey(record)] ?? (architecture: record.bundleIdentifier ?? record.app, device: record.deviceName ?? record.deviceId ?? record.target)
                var status = directoryMarkers.isEmpty ? (RunStatus(rawValue: record.result) ?? .noReport) : .deadlock
                var reasons = [record.detail ?? "no report (\(record.result))"] + markerReasons
                let partial = reportPath(entry).flatMap { partialsByPath[$0] } ?? partials.first { isUnder($0.url, directory) }?.report
                if let partial {
                    status = .fail
                    reasons = (partial.failureReasons ?? ["the report could not be encoded"]) + markerReasons
                } else if status == .pass || status == .fail {
                    status = .noReport
                }
                runs.append(
                    SummaryRun(
                        architecture: label.architecture, device: label.device, scenario: record.scenario, status: status, report: nil, reasons: reasons,
                        source: relative(entry.url)))
            }

            for entry in reports where !used.contains(Self.identity(entry.report)) {
                used.insert(Self.identity(entry.report))
                runs.append(run(from: entry.report, url: entry.url))
            }
            for entry in partials where !directoriesWithRecords.contains(where: { isUnder(entry.url, $0) }) {
                runs.append(
                    SummaryRun(
                        architecture: "unknown", device: "unknown", scenario: entry.report.run.scenario, status: .fail, report: nil,
                        reasons: entry.report.failureReasons ?? ["the report could not be encoded"], source: relative(entry.url)))
            }
            // A marker beside a record was counted with it; one beside the report of a deadlocked run is that run.
            for entry in markers {
                let directory = entry.url.deletingLastPathComponent().path
                let inRecordDirectory = directoriesWithRecords.contains { isUnder(entry.url, $0) }
                let besideReport = reports.contains {
                    $0.url.deletingLastPathComponent().path == directory && $0.report.outcome == .deadlock
                        && (entry.marker.scenario == nil || $0.report.run.scenario == entry.marker.scenario)
                }
                guard !inRecordDirectory, !besideReport else { continue }
                runs.append(
                    SummaryRun(
                        architecture: "unknown", device: "unknown", scenario: entry.marker.scenario ?? "unknown", status: .deadlock, report: nil,
                        reasons: ["deadlock marker: \(entry.marker.reason ?? "no reason given")"], source: relative(entry.url)))
            }
            return ReportSummary(runs: runs, warnings: warnings, knownFindings: knownFindings, manifests: manifests)
        }
    }
#endif
