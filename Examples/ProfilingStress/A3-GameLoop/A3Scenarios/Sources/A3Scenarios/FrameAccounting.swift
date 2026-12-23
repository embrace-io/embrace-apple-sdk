//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarness

/// One display-link callback as the loop records it: the link's own timestamps (`CACurrentMediaTime` seconds, the
/// `mach_absolute_time` clock) and the callback's ticks (`mach_absolute_time`). Plain values, so the math below runs on
/// synthetic ones too.
public struct FrameRecord: Equatable, Sendable {
    /// `link.timestamp`: when the frame being replaced was shown (the last vsync).
    public var timestamp: Double
    /// `link.targetTimestamp`: when the frame this callback renders is due.
    public var targetTimestamp: Double
    public var callbackStartTicks: UInt64
    /// After the simulated update (the marker spin), before the draw.
    public var updateEndTicks: UInt64
    /// Ticks spent in `CAMetalLayer.nextDrawable()`, waiting for a drawable rather than running.
    public var drawableWaitTicks: UInt64
    public var callbackEndTicks: UInt64
    /// The load this callback spun for, in thousandths of `expected`.
    public var loadPermille: UInt32
    /// False when no drawable came back, so nothing was drawn or presented.
    public var drew: Bool

    public init(
        timestamp: Double, targetTimestamp: Double, callbackStartTicks: UInt64 = 0, updateEndTicks: UInt64 = 0, drawableWaitTicks: UInt64 = 0,
        callbackEndTicks: UInt64 = 0, loadPermille: UInt32 = 0, drew: Bool = true
    ) {
        self.timestamp = timestamp
        self.targetTimestamp = targetTimestamp
        self.callbackStartTicks = callbackStartTicks
        self.updateEndTicks = updateEndTicks
        self.drawableWaitTicks = drawableWaitTicks
        self.callbackEndTicks = callbackEndTicks
        self.loadPermille = loadPermille
        self.drew = drew
    }

    public static let zero = FrameRecord(timestamp: 0, targetTimestamp: 0)
}

/// How the loop's clocks map onto the samples' clock. The link's timestamps and `mach_absolute_time` run on the uptime
/// clock (`CLOCK_UPTIME_RAW`, which stops while the device sleeps); the engine stamps samples with `CLOCK_MONOTONIC_RAW`
/// (`profharness_now_ns()`), which doesn't. The two differ by a constant while the device is awake, read once when the
/// loop starts.
public struct FrameClock: Equatable, Sendable {
    /// `mach_timebase_info`: nanoseconds = ticks × numer ÷ denom.
    public var numer: UInt32
    public var denom: UInt32
    /// The sample clock minus the uptime clock, in nanoseconds.
    public var offsetNs: Int64

    public init(numer: UInt32, denom: UInt32, offsetNs: Int64) {
        self.numer = numer
        self.denom = max(1, denom)
        self.offsetNs = offsetNs
    }

    /// The clocks as they are now.
    public static func current() -> FrameClock {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        // Uptime first: the sample clock never runs behind it, so the offset is never negative.
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let sample = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        return FrameClock(numer: info.numer, denom: info.denom, offsetNs: Int64(bitPattern: sample &- uptime))
    }

    public func nanoseconds(ticks: UInt64) -> UInt64 {
        UInt64(Double(ticks) * Double(numer) / Double(denom))
    }

    /// A link timestamp on the samples' clock.
    public func sampleClock(mediaSeconds: Double) -> UInt64 {
        UInt64(clamping: Int64((mediaSeconds * 1e9).rounded()) &+ offsetNs)
    }

    /// A `mach_absolute_time` reading on the samples' clock.
    public func sampleClock(ticks: UInt64) -> UInt64 {
        UInt64(clamping: Int64(clamping: nanoseconds(ticks: ticks)) &+ offsetNs)
    }
}

/// One callback's own timing, from its record: when it started relative to the vsync it was for, and where its time
/// went. All on the uptime clock: the link's `timestamp` is `CACurrentMediaTime()` seconds, which is
/// `mach_absolute_time()` through the timebase, the same conversion as ``FrameClock/nanoseconds(ticks:)``.
public struct CallbackTiming: Equatable, Sendable {
    /// The callback's start minus `link.timestamp` (the last vsync). The link fires at a steady offset after it (about
    /// 5 ms at 60 Hz on the iOS 27.3 simulator), so what counts as late is the excess over the run's median
    /// (``FrameTimingSummary/startLatenessP50Ns``).
    public var latenessNs: Int64
    /// How late it started past the later of its usual time (`timestamp` plus the run's median lateness) and the end of
    /// the callback before it: the delay neither the link's offset nor the loop's own previous callback explains. A
    /// callback that runs past the frame makes the next ones start late; that is the app's, not the link's. Set by
    /// ``FrameTimingSummary/measure(_:from:clock:)``; ``latenessNs`` until then.
    public var excessLatenessNs: Int64
    /// The simulated update (the load's work): callback start to the draw.
    public var updateNs: UInt64
    /// Waiting in `CAMetalLayer.nextDrawable()`.
    public var drawableWaitNs: UInt64
    /// The rest of the draw: encoding, present and commit, less the wait.
    public var drawNs: UInt64
    /// The whole callback.
    public var durationNs: UInt64

    public init(latenessNs: Int64, updateNs: UInt64, drawableWaitNs: UInt64, drawNs: UInt64, excessLatenessNs: Int64? = nil) {
        self.latenessNs = latenessNs
        self.excessLatenessNs = excessLatenessNs ?? latenessNs
        self.updateNs = updateNs
        self.drawableWaitNs = drawableWaitNs
        self.drawNs = drawNs
        durationNs = updateNs &+ drawableWaitNs &+ drawNs
    }

    /// Nil when the record's ticks are missing or out of order.
    public init?(_ record: FrameRecord, clock: FrameClock) {
        guard record.callbackStartTicks > 0, record.updateEndTicks >= record.callbackStartTicks, record.callbackEndTicks >= record.updateEndTicks else {
            return nil
        }
        let startNs = clock.nanoseconds(ticks: record.callbackStartTicks)
        let update = clock.nanoseconds(ticks: record.updateEndTicks - record.callbackStartTicks)
        let drawTotal = clock.nanoseconds(ticks: record.callbackEndTicks - record.updateEndTicks)
        let wait = min(drawTotal, clock.nanoseconds(ticks: record.drawableWaitTicks))
        self.init(
            latenessNs: Int64(clamping: startNs) &- Int64((record.timestamp * 1e9).rounded()), updateNs: update, drawableWaitNs: wait,
            drawNs: drawTotal - wait)
    }
}

/// Why a frame was dropped, judged from the callback inside it (the previous one, `P`) against the interval's `expected`
/// (`E`, which `P`'s own target set). `P`'s lateness here is ``CallbackTiming/excessLatenessNs``: past both the link's
/// usual offset after the vsync and the end of the callback before it.
///
/// - `P` finished within the frame (its lateness plus its duration at most `E`): the link didn't deliver the next
///   callback at its time though the main thread was free of the loop. **lateLink**: the system delivered it late, or
///   the main thread was busy outside the callback.
/// - `P` ran past the frame, with a drawable wait or a late start of more than ``abnormalShare`` of `E` (whichever is
///   larger): **drawableWait**, or **lateLink** (`P` itself was delivered late).
/// - `P` ran past the frame otherwise, and its update took at least as long as its draw: **slowUpdate**. The load's
///   own work filled the frame (burstLoad's 110%, a slow core, a suspension inside it).
/// - Otherwise (the draw, present and commit took the frame), or with `P`'s timing missing: **unknown**.
public enum FrameCause: String, CaseIterable, Sendable {
    case lateLink, slowUpdate, drawableWait, unknown

    /// A late start or a drawable wait longer than this share of `expected` is out of the ordinary (2.1 ms at 120 Hz).
    public static let abnormalShare = 0.25

    public static func classify(expected: Double, previous: CallbackTiming?) -> FrameCause {
        guard let previous, expected > 0 else { return .unknown }
        let frameNs = expected * 1e9
        let lateness = Double(max(0, previous.excessLatenessNs))
        guard lateness + Double(previous.durationNs) > frameNs else { return .lateLink }
        let wait = Double(previous.drawableWaitNs)
        let threshold = abnormalShare * frameNs
        if wait > threshold || lateness > threshold { return wait >= lateness ? .drawableWait : .lateLink }
        return previous.updateNs >= previous.drawNs ? .slowUpdate : .unknown
    }
}

extension FrameCause {
    /// The dropped frames among `intervals` by cause, with every cause present.
    public static func counts(_ intervals: [FrameInterval]) -> [FrameCause: Int] {
        var counts = Dictionary(uniqueKeysWithValues: allCases.map { ($0, 0) })
        for interval in intervals where interval.dropped { counts[interval.cause ?? .unknown, default: 0] += 1 }
        return counts
    }
}

/// One measured frame: the interval between two callbacks' timestamps, on the samples' clock, and whether it was late.
public struct FrameInterval: Equatable, Sendable {
    public var startNs: UInt64
    public var endNs: UInt64
    /// `actual` and `expected`, in seconds.
    public var actual: Double
    public var expected: Double
    public var dropped: Bool
    /// The load of the callback that ran inside this interval (the one before its end), in thousandths.
    public var loadPermille: UInt32
    /// The callback inside the interval (the one at its start), and the one at its end.
    public var previous: CallbackTiming? = nil
    public var next: CallbackTiming? = nil
    /// Why a dropped frame was dropped (``FrameCause``); nil for a frame on time.
    public var cause: FrameCause? = nil

    /// For a frame on time: the callback inside it started late (``CallbackTiming/excessLatenessNs``), or waited for a
    /// drawable, by more than ``FrameCause/abnormalShare`` of `expected`, without costing the frame.
    public var onTimeLateStart: Bool {
        guard !dropped, let previous, expected > 0 else { return false }
        return Double(previous.excessLatenessNs) > FrameCause.abnormalShare * expected * 1e9
    }
    public var onTimeLongDrawableWait: Bool {
        guard !dropped, let previous, expected > 0 else { return false }
        return Double(previous.drawableWaitNs) > FrameCause.abnormalShare * expected * 1e9
    }

    /// `actual − expected` for a dropped frame, 0 otherwise.
    public var hitch: Double { dropped ? actual - expected : 0 }

    /// The end of the interval's first `expected` (or its whole length, when shorter or `expected` is unknown), on the
    /// samples' clock: the part of every frame, dropped or not, that attribution looks at.
    public var exposureEndNs: UInt64 {
        let seconds = expected > 0 ? min(expected, actual) : actual
        return min(endNs, startNs &+ UInt64(max(0, seconds * 1e9).rounded()))
    }
}

/// The spec's frame accounting (apps/a03-game-loop.md), from the loop's records after the run.
public struct FrameTimingSummary: Equatable, Sendable {
    /// A frame is dropped when `actual` is more than this many times `expected`.
    public static let droppedFactor = 1.5
    /// WWDC20 10077's thresholds for the hitch time ratio, in ms per second.
    public static let goodHitchRatio = 5.0
    public static let criticalHitchRatio = 10.0
    /// An interval longer than this is left out of the dropped frames and the hitch time: the link was paused or the
    /// main thread stalled (the watchdog's stall threshold, 250 ms), and the watchdog judges stalls. Counting one would
    /// make a single pause outweigh everything else in the run.
    public static let longIntervalSeconds = 0.25

    /// Callbacks in the measured window (after the warm-up).
    public var callbacks: Int
    /// The measured intervals between them: one fewer than ``callbacks``, less the long ones.
    public var intervals: [FrameInterval]
    /// Intervals longer than ``longIntervalSeconds``, left out of ``intervals``, and their total length.
    public var excludedLongIntervals: Int
    public var excludedLongSeconds: Double
    public var droppedFrames: Int
    /// Total `actual − expected` of the dropped frames, in seconds.
    public var hitchSeconds: Double
    /// From the window's first callback's timestamp to its last's.
    public var durationSeconds: Double
    /// Total hitch time ÷ the measured time (the duration less the long intervals), in ms per second (Apple's definition).
    public var hitchRatioMsPerSecond: Double
    /// Intervals ÷ the measured time.
    public var achievedHz: Double
    public var expectedMedianSeconds: Double
    public var actualMedianSeconds: Double
    /// Callback time (end minus start), nearest-rank percentiles.
    public var callbackP50Ns: UInt64
    public var callbackP99Ns: UInt64
    public var callbackMaxNs: UInt64
    /// The simulated update's time (the load's work, callback start to the draw), median.
    public var updateP50Ns: UInt64
    /// The callbacks' start lateness (``CallbackTiming/latenessNs``), median and p99, and the drawable wait's p99.
    public var startLatenessP50Ns: Int64
    public var startLatenessP99Ns: Int64
    public var drawableWaitP99Ns: UInt64
    /// Callback time less the wait for a drawable: the main thread's own time in the callbacks.
    public var busyNs: UInt64
    public var drawableWaitNs: UInt64
    public var callbacksWithoutDrawable: Int
    /// The window on the samples' clock.
    public var windowStartNs: UInt64
    public var windowEndNs: UInt64

    public var frames: Int { intervals.count }
    /// The time the frames cover: the duration less the long intervals.
    public var measuredSeconds: Double { max(0, durationSeconds - excludedLongSeconds) }
    /// The share of the window the main thread spent in the callbacks, running (``busyNs`` ÷ duration).
    public var busyShare: Double { durationSeconds > 0 ? min(1, Double(busyNs) / (durationSeconds * 1e9)) : 0 }
    public var droppedIntervals: [FrameInterval] { intervals.filter(\.dropped) }
    /// The dropped frames by cause, every cause present (0 when none).
    public var droppedByCause: [FrameCause: Int] { FrameCause.counts(intervals) }
    public var onTimeLateStarts: Int { intervals.filter(\.onTimeLateStart).count }
    public var onTimeLongDrawableWaits: Int { intervals.filter(\.onTimeLongDrawableWait).count }

    /// The hitch ratio in WWDC20's words.
    public var hitchRating: String {
        hitchRatioMsPerSecond <= Self.goodHitchRatio ? "good" : hitchRatioMsPerSecond <= Self.criticalHitchRatio ? "warning" : "critical"
    }

    /// Measures the records from `measuringFrom` (a link timestamp: the end of the warm-up) on. Nil with fewer than two
    /// callbacks in that window, which leaves no frame to measure.
    ///
    /// For each pair of consecutive callbacks: `actual` is the later one's timestamp minus the earlier one's, and
    /// `expected` the earlier one's `targetTimestamp − timestamp`, the length the link promised for that very interval
    /// (the later callback's own target describes the interval after it, which a rate change makes different). The frame
    /// is dropped when `actual > 1.5 × expected`, and its hitch time is `actual − expected`. An interval longer than
    /// ``longIntervalSeconds`` is left out and counted in ``excludedLongIntervals``.
    public static func measure(_ records: [FrameRecord], from measuringFrom: Double = -.infinity, clock: FrameClock) -> FrameTimingSummary? {
        let window = records.filter { $0.timestamp >= measuringFrom }
        guard window.count >= 2, let first = window.first, let last = window.last else { return nil }
        // Each callback's timing, its lateness taken past the link's usual offset (the run's median) and past the end of
        // the callback before it.
        var timings = window.map { CallbackTiming($0, clock: clock) }
        let baseline = percentile(timings.compactMap { $0?.latenessNs }.sorted(), 0.5)
        for index in timings.indices {
            guard var timing = timings[index] else { continue }
            let vsyncNs = Int64((window[index].timestamp * 1e9).rounded())
            var readyNs = vsyncNs &+ baseline
            if index > 0, timings[index - 1] != nil {
                readyNs = max(readyNs, Int64(clamping: clock.nanoseconds(ticks: window[index - 1].callbackEndTicks)))
            }
            timing.excessLatenessNs = (vsyncNs &+ timing.latenessNs) &- readyNs
            timings[index] = timing
        }
        var intervals: [FrameInterval] = []
        intervals.reserveCapacity(window.count - 1)
        var excluded = 0
        var excludedSeconds = 0.0
        for index in 1..<window.count {
            let previous = window[index - 1]
            let current = window[index]
            let actual = current.timestamp - previous.timestamp
            let expected = previous.targetTimestamp - previous.timestamp
            if actual > longIntervalSeconds {
                excluded += 1
                excludedSeconds += actual
                continue
            }
            let dropped = expected > 0 && actual > droppedFactor * expected
            let timing = timings[index - 1]
            intervals.append(
                FrameInterval(
                    startNs: clock.sampleClock(mediaSeconds: previous.timestamp), endNs: clock.sampleClock(mediaSeconds: current.timestamp),
                    actual: actual, expected: expected, dropped: dropped, loadPermille: previous.loadPermille, previous: timing,
                    next: timings[index],
                    cause: dropped ? FrameCause.classify(expected: expected, previous: timing) : nil))
        }
        let duration = last.timestamp - first.timestamp
        let measured = max(0, duration - excludedSeconds)
        let dropped = intervals.filter(\.dropped)
        let hitch = dropped.reduce(0) { $0 + $1.hitch }
        let durations = window.map { clock.nanoseconds(ticks: $0.callbackEndTicks &- $0.callbackStartTicks) }
        let waits = window.map { clock.nanoseconds(ticks: $0.drawableWaitTicks) }
        let busy = zip(durations, waits).reduce(UInt64(0)) { $0 &+ ($1.0 > $1.1 ? $1.0 - $1.1 : 0) }
        let callbackNs = durations.sorted()
        let lateness = timings.compactMap { $0?.latenessNs }.sorted()
        let updateNs = window.map { clock.nanoseconds(ticks: $0.updateEndTicks > $0.callbackStartTicks ? $0.updateEndTicks - $0.callbackStartTicks : 0) }.sorted()
        return FrameTimingSummary(
            callbacks: window.count,
            intervals: intervals,
            excludedLongIntervals: excluded,
            excludedLongSeconds: excludedSeconds,
            droppedFrames: dropped.count,
            hitchSeconds: hitch,
            durationSeconds: duration,
            hitchRatioMsPerSecond: measured > 0 ? hitch * 1000 / measured : 0,
            achievedHz: measured > 0 ? Double(intervals.count) / measured : 0,
            expectedMedianSeconds: median(intervals.map(\.expected)),
            actualMedianSeconds: median(intervals.map(\.actual)),
            callbackP50Ns: percentile(callbackNs, 0.5),
            callbackP99Ns: percentile(callbackNs, 0.99),
            callbackMaxNs: callbackNs.last ?? 0,
            updateP50Ns: percentile(updateNs, 0.5),
            startLatenessP50Ns: percentile(lateness, 0.5),
            startLatenessP99Ns: percentile(lateness, 0.99),
            drawableWaitP99Ns: percentile(waits.sorted(), 0.99),
            busyNs: busy,
            drawableWaitNs: waits.reduce(0, &+),
            callbacksWithoutDrawable: window.filter { !$0.drew }.count,
            windowStartNs: clock.sampleClock(mediaSeconds: first.timestamp),
            windowEndNs: clock.sampleClock(mediaSeconds: last.timestamp))
    }

    /// The nearest-rank percentile of ascending `sorted`; 0 when empty.
    public static func percentile<Value: BinaryInteger>(_ sorted: [Value], _ fraction: Double) -> Value {
        guard !sorted.isEmpty else { return 0 }
        let rank = max(1, Int((fraction * Double(sorted.count) - 1e-9).rounded(.up)))
        return sorted[min(sorted.count, rank) - 1]
    }

    public static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }
}

/// The load the callbacks achieved: the median update (callback start to the draw) over the median `expected` of the
/// callbacks asked for each load, against that load. It shows whether the load's work came out at the share asked for
/// (``LoadWork``).
public struct AchievedLoad: Equatable, Sendable {
    /// More than this far off the asked load, relative, is worth a line in the frame check.
    public static let tolerance = 0.1

    public var requestedPermille: UInt32
    public var achievedPermille: Double
    public var callbacks: Int

    /// Achieved over asked, minus 1.
    public var relativeError: Double { requestedPermille > 0 ? achievedPermille / Double(requestedPermille) - 1 : 0 }
    public var isOff: Bool { abs(relativeError) > Self.tolerance }

    /// One entry per load asked for in `window` (the measured window's callbacks), by load.
    public static func measure(_ window: [FrameRecord], clock: FrameClock) -> [AchievedLoad] {
        var byLoad: [UInt32: (updates: [Double], budgets: [Double])] = [:]
        for record in window where record.targetTimestamp > record.timestamp {
            let update = record.updateEndTicks > record.callbackStartTicks ? clock.nanoseconds(ticks: record.updateEndTicks - record.callbackStartTicks) : 0
            byLoad[record.loadPermille, default: ([], [])].updates.append(Double(update))
            byLoad[record.loadPermille, default: ([], [])].budgets.append((record.targetTimestamp - record.timestamp) * 1e9)
        }
        return byLoad.keys.sorted().compactMap { load in
            guard let values = byLoad[load], !values.budgets.isEmpty else { return nil }
            let budget = FrameTimingSummary.median(values.budgets)
            guard budget > 0 else { return nil }
            return AchievedLoad(
                requestedPermille: load, achievedPermille: FrameTimingSummary.median(values.updates) / budget * 1000, callbacks: values.budgets.count)
        }
    }
}

/// The frames grouped by the load of the callback inside them (burstLoad's two phases).
public struct LoadPhase: Equatable, Sendable {
    public var loadPermille: UInt32
    public var frames: Int
    public var droppedFrames: Int
    public var hitchSeconds: Double
    /// The phase's frames' total `actual`.
    public var seconds: Double
    /// The phase's dropped frames by cause.
    public var droppedByCause: [FrameCause: Int] = [:]

    public var hitchRatioMsPerSecond: Double { seconds > 0 ? hitchSeconds * 1000 / seconds : 0 }

    public static func phases(_ intervals: [FrameInterval]) -> [LoadPhase] {
        var byLoad: [UInt32: LoadPhase] = [:]
        for interval in intervals {
            var phase =
                byLoad[interval.loadPermille]
                ?? LoadPhase(
                    loadPermille: interval.loadPermille, frames: 0, droppedFrames: 0, hitchSeconds: 0, seconds: 0,
                    droppedByCause: Dictionary(uniqueKeysWithValues: FrameCause.allCases.map { ($0, 0) }))
            phase.frames += 1
            if interval.dropped {
                phase.droppedFrames += 1
                phase.droppedByCause[interval.cause ?? .unknown, default: 0] += 1
            }
            phase.hitchSeconds += interval.hitch
            phase.seconds += interval.actual
            byLoad[interval.loadPermille] = phase
        }
        return byLoad.values.sorted { $0.loadPermille < $1.loadPermille }
    }
}

/// For each frame, whether a sample (its suspension) fell inside it: the spec's attribution, done here because the report
/// keeps no sample timestamps for `summarize` to match later. If dropped frames hold a sample no more often than frames
/// that weren't dropped, the engine is not what drops them.
///
/// Only a sample in the frame's first `expected` counts (``FrameInterval/exposureEndNs``). A dropped frame is at least
/// 1.5 times as long as an on-time one, so counting its whole length would find a sample in it more often by chance
/// alone (at 10 ms and 120 Hz an on-time frame holds one about 83% of the time and a dropped one always does), and the
/// comparison would blame the engine whatever it did. With equal exposure, samples unrelated to the drops give both kinds
/// the same share; a sample that delays a frame lands in its first `expected`, where the delay starts.
public struct FrameAttribution: Equatable, Sendable {
    public var droppedWithSample = 0
    public var droppedWithoutSample = 0
    public var onTimeWithSample = 0
    public var onTimeWithoutSample = 0
    /// The dropped frames with and without a sample, by cause, every cause present.
    public var droppedWithSampleByCause = Dictionary(uniqueKeysWithValues: FrameCause.allCases.map { ($0, 0) })
    public var droppedWithoutSampleByCause = Dictionary(uniqueKeysWithValues: FrameCause.allCases.map { ($0, 0) })

    public init() {}

    public var dropped: Int { droppedWithSample + droppedWithoutSample }
    public var onTime: Int { onTimeWithSample + onTimeWithoutSample }
    /// The share of dropped frames with a sample inside, and of the rest; nil without frames of that kind.
    public var droppedSampledShare: Double? { dropped > 0 ? Double(droppedWithSample) / Double(dropped) : nil }
    public var onTimeSampledShare: Double? { onTime > 0 ? Double(onTimeWithSample) / Double(onTime) : nil }

    /// `samples` ascending on the samples' clock; a sample counts for the frame whose `[start, start + expected)` holds it.
    public static func attribute(_ intervals: [FrameInterval], samples: [UInt64]) -> FrameAttribution {
        var result = FrameAttribution()
        var next = 0
        for interval in intervals {
            while next < samples.count && samples[next] < interval.startNs { next += 1 }
            let sampled = next < samples.count && samples[next] < interval.exposureEndNs
            let cause = interval.cause ?? .unknown
            switch (interval.dropped, sampled) {
            case (true, true):
                result.droppedWithSample += 1
                result.droppedWithSampleByCause[cause, default: 0] += 1
            case (true, false):
                result.droppedWithoutSample += 1
                result.droppedWithoutSampleByCause[cause, default: 0] += 1
            case (false, true): result.onTimeWithSample += 1
            case (false, false): result.onTimeWithoutSample += 1
            }
        }
        return result
    }
}

/// sampleAlignment: whether samples land on the main thread's busy and idle parts of the frame in proportion. The share of
/// samples that found the main thread not running (its run state, read just before the suspension) should match the share
/// of time it was not running. The flags' `TH_FLAGS_IDLE` is no use for this: an idle main thread shows it on none of its
/// samples, and the `waiting` state on nearly all.
public struct FrameAlignment: Equatable, Sendable {
    /// How far the not-running share may be from the expected share, in share points, at the least: the spec's 5 points,
    /// which suits its 120 s runs (about 1,200 samples at 100 ms). See ``allowedDeviation``.
    public static let tolerance = 0.05
    /// Fewer judged samples than this are too few to judge.
    public static let minimumSamples = 30

    public struct Window: Equatable, Sendable {
        /// Seconds from the measured window's start.
        public var startSeconds: Double
        public var samples: Int
        public var notRunning: Int
        /// 1 − the share of this window the callbacks ran.
        public var expectedNotRunningShare: Double

        public var notRunningShare: Double? { samples > 0 ? Double(notRunning) / Double(samples) : nil }
    }

    /// Samples in the measured window with a known run state, and those not `running`.
    public var samples: Int
    public var notRunning: Int
    /// Samples in the window whose state the engine could not read; left out of the share.
    public var unknownState: Int
    /// 1 − the share of the window the callbacks ran (``FrameTimingSummary/busyShare``).
    public var expectedNotRunningShare: Double
    public var windows: [Window]

    public var notRunningShare: Double? { samples > 0 ? Double(notRunning) / Double(samples) : nil }
    /// How far the share may be from the expected one: ``tolerance``, or three standard deviations of a binomial share of
    /// this many samples when that is wider. A 30 s run at 100 ms has 99 samples, whose share at 40% has a standard
    /// deviation of 4.9 points, so a fixed 5 points would fail an unbiased sampler about one run in three; a phase lock (0%
    /// against 40% at 100 ms on the simulator) is still far outside.
    public var allowedDeviation: Double {
        guard samples > 0 else { return Self.tolerance }
        let p = min(max(expectedNotRunningShare, 0), 1)
        return max(Self.tolerance, 3 * (p * (1 - p) / Double(samples)).squareRoot())
    }
    /// The not-running share minus the expected one.
    public var deviation: Double? { notRunningShare.map { $0 - expectedNotRunningShare } }
    /// The largest deviation of a sub-window with at least ``minimumSamples`` samples.
    public var largestWindowDeviation: Double? {
        windows.filter { $0.samples >= Self.minimumSamples }.compactMap { window in window.notRunningShare.map { $0 - window.expectedNotRunningShare } }
            .max { abs($0) < abs($1) }
    }

    /// `records` are the measured window's callbacks, for each sub-window's busy time.
    public static func measure(
        _ samples: [SampleTime], summary: FrameTimingSummary, records: [FrameRecord], clock: FrameClock, windowSeconds: Double = 3
    ) -> FrameAlignment {
        let start = summary.windowStartNs
        let end = summary.windowEndNs
        let windowNs = UInt64(max(0.001, windowSeconds) * 1e9)
        let windowCount = end > start ? Int((end - start - 1) / windowNs) + 1 : 0
        var windowSamples = [Int](repeating: 0, count: windowCount)
        var windowNotRunning = [Int](repeating: 0, count: windowCount)
        var windowBusy = [UInt64](repeating: 0, count: windowCount)
        var judged = 0
        var notRunning = 0
        var unknown = 0
        for sample in samples where sample.timestamp >= start && sample.timestamp < end {
            guard sample.isStateKnown else {
                unknown += 1
                continue
            }
            let index = Int((sample.timestamp - start) / windowNs)
            judged += 1
            windowSamples[index] += 1
            if !sample.isRunning {
                notRunning += 1
                windowNotRunning[index] += 1
            }
        }
        for record in records {
            let callbackStart = clock.sampleClock(ticks: record.callbackStartTicks)
            guard callbackStart >= start, callbackStart < end else { continue }
            let total = clock.nanoseconds(ticks: record.callbackEndTicks &- record.callbackStartTicks)
            let wait = clock.nanoseconds(ticks: record.drawableWaitTicks)
            windowBusy[Int((callbackStart - start) / windowNs)] &+= total > wait ? total - wait : 0
        }
        let windows = (0..<windowCount).map { index -> Window in
            let windowStart = start + UInt64(index) * windowNs
            let length = min(windowNs, end - windowStart)
            return Window(
                startSeconds: Double(UInt64(index) * windowNs) / 1e9, samples: windowSamples[index], notRunning: windowNotRunning[index],
                expectedNotRunningShare: length > 0 ? max(0, 1 - Double(windowBusy[index]) / Double(length)) : 0)
        }
        return FrameAlignment(
            samples: judged, notRunning: notRunning, unknownState: unknown, expectedNotRunningShare: 1 - summary.busyShare, windows: windows)
    }
}
