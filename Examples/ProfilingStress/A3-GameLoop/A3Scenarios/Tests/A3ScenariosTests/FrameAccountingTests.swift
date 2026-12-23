//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarness
import ProfilingHarnessC
import XCTest

@testable import A3Scenarios

/// The spec's frame accounting on synthetic timestamps: no display link, no device.
final class FrameAccountingTests: XCTestCase {
    /// Ticks are nanoseconds and the sample clock is the uptime clock, so the numbers read directly.
    let clock = FrameClock(numer: 1, denom: 1, offsetNs: 0)

    /// `count` callbacks at `hz`, each expecting one period, the callback taking `callbackNs` (no drawable wait).
    func steady(_ count: Int, hz: Double, from start: Double = 100, callbackNs: UInt64 = 1_000_000, load: UInt32 = 600) -> [FrameRecord] {
        (0..<count).map { index in
            let timestamp = start + Double(index) / hz
            let ticks = UInt64(timestamp * 1e9)
            return FrameRecord(
                timestamp: timestamp, targetTimestamp: timestamp + 1 / hz, callbackStartTicks: ticks, updateEndTicks: ticks + callbackNs / 2,
                drawableWaitTicks: 0, callbackEndTicks: ticks + callbackNs, loadPermille: load)
        }
    }

    func test_steady120Hz_dropsNothing() throws {
        let summary = try XCTUnwrap(FrameTimingSummary.measure(steady(121, hz: 120), clock: clock))
        XCTAssertEqual(summary.callbacks, 121)
        XCTAssertEqual(summary.frames, 120)
        XCTAssertEqual(summary.droppedFrames, 0)
        XCTAssertEqual(summary.hitchSeconds, 0)
        XCTAssertEqual(summary.hitchRatioMsPerSecond, 0)
        XCTAssertEqual(summary.durationSeconds, 1, accuracy: 1e-9)
        XCTAssertEqual(summary.achievedHz, 120, accuracy: 1e-6)
        XCTAssertEqual(summary.expectedMedianSeconds, 1 / 120.0, accuracy: 1e-9)
        XCTAssertEqual(summary.actualMedianSeconds, 1 / 120.0, accuracy: 1e-9)
        XCTAssertEqual(summary.hitchRating, "good")
    }

    /// A callback that ran three periods late: one dropped frame, whose hitch is actual minus expected.
    func test_lateFrame_isDropped_withItsHitch() throws {
        var records = steady(121, hz: 120)
        // Callback 60 arrives two periods late; the rest keep their cadence after it.
        let late = 2.0 / 120
        for index in 60..<records.count {
            records[index].timestamp += late
            records[index].targetTimestamp += late
        }
        let summary = try XCTUnwrap(FrameTimingSummary.measure(records, clock: clock))
        XCTAssertEqual(summary.droppedFrames, 1)
        let dropped = try XCTUnwrap(summary.droppedIntervals.first)
        XCTAssertEqual(dropped.actual, 3 / 120.0, accuracy: 1e-9)
        XCTAssertEqual(dropped.expected, 1 / 120.0, accuracy: 1e-9)
        XCTAssertEqual(summary.hitchSeconds, 2 / 120.0, accuracy: 1e-9)
        XCTAssertEqual(summary.durationSeconds, 1 + late, accuracy: 1e-9)
        XCTAssertEqual(summary.hitchRatioMsPerSecond, (2000 / 120.0) / (1 + late), accuracy: 1e-6)
        XCTAssertEqual(summary.hitchRating, "critical")
        XCTAssertEqual(dropped.startNs, UInt64((records[59].timestamp * 1e9).rounded()))
        XCTAssertEqual(dropped.endNs, UInt64((records[60].timestamp * 1e9).rounded()))
    }

    func test_dropped_isStrictlyOverOneAndAHalfExpected() throws {
        let expected = 0.010
        func record(_ timestamp: Double) -> FrameRecord { FrameRecord(timestamp: timestamp, targetTimestamp: timestamp + expected) }
        let atThreshold = try XCTUnwrap(FrameTimingSummary.measure([record(1), record(1.015)], clock: clock))
        XCTAssertEqual(atThreshold.droppedFrames, 0, "exactly 1.5 x expected is not dropped")
        let over = try XCTUnwrap(FrameTimingSummary.measure([record(1), record(1.0151)], clock: clock))
        XCTAssertEqual(over.droppedFrames, 1)
        XCTAssertEqual(over.hitchSeconds, 0.0051, accuracy: 1e-9)
    }

    /// Low Power Mode's cap: a 60 Hz cadence whose `expected` follows it drops nothing; had `expected` stayed at the 120 Hz
    /// period asked for, every frame would count.
    func test_cappedRate_withExpectedFollowingIt_dropsNothing() throws {
        let capped = try XCTUnwrap(FrameTimingSummary.measure(steady(61, hz: 60), clock: clock))
        XCTAssertEqual(capped.droppedFrames, 0)
        XCTAssertEqual(capped.achievedHz, 60, accuracy: 1e-6)
        XCTAssertEqual(capped.expectedMedianSeconds, 1 / 60.0, accuracy: 1e-9)

        var stale = steady(61, hz: 60)
        for index in stale.indices { stale[index].targetTimestamp = stale[index].timestamp + 1 / 120.0 }
        let wrong = try XCTUnwrap(FrameTimingSummary.measure(stale, clock: clock))
        XCTAssertEqual(wrong.droppedFrames, 60)
        XCTAssertEqual(wrong.hitchRatioMsPerSecond, 500, accuracy: 1e-6, "half of every second")
    }

    /// The rate steps from 60 Hz to 120 Hz: the interval that ends on the first 120 Hz callback was promised at 60 Hz by the
    /// callback before it, so it is on time. Judged by the later callback's own target (8.3 ms), it would count as dropped.
    func test_rateStep60To120_dropsNothing() throws {
        let slow = steady(31, hz: 60, from: 0)
        let fast = steady(61, hz: 120, from: 0.5)
        let records = Array(slow.dropLast()) + fast
        XCTAssertEqual(records[30].timestamp, 0.5, accuracy: 1e-12)
        let summary = try XCTUnwrap(FrameTimingSummary.measure(records, clock: clock))
        XCTAssertEqual(summary.frames, 90)
        XCTAssertEqual(summary.droppedFrames, 0)
        XCTAssertEqual(summary.hitchSeconds, 0)
        // And back down: 120 Hz to 60 Hz, the first 60 Hz interval promised by a 60 Hz callback.
        var down = steady(61, hz: 120, from: 0)
        let tail = steady(31, hz: 60, from: 0.5)
        down[60].targetTimestamp = tail[1].timestamp
        let stepDown = try XCTUnwrap(FrameTimingSummary.measure(down + tail.dropFirst(), clock: clock))
        XCTAssertEqual(stepDown.droppedFrames, 0)
    }

    /// An interval over 250 ms (a paused link, a stalled main thread) is left out of the frames and the hitch time, and
    /// counted on its own.
    func test_longInterval_isExcluded_andCounted() throws {
        var records = steady(121, hz: 120)
        for index in 60..<records.count {
            records[index].timestamp += 0.5
            records[index].targetTimestamp += 0.5
        }
        let summary = try XCTUnwrap(FrameTimingSummary.measure(records, clock: clock))
        XCTAssertEqual(summary.excludedLongIntervals, 1)
        XCTAssertEqual(summary.excludedLongSeconds, 0.5 + 1 / 120.0, accuracy: 1e-9)
        XCTAssertEqual(summary.frames, 119)
        XCTAssertEqual(summary.droppedFrames, 0)
        XCTAssertEqual(summary.hitchRatioMsPerSecond, 0)
        XCTAssertEqual(summary.durationSeconds, 1.5, accuracy: 1e-9)
        XCTAssertEqual(summary.measuredSeconds, 1 - 1 / 120.0, accuracy: 1e-9)
        XCTAssertEqual(summary.achievedHz, 120, accuracy: 1e-6)
        let check = FrameLoopChecks.frameTiming(summary, setup: setup(), notKept: 0)
        XCTAssertEqual(check.status, .informational)
        XCTAssertTrue(check.detail.contains("1 intervals over 250 ms"), check.detail)

        // Just under the limit is still a dropped frame.
        var slow = steady(121, hz: 120)
        for index in 60..<slow.count {
            slow[index].timestamp += 0.24
            slow[index].targetTimestamp += 0.24
        }
        let counted = try XCTUnwrap(FrameTimingSummary.measure(slow, clock: clock))
        XCTAssertEqual(counted.excludedLongIntervals, 0)
        XCTAssertEqual(counted.droppedFrames, 1)
    }

    /// Callbacks the recorder had no room for fail the frame check: the measured window ended before the run.
    func test_recorderOverflow_failsTheFrameCheck() throws {
        let summary = try XCTUnwrap(FrameTimingSummary.measure(steady(121, hz: 120), clock: clock))
        let check = FrameLoopChecks.frameTiming(summary, setup: setup(), notKept: 3)
        XCTAssertEqual(check.status, .fail)
        XCTAssertTrue(check.detail.contains("3 callbacks past the recorder's capacity"), check.detail)
    }

    func setup(rateHz: Int = 120, screenHz: Int = 120, lowPower: Bool = false) -> FrameLoopState.Setup {
        FrameLoopState.Setup(
            configuration: FrameLoopConfiguration(rateHz: rateHz), clock: clock, lowPowerAtStart: lowPower, screenMaximumHz: screenHz, onScreen: true)
    }

    /// lowPower: judged only with Low Power Mode on and the rate capped; then the cap must not count as hitches.
    func test_expectedTracksCap_judgesOnlyACappedRate() throws {
        let capped = try XCTUnwrap(FrameTimingSummary.measure(steady(601, hz: 60), clock: clock))
        let pass = FrameLoopChecks.expectedTracksCap(capped, setup: setup(lowPower: true), lowPowerAtEnd: true)
        XCTAssertEqual(pass.status, .pass, pass.detail)
        XCTAssertTrue(pass.detail.contains("rate capped"), pass.detail)

        // Capped, but `expected` stuck at the 120 Hz asked for: every frame counts as dropped.
        var stale = steady(601, hz: 60)
        for index in stale.indices { stale[index].targetTimestamp = stale[index].timestamp + 1 / 120.0 }
        let miscounted = try XCTUnwrap(FrameTimingSummary.measure(stale, clock: clock))
        XCTAssertEqual(miscounted.droppedFrames, 600)
        XCTAssertEqual(FrameLoopChecks.expectedTracksCap(miscounted, setup: setup(lowPower: true), lowPowerAtEnd: true).status, .fail)

        // Capped, with a few frames late beyond the bound: 10% dropped.
        var late = steady(601, hz: 60)
        for index in stride(from: 10, to: late.count, by: 10) {
            for later in index..<late.count {
                late[later].timestamp += 1 / 60.0
                late[later].targetTimestamp += 1 / 60.0
            }
        }
        let tooMany = try XCTUnwrap(FrameTimingSummary.measure(late, clock: clock))
        XCTAssertEqual(tooMany.droppedFrames, 60)
        XCTAssertEqual(FrameLoopChecks.expectedTracksCap(tooMany, setup: setup(lowPower: true), lowPowerAtEnd: true).status, .fail)

        // On, but not capped: 120 Hz throughout.
        let uncapped = try XCTUnwrap(FrameTimingSummary.measure(steady(121, hz: 120), clock: clock))
        XCTAssertEqual(FrameLoopChecks.expectedTracksCap(uncapped, setup: setup(lowPower: true), lowPowerAtEnd: true).status, .notApplicable)
        // A 60 Hz screen asked for 120 Hz is not a cap.
        XCTAssertEqual(FrameLoopChecks.expectedTracksCap(capped, setup: setup(screenHz: 60, lowPower: true), lowPowerAtEnd: true).status, .notApplicable)
        // Off, and changed during the run.
        XCTAssertEqual(FrameLoopChecks.expectedTracksCap(capped, setup: setup(), lowPowerAtEnd: false).status, .notApplicable)
        XCTAssertEqual(FrameLoopChecks.expectedTracksCap(capped, setup: setup(lowPower: true), lowPowerAtEnd: false).status, .informational)
    }

    func test_warmup_isLeftOut_andTooFewCallbacksMeasureNothing() throws {
        let records = steady(240, hz: 120, from: 10)
        let summary = try XCTUnwrap(FrameTimingSummary.measure(records, from: 11, clock: clock))
        XCTAssertEqual(summary.callbacks, 120)
        XCTAssertEqual(summary.windowStartNs, 11_000_000_000)
        XCTAssertNil(FrameTimingSummary.measure(records, from: records.last!.timestamp, clock: clock), "one callback is no frame")
        XCTAssertNil(FrameTimingSummary.measure([], clock: clock))
    }

    func test_callbackPercentiles_andBusyShare() throws {
        // 100 callbacks of 1...100 ms, 10 ms apart, each waiting 0.5 ms for a drawable.
        let records = (0..<100).map { index -> FrameRecord in
            let start = UInt64(index) * 10_000_000
            return FrameRecord(
                timestamp: Double(start) / 1e9, targetTimestamp: Double(start) / 1e9 + 0.01, callbackStartTicks: start,
                drawableWaitTicks: 500_000, callbackEndTicks: start + UInt64(index + 1) * 1_000_000, drew: index != 0)
        }
        let summary = try XCTUnwrap(FrameTimingSummary.measure(records, clock: clock))
        XCTAssertEqual(summary.callbackP50Ns, 50_000_000)
        XCTAssertEqual(summary.callbackP99Ns, 99_000_000)
        XCTAssertEqual(summary.callbackMaxNs, 100_000_000)
        XCTAssertEqual(summary.drawableWaitNs, 50_000_000)
        XCTAssertEqual(summary.busyNs, 5_050_000_000 - 50_000_000)
        XCTAssertEqual(summary.busyShare, 1, "capped at the whole window")
        XCTAssertEqual(summary.callbacksWithoutDrawable, 1)
        XCTAssertEqual(FrameTimingSummary.percentile([], 0.5), 0)
        XCTAssertEqual(FrameTimingSummary.percentile([7], 0.99), 7)
        XCTAssertEqual(FrameTimingSummary.median([3, 1, 2, 4]), 2.5)
    }

    func test_clock_convertsTicksAndAppliesTheOffset() {
        let clock = FrameClock(numer: 125, denom: 3, offsetNs: 500)
        XCTAssertEqual(clock.nanoseconds(ticks: 24), 1000)
        XCTAssertEqual(clock.sampleClock(ticks: 24), 1500)
        XCTAssertEqual(clock.sampleClock(mediaSeconds: 2), 2_000_000_500)
        XCTAssertEqual(FrameClock(numer: 1, denom: 1, offsetNs: -10).sampleClock(mediaSeconds: 0), 0, "never below zero")
        let current = FrameClock.current()
        XCTAssertGreaterThan(current.numer, 0)
        XCTAssertGreaterThanOrEqual(current.offsetNs, 0, "the sample clock counts sleep, the uptime clock doesn't")
    }

    func test_attribution_countsFramesWithASampleInTheirFirstExpected() {
        /// A frame from `start` to `end` µs, expecting 10 µs.
        func interval(_ start: UInt64, _ end: UInt64) -> FrameInterval {
            FrameInterval(
                startNs: start * 1000, endNs: end * 1000, actual: Double(end - start) / 1e6, expected: 10 / 1e6, dropped: end - start > 15, loadPermille: 0)
        }
        let intervals = [interval(0, 10), interval(10, 30), interval(30, 50), interval(50, 60), interval(60, 70)]
        // 10 µs is the second frame's start ([start, start + expected)); 45 µs is in the third frame, but past its first
        // 10 µs, so it doesn't count; 55 µs is in the fourth; 80 µs is after them all.
        let result = FrameAttribution.attribute(intervals, samples: [10_000, 45_000, 55_000, 80_000])
        XCTAssertEqual(result.droppedWithSample, 1)
        XCTAssertEqual(result.droppedWithoutSample, 1)
        XCTAssertEqual(result.onTimeWithSample, 1)
        XCTAssertEqual(result.onTimeWithoutSample, 2)
        XCTAssertEqual(result.droppedSampledShare, 0.5)
        XCTAssertEqual(result.onTimeSampledShare ?? 0, 1 / 3.0, accuracy: 1e-12)
        XCTAssertNil(FrameAttribution().droppedSampledShare)
    }

    /// Samples unrelated to the drops (uniform at random, Poisson at 100 a second) and frames dropped at random (one in 10,
    /// two or three periods long): with equal exposure the two kinds hold a sample equally often. Over the whole frame
    /// the dropped ones would hold one far more often, by their length alone.
    func test_attribution_withUnrelatedSamples_givesBothKindsTheSameShare() {
        var generator = SplitMix64(seed: 7)
        let period = 1 / 120.0
        var intervals: [FrameInterval] = []
        var time = 0.0
        for _ in 0..<40_000 {
            let dropped = generator.unit() < 0.1
            let actual = dropped ? period * Double(2 + Int(generator.unit() * 2)) : period
            intervals.append(
                FrameInterval(
                    startNs: UInt64(time * 1e9), endNs: UInt64((time + actual) * 1e9), actual: actual, expected: period, dropped: dropped,
                    loadPermille: 600))
            time += actual
        }
        var samples: [UInt64] = []
        var at = 0.0
        while at < time {
            at += -log(1 - generator.unit()) / 100
            samples.append(UInt64(at * 1e9))
        }
        let result = FrameAttribution.attribute(intervals, samples: samples)
        let dropped = result.droppedSampledShare ?? 0
        let onTime = result.onTimeSampledShare ?? 0
        let poisson = 1 - exp(-100 * period)  // 56.5%
        XCTAssertEqual(onTime, poisson, accuracy: 0.01)
        XCTAssertEqual(dropped, onTime, accuracy: 0.03, "dropped \(dropped), on time \(onTime)")

        // Over the whole frame instead: the dropped frames' share is far higher, with the engine nowhere involved.
        let whole = intervals.map { interval -> FrameInterval in
            var interval = interval
            interval.expected = interval.actual
            return interval
        }
        let biased = FrameAttribution.attribute(whole, samples: samples)
        XCTAssertGreaterThan((biased.droppedSampledShare ?? 0) - (biased.onTimeSampledShare ?? 0), 0.2)
    }

    func test_longestDroppedFrames_areListedInTimeOrder() {
        let intervals = [3.0, 1.0, 5.0, 2.0, 5.0, 4.0].enumerated().map { index, actual in
            FrameInterval(startNs: UInt64(index), endNs: UInt64(index + 1), actual: actual, expected: 1, dropped: true, loadPermille: 0)
        }
        XCTAssertEqual(FrameLoopChecks.longestInTimeOrder(intervals, 3).map(\.actual), [5, 5, 4])
        XCTAssertEqual(FrameLoopChecks.longestInTimeOrder(intervals, 3).map(\.startNs), [2, 4, 5])
        XCTAssertEqual(FrameLoopChecks.longestInTimeOrder(intervals, 10).count, 6)
    }

    /// One warm-up callback against a synthetic clock: `iterations` take `iterations ÷ rate` µs. Returns the update in µs.
    @discardableResult
    func update(_ controller: LoadController, targetMicroseconds: Double, rate: Double) -> Double {
        let iterations = controller.iterations(microseconds: targetMicroseconds)
        let microseconds = Double(iterations) / rate
        controller.observe(iterations: iterations, updateNanoseconds: UInt64((microseconds * 1000).rounded()))
        return microseconds
    }

    /// The core ramps its clock 1.7 times during the warm-up (what a device showed): the controller converges on the asked
    /// update within 40 callbacks, a single long update (a suspension) barely moves it, and once frozen it doesn't move
    /// when the core then slows, so the work lengthens.
    func test_loadController_followsAClockStepDuringWarmup_thenFreezes() throws {
        let controller = LoadController(launchWork: LoadWork(iterationsPerMicrosecond: 600))
        let target = 5000.0  // 60% of 8.33 ms
        for _ in 0..<30 { XCTAssertEqual(update(controller, targetMicroseconds: target, rate: 600), target, accuracy: 1) }
        XCTAssertEqual(controller.adjustments, 0, "a right rate is left alone")

        var updates: [Double] = []
        for _ in 0..<200 { updates.append(update(controller, targetMicroseconds: target, rate: 1020)) }
        XCTAssertEqual(updates[0], target / 1.7, accuracy: 1, "the first callback after the ramp runs 1.7 times fast")
        let settled = try XCTUnwrap(updates.indices.first { index in updates[index...].allSatisfy { abs($0 / target - 1) < 0.02 } })
        XCTAssertLessThanOrEqual(settled, 40, "converged within 2% after \(settled) callbacks")
        XCTAssertEqual(controller.work.iterationsPerMicrosecond, 1020, accuracy: 1020 * 0.01)
        XCTAssertGreaterThan(controller.adjustments, 0)

        // One update ten times too long, as if the thread had been suspended: the median ignores it.
        let before = controller.work.iterationsPerMicrosecond
        let iterations = controller.iterations(microseconds: target)
        controller.observe(iterations: iterations, updateNanoseconds: UInt64(target * 10 * 1000))
        XCTAssertEqual(controller.work.iterationsPerMicrosecond, before, accuracy: before * 0.002)

        // Frozen: the core slows (thermal throttling), the rate stays, and the work takes longer.
        controller.freeze()
        let frozen = controller.work
        let adjustments = controller.adjustments
        for _ in 0..<50 { XCTAssertEqual(update(controller, targetMicroseconds: target, rate: 700), target * 1020 / 700, accuracy: target * 0.01) }
        XCTAssertEqual(controller.work, frozen)
        XCTAssertEqual(controller.adjustments, adjustments)
        XCTAssertEqual(controller.launchWork.iterationsPerMicrosecond, 600)
    }

    /// burstLoad: each phase has its own controller, so a clock that runs slower in the 30% phase than in the 110% one
    /// (DVFS following how busy the core is) still gives each phase its own share.
    func test_loadControllers_giveEachBurstPhaseItsOwnRate() throws {
        let controllers = LoadControllers(schedule: FrameLoopScenarios.burstSchedule, launchWork: LoadWork(iterationsPerMicrosecond: 600))
        let budget = 8333.0
        for index in 0..<960 {
            let high = index / 240 % 2 == 1
            update(controllers.controller(for: high ? 1100 : 300), targetMicroseconds: budget * (high ? 1.1 : 0.3), rate: high ? 1000 : 800)
        }
        XCTAssertEqual(update(controllers.controller(for: 300), targetMicroseconds: budget * 0.3, rate: 800) / budget, 0.3, accuracy: 0.006)
        XCTAssertEqual(update(controllers.controller(for: 1100), targetMicroseconds: budget * 1.1, rate: 1000) / budget, 1.1, accuracy: 0.015)
        controllers.freeze()
        XCTAssertTrue(controllers.controller(for: 300).isFrozen && controllers.controller(for: 1100).isFrozen)
        let calibration = controllers.calibration(closedLoop: true)
        XCTAssertEqual(calibration.phases.map(\.requestedPermille), [300, 1100])
        XCTAssertEqual(calibration.phases[0].finalIterationsPerMicrosecond, 800, accuracy: 8)
        XCTAssertEqual(calibration.phases[1].finalIterationsPerMicrosecond, 1000, accuracy: 10)
        XCTAssertTrue(calibration.phases.allSatisfy { $0.launchIterationsPerMicrosecond == 600 && $0.adjustments > 0 })
        // A constant load has one controller, which any load maps to.
        let constant = LoadControllers(schedule: .constant(permille: 600), launchWork: LoadWork(iterationsPerMicrosecond: 600))
        XCTAssertTrue(constant.controller(for: 600) === constant.controller(for: 1100))
        XCTAssertEqual(constant.calibration(closedLoop: false).phases.count, 1)
        // A load too small to measure the clock by is ignored.
        let quiet = LoadController(launchWork: LoadWork(iterationsPerMicrosecond: 600))
        for _ in 0..<50 { update(quiet, targetMicroseconds: 100, rate: 1000) }
        XCTAssertEqual(quiet.adjustments, 0)
    }

    /// The achieved load: median update over median `expected`, per load asked for.
    func test_achievedLoad_isTheMedianUpdateOverTheMedianExpected() throws {
        var records = steady(121, hz: 100, from: 0)
        for index in records.indices {
            records[index].loadPermille = index % 2 == 0 ? 300 : 1100
            // 30% callbacks run 3 ms of their 10 ms, 110% ones 8 ms: the second is more than 10% short.
            records[index].updateEndTicks = records[index].callbackStartTicks + (index % 2 == 0 ? 3_000_000 : 8_000_000)
        }
        let loads = AchievedLoad.measure(records, clock: clock)
        XCTAssertEqual(loads.map(\.requestedPermille), [300, 1100])
        XCTAssertEqual(loads[0].achievedPermille, 300, accuracy: 0.5)
        XCTAssertFalse(loads[0].isOff)
        XCTAssertEqual(loads[1].achievedPermille, 800, accuracy: 0.5)
        XCTAssertTrue(loads[1].isOff)
        let summary = try XCTUnwrap(FrameTimingSummary.measure(records, clock: clock))
        let calibration = LoadCalibration(
            phases: [LoadCalibration.Phase(requestedPermille: 300, launchIterationsPerMicrosecond: 600, finalIterationsPerMicrosecond: 600, adjustments: 0)],
            closedLoop: false)
        let check = FrameLoopChecks.frameTiming(summary, setup: setup(), notKept: 0, loads: loads, calibration: calibration)
        XCTAssertEqual(check.status, .informational)
        XCTAssertTrue(check.detail.contains("the load came out at 80.0% of the frame where 110.0% was asked"), check.detail)
        XCTAssertFalse(check.detail.contains("where 30.0% was asked"), check.detail)
        XCTAssertTrue(check.detail.contains("uncalibrated against the running clock"), check.detail)
    }

    func test_loadWork_isCalibratedIterations() {
        let work = LoadWork(iterationsPerMicrosecond: 250)
        XCTAssertEqual(work.iterations(microseconds: 4000), 1_000_000)
        XCTAssertEqual(work.iterations(microseconds: 0), 0)
        XCTAssertEqual(work.iterations(microseconds: -1), 0)
        let measured = LoadWork.calibrate()
        XCTAssertGreaterThan(measured.iterationsPerMicrosecond, 1)
        // A millisecond of calibrated work takes about a millisecond (the fastest of five, so a preemption doesn't decide it).
        let iterations = measured.iterations(microseconds: 1000)
        let durations = (0..<5).map { _ -> UInt64 in
            let start = profharness_now_ns()
            profharness_marker_work(iterations)
            return profharness_now_ns() - start
        }
        let fastest = durations.min() ?? 0
        XCTAssertEqual(Double(fastest) / 1e6, 1, accuracy: 0.3, "\(fastest) ns")
    }

    /// A callback's timing from its record: lateness on the uptime clock (the link's seconds against the ticks through the
    /// timebase), and its time split into update, drawable wait and the rest of the draw.
    func test_callbackTiming_fromARecord_throughTheTimebase() throws {
        // A 24 MHz timebase (125/3 ns a tick), as on a device: the callback starts 600 µs after the vsync.
        let clock = FrameClock(numer: 125, denom: 3, offsetNs: 0)
        let vsync = 100.0
        let start = UInt64(((vsync * 1e9 + 600_000) * 3 / 125).rounded())
        let record = FrameRecord(
            timestamp: vsync, targetTimestamp: vsync + 1 / 120.0, callbackStartTicks: start, updateEndTicks: start + 120_000,  // 5 ms
            drawableWaitTicks: 24_000, callbackEndTicks: start + 120_000 + 48_000)  // 1 ms of wait in 2 ms of draw
        let timing = try XCTUnwrap(CallbackTiming(record, clock: clock))
        XCTAssertEqual(Double(timing.latenessNs), 600_000, accuracy: 100)
        XCTAssertEqual(timing.updateNs, 5_000_000)
        XCTAssertEqual(timing.drawableWaitNs, 1_000_000)
        XCTAssertEqual(timing.drawNs, 1_000_000)
        XCTAssertEqual(timing.durationNs, 7_000_000)
        XCTAssertNil(CallbackTiming(FrameRecord(timestamp: 1, targetTimestamp: 2), clock: clock), "no ticks")
        XCTAssertNil(CallbackTiming(FrameRecord(timestamp: 1, targetTimestamp: 2, callbackStartTicks: 10, updateEndTicks: 5), clock: clock), "out of order")
    }

    /// Each cause, and the boundaries of the rules, at 120 Hz (`E` = 8.33 ms, the abnormal share 2.08 ms).
    func test_frameCause_classifiesEachCauseAndItsBoundaries() {
        let frame = 1 / 120.0
        let e = frame * 1e9
        func timing(late: Double = 0.3e6, update: Double = 5e6, wait: Double = 0.05e6, draw: Double = 0.5e6) -> CallbackTiming {
            CallbackTiming(latenessNs: Int64(late), updateNs: UInt64(update), drawableWaitNs: UInt64(wait), drawNs: UInt64(draw))
        }
        func cause(_ timing: CallbackTiming?) -> FrameCause { FrameCause.classify(expected: frame, previous: timing) }
        // The previous callback finished within the frame: the link delivered the next one late.
        XCTAssertEqual(cause(timing()), .lateLink)
        // Exactly at the frame's end is within it; a nanosecond past is not.
        XCTAssertEqual(cause(timing(late: 0, update: e - 0.55e6, wait: 0.05e6, draw: 0.5e6)), .lateLink)
        XCTAssertEqual(cause(timing(late: 1, update: e - 0.55e6, wait: 0.05e6, draw: 0.5e6)), .slowUpdate)
        // Past the frame by its own update: slowUpdate (burstLoad's 110%).
        XCTAssertEqual(cause(timing(update: 1.1 * e)), .slowUpdate)
        // Past the frame by a drawable wait over a quarter of the frame; at a quarter it is not abnormal.
        XCTAssertEqual(cause(timing(update: 6e6, wait: 2.5e6)), .drawableWait)
        XCTAssertEqual(cause(timing(late: 0, update: 6.4e6, wait: 0.25 * e, draw: 0)), .slowUpdate)
        // Past the frame because it started late: lateLink, even with a normal update.
        XCTAssertEqual(cause(timing(late: 3e6, update: 5.5e6)), .lateLink)
        // Both abnormal: the larger decides.
        XCTAssertEqual(cause(timing(late: 2.5e6, update: 4e6, wait: 3e6)), .drawableWait)
        XCTAssertEqual(cause(timing(late: 3e6, update: 4e6, wait: 2.5e6)), .lateLink)
        // Past the frame by the draw, present and commit: unknown; and with no timing at all.
        XCTAssertEqual(cause(timing(update: 2e6, draw: 7e6)), .unknown)
        XCTAssertEqual(cause(nil), .unknown)
        XCTAssertEqual(FrameCause.classify(expected: 0, previous: timing()), .unknown)
        // Only the excess lateness counts: a callback at the link's usual offset (5 ms on the simulator at 60 Hz) that runs
        // past the frame is slowUpdate, and one 3 ms past it is lateLink.
        func cause(_ timing: CallbackTiming, excess: Double) -> FrameCause {
            var timing = timing
            timing.excessLatenessNs = Int64(excess)
            return FrameCause.classify(expected: frame, previous: timing)
        }
        XCTAssertEqual(cause(timing(late: 5e6, update: 5e6), excess: 0), .lateLink, "finished within the frame")
        XCTAssertEqual(cause(timing(late: 5e6, update: 9e6), excess: 0), .slowUpdate)
        XCTAssertEqual(cause(timing(late: 8e6, update: 5.5e6), excess: 3e6), .lateLink)
    }

    /// A load over the frame (burstLoad's 110% at 60 Hz) as the link delivers it: each callback starts at the link's offset
    /// after its vsync or when the one before it ends, whichever is later, and the link skips a vsync once the lateness
    /// builds up past a frame. The callbacks that end up late are late because of the loop's own overruns, so every drop
    /// is slowUpdate, not lateLink.
    func test_ownOverruns_delayingTheNextCallbacks_areSlowUpdate() throws {
        let period = 1 / 60.0
        let offset = 0.005
        let duration = 1.1 * period
        var records: [FrameRecord] = []
        var vsync = 100.0
        var previousEnd = 0.0
        for _ in 0..<60 {
            let start = max(vsync + offset, previousEnd)
            let end = start + duration
            let startTicks = UInt64((start * 1e9).rounded())
            records.append(
                FrameRecord(
                    timestamp: vsync, targetTimestamp: vsync + period, callbackStartTicks: startTicks, updateEndTicks: startTicks + UInt64(duration * 0.97e9),
                    drawableWaitTicks: 10_000, callbackEndTicks: UInt64((end * 1e9).rounded()), loadPermille: 1100))
            previousEnd = end
            // The next callback is for the latest vsync whose usual time has passed by the time this one ends, and at
            // least the next one.
            vsync = max(vsync + period, vsync + (((end - offset) - vsync) / period).rounded(.down) * period)
        }
        let summary = try XCTUnwrap(FrameTimingSummary.measure(records, clock: clock))
        XCTAssertGreaterThan(summary.droppedFrames, 3)
        XCTAssertEqual(summary.droppedByCause[.slowUpdate], summary.droppedFrames, "\(summary.droppedByCause)")
        XCTAssertEqual(summary.onTimeLateStarts, 0, "the late starts are explained by the callback before")
    }

    /// The accounting classifies each dropped frame from the callback inside it, counts on-time frames that started late
    /// or waited long, and splits the phases and the attribution by cause.
    func test_droppedFrames_areClassifiedAndCounted() throws {
        var records = steady(41, hz: 120)
        let frameNs = 1e9 / 120
        func ticks(_ index: Int) -> UInt64 { records[index].callbackStartTicks }
        func shift(from index: Int, by seconds: Double) {
            for later in index..<records.count {
                records[later].timestamp += seconds
                records[later].targetTimestamp += seconds
                records[later].callbackStartTicks += UInt64(seconds * 1e9)
                records[later].updateEndTicks += UInt64(seconds * 1e9)
                records[later].callbackEndTicks += UInt64(seconds * 1e9)
            }
        }
        // Frame 9-10: callback 9 runs its update 12 ms (slowUpdate); the link then skips a vsync.
        records[9].updateEndTicks = ticks(9) + 12_000_000
        records[9].callbackEndTicks = ticks(9) + 12_500_000
        shift(from: 10, by: 1 / 120.0)
        // Frame 19-20: callback 19 waits 9 ms for a drawable (drawableWait).
        records[19].drawableWaitTicks = 9_000_000
        records[19].callbackEndTicks = records[19].updateEndTicks + 9_200_000
        shift(from: 20, by: 1 / 120.0)
        // Frame 29-30: callback 29 is normal, and the next one comes two vsyncs late (lateLink), starting 1 ms late.
        shift(from: 30, by: 2 / 120.0)
        records[30].callbackStartTicks += 1_000_000
        records[30].updateEndTicks += 1_000_000
        records[30].callbackEndTicks += 1_000_000
        // Frame 34-35 on time, but callback 34 started 3 ms late and waited 2.5 ms for a drawable.
        records[34].callbackStartTicks += 3_000_000
        records[34].updateEndTicks = records[34].callbackStartTicks + 500_000
        records[34].drawableWaitTicks = 2_500_000
        records[34].callbackEndTicks = records[34].updateEndTicks + 2_600_000
        let summary = try XCTUnwrap(FrameTimingSummary.measure(records, clock: clock))
        XCTAssertEqual(summary.droppedFrames, 3)
        XCTAssertEqual(summary.droppedIntervals.map { $0.cause }, [.slowUpdate, .drawableWait, .lateLink])
        XCTAssertEqual(summary.droppedByCause, [.lateLink: 1, .slowUpdate: 1, .drawableWait: 1, .unknown: 0])
        XCTAssertEqual(summary.droppedByCause.values.reduce(0, +), summary.droppedFrames)
        XCTAssertEqual(summary.onTimeLateStarts, 1)
        XCTAssertEqual(summary.onTimeLongDrawableWaits, 1)
        XCTAssertTrue(summary.intervals.allSatisfy { $0.dropped == ($0.cause != nil) })
        let late = summary.droppedIntervals[2]
        XCTAssertEqual(Double(try XCTUnwrap(late.next?.excessLatenessNs)), 1_000_000, accuracy: 10)
        XCTAssertEqual(Double(try XCTUnwrap(late.next?.latenessNs)), 1_000_000, accuracy: 10)
        XCTAssertEqual(Double(try XCTUnwrap(late.previous?.latenessNs)), 0, accuracy: 10)
        XCTAssertEqual(Double(summary.startLatenessP50Ns), 0, accuracy: 10)
        XCTAssertEqual(Double(summary.drawableWaitP99Ns), 9_000_000, accuracy: 10)
        XCTAssertLessThan(Double(summary.startLatenessP99Ns), frameNs)

        // The frame check and the phases carry the split.
        let check = FrameLoopChecks.frameTiming(summary, setup: setup(), notKept: 0)
        XCTAssertTrue(check.detail.contains("dropped by cause (lateLink 1, slowUpdate 1, drawableWait 1, unknown 0)"), check.detail)
        let phases = LoadPhase.phases(summary.intervals)
        XCTAssertEqual(phases.first?.droppedByCause, [.lateLink: 1, .slowUpdate: 1, .drawableWait: 1, .unknown: 0])

        // A sample in the first frame length of the slowUpdate frame only.
        let attribution = FrameAttribution.attribute(summary.intervals, samples: [summary.droppedIntervals[0].startNs + 1_000_000])
        XCTAssertEqual(attribution.droppedWithSampleByCause[.slowUpdate], 1)
        XCTAssertEqual(attribution.droppedWithSampleByCause[.lateLink], 0)
        XCTAssertEqual(attribution.droppedWithoutSampleByCause[.lateLink], 1)
        XCTAssertEqual(attribution.droppedWithoutSampleByCause[.drawableWait], 1)
        XCTAssertEqual(FrameLoopChecks.causeKey("load30Dropped", .slowUpdate), "load30DroppedSlowUpdate")
    }

    /// The not-running share against the time outside the callbacks, per 3 s sub-window too.
    func test_alignment_comparesTheNotRunningShareWithTheIdleTime() throws {
        // 6 s at 100 Hz, each callback running 6 ms of its 10 ms: 40% of the time outside the callbacks.
        let records = steady(601, hz: 100, from: 0, callbackNs: 6_000_000)
        let summary = try XCTUnwrap(FrameTimingSummary.measure(records, clock: clock))
        XCTAssertEqual(summary.busyShare, 0.6, accuracy: 0.002)
        // One sample every 7 ms: running when it lands in a callback, waiting otherwise; plus one unknown and one outside.
        var samples: [SampleTime] = []
        var at: UInt64 = 1_000_000
        while at < 6_000_000_000 {
            let inCallback = at % 10_000_000 < 6_000_000
            samples.append(SampleTime(timestamp: at, threadState: inCallback ? 1 : 3))
            at += 7_000_000
        }
        samples.append(SampleTime(timestamp: 2_000_000_001, threadState: 255))
        samples.append(SampleTime(timestamp: 7_000_000_000, threadState: 3))
        samples.sort { $0.timestamp < $1.timestamp }
        let alignment = FrameAlignment.measure(samples, summary: summary, records: records, clock: clock)
        XCTAssertEqual(alignment.unknownState, 1)
        XCTAssertEqual(alignment.samples, 857)
        XCTAssertEqual(alignment.expectedNotRunningShare, 0.4, accuracy: 0.002)
        let deviation = try XCTUnwrap(alignment.deviation)
        XCTAssertLessThan(abs(deviation), FrameAlignment.tolerance, "a 7 ms cadence against 10 ms frames isn't phase-locked")
        XCTAssertEqual(alignment.windows.map(\.startSeconds), [0, 3])
        XCTAssertEqual(alignment.windows.map(\.samples).reduce(0, +), alignment.samples)
        for window in alignment.windows {
            XCTAssertEqual(window.expectedNotRunningShare, 0.4, accuracy: 0.01)
        }
        XCTAssertLessThan(abs(alignment.largestWindowDeviation ?? 1), FrameAlignment.tolerance)
        // 99 samples at a 40% share: three standard deviations (14.7 points) outruns the 5-point floor.
        XCTAssertEqual(
            FrameAlignment(samples: 99, notRunning: 0, unknownState: 0, expectedNotRunningShare: 0.4, windows: []).allowedDeviation,
            3 * (0.4 * 0.6 / 99).squareRoot(), accuracy: 1e-12)
        // 10,000 samples: the floor holds.
        XCTAssertEqual(
            FrameAlignment(samples: 10_000, notRunning: 0, unknownState: 0, expectedNotRunningShare: 0.4, windows: []).allowedDeviation,
            FrameAlignment.tolerance)

        // Phase-locked: a 10 ms cadence always landing 1 ms into the callback finds the thread running every time.
        let locked = stride(from: UInt64(1_000_000), to: 6_000_000_000, by: 10_000_000).map { SampleTime(timestamp: $0, threadState: 1) }
        let biased = FrameAlignment.measure(locked, summary: summary, records: records, clock: clock)
        XCTAssertEqual(biased.notRunningShare, 0)
        XCTAssertEqual(biased.deviation ?? 0, -0.4, accuracy: 0.002)
    }

    func test_loadPhases_followTheCallbackInsideEachFrame() throws {
        var records = steady(9, hz: 100, from: 0)
        for index in records.indices { records[index].loadPermille = index < 4 ? 300 : 1100 }
        // The frame after the first 110% callback (index 4 to 5) is late.
        for index in 5..<records.count {
            records[index].timestamp += 0.01
            records[index].targetTimestamp += 0.01
        }
        let summary = try XCTUnwrap(FrameTimingSummary.measure(records, clock: clock))
        let phases = LoadPhase.phases(summary.intervals)
        XCTAssertEqual(phases.map(\.loadPermille), [300, 1100])
        XCTAssertEqual(phases.map(\.frames), [4, 4], "intervals 1-4 hold a 30% callback, 5-8 a 110% one")
        XCTAssertEqual(phases.map(\.droppedFrames), [0, 1])
        XCTAssertEqual(phases[1].hitchRatioMsPerSecond, 10 / 0.05, accuracy: 1e-6)
    }

    func test_loadSchedule_andFrameRateRange() {
        XCTAssertEqual(LoadSchedule.constant(permille: 850).permille(atSeconds: 99), 850)
        let burst = FrameLoopScenarios.burstSchedule
        XCTAssertEqual(burst.permille(atSeconds: 0), 300)
        XCTAssertEqual(burst.permille(atSeconds: 1.99), 300)
        XCTAssertEqual(burst.permille(atSeconds: 2), 1100)
        XCTAssertEqual(burst.permille(atSeconds: 4.5), 300)
        XCTAssertTrue(FrameLoopConfiguration(rateHz: 120).frameRateRange == (80, 120, 120), "Apple's ProMotion range")
        XCTAssertTrue(FrameLoopConfiguration(rateHz: 60).frameRateRange == (60, 60, 60))
        XCTAssertTrue(FrameLoopConfiguration(rateHz: 90).frameRateRange == (60, 90, 90))
    }

    func test_options_defaultsAndOverrides() throws {
        let defaults = try FrameLoopScenarios.configuration(.frameLoad, options: [:], durationSeconds: 10)
        XCTAssertEqual(defaults, FrameLoopConfiguration(rateHz: 120, load: .constant(permille: 600), sprites: 256, warmupSeconds: 0))
        let set = try FrameLoopScenarios.configuration(
            .frameLoad, options: ["loadPercent": "85", "rateHz": "60", "sprites": "1000", "warmupSeconds": "10"], durationSeconds: 130)
        XCTAssertEqual(set, FrameLoopConfiguration(rateHz: 60, load: .constant(permille: 850), sprites: 1000, warmupSeconds: 10))
        XCTAssertEqual(try FrameLoopScenarios.configuration(.burstLoad, options: [:], durationSeconds: 10).load, FrameLoopScenarios.burstSchedule)
        let invalid = [
            ("loadPercent", "lots"), ("loadPercent", "250"), ("loadPercent", "0"), ("loadPercent", "-5"), ("rateHz", "0"), ("rateHz", "59.9"),
            ("sprites", "0"), ("warmupSeconds", "10")
        ]
        for (key, value) in invalid {
            XCTAssertThrowsError(try FrameLoopScenarios.configuration(.frameLoad, options: [key: value], durationSeconds: 10), "\(key)=\(value)") { error in
                XCTAssertEqual((error as? FrameLoopOptionError)?.key, key)
            }
        }
    }

    func test_scenarios_takeTheirOptions() {
        let byName = Dictionary(uniqueKeysWithValues: A3Scenarios.all.map { ($0.name, $0) })
        XCTAssertEqual(byName["frameLoad"]?.optionKeys, ["loadPercent", "rateHz", "sprites", "warmupSeconds"])
        XCTAssertEqual(byName["burstLoad"]?.optionKeys, ["rateHz", "sprites", "warmupSeconds"], "burstLoad's loads are fixed")
        XCTAssertEqual(byName["frameLoadFile"]?.requiresFileStorage, true)
        XCTAssertTrue(A3Scenarios.all.allSatisfy { $0.collectsSampleTimes && $0.marker == .dutyCycle && $0.engineUse == .runner })
    }

    func test_recorder_keepsUpToItsCapacity() {
        let recorder = FrameRecorder(capacity: 2)
        for index in 0..<5 { recorder.record(FrameRecord(timestamp: Double(index), targetTimestamp: 0)) }
        XCTAssertEqual(recorder.snapshot().map(\.timestamp), [0, 1])
        XCTAssertEqual(recorder.notKept, 3)
        XCTAssertEqual(FrameRecorder.capacity(seconds: 10, rateHz: 120), 2250)
    }
}

/// A small seeded generator, so the synthetic runs are the same every time.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}
