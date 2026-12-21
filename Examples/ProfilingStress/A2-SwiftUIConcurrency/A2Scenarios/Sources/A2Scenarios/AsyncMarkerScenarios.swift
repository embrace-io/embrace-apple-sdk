//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarness
import ProfilingHarnessC

/// The asyncMarker family: the main thread spends its time in a known place inside Swift async code, so the marker
/// hit rate, the marker's caller and the async frames say whether the walker passes through async frames and
/// attributes the time correctly.
enum AsyncMarkerScenarios {
    /// The main thread's time between suspensions, under the harness's 8 ms rule.
    static let sliceNs: UInt64 = 5_000_000

    static var asyncMarker: Scenario {
        Scenario(
            name: "asyncMarker",
            summary: "A @MainActor async function loops: profharness_marker_leaf calls for 5 ms, then await Task.yield().",
            marker: .dutyCycle,
            collectsStacks: true,
            assess: { assessment in
                [
                    A2Checks.asyncTagPresent(assessment, evidence: .dominant), A2Checks.attributionBelowMarker(assessment, token: "a2AsyncMarkerLoop"),
                    A2Checks.asyncSplit(assessment)
                ]
            },
            run: { context in
                A2Tasks.startOnMain(context) { await a2AsyncMarkerLoop(context) }
            })
    }

    /// The spec's single 5 s synchronous call under one async frame. It holds the main thread for up to 5 s at a time,
    /// past the harness's 8 ms rule, so the watchdog logs stalls (the main thread is busy, not suspended, so they are
    /// not F1 events and fail nothing).
    static var asyncLongSync: Scenario {
        Scenario(
            name: "asyncLongSync",
            summary: "An async function with no suspension point makes one synchronous call that spins in the marker for up to 5 s, back to back.",
            marker: .dutyCycle,
            collectsStacks: true,
            assess: { assessment in
                [
                    A2Checks.asyncTagPresent(assessment, evidence: .dominant), A2Checks.attributionBelowMarker(assessment, token: "a2LongSyncCall"),
                    A2Checks.asyncSplit(assessment)
                ]
            },
            run: { context in
                let end = profharness_now_ns() + UInt64(context.options.durationSeconds * 1e9)
                A2Tasks.startOnMain(context) { await a2LongSyncLoop(context, end: end) }
            })
    }

    static var asyncBody: Scenario {
        Scenario(
            name: "asyncBody",
            summary: "The PC is in an async function's own body: a spin loop written in it, 5 ms between Task.yield() calls.",
            collectsStacks: true,
            assess: { assessment in
                [
                    A2Checks.asyncTagPresent(assessment, evidence: .dominant), A2Checks.noWatchdogEvents(assessment), walkContinuesPastBody(assessment),
                    A2Checks.asyncSplit(assessment)
                ]
            },
            run: { context in
                A2Tasks.startOnMain(context) { _ = await a2AsyncBodySpin(context) }
            })
    }

    /// The tag is on the *saved* frame pointer, not the live register: if the live `fp` carried it, a walk from the async
    /// body would stop at its first bounds check with the PC alone. So the samples whose PC is in the body must walk on.
    static func walkContinuesPastBody(_ assessment: ScenarioAssessment) -> ScenarioCheck {
        let name = "walkContinuesPastBody"
        guard let stacks = assessment.stacks else { return ScenarioCheck(name: name, status: .fail, detail: "no stacks") }
        var inBody = 0
        var walkedOn = 0
        for stack in stacks.stacks where stacks.symbol(stack, frame: 0)?.symbol?.contains("a2AsyncBodySpin") == true {
            inBody += stack.count
            if stack.frames.count > 2 { walkedOn += stack.count }
        }
        let total = stacks.samplesKept
        guard inBody >= A2Checks.minimumSamples else {
            return ScenarioCheck(name: name, status: .fail, detail: "\(inBody) of \(total) samples have the PC in a2AsyncBodySpin, at least \(A2Checks.minimumSamples) needed")
        }
        let share = Double(walkedOn) / Double(inBody)
        return ScenarioCheck(
            name: name, status: share >= 0.95 ? .pass : .fail,
            detail: String(
                format: "%d of %d samples (%.1f%%) have the PC in a2AsyncBodySpin; %.1f%% of those walk past the body's caller (more than 2 frames; pass at 95%%)", inBody,
                total, Double(inBody) / Double(max(1, total)) * 100, share * 100))
    }
}

// The scenarios' functions are free functions with distinctive names, so a check finds them in a frame's mangled symbol.
// Each is `@inline(never)`, so it keeps its own frame (and, being async, its own tagged frame record).

/// asyncMarker: marker calls for a slice, then a suspension.
@MainActor @inline(never)
func a2AsyncMarkerLoop(_ context: ScenarioContext) async {
    while !context.isFinished && !Task.isCancelled {
        let end = profharness_now_ns() + AsyncMarkerScenarios.sliceNs
        repeat {
            profharness_marker_leaf(250)
        } while profharness_now_ns() < end
        await Task.yield()
    }
}

/// asyncLongSync: one long call at a time, each under its own async frame, until the run's end.
@MainActor @inline(never)
func a2LongSyncLoop(_ context: ScenarioContext, end: UInt64) async {
    while !context.isFinished && !Task.isCancelled {
        let now = profharness_now_ns()
        let remainingMs = end > now ? (end - now) / 1_000_000 : 0
        await a2LongSyncCall(milliseconds: UInt32(max(1, min(5000, remainingMs))))
        await Task.yield()
    }
}

/// An async function with no suspension point: the whole call runs under its frame.
@MainActor @inline(never)
func a2LongSyncCall(milliseconds: UInt32) async {
    profharness_marker_spin(milliseconds)
}

/// asyncBody: the spin is in the async function's own body. The clock is read once per 4,096 iterations, so the PC
/// is almost always in the body's own instructions. The checksum goes into the details at each suspension, as the run
/// goes: the loop's last pass can end after the runner has collected them.
@MainActor @inline(never)
func a2AsyncBodySpin(_ context: ScenarioContext) async -> UInt64 {
    var accumulator: UInt64 = 0
    while !context.isFinished && !Task.isCancelled {
        let end = profharness_now_ns() + AsyncMarkerScenarios.sliceNs
        repeat {
            var index: UInt64 = 0
            while index < 4096 {
                accumulator = accumulator &* 31 &+ index
                index &+= 1
            }
        } while profharness_now_ns() < end
        context.setDetail("asyncBodyChecksum", String(accumulator))
        await Task.yield()
    }
    return accumulator
}

/// Main-actor tasks for the scenarios.
enum A2Tasks {
    /// Starts `body` as a main-actor task, and cancels it when the run ends.
    static func startOnMain(_ context: ScenarioContext, _ body: @escaping @MainActor @Sendable () async -> Void) {
        let task = Task { @MainActor in await body() }
        context.addTeardown { task.cancel() }
    }
}
