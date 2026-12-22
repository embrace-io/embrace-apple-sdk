//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

/// Configuration for the profiling engine.
///
/// A value of this type is always valid: the initializer checks every rule the sampler enforces and
/// throws ``ValidationError`` for the first one a value breaks. ``default`` suits most uses. Pass a
/// custom configuration to ``ProfilingEngine/start(configuration:storage:paused:)`` to override it.
public struct ProfilingConfiguration: Hashable, Sendable {
    /// How the sampler's worker thread is scheduled while it samples (`DECISIONS.md` SA-17). The worker holds the
    /// main thread suspended while it walks its stack, so a worker preempted inside that window stalls the main
    /// thread with it; the policy decides what can preempt it.
    public enum WorkerPolicy: Hashable, Sendable, CaseIterable {
        /// A realtime time-constraint policy: the sampling interval as its period, 0.5 ms of CPU per period, to be
        /// done within 1 ms of each wake-up. Nothing at a QoS class preempts it. If the kernel refuses it, the
        /// worker runs at ``interactive`` instead, and ``ProfilingEngine/Statistics/workerPolicyApplied`` says so.
        /// While the kernel has it demoted (most likely while the app is backgrounded) it runs timeshare with no
        /// QoS floor, like the app's other throttled threads. The engine's default.
        case realtime
        /// `QOS_CLASS_USER_INTERACTIVE`, the main thread's own class: the app's other user-interactive threads can
        /// preempt it. The kill switch for ``realtime``.
        case interactive
    }

    /// Why ``ProfilingConfiguration/init(samplingIntervalMs:minSamplingIntervalMs:maxFramesPerSample:bufferCapacityBytes:workerPolicy:)``
    /// rejected its arguments. Each case names the field, the value it was given, and the values it accepts.
    public enum ValidationError: Error, Hashable, Sendable, CustomStringConvertible {
        /// `samplingIntervalMs` is below `minimum` (10 ms).
        case samplingIntervalTooShort(samplingIntervalMs: UInt32, minimum: UInt32)
        /// `minSamplingIntervalMs` is outside `validRange`: above 0 and below half the sampling interval
        /// (integer division).
        case minSamplingIntervalOutOfRange(minSamplingIntervalMs: UInt32, validRange: Range<UInt32>)
        /// `maxFramesPerSample` is outside `validRange` (1 to 1024).
        case maxFramesOutOfRange(maxFramesPerSample: UInt32, validRange: ClosedRange<UInt32>)
        /// `bufferCapacityBytes` is outside `validRange` (above 128 KiB, up to 10 MiB).
        case bufferCapacityOutOfRange(bufferCapacityBytes: UInt32, validRange: ClosedRange<UInt32>)

        public var description: String {
            switch self {
            case let .samplingIntervalTooShort(value, minimum):
                return "samplingIntervalMs \(value) is below the minimum of \(minimum)"
            case let .minSamplingIntervalOutOfRange(value, range):
                return "minSamplingIntervalMs \(value) is outside \(range.lowerBound)..<\(range.upperBound)"
            case let .maxFramesOutOfRange(value, range):
                return "maxFramesPerSample \(value) is outside \(range.lowerBound)...\(range.upperBound)"
            case let .bufferCapacityOutOfRange(value, range):
                return "bufferCapacityBytes \(value) is outside \(range.lowerBound)...\(range.upperBound)"
            }
        }
    }

    /// Shortest sampling interval, in milliseconds (the C sampler's `EMB_SAMPLER_MIN_INTERVAL_MS`).
    static let minimumSamplingIntervalMs: UInt32 = 10
    /// Valid `maxFramesPerSample` values (1 to the C layer's `EMB_MAX_STACK_FRAMES`).
    static let maxFramesRange: ClosedRange<UInt32> = 1...1024
    /// Valid `bufferCapacityBytes` values: above 128 KiB, so the ring is not churned, and up to 10 MiB.
    static let bufferCapacityRange: ClosedRange<UInt32> = 131_073...10_485_760
    /// The fallback-walker threshold the engine would use; see ``minFramesPerSample``.
    static let defaultMinFramesPerSample: UInt32 = 3

    /// The configuration every parameter's default gives: 100 ms (10 Hz), a 10 ms drift floor,
    /// 500 frames per sample, a 1 MiB buffer and the engine's default worker policy (realtime).
    public static let `default` = ProfilingConfiguration(
        validatedSamplingIntervalMs: 100,
        minSamplingIntervalMs: 10,
        maxFramesPerSample: 500,
        bufferCapacityBytes: 1024 * 1024,
        workerPolicy: nil
    )

    /// Sampling interval in milliseconds. At least 10. Recommend: 100.
    public let samplingIntervalMs: UInt32

    /// Minimum sampling interval when recovering from drift (ms).
    /// Prevents back-to-back sampling from starving the main thread.
    /// Above 0 and below half of ``samplingIntervalMs`` (integer division).
    public let minSamplingIntervalMs: UInt32

    /// Maximum number of frames to capture per sample, 1 to 1024. A deeper stack is cut at this depth
    /// and the sample's flags contain ``ProfilingSample/Flags/truncated``. Recommend: 500.
    public let maxFramesPerSample: UInt32

    /// Ring buffer capacity in bytes (rounded up to a page boundary). Above 128 KiB (131,072 itself is
    /// rejected) and at most 10 MiB. In file-backed mode also the size of the session file's data region;
    /// the file adds a two-page footer. Recommend: 1-5 MB.
    public let bufferCapacityBytes: UInt32

    /// How the worker thread is scheduled, or nil for the engine's default, ``WorkerPolicy/realtime``. Meant to be
    /// set from remote config, so realtime can be turned off in the field. Applied when a session starts; a
    /// running session keeps its own, and starting with a different policy while one runs is a config mismatch.
    /// The engine treats nil and ``WorkerPolicy/realtime`` as the same running session (a start reports
    /// `.alreadyActive`), though the two values are not equal here and the statistics report which was asked for.
    public let workerPolicy: WorkerPolicy?

    /// Minimum frame count before the C sampler would invoke a fallback stack walker: 3, or
    /// ``maxFramesPerSample`` when that is smaller, so the sampler's `min_frames <= max_frames` rule
    /// always holds. A walk of fewer than 3 frames is at most the PC plus one unreliable frame.
    ///
    /// Internal and fixed: ``ProfilingEngine`` configures no fallback walker yet (it passes `nil` to the C
    /// sampler), so the value has no effect. It becomes a parameter when a walker is wired in; see
    /// `DECISIONS.md`.
    var minFramesPerSample: UInt32 {
        min(Self.defaultMinFramesPerSample, maxFramesPerSample)
    }

    /// Creates a configuration, checking each value against the rules the sampler enforces.
    ///
    /// - Parameters:
    ///   - samplingIntervalMs: target gap between samples, at least 10 ms.
    ///   - minSamplingIntervalMs: floor for the sleep when the worker is catching up after a slow tick.
    ///     `nil` (the default) means `max(1, samplingIntervalMs / 10)`, which is valid for every valid
    ///     interval, so changing only the interval never makes the configuration invalid.
    ///   - maxFramesPerSample: 1 to 1024.
    ///   - bufferCapacityBytes: above 131,072 and at most 10,485,760.
    ///   - workerPolicy: how the worker thread is scheduled; nil (the default) leaves it to the engine, which
    ///     runs ``WorkerPolicy/realtime``. Every value is valid.
    /// - Throws: ``ValidationError`` for the first rule the values break, checked in parameter order.
    public init(
        samplingIntervalMs: UInt32 = 100,
        minSamplingIntervalMs: UInt32? = nil,
        maxFramesPerSample: UInt32 = 500,
        bufferCapacityBytes: UInt32 = 1024 * 1024,
        workerPolicy: WorkerPolicy? = nil
    ) throws {
        let minInterval = minSamplingIntervalMs ?? max(1, samplingIntervalMs / 10)
        // The first three rules are emb_sampler_config_validate's, in its order: the C sampler refuses a
        // config that breaks them (EMB_SAMPLER_CONFIG_*). Its last rule, min_frames <= max_frames, holds by
        // construction (see minFramesPerSample). The buffer bounds are this layer's own.
        guard samplingIntervalMs >= Self.minimumSamplingIntervalMs else {
            throw ValidationError.samplingIntervalTooShort(samplingIntervalMs: samplingIntervalMs, minimum: Self.minimumSamplingIntervalMs)
        }
        let minIntervalRange: Range<UInt32> = 1..<(samplingIntervalMs / 2)
        guard minIntervalRange.contains(minInterval) else {
            throw ValidationError.minSamplingIntervalOutOfRange(minSamplingIntervalMs: minInterval, validRange: minIntervalRange)
        }
        guard Self.maxFramesRange.contains(maxFramesPerSample) else {
            throw ValidationError.maxFramesOutOfRange(maxFramesPerSample: maxFramesPerSample, validRange: Self.maxFramesRange)
        }
        guard Self.bufferCapacityRange.contains(bufferCapacityBytes) else {
            throw ValidationError.bufferCapacityOutOfRange(bufferCapacityBytes: bufferCapacityBytes, validRange: Self.bufferCapacityRange)
        }
        self.init(
            validatedSamplingIntervalMs: samplingIntervalMs,
            minSamplingIntervalMs: minInterval,
            maxFramesPerSample: maxFramesPerSample,
            bufferCapacityBytes: bufferCapacityBytes,
            workerPolicy: workerPolicy
        )
    }

    /// Stores values already known to be valid.
    private init(
        validatedSamplingIntervalMs: UInt32, minSamplingIntervalMs: UInt32, maxFramesPerSample: UInt32, bufferCapacityBytes: UInt32,
        workerPolicy: WorkerPolicy?
    ) {
        self.samplingIntervalMs = validatedSamplingIntervalMs
        self.minSamplingIntervalMs = minSamplingIntervalMs
        self.maxFramesPerSample = maxFramesPerSample
        self.bufferCapacityBytes = bufferCapacityBytes
        self.workerPolicy = workerPolicy
    }
}
