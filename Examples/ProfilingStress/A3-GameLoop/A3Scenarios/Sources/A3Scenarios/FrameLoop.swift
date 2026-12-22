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
/// load, measured once before the run. Not a spin to a deadline (`profharness_marker_leaf`): a deadline spin ends on
/// time however long the sampler kept the thread suspended inside it, so the suspension would vanish from the callback's
/// length and the engine's cost from the frame timing. Fixed work takes as much longer as the thread was off the CPU,
/// as a game's update does. The alternative, spinning to a thread-CPU-time deadline, costs a Mach call per check. The
/// calibration takes the fastest of several trials after a warm-up, so a suspension or a cold core during it doesn't
/// set the rate; a core that later runs slower (thermal throttling) makes the load take longer than asked, which
/// `updateP50Ms` shows.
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
    private let work: LoadWork
    private let renderer: SpriteRenderer
    private let recorder: FrameRecorder
    private let isFinished: () -> Bool
    private var link: CADisplayLink?
    private var firstTimestamp: Double = 0

    init(configuration: FrameLoopConfiguration, work: LoadWork, renderer: SpriteRenderer, recorder: FrameRecorder, isFinished: @escaping () -> Bool) {
        self.configuration = configuration
        self.work = work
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
        // The load's share of `expected`, in microseconds (seconds × permille ÷ 1000 × 1,000,000), as calibrated work.
        let budget = target - timestamp
        let loadMicroseconds = budget > 0 ? min(1_000_000, budget * Double(permille) * 1000) : 0
        let iterations = work.iterations(microseconds: loadMicroseconds)
        if iterations > 0 { profharness_marker_work(iterations) }
        let updateEnd = mach_absolute_time()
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
