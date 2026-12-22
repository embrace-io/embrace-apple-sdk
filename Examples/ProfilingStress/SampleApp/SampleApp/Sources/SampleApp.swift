//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import ProfilingHarness
import SwiftUI

@main
struct SampleApp: App {
    @StateObject private var model: HarnessModel

    init() {
        let model = HarnessModel()
        _model = StateObject(wrappedValue: model)
        // The app contract: with -ProfScenario (or PROF_SCENARIO) this runs it, and exits when done with
        // -ProfExitWhenDone YES; without one the app shows its menu.
        model.startFromLaunchContract()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
    }
}

/// Runs scenarios and holds the status line. Used on the main thread only: the harness calls its completions there.
final class HarnessModel: ObservableObject {
    /// The architecture the report names.
    static let architecture = "native-swiftui-sample"
    /// How long a scenario started from the menu runs.
    static let menuDurationSeconds: Double = 10

    @Published private(set) var status = "Pick a scenario."
    @Published private(set) var isRunning = false

    /// Every scenario the app runs: the built-in ones, with runtimeMarker driven by the app's own Swift loop.
    var scenarios: [Scenario] {
        BuiltInScenarios.all.map { builtIn in SampleScenarios.all.first { $0.name == builtIn.name } ?? builtIn }
    }

    var app: AppInfo {
        let commit = (Bundle.main.object(forInfoDictionaryKey: "ProfEngineCommit") as? String).flatMap { $0.isEmpty ? nil : $0 }
        return AppInfo.current(architecture: Self.architecture, engineCommit: commit)
    }

    func startFromLaunchContract() {
        let started = ProfilingHarness.runFromLaunchContract(app: app, scenarios: SampleScenarios.all) { [weak self] outcome in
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
        let runner = ScenarioRunner(options: options, app: app, scenarios: SampleScenarios.all)
        do {
            try runner.start { [weak self] outcome in self?.finished(outcome) }
            isRunning = true
            status = "Running \(name) for \(Int(Self.menuDurationSeconds)) s..."
        } catch {
            status = "Could not start \(name): \(error)"
        }
    }

    private func finished(_ outcome: RunOutcome) {
        let report = outcome.report
        isRunning = false
        // Where the report went, for a person reading the console; run.sh finds it on its own.
        print("SampleApp: report file \(outcome.fileURL?.path ?? "not written")")
        if report.passed {
            status = "\(report.run.scenario) passed."
        } else {
            status = "\(report.run.scenario) failed: \(report.failureReasons.first ?? report.outcome.rawValue)"
        }
    }
}
