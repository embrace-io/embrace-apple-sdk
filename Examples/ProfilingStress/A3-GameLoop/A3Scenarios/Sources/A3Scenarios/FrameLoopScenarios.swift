//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarness
import ProfilingHarnessC
import UIKit

/// A `-ProfScenarioOptions` value the frame loop can't use.
struct FrameLoopOptionError: Error, CustomStringConvertible {
    var key: String
    var value: String
    var expected: String

    var description: String { "-ProfScenarioOptions \(key): '\(value)' is not \(expected)" }
}

/// The five frame loop scenarios and their checks. Each runs the same loop (``FrameLoop``) with its own load and checks;
/// the frame accounting is the spec's (``FrameTimingSummary``).
enum FrameLoopScenarios {
    enum Kind: String, CaseIterable, Sendable {
        case frameLoad, frameLoadFile, sampleAlignment, lowPower, burstLoad
    }

    static let optionKeys: Set<String> = ["loadPercent", "rateHz", "sprites", "warmupSeconds"]
    static let defaultLoadPercent = 60.0
    static let burstSchedule = LoadSchedule.alternating(lowPermille: 300, highPermille: 1100, periodSeconds: 2)
    /// The dropped frames' windows the details list, at most: the longest ones, in time order.
    static let listedWindows = 200

    static var frameLoad: Scenario {
        make(
            .frameLoad,
            summary:
                "The game loop: each CADisplayLink callback spins in the marker for the load's share of the frame (default 60%, at 120 Hz), draws 256 instanced sprites with Metal and presents.")
    }

    static var frameLoadFile: Scenario {
        make(.frameLoadFile, summary: "frameLoad, with the engine's samples file-backed (always -ProfStorage file).")
    }

    static var sampleAlignment: Scenario {
        make(
            .sampleAlignment,
            summary:
                "frameLoad, judging whether samples land on the frame's busy and idle parts in proportion (run it at -ProfIntervalMs 10 and at 100).")
    }

    static var lowPower: Scenario {
        make(.lowPower, summary: "frameLoad with Low Power Mode on (set by hand): a capped frame rate must not count as hitches.")
    }

    static var burstLoad: Scenario {
        make(.burstLoad, summary: "The game loop with the load alternating between 30% and 110% of the frame every 2 s.")
    }

    static func make(_ kind: Kind, summary: String) -> Scenario {
        let state = FrameLoopState()
        return Scenario(
            name: kind.rawValue,
            summary: summary,
            marker: .dutyCycle,
            requiresFileStorage: kind == .frameLoadFile,
            collectsSampleTimes: true,
            optionKeys: kind == .burstLoad ? optionKeys.subtracting(["loadPercent"]) : optionKeys,
            assess: { assessment in FrameLoopChecks.assess(kind, state: state, assessment) },
            run: { context in
                MainActor.assumeIsolated { start(kind, context: context, state: state) }
            })
    }

    // MARK: Options

    /// The run's configuration: the defaults, then `-ProfScenarioOptions`.
    static func configuration(_ kind: Kind, options: [String: String], durationSeconds: Double) throws -> FrameLoopConfiguration {
        var configuration = FrameLoopConfiguration(load: kind == .burstLoad ? burstSchedule : .constant(permille: UInt32(defaultLoadPercent * 10)))
        if let text = options["loadPercent"] {
            guard let percent = Double(text), percent.isFinite, percent > 0, percent <= 200 else {
                throw FrameLoopOptionError(key: "loadPercent", value: text, expected: "a number above 0, up to 200")
            }
            configuration.load = .constant(permille: UInt32((percent * 10).rounded()))
        }
        if let text = options["rateHz"] {
            guard let rate = Int(text), (1...240).contains(rate) else {
                throw FrameLoopOptionError(key: "rateHz", value: text, expected: "a whole number of Hz from 1 to 240")
            }
            configuration.rateHz = rate
        }
        if let text = options["sprites"] {
            guard let sprites = Int(text), (1...100_000).contains(sprites) else {
                throw FrameLoopOptionError(key: "sprites", value: text, expected: "a whole number from 1 to 100000")
            }
            configuration.sprites = sprites
        }
        if let text = options["warmupSeconds"] {
            guard let seconds = Double(text), seconds.isFinite, seconds >= 0, seconds < durationSeconds else {
                throw FrameLoopOptionError(key: "warmupSeconds", value: text, expected: "a number of seconds from 0 to below the run's duration")
            }
            configuration.warmupSeconds = seconds
        }
        return configuration
    }

    // MARK: Running

    @MainActor
    static func start(_ kind: Kind, context: ScenarioContext, state: FrameLoopState) {
        let configuration: FrameLoopConfiguration
        do {
            configuration = try self.configuration(kind, options: context.options.scenarioOptions, durationSeconds: context.options.durationSeconds)
        } catch {
            context.recordError("\(error)")
            context.finish()
            return
        }
        let controller = A3GameViewController()
        A3Stage.shared.present(controller)
        let renderer: SpriteRenderer
        do {
            renderer = try SpriteRenderer(layer: controller.metalLayer, sprites: configuration.sprites)
        } catch {
            A3Stage.shared.dismiss()
            context.recordError("\(kind.rawValue): \(error)")
            context.finish()
            return
        }
        let screenHz = controller.screenMaximumFramesPerSecond
        let recorder = FrameRecorder(capacity: FrameRecorder.capacity(seconds: context.options.durationSeconds, rateHz: max(configuration.rateHz, screenHz, 120)))
        // Before the first callback: the load's work per microsecond, on this thread and core.
        let calibrationStart = profharness_now_ns()
        let work = LoadWork.calibrate()
        let calibrationNs = profharness_now_ns() - calibrationStart
        let loop = FrameLoop(configuration: configuration, work: work, renderer: renderer, recorder: recorder, isFinished: { context.isFinished })
        state.begin(
            FrameLoopState.Setup(
                configuration: configuration, clock: FrameClock.current(), lowPowerAtStart: ProcessInfo.processInfo.isLowPowerModeEnabled,
                screenMaximumHz: screenHz, onScreen: A3Stage.shared.isOnScreen, work: work, calibrationNs: calibrationNs))
        FrameLoopChecks.recordSetup(context, state: state)
        addTeardown(context, loop: loop, recorder: recorder, state: state)
        loop.start()
    }

    /// At the run's end, before the engine stops: the loop stops on the main thread, and its records go to the state for
    /// the assessment, which has the samples. Built outside the main actor, since the runner calls it on its own queue.
    nonisolated static func addTeardown(_ context: ScenarioContext, loop: FrameLoop, recorder: FrameRecorder, state: FrameLoopState) {
        context.addTeardown {
            let records = DispatchQueue.main.sync {
                MainActor.assumeIsolated { () -> (records: [FrameRecord], notKept: Int, calibration: LoadCalibration) in
                    loop.stop()
                    A3Stage.shared.dismiss()
                    return (recorder.snapshot(), recorder.notKept, loop.calibration)
                }
            }
            state.end(
                FrameLoopState.End(
                    records: records.records, notKept: records.notKept, clockAtEnd: FrameClock.current(),
                    lowPowerAtEnd: ProcessInfo.processInfo.isLowPowerModeEnabled, calibration: records.calibration))
        }
    }
}

/// What a frame loop run's start and end leave for its assessment. Written on the main thread and the runner's queue,
/// read in the assessment, behind a lock.
final class FrameLoopState: @unchecked Sendable {
    struct Setup: Sendable {
        var configuration: FrameLoopConfiguration
        var clock: FrameClock
        var lowPowerAtStart: Bool
        var screenMaximumHz: Int
        var onScreen: Bool
        var work = LoadWork(iterationsPerMicrosecond: 1)
        var calibrationNs: UInt64 = 0
    }

    struct End: Sendable {
        var records: [FrameRecord]
        var notKept: Int
        var clockAtEnd: FrameClock
        var lowPowerAtEnd: Bool
        var calibration: LoadCalibration?
    }

    private let lock = NSLock()
    private var setupValue: Setup?
    private var endValue: End?

    func begin(_ setup: Setup) {
        lock.lock()
        setupValue = setup
        lock.unlock()
    }

    func end(_ end: End) {
        lock.lock()
        endValue = end
        lock.unlock()
    }

    var setup: Setup? {
        lock.lock()
        defer { lock.unlock() }
        return setupValue
    }

    var ended: End? {
        lock.lock()
        defer { lock.unlock() }
        return endValue
    }
}

/// The frame loop's details and checks. Hitch numbers are reported, never gated here: the spec's budgets are on the
/// engine's cost, the difference from engine-off runs (`-ProfEngine off`), which `summarize` works out across runs.
enum FrameLoopChecks {
    /// lowPower: the rate is capped when the median `actual` is longer than this many times the uncapped period.
    static let capFactor = 1.25
    /// lowPower: at most this share of frames dropped while capped (with the hitch ratio at most Apple's critical line).
    static let lowPowerMaximumDroppedShare = 0.05

    static func recordSetup(_ context: ScenarioContext, state: FrameLoopState) {
        guard let setup = state.setup else { return }
        let configuration = setup.configuration
        let range = configuration.frameRateRange
        context.setDetail("frameLoop", "CADisplayLink")
        context.setDetail("requestedRateHz", String(configuration.rateHz))
        context.setDetail("preferredFrameRateRange", String(format: "%.0f-%.0f, preferred %.0f", range.minimum, range.maximum, range.preferred))
        context.setDetail("load", configuration.load.description)
        context.setDetail("sprites", String(configuration.sprites))
        context.setDetail("warmupSeconds", String(format: "%g", configuration.warmupSeconds))
        context.setDetail("screenMaximumHz", String(setup.screenMaximumHz))
        let disabled = Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool ?? false
        context.setDetail("minimumFrameDurationDisabled", disabled ? "yes" : "no")
        context.setDetail("viewOnScreen", setup.onScreen ? "yes" : "no (laid out in a window no scene draws)")
        context.setDetail("loadWorkLaunchIterationsPerUs", String(format: "%.1f", setup.work.iterationsPerMicrosecond))
        context.setDetail("loadWorkCalibrationMs", String(format: "%.1f", Double(setup.calibrationNs) / 1e6))
    }

    static func assess(_ kind: FrameLoopScenarios.Kind, state: FrameLoopState, _ assessment: ScenarioAssessment) -> [ScenarioCheck] {
        let context = assessment.context
        // No setup: the options or the renderer failed, and the run's errors say why.
        guard let setup = state.setup else { return [] }
        let records = state.ended?.records ?? []
        let measuringFrom = (records.first?.timestamp ?? 0) + setup.configuration.warmupSeconds
        guard let ended = state.ended, let summary = FrameTimingSummary.measure(records, from: measuringFrom, clock: setup.clock) else {
            return [
                ScenarioCheck(
                    name: "frameTiming", status: .fail,
                    detail: "the display link delivered \(records.filter { $0.timestamp >= measuringFrom }.count) callbacks after the warm-up; at least 2 are needed to measure a frame")
            ]
        }
        let window = records.filter { $0.timestamp >= measuringFrom }
        recordTiming(context, summary: summary, ended: ended, setup: setup)

        let loads = AchievedLoad.measure(window, clock: setup.clock)
        recordLoad(context, loads: loads, calibration: ended.calibration, setup: setup)
        var checks = [frameTiming(summary, setup: setup, notKept: ended.notKept, loads: loads, calibration: ended.calibration)]
        let samples = context.engineIsOn ? assessment.sampleTimes : nil
        checks.append(attribution(context, summary: summary, samples: samples))
        let alignment = samples.map { FrameAlignment.measure($0.times, summary: summary, records: window, clock: setup.clock) }
        if let alignment { recordAlignment(context, alignment, setup: setup) }
        switch kind {
        case .frameLoad:
            break
        case .frameLoadFile:
            checks.append(
                ScenarioCheck(
                    name: "fileStorageHitches", status: .informational,
                    detail: String(
                        format: "%@ storage: hitch ratio %.2f ms/s, %d dropped frames; compare with frameLoad's at the same load, rate and interval (summarize)",
                        context.storage.rawValue, summary.hitchRatioMsPerSecond, summary.droppedFrames)))
        case .sampleAlignment:
            checks.append(notPhaseLocked(context, alignment))
        case .lowPower:
            checks.append(expectedTracksCap(summary, setup: setup, lowPowerAtEnd: ended.lowPowerAtEnd))
        case .burstLoad:
            checks.append(burstPhases(context, summary))
        }
        return checks
    }

    // MARK: Details

    /// Seconds from the run's start to `ns` on the samples' clock.
    static func runSeconds(_ ns: UInt64, _ context: ScenarioContext) -> Double {
        Double(Int64(bitPattern: ns &- context.runStartNs)) / 1e9
    }

    static func milliseconds(_ ns: UInt64) -> String { String(format: "%.3f", Double(ns) / 1e6) }
    static func milliseconds(_ ns: Int64) -> String { String(format: "%.3f", Double(ns) / 1e6) }

    static func recordTiming(_ context: ScenarioContext, summary: FrameTimingSummary, ended: FrameLoopState.End, setup: FrameLoopState.Setup) {
        context.setDetail("callbacks", String(summary.callbacks))
        context.setDetail("frames", String(summary.frames))
        context.setDetail("droppedFrames", String(summary.droppedFrames))
        context.setDetail("hitchMs", String(format: "%.3f", summary.hitchSeconds * 1000))
        context.setDetail("hitchRatioMsPerS", String(format: "%.3f", summary.hitchRatioMsPerSecond))
        context.setDetail("measuredSeconds", String(format: "%.3f", summary.measuredSeconds))
        context.setDetail("excludedLongIntervals", String(summary.excludedLongIntervals))
        context.setDetail("excludedLongIntervalsMs", String(format: "%.3f", summary.excludedLongSeconds * 1000))
        context.setDetail("achievedHz", String(format: "%.2f", summary.achievedHz))
        context.setDetail("expectedMedianMs", String(format: "%.3f", summary.expectedMedianSeconds * 1000))
        context.setDetail("actualMedianMs", String(format: "%.3f", summary.actualMedianSeconds * 1000))
        context.setDetail("callbackP50Ms", milliseconds(summary.callbackP50Ns))
        context.setDetail("callbackP99Ms", milliseconds(summary.callbackP99Ns))
        context.setDetail("callbackMaxMs", milliseconds(summary.callbackMaxNs))
        context.setDetail("updateP50Ms", milliseconds(summary.updateP50Ns))
        context.setDetail("mainBusyShare", String(format: "%.4f", summary.busyShare))
        context.setDetail("drawableWaitMs", milliseconds(summary.drawableWaitNs))
        context.setDetail("callbacksWithoutDrawable", String(summary.callbacksWithoutDrawable))
        context.setDetail("callbacksNotKept", String(ended.notKept))
        context.setDetail("frameWindowStartSeconds", String(format: "%.4f", runSeconds(summary.windowStartNs, context)))
        context.setDetail("frameWindowEndSeconds", String(format: "%.4f", runSeconds(summary.windowEndNs, context)))
        context.setDetail("clockOffsetDriftUs", String(format: "%.1f", Double(ended.clockAtEnd.offsetNs &- setup.clock.offsetNs) / 1000))
        context.setDetail("startLatenessP50Ms", milliseconds(summary.startLatenessP50Ns))
        context.setDetail("startLatenessP99Ms", milliseconds(summary.startLatenessP99Ns))
        context.setDetail("drawableWaitP99Ms", milliseconds(summary.drawableWaitP99Ns))
        for (cause, count) in summary.droppedByCause { context.setDetail(causeKey("dropped", cause), String(count)) }
        context.setDetail("onTimeLateStart", String(summary.onTimeLateStarts))
        context.setDetail("onTimeLongDrawableWait", String(summary.onTimeLongDrawableWaits))
        recordDroppedWindows(context, summary.droppedIntervals)
    }

    /// The detail key for `cause` after `prefix`: `droppedLateLink`, `load30DroppedSlowUpdate`.
    static func causeKey(_ prefix: String, _ cause: FrameCause) -> String {
        prefix + cause.rawValue.prefix(1).uppercased() + cause.rawValue.dropFirst()
    }

    /// The listed dropped frames (the longest, in time order): their windows, and in lists parallel to them (the same
    /// order, comma-separated), each one's cause, the callback inside it (its start lateness raw and in excess, its update
    /// and its drawable wait, in ms), and the start lateness, raw and in excess, of the callback that ended it. `-` where a
    /// callback's timing is missing.
    static func recordDroppedWindows(_ context: ScenarioContext, _ dropped: [FrameInterval]) {
        let listed = longestInTimeOrder(dropped, FrameLoopScenarios.listedWindows)
        func joined(_ value: (FrameInterval) -> String) -> String { listed.map(value).joined(separator: ",") }
        func ms(_ ns: Int64?) -> String { ns.map { String(format: "%.3f", Double($0) / 1e6) } ?? "-" }
        context.setDetail("droppedFrameWindows", joined { String(format: "%.4f-%.4f", runSeconds($0.startNs, context), runSeconds($0.endNs, context)) })
        context.setDetail("droppedFrameWindowsListed", "\(listed.count) of \(dropped.count)")
        context.setDetail("droppedFrameWindowCauses", joined { ($0.cause ?? .unknown).rawValue })
        context.setDetail("droppedFrameWindowStartLatenessMs", joined { ms($0.previous?.latenessNs) })
        context.setDetail("droppedFrameWindowStartExcessLatenessMs", joined { ms($0.previous?.excessLatenessNs) })
        context.setDetail("droppedFrameWindowUpdateMs", joined { ms($0.previous.map { Int64(clamping: $0.updateNs) }) })
        context.setDetail("droppedFrameWindowDrawableWaitMs", joined { ms($0.previous.map { Int64(clamping: $0.drawableWaitNs) }) })
        context.setDetail("droppedFrameWindowEndLatenessMs", joined { ms($0.next?.latenessNs) })
        context.setDetail("droppedFrameWindowEndExcessLatenessMs", joined { ms($0.next?.excessLatenessNs) })
    }

    /// ` (lateLink 3, slowUpdate 0, drawableWait 1, unknown 0)`; empty when nothing was dropped.
    static func causeText(_ counts: [FrameCause: Int]) -> String {
        guard counts.values.contains(where: { $0 > 0 }) else { return "" }
        return " (" + FrameCause.allCases.map { "\($0.rawValue) \(counts[$0] ?? 0)" }.joined(separator: ", ") + ")"
    }

    /// The `count` longest of `intervals` (by `actual`; the earlier of two the same length), in time order.
    static func longestInTimeOrder(_ intervals: [FrameInterval], _ count: Int) -> [FrameInterval] {
        guard intervals.count > count else { return intervals }
        return intervals.enumerated().sorted { $0.element.actual != $1.element.actual ? $0.element.actual > $1.element.actual : $0.offset < $1.offset }
            .prefix(count).sorted { $0.offset < $1.offset }.map(\.element)
    }

    /// The load's calibration and the load the measured window achieved. A constant load's is `loadAchievedPermille`;
    /// burstLoad's are `load<percent>AchievedPermille`, one per phase.
    static func recordLoad(_ context: ScenarioContext, loads: [AchievedLoad], calibration: LoadCalibration?, setup: FrameLoopState.Setup) {
        if let calibration, let first = calibration.phases.first {
            // The first (or only) load's rate, all warm-up corrections, and with burstLoad's two each phase's own.
            context.setDetail("loadWorkIterationsPerUs", String(format: "%.1f", first.finalIterationsPerMicrosecond))
            context.setDetail("loadWorkAdjustments", String(calibration.phases.reduce(0) { $0 + $1.adjustments }))
            if calibration.phases.count > 1 {
                for phase in calibration.phases {
                    let percent = String(format: "%.0f", Double(phase.requestedPermille) / 10)
                    context.setDetail("load\(percent)WorkIterationsPerUs", String(format: "%.1f", phase.finalIterationsPerMicrosecond))
                    context.setDetail("load\(percent)WorkAdjustments", String(phase.adjustments))
                }
            }
            context.setDetail(
                "loadCalibration",
                calibration.closedLoop
                    ? String(format: "closed loop over the %g s warm-up, then fixed", setup.configuration.warmupSeconds)
                    : "launch only (no warm-up): uncalibrated against the running clock")
        }
        if case .constant = setup.configuration.load, let load = loads.first, loads.count == 1 {
            context.setDetail("loadAchievedPermille", String(format: "%.0f", load.achievedPermille))
        } else {
            for load in loads {
                context.setDetail(String(format: "load%.0fAchievedPermille", Double(load.requestedPermille) / 10), String(format: "%.0f", load.achievedPermille))
            }
        }
    }

    static func recordAlignment(_ context: ScenarioContext, _ alignment: FrameAlignment, setup: FrameLoopState.Setup) {
        context.setDetail("alignmentSamples", String(alignment.samples))
        context.setDetail("alignmentUnknownState", String(alignment.unknownState))
        context.setDetail("notRunningShare", alignment.notRunningShare.map { String(format: "%.4f", $0) } ?? "-")
        context.setDetail("expectedNotRunningShare", String(format: "%.4f", alignment.expectedNotRunningShare))
        if case let .constant(permille) = setup.configuration.load {
            context.setDetail("nominalNotRunningShare", String(format: "%.4f", max(0, 1 - Double(permille) / 1000)))
        }
        let windows = alignment.windows.map { window in
            String(
                format: "%.0fs %@/%.1f%% n=%d", window.startSeconds, window.notRunningShare.map { String(format: "%.1f%%", $0 * 100) } ?? "-",
                window.expectedNotRunningShare * 100, window.samples)
        }
        context.setDetail("alignmentWindows", windows.joined(separator: "; "))
    }

    // MARK: Checks

    /// The run's frame timing, reported. It fails only when the recorder ran out of room (`notKept` callbacks were not
    /// recorded), since the measured window then ends before the run did.
    static func frameTiming(
        _ summary: FrameTimingSummary, setup: FrameLoopState.Setup, notKept: Int, loads: [AchievedLoad] = [], calibration: LoadCalibration? = nil
    ) -> ScenarioCheck {
        var detail = String(
            format:
                "%d frames in %.1f s at %.1f Hz (asked %d Hz, load %@); %d dropped (actual > 1.5 x expected), hitch ratio %.2f ms/s (%@: good <= 5, critical > 10); callback p50 %.2f ms, p99 %.2f ms, max %.2f ms",
            summary.frames, summary.measuredSeconds, summary.achievedHz, setup.configuration.rateHz, setup.configuration.load.description,
            summary.droppedFrames, summary.hitchRatioMsPerSecond, summary.hitchRating, Double(summary.callbackP50Ns) / 1e6,
            Double(summary.callbackP99Ns) / 1e6, Double(summary.callbackMaxNs) / 1e6)
        if summary.droppedFrames > 0 {
            detail += "; dropped by cause" + causeText(summary.droppedByCause)
        }
        if summary.excludedLongIntervals > 0 {
            detail += String(
                format: "; %d intervals over %.0f ms (%.1f ms in all) left out of the dropped frames and the hitch time: the link paused or the main thread stalled, which the watchdog judges",
                summary.excludedLongIntervals, FrameTimingSummary.longIntervalSeconds * 1000, summary.excludedLongSeconds * 1000)
        }
        if notKept > 0 {
            detail += "; \(notKept) callbacks past the recorder's capacity were not recorded, so the measured window ends early"
        }
        for load in loads where load.isOff {
            detail += String(
                format: "; the load came out at %.1f%% of the frame where %.1f%% was asked (%+.0f%%, more than %.0f%% off)", load.achievedPermille / 10,
                Double(load.requestedPermille) / 10, load.relativeError * 100, AchievedLoad.tolerance * 100)
        }
        if let calibration, !calibration.closedLoop {
            detail += "; the load is uncalibrated against the running clock (no warm-up: -ProfScenarioOptions warmupSeconds, 5 s or more on a device)"
        }
        return ScenarioCheck(name: "frameTiming", status: notKept > 0 ? .fail : .informational, detail: detail)
    }

    /// Whether dropped frames hold a sample more often than the rest, counting only samples in each frame's first
    /// `expected`, so both kinds have the same exposure (``FrameAttribution``). Reported, not judged: the follow-up's
    /// analysis pools it over the repetitions.
    static func attribution(_ context: ScenarioContext, summary: FrameTimingSummary, samples: SampleTimeCollector?) -> ScenarioCheck {
        let name = "droppedFrameAttribution"
        guard let samples else {
            return ScenarioCheck(name: name, status: .notApplicable, detail: "the engine was off, so no sample can fall in a frame")
        }
        let result = FrameAttribution.attribute(summary.intervals, samples: samples.times.map(\.timestamp))
        context.setDetail("droppedWithSample", String(result.droppedWithSample))
        context.setDetail("droppedWithoutSample", String(result.droppedWithoutSample))
        context.setDetail("onTimeWithSample", String(result.onTimeWithSample))
        context.setDetail("onTimeWithoutSample", String(result.onTimeWithoutSample))
        for cause in FrameCause.allCases {
            context.setDetail(causeKey("droppedWithSample", cause), String(result.droppedWithSampleByCause[cause] ?? 0))
            context.setDetail(causeKey("droppedWithoutSample", cause), String(result.droppedWithoutSampleByCause[cause] ?? 0))
        }
        func percent(_ value: Double?) -> String { value.map { String(format: "%.1f%%", $0 * 100) } ?? "-" }
        var detail =
            "\(result.droppedWithSample) of \(result.dropped) dropped frames (\(percent(result.droppedSampledShare))) had a sample in their first expected frame length, against \(result.onTimeWithSample) of \(result.onTime) on-time frames (\(percent(result.onTimeSampledShare)))"
        if samples.notKept > 0 { detail += "; \(samples.notKept) samples past the collector's limit were left out" }
        return ScenarioCheck(name: name, status: .informational, detail: detail)
    }

    /// sampleAlignment's check: the share of samples that found the main thread not running is within 5 points (or three
    /// binomial standard deviations, when fewer samples make that wider: ``FrameAlignment/allowedDeviation``) of the
    /// share of time it was not running. That share is measured (1 − the callbacks' running time ÷ the window), not taken
    /// as 1 − load, since the draw, the present and the run loop's own work run too; 1 − load is in the detail.
    static func notPhaseLocked(_ context: ScenarioContext, _ alignment: FrameAlignment?) -> ScenarioCheck {
        let name = "notPhaseLocked"
        guard let alignment else {
            return ScenarioCheck(name: name, status: .notApplicable, detail: "the engine was off, so there are no samples to align")
        }
        let interval = context.configuration.samplingIntervalMs
        guard alignment.samples >= FrameAlignment.minimumSamples, let share = alignment.notRunningShare, let deviation = alignment.deviation else {
            return ScenarioCheck(
                name: name, status: .fail,
                detail: "at \(interval) ms: \(alignment.samples) samples with a known state in the measured window, at least \(FrameAlignment.minimumSamples) needed to judge")
        }
        let nominal = context.options.scenarioOptions["loadPercent"].flatMap(Double.init) ?? FrameLoopScenarios.defaultLoadPercent
        var detail = String(
            format:
                "at %u ms: %.1f%% of %d samples found the main thread not running, expected %.1f%% (the time outside the callbacks; 1 - load is %.1f%%), %+.1f points (pass within %.1f)",
            interval, share * 100, alignment.samples, alignment.expectedNotRunningShare * 100, 100 - nominal, deviation * 100,
            alignment.allowedDeviation * 100)
        if let largest = alignment.largestWindowDeviation {
            detail += String(format: "; largest 3 s sub-window deviation %+.1f points (reported)", largest * 100)
        }
        return ScenarioCheck(name: name, status: abs(deviation) <= alignment.allowedDeviation ? .pass : .fail, detail: detail)
    }

    /// lowPower's check: with Low Power Mode on for the whole run and the rate capped below what the display could give,
    /// the cap is not counted as hitches. `expected` comes from `targetTimestamp`, so it follows the cap; were it the
    /// rate asked for, every frame would be dropped (a 60 Hz cap on 120 Hz is a dropped share near 100% and a hitch ratio
    /// near 500 ms/s). The bounds are what an uncapped run at a load the frame has room for shows: at most 5% of frames
    /// dropped and a hitch ratio no worse than Apple's critical line, 10 ms/s, an order of magnitude below a miscounted
    /// cap and room enough for the engine's own cost. Not applicable with Low Power Mode off (the app can't turn it on)
    /// or on without a cap; informational when it changed during the run.
    static func expectedTracksCap(_ summary: FrameTimingSummary, setup: FrameLoopState.Setup, lowPowerAtEnd: Bool) -> ScenarioCheck {
        let name = "expectedTracksCap"
        let uncappedHz = min(setup.configuration.rateHz, max(1, setup.screenMaximumHz))
        let expected = summary.expectedMedianSeconds
        let expectedHz = expected > 0 ? 1 / expected : 0
        // Capped by what the display delivered (the median `actual`), not by `expected`: a cap that `expected` missed must
        // still be judged, and fail.
        let capped = summary.actualMedianSeconds > capFactor / Double(uncappedHz)
        let droppedShare = summary.frames > 0 ? Double(summary.droppedFrames) / Double(summary.frames) : 0
        let numbers = String(
            format: "expected median %.2f ms (%.0f Hz; uncapped %d Hz), actual median %.2f ms; %d of %d frames dropped (%.1f%%), hitch ratio %.2f ms/s",
            expected * 1000, expectedHz, uncappedHz, summary.actualMedianSeconds * 1000, summary.droppedFrames, summary.frames, droppedShare * 100,
            summary.hitchRatioMsPerSecond)
        switch (setup.lowPowerAtStart, lowPowerAtEnd) {
        case (false, false):
            return ScenarioCheck(
                name: name, status: .notApplicable,
                detail: "Low Power Mode was off for the whole run, so there was no cap to track; turn it on (Settings > Battery) and run lowPower again")
        case (true, false), (false, true):
            return ScenarioCheck(
                name: name, status: .informational,
                detail: "Low Power Mode changed during the run (at the start \(setup.lowPowerAtStart ? "on" : "off"), at the end \(lowPowerAtEnd ? "on" : "off")); not judged: \(numbers)")
        case (true, true):
            guard capped else {
                return ScenarioCheck(
                    name: name, status: .notApplicable,
                    detail: "Low Power Mode was on, but the rate was not capped (\(numbers)), so there was no cap to track")
            }
            let passes = droppedShare <= lowPowerMaximumDroppedShare && summary.hitchRatioMsPerSecond <= FrameTimingSummary.criticalHitchRatio
            return ScenarioCheck(
                name: name, status: passes ? .pass : .fail,
                detail: String(
                    format: "Low Power Mode on, rate capped: %@ (pass at most %.0f%% dropped and %.0f ms/s)", numbers, lowPowerMaximumDroppedShare * 100,
                    FrameTimingSummary.criticalHitchRatio))
        }
    }

    /// burstLoad's phases. The over-budget phase drops frames of its own making, so this is reported, not judged; the
    /// engine's share is the difference from an engine-off run.
    static func burstPhases(_ context: ScenarioContext, _ summary: FrameTimingSummary) -> ScenarioCheck {
        let phases = LoadPhase.phases(summary.intervals)
        for phase in phases {
            let percent = String(format: "%.0f", Double(phase.loadPermille) / 10)
            context.setDetail("load\(percent)Frames", String(phase.frames))
            context.setDetail("load\(percent)DroppedFrames", String(phase.droppedFrames))
            context.setDetail("load\(percent)HitchRatioMsPerS", String(format: "%.3f", phase.hitchRatioMsPerSecond))
            for cause in FrameCause.allCases { context.setDetail(causeKey("load\(percent)Dropped", cause), String(phase.droppedByCause[cause] ?? 0)) }
        }
        let text = phases.map {
            String(format: "%.0f%%: %d frames, %d dropped", Double($0.loadPermille) / 10, $0.frames, $0.droppedFrames)
                + causeText($0.droppedByCause) + String(format: ", %.2f ms/s", $0.hitchRatioMsPerSecond)
        }
        return ScenarioCheck(
            name: "burstPhases", status: .informational,
            detail: text.joined(separator: "; ") + "; frames over budget are the app's own, so the engine's share is the difference from an engine-off run")
    }
}
