//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarness

/// The checks A2's scenarios add to the README's criteria, from the run's numbers and stacks (after the run, off the
/// main thread). A function named in a check is found by a token of its name in the frame's mangled symbol, so the
/// checks need a build with local symbols: any Debug build, which is what the tests and run.sh use.
enum A2Checks {
    /// Below this many samples to judge, a share check fails as too little to judge.
    static let minimumSamples = 30
    /// The share of marker hits whose caller must be the scenario's async function.
    static let attributionBudget = 0.95

    /// The disassembly check of the spec, done at run time: a run that walked no async frame was not built with the
    /// Swift async frame-pointer tag (or never sampled async code), so it says nothing about async frames.
    ///
    /// `required` is false for a scenario whose async share is too small for every run to sample it (realistic spends
    /// about 0.1% of its main-thread samples in async code): there no async frame is informational, and the scenarios
    /// that run async code all the time say whether the build sets the tag.
    static func asyncTagPresent(_ assessment: ScenarioAssessment, required: Bool = true) -> ScenarioCheck {
        let name = "asyncTagPresent"
        guard let statistics = assessment.statistics else {
            return ScenarioCheck(name: name, status: .fail, detail: "no engine statistics, so whether the tag is present is unknown; the run is invalid")
        }
        guard statistics.asyncFramesWalked > 0 else {
            guard required else {
                return ScenarioCheck(
                    name: name, status: .informational,
                    detail:
                        "the engine walked no async frame in \(statistics.samplesWritten) samples: this scenario's async share is too small for every run to sample it; asyncMarker, asyncLongSync and asyncBody say whether the build sets the tag"
                )
            }
            return ScenarioCheck(
                name: name, status: .fail,
                detail:
                    "the engine walked no async frame in \(statistics.samplesWritten) samples: the build under test does not set the Swift async frame-pointer tag, or no sample landed in async code, so the run is invalid"
            )
        }
        return ScenarioCheck(
            name: name, status: .pass,
            detail: String(
                format: "the engine walked %llu async frame records in %llu samples (%.2f per sample), so the build sets the tag", statistics.asyncFramesWalked,
                statistics.samplesWritten, Double(statistics.asyncFramesWalked) / Double(max(1, statistics.samplesWritten))))
    }

    /// The spec's "zero watchdog events" for asyncBody, taskGroup and actorHop: no stall at all, suspended or not.
    static func noWatchdogEvents(_ assessment: ScenarioAssessment) -> ScenarioCheck {
        guard let watchdog = assessment.watchdog, watchdog.pingsSent > 0 else {
            return ScenarioCheck(name: "noWatchdogEvents", status: .fail, detail: "the watchdog did not ping, so its events are unknown")
        }
        return ScenarioCheck(
            name: "noWatchdogEvents", status: watchdog.stallCount == 0 ? .pass : .fail,
            detail: String(
                format: "%d stall(s), %d with the main thread suspended; max reply latency %.1f ms", watchdog.stallCount, watchdog.suspendedStallCount,
                watchdog.maxReplyLatencyMs))
    }

    /// The async-frame numbers in words: how much of the run was in async code and whether those samples reached main
    /// as often as the rest. Reported, not judged (Q2 is decided on these numbers, not by a threshold here).
    static func asyncSplit(_ assessment: ScenarioAssessment) -> ScenarioCheck {
        guard let async = assessment.stackQuality.asyncFrames else {
            return ScenarioCheck(name: "asyncSplit", status: .informational, detail: "no stacks were collected")
        }
        func percent(_ value: Double?) -> String { value.map { String(format: "%.1f%%", $0 * 100) } ?? "-" }
        let perSample = async.asyncFramesPerSample.map { String(format: "%.2f", $0) } ?? "-"
        return ScenarioCheck(
            name: "asyncSplit", status: .informational,
            detail:
                "\(percent(async.asyncSampleShare)) of \(async.samplesClassified) samples have an async frame (by symbol); \(perSample) async frames per sample (engine); reaches main: \(percent(async.asyncReachesMainShare)) of async samples, \(percent(async.syncReachesMainShare)) of the rest; symbols found \(async.asyncFramesBySymbol) of the engine's \(async.asyncFramesWalked.map(String.init) ?? "-") async frames"
        )
    }

    /// Of the samples with a marker frame, the share whose frame just below the deepest marker frame (the marker's
    /// caller) is in the function `token` names: the attribution a customer acts on.
    static func attributionBelowMarker(_ assessment: ScenarioAssessment, token: String) -> ScenarioCheck {
        let name = "attributionBelowMarker"
        guard let stacks = assessment.stacks, let range = MarkerRange.current() else {
            return ScenarioCheck(name: name, status: .fail, detail: "no stacks, or the marker section could not be found")
        }
        var hits = 0
        var matching = 0
        var callers: [String: Int] = [:]
        for stack in stacks.stacks {
            guard let deepest = stack.frames.indices.last(where: { range.contains(frameIndex: $0, address: stack.frames[$0]) }) else { continue }
            hits += stack.count
            let caller = deepest + 1 < stack.frames.count ? stacks.symbol(stack, frame: deepest + 1) : nil
            if caller?.symbol?.contains(token) == true {
                matching += stack.count
            } else {
                callers[caller.map { "\($0.image)`\($0.symbol ?? "?")" } ?? "(none)", default: 0] += stack.count
            }
        }
        guard hits >= minimumSamples else {
            return ScenarioCheck(name: name, status: .fail, detail: "\(hits) marker samples, at least \(minimumSamples) needed to judge")
        }
        let share = Double(matching) / Double(hits)
        var detail = String(format: "%.1f%% of %d marker samples have %@ as the marker's caller (pass at %.0f%%)", share * 100, hits, token, attributionBudget * 100)
        if let other = callers.max(by: { $0.value < $1.value }) { detail += "; most frequent other caller \(other.key) (\(other.value))" }
        return ScenarioCheck(name: name, status: share >= attributionBudget ? .pass : .fail, detail: detail)
    }

    /// Samples with a frame in the function `token` names, at frame 0 only or anywhere.
    static func samples(_ assessment: ScenarioAssessment, inFunction token: String, atPCOnly: Bool = false) -> (matching: Int, total: Int) {
        guard let stacks = assessment.stacks else { return (0, 0) }
        var matching = 0
        for stack in stacks.stacks {
            let frames = atPCOnly ? [0] : Array(stack.frames.indices)
            if frames.contains(where: { stacks.symbol(stack, frame: $0)?.symbol?.contains(token) == true }) { matching += stack.count }
        }
        return (matching, stacks.samplesKept)
    }
}
