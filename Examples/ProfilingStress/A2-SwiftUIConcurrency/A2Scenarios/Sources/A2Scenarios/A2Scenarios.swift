//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarness

/// A2's scenarios, which the app adds to the harness's built-in ones (apps/a02-swiftui-concurrency.md). Each one keeps
/// the run's stacks, so its report carries the async-frame split (`stackQuality.asyncFrames`).
public enum A2Scenarios {
    /// The architecture the reports name.
    public static let architecture = "swiftui-concurrency"

    /// Every A2 scenario, in the spec's order.
    public static var all: [Scenario] {
        [
            AsyncMarkerScenarios.asyncMarker, AsyncMarkerScenarios.asyncLongSync, AsyncMarkerScenarios.asyncBody, ConcurrencyScenarios.taskGroup,
            ConcurrencyScenarios.asyncStream, ConcurrencyScenarios.actorHop, ViewScenarios.viewGraph, ViewScenarios.observation,
            ViewScenarios.observationFallback, RealisticScenario.realistic
        ]
    }

    /// The names of ``all``, in order (run.sh's `A2_SCENARIOS` lists the same).
    public static var names: [String] { all.map(\.name) }

    /// The built-in scenarios A2 drives itself, replacing the harness's: runtimeMarker, which the harness leaves to the
    /// app's own loop.
    public static var builtInOverrides: [Scenario] { [BuiltInOverrides.runtimeMarker] }

    /// What the app (and A2ScenariosTests) hands the runner: ``all`` and ``builtInOverrides``. The runner adds the
    /// other built-in scenarios itself.
    public static var runnerScenarios: [Scenario] { builtInOverrides + all }

    /// actorHop's least hop-rate ratio, engine on to nearly off (``ConcurrencyScenarios/engineOffRatioFloor``).
    public static var actorHopEngineOffRatioFloor: Double { ConcurrencyScenarios.engineOffRatioFloor }

    /// The scenarios that need a window to mean anything: they draw SwiftUI views, which only an app (or a test that
    /// can host a window) renders.
    public static let windowScenarios: Set<String> = ["asyncStream", "viewGraph", "observation", "observationFallback", "realistic"]

    /// The versions the report names under `app.runtimeVersions`.
    public static var runtimeVersions: [String: String] {
        ["swift-language-mode": "6", "deployment-target": "iOS 15.0"]
    }
}
