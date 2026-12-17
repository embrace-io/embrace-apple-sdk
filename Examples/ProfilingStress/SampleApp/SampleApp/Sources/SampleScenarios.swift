//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import ProfilingHarness
import ProfilingHarnessC

/// The app's own scenarios, which the harness adds to its built-in ones (replacing a built-in one of the same name).
enum SampleScenarios {
    static var all: [Scenario] { [runtimeMarker] }

    /// runtimeMarker is app-driven: the app's runtime loops on the main thread, calling the leaf marker each
    /// iteration. In a native app that runtime is Swift, so this is a Swift loop that spends about 800 µs in the
    /// marker and 200 µs in its own code per iteration, returning to the run loop every 6 ms.
    static let runtimeMarker = Scenario(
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

    /// Work outside the marker, so the duty cycle is below one.
    @inline(never)
    static func ownWork(nanoseconds: UInt64) {
        let end = profharness_now_ns() + nanoseconds
        var value: UInt64 = 0
        while profharness_now_ns() < end { value &+= 1 }
        if value == .max { print(value) }
    }
}
