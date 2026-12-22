//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import A2Scenarios
import ProfilingHarness
import SwiftUI

@main
struct A2App: App {
    @StateObject private var model = HarnessModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                // The app contract, once the window is up: the SwiftUI scenarios put their views on a window of the
                // active scene. With -ProfScenario (or PROF_SCENARIO) this runs it, and exits when done with
                // -ProfExitWhenDone YES; without one the app shows its menu.
                .onAppear { model.startFromLaunchContract() }
        }
    }
}

/// Runs scenarios and holds the status line and the done marker. Main actor only: the harness calls its completions
/// on the main thread.
@MainActor
final class HarnessModel: ObservableObject {
    /// How long a scenario started from the menu runs.
    static let menuDurationSeconds: Double = 10

    /// What A2UITests reads when a run ends: the `profharness.done` element's label (`passed` or `failed`) and value (the
    /// report's key numbers as JSON).
    struct DoneMarker: Equatable {
        var label: String
        var value: String
    }

    @Published private(set) var status = "Pick a scenario."
    @Published private(set) var isRunning = false
    @Published private(set) var done: DoneMarker?
    private var launchContractRead = false

    /// The menu: A2's scenarios, then the built-in ones, with runtimeMarker driven by A2's own Swift loop
    /// (``A2Scenarios/builtInOverrides``).
    var sections: [(title: String, scenarios: [Scenario])] {
        let builtIns = BuiltInScenarios.all.map { builtIn in A2Scenarios.builtInOverrides.first { $0.name == builtIn.name } ?? builtIn }
        return [("A2", A2Scenarios.all), ("Built-in", builtIns)]
    }

    var app: AppInfo {
        let commit = (Bundle.main.object(forInfoDictionaryKey: "ProfEngineCommit") as? String).flatMap { $0.isEmpty ? nil : $0 }
        return AppInfo.current(architecture: A2Scenarios.architecture, engineCommit: commit, runtimeVersions: A2Scenarios.runtimeVersions)
    }

    func startFromLaunchContract() {
        guard !launchContractRead else { return }
        launchContractRead = true
        let started = ProfilingHarness.runFromLaunchContract(app: app, scenarios: A2Scenarios.runnerScenarios) { [weak self] outcome in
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
        let runner = ScenarioRunner(options: options, app: app, scenarios: A2Scenarios.runnerScenarios)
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
        print("A2: report file \(outcome.fileURL?.path ?? "not written")")
        status = report.passed ? "\(report.run.scenario) passed." : "\(report.run.scenario) failed: \(report.failureReasons.first ?? report.outcome.rawValue)"
        done = DoneMarker(label: report.passed ? "passed" : "failed", value: Self.summary(report, file: outcome.fileURL))
    }

    /// The report's key numbers, for A2UITests (the whole report is in the file and on the console).
    static func summary(_ report: HarnessReport, file: URL?) -> String {
        let async = report.stackQuality.asyncFrames
        let fields: [String: Any] = [
            "scenario": report.run.scenario,
            "passed": report.passed,
            "failureReasons": report.failureReasons,
            "samples": report.statistics?.samplesWritten ?? 0,
            "asyncFramesWalked": report.statistics?.asyncFramesWalked ?? 0,
            "asyncSampleShare": async?.asyncSampleShare ?? -1,
            "asyncReachesMainShare": async?.asyncReachesMainShare ?? -1,
            "syncReachesMainShare": async?.syncReachesMainShare ?? -1,
            "reachesMainShare": report.stackQuality.reachesMainShare ?? -1,
            "markerHitRate": report.stackQuality.markerHitRate ?? -1,
            "stalls": report.watchdog.stallCount,
            "details": report.scenarioDetails,
            "reportFile": file?.path ?? ""
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
