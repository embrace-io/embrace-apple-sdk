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

    /// How ``asyncTagPresent(_:evidence:)`` ties the engine's tagged frames to the scenario's own async code.
    enum TagEvidence {
        /// The scenario's async function holds most samples (asyncMarker, asyncLongSync, asyncBody, taskGroup), with
        /// only synchronous runtime frames (the job runner) below it: at least ``dominantShare`` tagged frame records per
        /// sample (engine), and at least that share of samples with an async frame in the app's own image (symbols).
        case dominant
        /// The scenario's async code holds a small share of samples (asyncStream, actorHop), beside the runtime's own
        /// async entry points: the symbols find an async frame in the app's image, and the symbols' count is not above
        /// the engine's by as many frames as those. Were the app's frames untagged, the symbols would count them on top
        /// of every frame the engine counted.
        case agreement
        /// The async share is too small for every run to sample it (realistic): the numbers are reported, not judged;
        /// the scenarios above say whether the build sets the tag.
        case informational
    }

    /// The tagged-frame share ``TagEvidence/dominant`` asks for, per sample and of samples.
    static let dominantShare = 0.5

    /// The spec's disassembly check, done at run time: the engine walked frame records with the Swift async tag, and
    /// they are the app's own async code's, not only the concurrency runtime's (whose own async entry points carry the
    /// tag whatever the app's build does). A run without that evidence says nothing about the app's async frames.
    static func asyncTagPresent(_ assessment: ScenarioAssessment, evidence: TagEvidence) -> ScenarioCheck {
        let name = "asyncTagPresent"
        func check(_ passed: Bool, _ detail: String) -> ScenarioCheck {
            ScenarioCheck(name: name, status: evidence == .informational ? .informational : passed ? .pass : .fail, detail: detail)
        }
        guard let statistics = assessment.statistics else {
            return check(false, "no engine statistics, so whether the tag is present is unknown; the run is invalid")
        }
        let walked = statistics.asyncFramesWalked
        let samplesWritten = statistics.samplesWritten
        guard walked > 0 else {
            if evidence == .informational {
                return check(
                    false,
                    "the engine walked no async frame in \(samplesWritten) samples: this scenario's async share is too small for every run to sample it; asyncMarker, asyncLongSync and asyncBody say whether the build sets the tag"
                )
            }
            return check(
                false,
                "the engine walked no async frame in \(samplesWritten) samples: the build under test does not set the Swift async frame-pointer tag, or no sample landed in async code, so the run is invalid"
            )
        }
        guard let stacks = assessment.stacks, let async = assessment.stackQuality.asyncFrames else {
            return check(false, "the engine walked \(walked) async frame records, but no stacks were kept to tie them to the app's code")
        }
        let app = appAsyncFrames(stacks)
        let perSample = Double(walked) / Double(max(1, samplesWritten))
        let sampleShare = Double(app.samples) / Double(max(1, stacks.samplesKept))
        let image = appImage ?? "the app's image"
        var detail = String(
            format: "the engine walked %llu async frame records in %llu samples (%.2f per sample); the symbols find %d async frames in %d samples (%.1f%%) in %@, and %d async frames in all",
            walked, samplesWritten, perSample, app.frames, app.samples, sampleShare * 100, image, async.asyncFramesBySymbol)
        switch evidence {
        case .dominant:
            let passed = perSample >= dominantShare && sampleShare >= dominantShare
            detail += String(format: " (pass at %.2f per sample and %.0f%% of samples)", dominantShare, dominantShare * 100)
            return check(passed, detail + (passed ? ", so the app's async functions carry the tag" : ", too few to say the app's own async functions carry the tag"))
        case .agreement, .informational:
            let expected = Double(walked) * Double(stacks.samplesKept) / Double(max(1, stacks.samplesKept + stacks.samplesNotKept))
            let excess = Double(async.asyncFramesBySymbol) - expected
            let passed = app.frames > 0 && excess < Double(app.frames)
            if app.frames == 0 {
                detail += "; no async frame of the app's own was sampled, so the engine's frames may all be the runtime's"
            } else if passed {
                detail += "; the symbols' count is not above the engine's by the app's frames, so those are among the frames the engine found tagged"
            } else {
                detail += String(format: "; the symbols count %.0f more than the engine, at least the app's %d, as if the app's async frames carried no tag", excess, app.frames)
            }
            if async.symbolSplitReliable == false { detail += " (the symbol split is unreliable for this run: see asyncSplit)" }
            return check(passed, detail)
        }
    }

    /// The image A2's code is in (the app, its debug dylib, or the test bundle), as frames name it.
    static let appImage: String? = DladdrResolver().resolve(UInt(bitPattern: #dsohandle))?.image

    /// The async frames by symbol (``CollectedStacks/asyncFrameIndices(_:)``) in ``appImage``, and the samples with one.
    static func appAsyncFrames(_ stacks: CollectedStacks) -> (frames: Int, samples: Int) {
        guard let appImage else { return (0, 0) }
        var frames = 0
        var samples = 0
        for stack in stacks.stacks {
            let own = stacks.asyncFrameIndices(stack).filter { stacks.symbol(stack, frame: $0)?.image == appImage }.count
            frames += own * stack.count
            if own > 0 { samples += stack.count }
        }
        return (frames, samples)
    }

    /// The spec's "zero watchdog events" for asyncBody, taskGroup and actorHop: no stall, suspended or not, except the
    /// app's own launch. A run starts as soon as the app is up, so on a simulator its first SwiftUI render shows as one
    /// stall a few milliseconds in (about 300-700 ms, in every scenario, built-ins included, and with the main thread
    /// not suspended); a device shows none. That one stall is reported, not judged: a stall starting within
    /// `launchWindowSeconds` with the main thread never suspended. Every other stall fails the check.
    static let launchWindowSeconds = 0.05

    static func noWatchdogEvents(_ assessment: ScenarioAssessment) -> ScenarioCheck {
        guard let watchdog = assessment.watchdog, watchdog.pingsSent > 0 else {
            return ScenarioCheck(name: "noWatchdogEvents", status: .fail, detail: "the watchdog did not ping, so its events are unknown")
        }
        // With events dropped, the list is incomplete, so nothing is excused.
        let launch = watchdog.eventsDropped == 0
            ? watchdog.events.filter { $0.kind == .stall && !$0.mainThreadSuspended && $0.startSeconds < launchWindowSeconds } : []
        let judged = watchdog.stallCount - launch.count
        let launchNote = launch.first.map { String(format: "; launch stall %.1f ms (not judged)", $0.durationMs) } ?? ""
        return ScenarioCheck(
            name: "noWatchdogEvents", status: judged == 0 ? .pass : .fail,
            detail: String(
                format: "%d stall(s) after launch, %d with the main thread suspended; max reply latency %.1f ms%@", judged,
                watchdog.suspendedStallCount, watchdog.maxReplyLatencyMs, launchNote))
    }

    /// The async-frame numbers in words: how much of the run was in async code and whether those samples reached main
    /// as often as the rest. Reported, not judged (Q2 is decided on these numbers, not by a threshold here).
    static func asyncSplit(_ assessment: ScenarioAssessment) -> ScenarioCheck {
        guard let async = assessment.stackQuality.asyncFrames else {
            return ScenarioCheck(name: "asyncSplit", status: .informational, detail: "no stacks were collected")
        }
        func percent(_ value: Double?) -> String { value.map { String(format: "%.1f%%", $0 * 100) } ?? "-" }
        let perSample = async.asyncFramesPerSample.map { String(format: "%.2f", $0) } ?? "-"
        var detail =
            "\(percent(async.asyncSampleShare)) of \(async.samplesClassified) samples have an async frame (by symbol); \(perSample) async frames per sample (engine); reaches main: \(percent(async.asyncReachesMainShare)) of async samples, \(percent(async.syncReachesMainShare)) of the rest; symbols found \(async.asyncFramesBySymbol) of the engine's \(async.asyncFramesWalked.map(String.init) ?? "-") async frames"
        if async.symbolSplitReliable == false {
            detail +=
                "; the split is unreliable: the symbols' count is more than 20% (or 2 frames) from the engine's, so samples are misfiled between async and the rest"
        }
        return ScenarioCheck(name: "asyncSplit", status: .informational, detail: detail)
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
