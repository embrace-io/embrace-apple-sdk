//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

/// Run state of the sampled (main) thread at the moment a sample was captured.
///
/// Raw values mirror the Mach `TH_STATE_*` constants (and the C
/// `emb_thread_run_state_t`). `.unknown` (255) means the state could not be
/// captured (e.g. `thread_info` failed).
public enum ThreadState: UInt8, Sendable {
    case running = 1
    case stopped = 2
    case waiting = 3
    case uninterruptible = 4
    case halted = 5
    case unknown = 255
}

/// A single profiling sample containing a stack trace captured at a point in time.
///
/// Frame addresses are stored in a flat array shared across all samples in a
/// ``ProfilingResult``. Use ``frameRange`` to index into that array, or use
/// ``ProfilingResult/frames(for:)`` for convenient per-sample access.
public struct ProfilingSample: Equatable, Hashable, Sendable {
    /// Per-sample flags stored in the record header's `flags` byte.
    ///
    /// Raw values mirror the C `EMB_RECORD_FLAG_*` bits (see `PROFILING-THREAD-STATE.md`). This is
    /// the SDK's own packed layout, not Mach's `thread_basic_info.flags`. Bits this build does not
    /// name (3-7 are reserved) are kept in ``rawValue``.
    public struct Flags: OptionSet, Hashable, Sendable {
        public let rawValue: UInt8

        public init(rawValue: UInt8) {
            self.rawValue = rawValue
        }

        /// The sampled thread was an idle thread (from Mach's `TH_FLAGS_IDLE`).
        public static let idle = Flags(rawValue: 1 << 0)
        /// The sampled thread was swapped out (from Mach's `TH_FLAGS_SWAPPED`).
        public static let swapped = Flags(rawValue: 1 << 1)
        /// The stack was deeper than `maxFramesPerSample`, so its outermost frames were dropped.
        public static let truncated = Flags(rawValue: 1 << 2)
    }

    /// `CLOCK_MONOTONIC_RAW` timestamp in nanoseconds when this sample was captured.
    public let timestamp: UInt64

    /// Index range into the shared frames array for this sample's return addresses.
    public let frameRange: Range<Int>

    /// Run state of the sampled thread when this sample was captured.
    public let threadState: ThreadState

    /// Flags captured with this sample: idle, swapped, and whether the stack was truncated.
    public let flags: Flags

    init(timestamp: UInt64, frameRange: Range<Int>, threadState: ThreadState, flags: Flags = []) {
        self.timestamp = timestamp
        self.frameRange = frameRange
        self.threadState = threadState
        self.flags = flags
    }
}

/// Container for profiling results that couples samples with their frame data.
///
/// Each ``ProfilingSample`` in ``samples`` has a ``ProfilingSample/frameRange``
/// that indexes into the shared ``frames`` array. Use ``frames(for:)`` for
/// convenient access per sample.
///
/// - Important: The ``ProfilingSample/frameRange`` values are only meaningful
///   relative to **this** result's ``frames`` array. Do not use them with
///   frames from a different retrieval.
public struct ProfilingResult: Equatable, Hashable, Sendable {
    /// The profiling samples in chronological order.
    public let samples: [ProfilingSample]

    /// Flat buffer of return addresses shared across all samples.
    public let frames: [UInt]

    /// `true` when ``ProfilingEngine/recover(_:)`` stopped at an untrustworthy record (torn, zeroed or
    /// garbage) before the end of the session's committed data, so the records after it were dropped.
    /// The samples here are still valid. `false` when recovery read every committed record, and always
    /// `false` for ``ProfilingEngine/retrieveSamples(from:through:)``.
    ///
    /// This is not a crash signal. The writer seals each record before it advances the committed end,
    /// so a record a crash interrupted lies past that end and an ordinary crash reports `false`. `true`
    /// means damage inside the committed data, such as power loss with the control page written back
    /// ahead of the data pages, or corruption.
    public let recoveryStoppedEarly: Bool

    /// Access the frame addresses for a specific sample.
    public func frames(for sample: ProfilingSample) -> ArraySlice<UInt> {
        frames[sample.frameRange]
    }

    init(samples: [ProfilingSample], frames: [UInt], recoveryStoppedEarly: Bool = false) {
        self.samples = samples
        self.frames = frames
        self.recoveryStoppedEarly = recoveryStoppedEarly
    }
}
