//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarnessC
import QuartzCore

/// The loads a run spins for: one fraction of the frame budget, or two alternating (burstLoad).
public enum LoadSchedule: Equatable, Sendable {
    case constant(permille: UInt32)
    case alternating(lowPermille: UInt32, highPermille: UInt32, periodSeconds: Double)

    /// The load at `seconds` after the loop's first callback.
    @inline(__always)
    func permille(atSeconds seconds: Double) -> UInt32 {
        switch self {
        case let .constant(permille):
            return permille
        case let .alternating(low, high, period):
            return Int(max(0, seconds) / period) % 2 == 0 ? low : high
        }
    }

    var description: String {
        switch self {
        case let .constant(permille):
            return String(format: "%.0f%%", Double(permille) / 10)
        case let .alternating(low, high, period):
            return String(format: "%.0f%% and %.0f%%, alternating every %.0f s", Double(low) / 10, Double(high) / 10, period)
        }
    }
}

/// What a frame loop run asks for.
public struct FrameLoopConfiguration: Equatable, Sendable {
    public var rateHz: Int
    public var load: LoadSchedule
    public var sprites: Int
    /// Callbacks in the first this many seconds run but are not measured.
    public var warmupSeconds: Double

    public init(rateHz: Int = 120, load: LoadSchedule = .constant(permille: 600), sprites: Int = 256, warmupSeconds: Double = 0) {
        self.rateHz = rateHz
        self.load = load
        self.sprites = sprites
        self.warmupSeconds = warmupSeconds
    }

    /// `preferredFrameRateRange`: at 120 Hz the range Apple's ProMotion guide shows (80-120, preferred 120); at any other
    /// rate above 60 a third below it, and at 60 or less the rate alone.
    public var frameRateRange: (minimum: Float, maximum: Float, preferred: Float) {
        let rate = Float(rateHz)
        return (rateHz > 60 ? max(60, (rate * 2 / 3).rounded()) : rate, rate, rate)
    }
}

/// The load as CPU work: iterations of the marker's arithmetic (`profharness_marker_work`), so many per microsecond of
/// load. Not a spin to a deadline (`profharness_marker_leaf`): a deadline spin ends on time however long the sampler kept
/// the thread suspended inside it, so the suspension would vanish from the callback's length and the engine's cost from
/// the frame timing. Fixed work takes as much longer as the thread was off the CPU, as a game's update does. The
/// alternative, spinning to a thread-CPU-time deadline, costs a Mach call per check.
///
/// ``calibrate()`` measures the rate once, before the first callback, and is only the starting point. On a device that
/// launch-time rate is the core's before it has ramped its clock (DVFS): on an iPhone Pro at 120 Hz the loop then ran the
/// work up to 1.7 times faster, giving 50-80% of the asked load, and a different share in each run as the clock at launch
/// varied. So during the run's warm-up (`warmupSeconds`) the loop corrects the rate from each callback's measured update
/// (``LoadController``), and freezes it when the warm-up ends: from then on the work is fixed, and a core that slows
/// (thermal throttling) lengthens it, as it would a game's. Without a warm-up the launch-time rate stays.
public struct LoadWork: Equatable, Sendable {
    public var iterationsPerMicrosecond: Double

    public init(iterationsPerMicrosecond: Double) {
        self.iterationsPerMicrosecond = max(0.001, iterationsPerMicrosecond)
    }

    @inline(__always)
    public func iterations(microseconds: Double) -> UInt64 {
        microseconds > 0 ? UInt64((microseconds * iterationsPerMicrosecond).rounded()) : 0
    }

    /// Measures the rate on the calling thread: about 30 ms of warm-up, then the fastest of 7 trials of about 1 ms.
    public static func calibrate() -> LoadWork {
        let warmupEnd = profharness_now_ns() + 30_000_000
        var warmupIterations: UInt64 = 0
        let warmupStart = profharness_now_ns()
        while profharness_now_ns() < warmupEnd {
            profharness_marker_work(20_000)
            warmupIterations += 20_000
        }
        let warmupRate = Double(warmupIterations) / max(1, Double(profharness_now_ns() - warmupStart) / 1000)
        let trialIterations = UInt64(max(10_000, warmupRate * 1000))
        var best = warmupRate
        for _ in 0..<7 {
            let start = profharness_now_ns()
            profharness_marker_work(trialIterations)
            let elapsedUs = max(1, Double(profharness_now_ns() - start) / 1000)
            best = max(best, Double(trialIterations) / elapsedUs)
        }
        return LoadWork(iterationsPerMicrosecond: best)
    }
}

/// The closed-loop correction of ``LoadWork``'s rate during the warm-up. Each callback's update gives a measurement of the
/// rate the core is running at now (iterations ÷ the update's microseconds), which doesn't depend on the rate the loop
/// used or on the load. The controller keeps the median of the last ``window`` measurements (so a suspension or a
/// preemption in one update doesn't move it) and moves its rate a share (``gain``) of the way toward it, at most
/// ``maximumStep`` per callback; within ``deadband`` of it, it stays. The update's median then converges on the load's
/// share of `expected`. When the warm-up ends the loop calls ``freeze()``, and the rate no longer moves.
///
/// Used on the main thread only. Its storage is allocated once, at init: ``observe(iterations:updateNanoseconds:)``
/// allocates nothing, takes no lock and logs nothing.
final class LoadController {
    /// Measurements the median is taken over.
    static let window = 15
    /// The share of the way to the median the rate moves per callback.
    static let gain = 0.25
    /// The most the rate moves in one callback, as a share of itself.
    static let maximumStep = 0.05
    /// A median this close to the rate, relative, leaves it alone, so ``adjustments`` counts real corrections.
    static let deadband = 0.005
    /// Updates shorter than this measure the clock too coarsely to use (a load of 0, a tiny budget).
    static let minimumUpdateNanoseconds: UInt64 = 200_000

    private(set) var work: LoadWork
    /// The rate at the start, from ``LoadWork/calibrate()``.
    let launchWork: LoadWork
    private(set) var isFrozen = false
    /// Callbacks whose measurement moved the rate.
    private(set) var adjustments = 0
    private let ring: UnsafeMutablePointer<Double>
    private let scratch: UnsafeMutablePointer<Double>
    private var count = 0
    private var next = 0

    init(launchWork: LoadWork) {
        self.launchWork = launchWork
        work = launchWork
        ring = UnsafeMutablePointer<Double>.allocate(capacity: Self.window)
        ring.initialize(repeating: 0, count: Self.window)
        scratch = UnsafeMutablePointer<Double>.allocate(capacity: Self.window)
        scratch.initialize(repeating: 0, count: Self.window)
    }

    deinit {
        ring.deinitialize(count: Self.window)
        ring.deallocate()
        scratch.deinitialize(count: Self.window)
        scratch.deallocate()
    }

    @inline(__always)
    func iterations(microseconds: Double) -> UInt64 { work.iterations(microseconds: microseconds) }

    /// One update: `iterations` of work took `updateNanoseconds`. Ignored once frozen.
    func observe(iterations: UInt64, updateNanoseconds: UInt64) {
        guard !isFrozen, iterations > 0, updateNanoseconds >= Self.minimumUpdateNanoseconds else { return }
        ring[next] = Double(iterations) / (Double(updateNanoseconds) / 1000)
        next = (next + 1) % Self.window
        count = min(count + 1, Self.window)
        let measured = median()
        let current = work.iterationsPerMicrosecond
        let error = measured / current - 1
        guard abs(error) > Self.deadband else { return }
        let step = min(Self.maximumStep, max(-Self.maximumStep, Self.gain * error))
        work = LoadWork(iterationsPerMicrosecond: current * (1 + step))
        adjustments += 1
    }

    func freeze() { isFrozen = true }

    /// The median of the measurements so far: an insertion sort of at most ``window`` values into the scratch buffer.
    private func median() -> Double {
        for index in 0..<count {
            let value = ring[index]
            var position = index
            while position > 0 && scratch[position - 1] > value {
                scratch[position] = scratch[position - 1]
                position -= 1
            }
            scratch[position] = value
        }
        return count % 2 == 1 ? scratch[count / 2] : (scratch[count / 2 - 1] + scratch[count / 2]) / 2
    }
}

/// One ``LoadController`` per load the schedule asks for: one for a constant load, one for each of burstLoad's two. A
/// core's clock follows how busy it has been (DVFS), so the 30% and 110% phases can run it at different speeds, and each
/// phase converges on its own share rather than one scaled from the other. On the simulator, with the one launch-time rate
/// for both, the 30% phase came out 18% long and the 110% one on target (and 4-15% long with its own rate after a 4 s
/// warm-up, as the light phase's clock kept drifting). Used on the main thread only; picking a controller allocates
/// nothing.
final class LoadControllers {
    private let controllers: [LoadController]
    private let permilles: [UInt32]

    init(schedule: LoadSchedule, launchWork: LoadWork) {
        switch schedule {
        case let .constant(permille):
            permilles = [permille]
        case let .alternating(low, high, _):
            permilles = low == high ? [low] : [low, high]
        }
        controllers = permilles.map { _ in LoadController(launchWork: launchWork) }
    }

    /// The controller for `permille`: its own, or the first one for a load the schedule doesn't name.
    @inline(__always)
    func controller(for permille: UInt32) -> LoadController {
        controllers.count > 1 && permille == permilles[1] ? controllers[1] : controllers[0]
    }

    var isFrozen: Bool { controllers[0].isFrozen }

    func freeze() {
        for controller in controllers { controller.freeze() }
    }

    func calibration(closedLoop: Bool) -> LoadCalibration {
        LoadCalibration(
            phases: zip(permilles, controllers).map { permille, controller in
                LoadCalibration.Phase(
                    requestedPermille: permille, launchIterationsPerMicrosecond: controller.launchWork.iterationsPerMicrosecond,
                    finalIterationsPerMicrosecond: controller.work.iterationsPerMicrosecond, adjustments: controller.adjustments)
            }, closedLoop: closedLoop)
    }
}

/// What the load's calibration ended at, for the report: one phase per load asked for.
public struct LoadCalibration: Equatable, Sendable {
    public struct Phase: Equatable, Sendable {
        public var requestedPermille: UInt32
        public var launchIterationsPerMicrosecond: Double
        public var finalIterationsPerMicrosecond: Double
        /// Warm-up callbacks whose measurement moved the rate.
        public var adjustments: Int
    }

    public var phases: [Phase]
    /// Whether the rate was corrected during a warm-up (false: the launch-time rate, uncalibrated against the running
    /// clock).
    public var closedLoop: Bool
}

/// Preallocated storage for the loop's records: the callback writes one record into it per frame, without allocating,
/// locking or logging. Used on the main thread only; the copy after the run is made there too.
final class FrameRecorder: @unchecked Sendable {
    let capacity: Int
    private let storage: UnsafeMutablePointer<FrameRecord>
    private(set) var count = 0
    /// Callbacks past ``capacity``, measured by nothing.
    private(set) var notKept = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        storage = UnsafeMutablePointer<FrameRecord>.allocate(capacity: self.capacity)
        storage.initialize(repeating: .zero, count: self.capacity)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    /// Room for `seconds` of callbacks at `rateHz`, with a quarter to spare and 5 s for the run's end.
    static func capacity(seconds: Double, rateHz: Int) -> Int {
        Int(((seconds + 5) * Double(max(rateHz, 1)) * 1.25).rounded(.up))
    }

    @inline(__always)
    func record(_ record: FrameRecord) {
        if count < capacity {
            storage[count] = record
            count += 1
        } else {
            notKept += 1
        }
    }

    func snapshot() -> [FrameRecord] {
        Array(UnsafeBufferPointer(start: storage, count: count))
    }
}

/// The game loop: a `CADisplayLink` on the main run loop in `.common` mode, whose callback, on the main thread, does the
/// load's share of the frame budget as CPU work in the marker (the simulated update, ``LoadWork``), draws the sprites
/// with Metal and presents them, then records the frame.
@MainActor
final class FrameLoop {
    let configuration: FrameLoopConfiguration
    private let controllers: LoadControllers
    private let timebase: mach_timebase_info_data_t
    private let renderer: SpriteRenderer
    private let recorder: FrameRecorder
    private let isFinished: () -> Bool
    private var link: CADisplayLink?
    private var firstTimestamp: Double = 0

    init(configuration: FrameLoopConfiguration, work: LoadWork, renderer: SpriteRenderer, recorder: FrameRecorder, isFinished: @escaping () -> Bool) {
        self.configuration = configuration
        controllers = LoadControllers(schedule: configuration.load, launchWork: work)
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        self.timebase = timebase
        self.renderer = renderer
        self.recorder = recorder
        self.isFinished = isFinished
    }

    func start() {
        let link = CADisplayLink(target: DisplayLinkTarget(loop: self), selector: #selector(DisplayLinkTarget.step(_:)))
        let range = configuration.frameRateRange
        link.preferredFrameRateRange = CAFrameRateRange(minimum: range.minimum, maximum: range.maximum, preferred: range.preferred)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Where the load's calibration ended.
    var calibration: LoadCalibration { controllers.calibration(closedLoop: configuration.warmupSeconds > 0) }

    /// Stops the link; it releases its target, and with it this loop.
    func stop() {
        link?.invalidate()
        link = nil
    }

    /// The callback. Everything but the draw is arithmetic, `mach_absolute_time` and one write into the recorder's
    /// preallocated storage. The draw is Metal's own work (a command buffer and an encoder per frame, in an autorelease
    /// pool), which is what a game's main thread does.
    fileprivate func step(_ link: CADisplayLink) {
        guard !isFinished() else {
            stop()
            return
        }
        let start = mach_absolute_time()
        let timestamp = link.timestamp
        let target = link.targetTimestamp
        if firstTimestamp == 0 { firstTimestamp = timestamp }
        let elapsed = timestamp - firstTimestamp
        let permille = configuration.load.permille(atSeconds: elapsed)
        // The warm-up is over: the rate is fixed for the measured window (at once without a warm-up).
        if !controllers.isFrozen && elapsed >= configuration.warmupSeconds { controllers.freeze() }
        let controller = controllers.controller(for: permille)
        // The load's share of `expected`, in microseconds (seconds × permille ÷ 1000 × 1,000,000), as calibrated work.
        let budget = target - timestamp
        let loadMicroseconds = budget > 0 ? min(1_000_000, budget * Double(permille) * 1000) : 0
        let iterations = controller.iterations(microseconds: loadMicroseconds)
        if iterations > 0 { profharness_marker_work(iterations) }
        let updateEnd = mach_absolute_time()
        if !controller.isFrozen {
            let updateTicks = updateEnd &- start
            controller.observe(iterations: iterations, updateNanoseconds: updateTicks &* UInt64(timebase.numer) / UInt64(max(1, timebase.denom)))
        }
        let draw = renderer.draw(seconds: elapsed)
        let end = mach_absolute_time()
        recorder.record(
            FrameRecord(
                timestamp: timestamp, targetTimestamp: target, callbackStartTicks: start, updateEndTicks: updateEnd, drawableWaitTicks: draw.waitTicks,
                callbackEndTicks: end, loadPermille: permille, drew: draw.drew))
    }
}

/// The display link's target. The link retains it, and it retains the loop, until the loop stops the link.
@MainActor
private final class DisplayLinkTarget: NSObject {
    let loop: FrameLoop

    init(loop: FrameLoop) {
        self.loop = loop
    }

    @objc func step(_ link: CADisplayLink) {
        loop.step(link)
    }
}
