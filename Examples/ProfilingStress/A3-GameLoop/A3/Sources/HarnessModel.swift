//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import A3Scenarios
import Foundation
import ProfilingHarness

/// Runs scenarios and holds the status line and the done marker. Main actor only: the harness calls its completions
/// on the main thread.
@MainActor
final class HarnessModel {
    /// How long a scenario started from the menu runs.
    static let menuDurationSeconds: Double = 10

    /// What A3UITests reads when a run ends: the `profharness.done` element's label (`passed` or `failed`) and value (the
    /// report's key numbers as JSON).
    struct DoneMarker: Equatable {
        var label: String
        var value: String
    }

    private(set) var status = "Pick a scenario." { didSet { onChange?() } }
    private(set) var isRunning = false { didSet { onChange?() } }
    private(set) var done: DoneMarker? { didSet { onChange?() } }
    /// Called when any of the above changes; the menu redraws its footer.
    var onChange: (() -> Void)?
    private var launchContractRead = false

    /// The menu: A3's scenarios, then the built-in ones.
    var sections: [(title: String, scenarios: [Scenario])] {
        [("A3", A3Scenarios.all), ("Built-in", BuiltInScenarios.all)]
    }

    var app: AppInfo {
        let commit = (Bundle.main.object(forInfoDictionaryKey: "ProfEngineCommit") as? String).flatMap { $0.isEmpty ? nil : $0 }
        return AppInfo.current(architecture: A3Scenarios.architecture, engineCommit: commit, runtimeVersions: A3Scenarios.runtimeVersions)
    }

    func startFromLaunchContract() {
        guard !launchContractRead else { return }
        launchContractRead = true
        let started = ProfilingHarness.runFromLaunchContract(app: app, scenarios: A3Scenarios.runnerScenarios) { [weak self] outcome in
            self?.finished(outcome)
        }
        if started {
            let options = try? HarnessOptions.parse(arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment)
            isRunning = true
            status = "Running \(options?.scenario ?? "a scenario") from the launch arguments..."
        }
    }

    func run(_ name: String) {
        let options = HarnessOptions(scenario: name, durationSeconds: Self.menuDurationSeconds)
        let runner = ScenarioRunner(options: options, app: app, scenarios: A3Scenarios.runnerScenarios)
        do {
            try runner.start { [weak self] outcome in self?.finished(outcome) }
            isRunning = true
            done = nil
            status = "Running \(name) for \(Int(Self.menuDurationSeconds)) s..."
        } catch {
            status = "Could not start \(name): \(error)"
        }
    }

    private func finished(_ outcome: RunOutcome) {
        let report = outcome.report
        isRunning = false
        // Where the report went, for a person reading the console; run.sh finds it on its own.
        print("A3: report file \(outcome.fileURL?.path ?? "not written")")
        status = report.passed ? "\(report.run.scenario) passed." : "\(report.run.scenario) failed: \(report.failureReasons.first ?? report.outcome.rawValue)"
        done = DoneMarker(label: report.passed ? "passed" : "failed", value: Self.summary(report, file: outcome.fileURL))
    }

    /// The report's key numbers, for A3UITests (the whole report is in the file and on the console).
    static func summary(_ report: HarnessReport, file: URL?) -> String {
        let fields: [String: Any] = [
            "scenario": report.run.scenario,
            "passed": report.passed,
            "failureReasons": report.failureReasons,
            "engine": report.run.engine?.rawValue ?? EngineMode.on.rawValue,
            "samples": report.statistics?.samplesWritten ?? 0,
            "reachesMainShare": report.stackQuality.reachesMainShare ?? -1,
            "markerHitRate": report.stackQuality.markerHitRate ?? -1,
            "stalls": report.watchdog.stallCount,
            "checks": report.scenarioChecks.map { "\($0.name)=\($0.status.rawValue)" },
            "details": report.scenarioDetails,
            "reportFile": file?.path ?? ""
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
