//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import ProfilingHarness
import ProfilingHarnessC

/// The built-in scenarios A2 drives itself, which replace the harness's of the same name (``A2Scenarios/builtInOverrides``).
enum BuiltInOverrides {
    /// runtimeMarker is app-driven: the app's runtime loops on the main thread, calling the leaf marker each iteration,
    /// and the harness's own runtimeMarker does nothing, so an app that doesn't drive it fails criterion 5. A2's runtime
    /// is Swift, so this is SampleApp's loop (SampleScenarios.runtimeMarker), unchanged so the two apps' runs compare:
    /// about 800 µs in the marker and 200 µs in its own code per iteration, returning to the run loop every 6 ms.
    static var runtimeMarker: Scenario {
        Scenario(
            name: BuiltInScenarios.runtimeMarker.name,
            summary: "The app's Swift loop on the main thread calls profharness_marker_leaf each iteration.",
            marker: .dutyCycle,
            appDriven: true,
            run: { context in
                context.loopOnMain { deadline in
                    repeat {
                        profharness_marker_leaf(800)
                        ownWork(nanoseconds: 200_000)
                    } while profharness_now_ns() < deadline
                }
            })
    }

    /// Work outside the marker, so the duty cycle is below one.
    @inline(never)
    static func ownWork(nanoseconds: UInt64) {
        let end = profharness_now_ns() + nanoseconds
        var value: UInt64 = 0
        while profharness_now_ns() < end { value &+= 1 }
        if value == .max { print(value) }
    }
}
