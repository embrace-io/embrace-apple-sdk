//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfilingSampler
#endif

extension ProfilingEngine {

    /// Why a frame-pointer walk of the main thread stopped (the C `emb_stack_walk_end_t`).
    public enum WalkEndReason: Hashable, Sendable, CaseIterable {
        /// The chain ended normally: a saved frame pointer was NULL. The usual reason.
        case nullFramePointer
        /// A frame record's return address was NULL.
        case nullReturnAddress
        /// A saved frame pointer did not point higher up the stack (the cycle guard).
        case nonIncreasingFramePointer
        /// The frame pointer, or the record it points to, left the thread's stack. Code built without
        /// frame pointers usually ends a walk this way or as ``misaligned``.
        case outOfBounds
        /// The frame pointer was not 16-byte aligned.
        case misaligned
        /// The sample's frame buffer filled while the chain still had frames (a truncated stack).
        case maxFrames
        /// The thread's registers could not be read; nothing was captured.
        case threadStateUnavailable
        /// The walk was refused for bad arguments; nothing was captured. Not expected from the engine.
        case invalidArguments
    }

    /// The scheduling the sampler's worker runs under (``Statistics/workerPolicyApplied``).
    public enum AppliedWorkerPolicy: Hashable, Sendable, CaseIterable {
        /// The realtime time-constraint policy (``ProfilingConfiguration/WorkerPolicy/realtime``).
        case realtime
        /// `QOS_CLASS_USER_INTERACTIVE` (``ProfilingConfiguration/WorkerPolicy/interactive``): asked for, or the
        /// fallback when the kernel refused realtime.
        case interactive
        /// The worker could set neither, so it runs with the scheduling it was created with. Not expected.
        case unchanged
    }

    /// How long the sampler held the main thread suspended, over every sample since the session started.
    public struct SuspensionStatistics: Hashable, Sendable {
        /// The number of buckets in ``histogram``.
        public static let bucketCount = 16

        /// The time the main thread spent suspended, summed (nanoseconds).
        public let totalNanoseconds: UInt64
        /// The longest single suspension (nanoseconds).
        public let maxNanoseconds: UInt64
        /// Suspensions by duration, in ``bucketCount`` log2 buckets of microseconds: bucket 0 is under
        /// 1 µs, bucket `k` is `[2^(k-1), 2^k)` µs (1–2 µs, 2–4 µs, …), and the last bucket holds
        /// everything from 2^14 µs (about 16.4 ms) up.
        public let histogram: [UInt64]

        /// The number of suspensions measured.
        public var count: UInt64 { histogram.reduce(0, &+) }

        /// The mean suspension (nanoseconds), or nil when there were none.
        public var meanNanoseconds: UInt64? {
            let n = count
            return n == 0 ? nil : totalNanoseconds / n
        }

        /// The median suspension estimated from ``histogram`` (nanoseconds), or nil when there were none.
        /// See ``estimatedPercentileNanoseconds(_:)`` for its precision.
        public var p50Nanoseconds: UInt64? { estimatedPercentileNanoseconds(0.50) }

        /// The 99th-percentile suspension estimated from ``histogram`` (nanoseconds), or nil when there
        /// were none. See ``estimatedPercentileNanoseconds(_:)`` for its precision.
        public var p99Nanoseconds: UInt64? { estimatedPercentileNanoseconds(0.99) }

        /// The exclusive upper bound of histogram bucket `index` (nanoseconds); nil for the open-ended last
        /// bucket and for an index out of range.
        public static func bucketUpperBoundNanoseconds(_ index: Int) -> UInt64? {
            guard index >= 0, index < bucketCount - 1 else { return nil }
            return (UInt64(1) << UInt64(index)) * 1_000
        }

        /// An upper estimate of the `percentile` (0...1) suspension: the upper bound of the bucket that
        /// holds it, capped at ``maxNanoseconds``. Buckets double in width, so the true value is at most
        /// this and, above 1 µs, more than half of it. Nil when there were no suspensions or `percentile`
        /// is outside 0...1.
        public func estimatedPercentileNanoseconds(_ percentile: Double) -> UInt64? {
            let n = count
            guard n > 0, percentile >= 0, percentile <= 1 else { return nil }
            // The rank of the wanted suspension among n sorted ones, 1-based (nearest-rank method).
            // The tolerance absorbs floating-point error in the product, which would otherwise push an exact
            // rank such as 0.07 x 100 (7.000000000000001) up to the next one.
            let rank = max(1, UInt64((percentile * Double(n) - 1e-9).rounded(.up)))
            var seen: UInt64 = 0
            for (index, inBucket) in histogram.enumerated() {
                seen &+= inBucket
                if seen >= rank {
                    guard let upper = Self.bucketUpperBoundNanoseconds(index) else { return maxNanoseconds }
                    return min(upper, maxNanoseconds)
                }
            }
            return maxNanoseconds
        }

        init(totalNanoseconds: UInt64, maxNanoseconds: UInt64, histogram: [UInt64]) {
            precondition(histogram.count == Self.bucketCount, "SuspensionStatistics needs \(Self.bucketCount) buckets")
            self.totalNanoseconds = totalNanoseconds
            self.maxNanoseconds = maxNanoseconds
            self.histogram = histogram
        }
    }

    /// What the sampler has done since the last successful ``start(configuration:storage:paused:)``: its own cost,
    /// what it saw, and how its worker was scheduled. The counters and the worker's scheduling reset when a
    /// session starts and keep their values after it stops or faults, until the next start launches a worker.
    ///
    /// An attempt is a sampling tick taken while not paused. Every attempt either writes a sample or drops
    /// an empty one, so `samplesAttempted == samplesWritten + samplesDroppedEmpty` once the session has
    /// stopped (while it runs, fields read a moment apart may disagree by one). A session that faulted
    /// counts its last attempt with neither outcome.
    public struct Statistics: Hashable, Sendable {
        /// Ticks, while not paused, that tried to sample the main thread.
        public let samplesAttempted: UInt64
        /// Samples written to the buffer.
        public let samplesWritten: UInt64
        /// Attempts that captured no frames and so wrote nothing.
        public let samplesDroppedEmpty: UInt64
        /// Written samples whose stack was cut off at the configured maximum frame count
        /// (``ProfilingSample/Flags/truncated``).
        public let walksTruncated: UInt64
        /// Why each attempt's frame-pointer walk stopped. Every ``WalkEndReason`` is present.
        public let walkEndReasons: [WalkEndReason: UInt64]
        /// How long the main thread was held suspended.
        public let suspension: SuspensionStatistics
        /// Ticks that ran so late that the sampler could not keep its cadence even at its minimum interval
        /// (``ProfilingConfiguration/minSamplingIntervalMs``): the next tick was pushed back.
        public let intervalOverruns: UInt64
        /// Written samples taken while something else already held the main thread suspended
        /// (``ProfilingSample/Flags/externallySuspended``): a stop-the-world garbage collector, another
        /// sampling profiler, a hang detector or a debugger.
        public let samplesExternallySuspended: UInt64
        /// Frame records the walker followed through a Swift async frame pointer, summed over every attempt.
        public let asyncFramesWalked: UInt64
        /// The worker policy the session's configuration asked for (``ProfilingConfiguration/workerPolicy``); nil
        /// when it left the choice to the engine, which runs ``ProfilingConfiguration/WorkerPolicy/realtime``.
        public let workerPolicyRequested: ProfilingConfiguration.WorkerPolicy?
        /// The policy the worker runs: ``AppliedWorkerPolicy/realtime``, ``AppliedWorkerPolicy/interactive`` when
        /// asked for or when the kernel refused realtime (``workerRealtimeKernReturn`` says why), or
        /// ``AppliedWorkerPolicy/unchanged`` when it could set neither. Nil until the session's worker has applied
        /// one (or for a value this version does not know).
        public let workerPolicyApplied: AppliedWorkerPolicy?
        /// The `kern_return_t` the kernel gave the worker's realtime request: 0 (`KERN_SUCCESS`) unless it
        /// refused it, and 0 when the session did not ask for realtime.
        public let workerRealtimeKernReturn: Int32
        /// Samples after which a realtime worker found the kernel had demoted it to timeshare scheduling. The
        /// kernel throttles a backgrounded process that way, so a nonzero count most likely means samples taken
        /// while the app was in the background, not a scheduling problem: overrunning the computation budget costs
        /// a deadline, not the policy, and the kernel's CPU failsafe needs about a second of continuous CPU. Send
        /// the app's state with it, and don't turn realtime off on demotion alone. Checked once per attempt,
        /// after the main thread is resumed; 0 when the worker did not run realtime.
        public let workerRealtimeDemotedSamples: UInt64
        /// For a realtime worker that has exited normally, whether it was still realtime as it exited: false
        /// means the kernel had demoted it, most likely because the session stopped while the app was in the
        /// background. Nil when not known: no realtime, a session still running, or a fault.
        public let workerRealtimeAtExit: Bool?

        /// Whether the kernel demoted the session's realtime worker at any check: during a sample or as it exited.
        /// Most likely the app was backgrounded; see ``workerRealtimeDemotedSamples``.
        public var workerWasDemoted: Bool { workerRealtimeDemotedSamples > 0 || workerRealtimeAtExit == false }

        /// All zeros: what a never-started engine, and watchOS, report.
        static let zero = Statistics(
            samplesAttempted: 0, samplesWritten: 0, samplesDroppedEmpty: 0, walksTruncated: 0,
            walkEndReasons: Dictionary(uniqueKeysWithValues: WalkEndReason.allCases.map { ($0, 0) }),
            suspension: SuspensionStatistics(
                totalNanoseconds: 0, maxNanoseconds: 0,
                histogram: [UInt64](repeating: 0, count: SuspensionStatistics.bucketCount)),
            intervalOverruns: 0, samplesExternallySuspended: 0, asyncFramesWalked: 0,
            workerPolicyRequested: nil, workerPolicyApplied: nil, workerRealtimeKernReturn: 0,
            workerRealtimeDemotedSamples: 0, workerRealtimeAtExit: nil)
    }

    /// The sampler's counters for the current or most recent session. Reads them directly, without the
    /// engine's gate, so it never blocks and is cheap enough to poll; safe on any thread.
    ///
    /// The counters are read one at a time while the worker may be updating them, so while a session runs
    /// the fields may be from slightly different moments. On watchOS every counter is zero.
    public var statistics: Statistics {
        #if os(watchOS)
            return .zero
        #else
            var raw = emb_sampler_stats_t()
            emb_sampler_get_stats(&raw)
            return Statistics(raw)
        #endif
    }
}

#if !os(watchOS)
    extension ProfilingConfiguration.WorkerPolicy {
        /// The C `emb_sampler_worker_policy_t` for a configuration's policy; nil is the engine's default.
        static func samplerValue(_ policy: Self?) -> emb_sampler_worker_policy_t {
            switch policy {
            case nil: return EMB_SAMPLER_WORKER_POLICY_DEFAULT
            case .realtime?: return EMB_SAMPLER_WORKER_POLICY_REALTIME
            case .interactive?: return EMB_SAMPLER_WORKER_POLICY_INTERACTIVE
            }
        }

        /// The Swift case for a C `emb_sampler_worker_policy_t`; nil for DEFAULT, UNCHANGED (never a request) and
        /// a value this version does not know.
        init?(_ policy: emb_sampler_worker_policy_t) {
            switch policy {
            case EMB_SAMPLER_WORKER_POLICY_REALTIME: self = .realtime
            case EMB_SAMPLER_WORKER_POLICY_INTERACTIVE: self = .interactive
            default: return nil
            }
        }
    }

    extension ProfilingEngine.AppliedWorkerPolicy {
        /// The Swift case for a C `emb_sampler_worker_policy_t` the worker reports; nil for DEFAULT (nothing
        /// applied yet) and a value this version does not know.
        init?(_ policy: emb_sampler_worker_policy_t) {
            switch policy {
            case EMB_SAMPLER_WORKER_POLICY_REALTIME: self = .realtime
            case EMB_SAMPLER_WORKER_POLICY_INTERACTIVE: self = .interactive
            case EMB_SAMPLER_WORKER_POLICY_UNCHANGED: self = .unchanged
            default: return nil
            }
        }
    }

    extension ProfilingEngine.WalkEndReason {
        /// The Swift case for a C `emb_stack_walk_end_t`, or nil for a value this version does not know.
        init?(_ reason: emb_stack_walk_end_t) {
            switch reason {
            case EMB_WALK_END_NULL_FP: self = .nullFramePointer
            case EMB_WALK_END_NULL_RETURN: self = .nullReturnAddress
            case EMB_WALK_END_NON_INCREASING_FP: self = .nonIncreasingFramePointer
            case EMB_WALK_END_OUT_OF_BOUNDS: self = .outOfBounds
            case EMB_WALK_END_MISALIGNED: self = .misaligned
            case EMB_WALK_END_MAX_FRAMES: self = .maxFrames
            case EMB_WALK_END_GET_STATE_FAILED: self = .threadStateUnavailable
            case EMB_WALK_END_INVALID_ARGS: self = .invalidArguments
            default: return nil
            }
        }
    }

    extension ProfilingEngine.Statistics {
        /// `emb_sampler_stats_t.worker_realtime_at_exit`: 1 still realtime, 2 demoted, anything else not known.
        static func realtimeAtExit(_ raw: Int32) -> Bool? {
            switch raw {
            case 1: return true
            case 2: return false
            default: return nil
            }
        }

        init(_ raw: emb_sampler_stats_t) {
            let endCounts = withUnsafeBytes(of: raw.walk_end_reason) { Array($0.bindMemory(to: UInt64.self)) }
            var reasons = ProfilingEngine.Statistics.zero.walkEndReasons
            for (index, value) in endCounts.enumerated() {
                if let reason = ProfilingEngine.WalkEndReason(emb_stack_walk_end_t(rawValue: numericCast(index))) {
                    reasons[reason] = value
                }
            }
            let histogram = withUnsafeBytes(of: raw.suspend_ns_histogram) { Array($0.bindMemory(to: UInt64.self)) }
            self.init(
                samplesAttempted: raw.samples_attempted,
                samplesWritten: raw.samples_written,
                samplesDroppedEmpty: raw.samples_dropped_empty,
                walksTruncated: raw.walks_truncated,
                walkEndReasons: reasons,
                suspension: ProfilingEngine.SuspensionStatistics(
                    totalNanoseconds: raw.suspend_ns_total,
                    maxNanoseconds: raw.suspend_ns_max,
                    histogram: histogram),
                intervalOverruns: raw.interval_overruns,
                samplesExternallySuspended: raw.samples_externally_suspended,
                asyncFramesWalked: raw.async_frames_walked,
                workerPolicyRequested: ProfilingConfiguration.WorkerPolicy(raw.worker_policy_requested),
                workerPolicyApplied: ProfilingEngine.AppliedWorkerPolicy(raw.worker_policy_applied),
                workerRealtimeKernReturn: raw.worker_realtime_kern_return,
                workerRealtimeDemotedSamples: raw.worker_realtime_demoted_samples,
                workerRealtimeAtExit: Self.realtimeAtExit(raw.worker_realtime_at_exit))
        }
    }
#endif
