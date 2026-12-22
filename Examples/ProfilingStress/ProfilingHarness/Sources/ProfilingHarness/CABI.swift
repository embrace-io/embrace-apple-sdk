//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// The Swift half of the C ABI in profharness.h. The marker functions are C (profharness_marker.c).

#if !os(watchOS)
    import Foundation
    import ProfilingHarnessC

    /// The C ABI's state: the run in progress and the report waiting to be taken.
    enum CABIState {
        static let lock = NSLock()
        static var runner: ScenarioRunner?
        /// Set when a run is accepted, so `profharness_is_done` is false from then until the duration ends.
        static var accepted = false
        static var pendingReport: String?
        static let scenariosJSON: UnsafePointer<CChar> = {
            let entries = BuiltInScenarios.all.map { ["name": $0.name, "summary": $0.summary, "appDriven": $0.appDriven] as [String: Any] }
            let data = (try? JSONSerialization.data(withJSONObject: entries, options: [.sortedKeys])) ?? Data("[]".utf8)
            return UnsafePointer(strdup(String(decoding: data, as: UTF8.self))!)
        }()
    }

    @_cdecl("profharness_run")
    public func profharnessRun(_ scenarioJSON: UnsafePointer<CChar>?, _ callback: profharness_report_cb?, _ context: UnsafeMutableRawPointer?) -> Int32 {
        guard let scenarioJSON else { return PROFHARNESS_RUN_INVALID_JSON }
        let parsed: (options: HarnessOptions, app: HarnessOptions.AppFields)
        do {
            parsed = try HarnessOptions.parse(json: String(cString: scenarioJSON))
            _ = try parsed.options.configuration()
        } catch {
            ReportOutput.emitLine("PROFHARNESS_ERROR \(error)")
            return PROFHARNESS_RUN_INVALID_JSON
        }
        guard let name = parsed.options.scenario, BuiltInScenarios.all.contains(where: { $0.name == name }) else {
            return PROFHARNESS_RUN_UNKNOWN_SCENARIO
        }
        var app = AppInfo.current(
            architecture: parsed.app.architecture ?? "unknown", engineCommit: parsed.app.engineCommit, runtimeVersions: parsed.app.runtimeVersions,
            sdkVersions: parsed.app.sdkVersions)
        if let appName = parsed.app.appName { app.name = appName }
        let runner = ScenarioRunner(options: parsed.options, app: app)

        CABIState.lock.lock()
        if CABIState.accepted, let current = CABIState.runner, !current.isDone {
            CABIState.lock.unlock()
            return PROFHARNESS_RUN_IN_PROGRESS
        }
        CABIState.runner = runner
        CABIState.accepted = true
        CABIState.pendingReport = nil
        CABIState.lock.unlock()

        let exitWhenDone = parsed.options.exitWhenDone
        let deliver: (RunOutcome) -> Void = { outcome in
            CABIState.lock.lock()
            CABIState.pendingReport = outcome.json
            CABIState.lock.unlock()
            if let callback {
                outcome.json.withCString { callback($0, context) }
            }
            if exitWhenDone { exit(outcome.report.passed ? 0 : 1) }
        }
        let startRun = {
            do {
                try runner.start(completion: deliver)
            } catch {
                // Accepted, then refused: another runner (started through the Swift API) holds the engine. The
                // caller was told the run started, so it gets a failing report the usual ways, never a done flag
                // with nothing to take.
                ReportOutput.emitLine("PROFHARNESS_ERROR \(error)")
                deliver(runner.reportStartFailure("the run was accepted but could not start: \(error)"))
            }
        }
        if Thread.isMainThread { startRun() } else { DispatchQueue.main.async(execute: startRun) }
        return PROFHARNESS_RUN_STARTED
    }

    @_cdecl("profharness_is_done")
    public func profharnessIsDone() -> Bool {
        CABIState.lock.lock()
        defer { CABIState.lock.unlock() }
        guard CABIState.accepted, let runner = CABIState.runner else { return true }
        return runner.isFinished || runner.isDone
    }

    @_cdecl("profharness_take_report")
    public func profharnessTakeReport() -> UnsafeMutablePointer<CChar>? {
        CABIState.lock.lock()
        defer { CABIState.lock.unlock() }
        guard let report = CABIState.pendingReport else { return nil }
        CABIState.pendingReport = nil
        return strdup(report)
    }

    @_cdecl("profharness_scenarios_json")
    public func profharnessScenariosJSON() -> UnsafePointer<CChar> {
        CABIState.scenariosJSON
    }
#endif
