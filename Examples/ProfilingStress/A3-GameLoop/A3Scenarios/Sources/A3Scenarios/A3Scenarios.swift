//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarness

/// A3's scenarios, which the app adds to the harness's built-in ones (apps/a03-game-loop.md): a Metal game loop on the
/// main thread, measured by its own frame accounting.
public enum A3Scenarios {
    /// The architecture the reports name.
    public static let architecture = "uikit-metal-game-loop"

    /// Every A3 scenario, in the spec's order.
    public static var all: [Scenario] {
        [
            FrameLoopScenarios.frameLoad, FrameLoopScenarios.frameLoadFile, FrameLoopScenarios.sampleAlignment, FrameLoopScenarios.lowPower,
            FrameLoopScenarios.burstLoad
        ]
    }

    /// The names of ``all``, in order (run.sh's `A3_SCENARIOS` lists the same).
    public static var names: [String] { all.map(\.name) }

    /// What the app (and A3ScenariosTests) hands the runner. The runner adds the built-in scenarios itself.
    public static var runnerScenarios: [Scenario] { all }

    /// The `-ProfScenarioOptions` keys the frame loop scenarios take (burstLoad takes all but `loadPercent`).
    public static var optionKeys: Set<String> { FrameLoopScenarios.optionKeys }

    /// The versions the report names under `app.runtimeVersions`.
    public static var runtimeVersions: [String: String] {
        ["swift-language-mode": "6", "deployment-target": "iOS 15.0", "render": "Metal, CADisplayLink"]
    }
}
