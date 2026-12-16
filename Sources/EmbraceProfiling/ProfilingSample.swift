//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

/// One sample's return addresses, top of the stack first. Frame 0 is the program counter at the moment
/// the thread was suspended.
///
/// A zero-based view into the flat frame array its ``ProfilingResult`` shares among all its samples, so
/// building it allocates nothing: `frames[0]` is always this sample's first frame. Two values are equal
/// when they hold the same addresses in the same order, whatever array they view.
public struct StackFrames: RandomAccessCollection, Hashable, Sendable {
    public typealias Element = UInt
    public typealias Index = Int
    public typealias Indices = Range<Int>
    public typealias SubSequence = Slice<StackFrames>

    /// The result's shared frame array.
    private let storage: [UInt]
    /// This sample's range within `storage`.
    let storageRange: Range<Int>

    init(storage: [UInt], range: Range<Int>) {
        precondition(range.lowerBound >= 0 && range.upperBound <= storage.count, "StackFrames range outside its storage")
        self.storage = storage
        self.storageRange = range
    }

    public var startIndex: Int { 0 }

    public var endIndex: Int { storageRange.count }

    public subscript(position: Int) -> UInt {
        precondition(position >= 0 && position < storageRange.count, "StackFrames index out of range")
        return storage[storageRange.lowerBound + position]
    }

    public static func == (lhs: StackFrames, rhs: StackFrames) -> Bool {
        lhs.elementsEqual(rhs)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(count)
        for frame in self {
            hasher.combine(frame)
        }
    }
}

/// A single profiling sample containing a stack trace captured at a point in time.
///
/// Two samples are equal when their timestamp, frames, thread state and flags are, whichever results
/// they came from.
public struct ProfilingSample: Hashable, Sendable {
    /// Run state of the sampled (main) thread at the moment a sample was captured.
    ///
    /// Raw values mirror the Mach `TH_STATE_*` constants (and the C `emb_thread_run_state_t`).
    public enum ThreadState: UInt8, Hashable, Sendable {
        case running = 1
        case stopped = 2
        case waiting = 3
        case uninterruptible = 4
        case halted = 5
        /// Not captured (`thread_info` failed), or a raw value this build does not recognize.
        case unknown = 255
    }

    /// Per-sample flags stored in the record header's `flags` byte.
    ///
    /// Raw values mirror the C `EMB_RECORD_FLAG_*` bits (see `PROFILING-THREAD-STATE.md`). This is
    /// the SDK's own packed layout, not Mach's `thread_basic_info.flags`. Bits this build does not
    /// name (4-7 are reserved) are kept in ``rawValue``.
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
        /// Something else already had the thread suspended when this sample was taken: a garbage
        /// collector stopping the world, another sampling profiler, a hang detector or a debugger. The
        /// stack shows where the thread was frozen, which is not time the thread spent running that code.
        public static let externallySuspended = Flags(rawValue: 1 << 3)
    }

    /// `CLOCK_MONOTONIC_RAW` timestamp in nanoseconds when this sample was captured.
    public let timestamp: UInt64

    /// This sample's return addresses, top of the stack first.
    public let frames: StackFrames

    /// Run state of the sampled thread when this sample was captured.
    public let threadState: ThreadState

    /// Flags captured with this sample: idle, swapped, externally suspended, and whether the stack was
    /// truncated.
    public let flags: Flags

    /// This sample's range in its result's shared ``ProfilingResult/frames`` array.
    var frameRange: Range<Int> { frames.storageRange }

    init(timestamp: UInt64, frames: StackFrames, threadState: ThreadState, flags: Flags = []) {
        self.timestamp = timestamp
        self.frames = frames
        self.threadState = threadState
        self.flags = flags
    }
}

/// Container for profiling results: the samples, and the flat frame array they share.
///
/// Each sample's ``ProfilingSample/frames`` is a view into ``frames``; read a sample's addresses from it.
/// Results are equal when their samples are.
public struct ProfilingResult: Equatable, Sendable {
    /// The profiling samples in chronological order.
    public let samples: [ProfilingSample]

    /// Flat buffer of return addresses shared across all samples, each sample's frames in order.
    public let frames: [UInt]

    init(samples: [ProfilingSample], frames: [UInt]) {
        self.samples = samples
        self.frames = frames
    }

    public static func == (lhs: ProfilingResult, rhs: ProfilingResult) -> Bool {
        lhs.samples == rhs.samples
    }
}

/// Collects records into one shared frame array, then builds a ``ProfilingResult`` whose samples all
/// view that array. Used by the live read and by recovery.
struct ProfilingResultBuilder {
    private struct PendingSample {
        let timestamp: UInt64
        let range: Range<Int>
        let threadState: UInt8
        let flags: UInt8
    }

    private var frames: [UInt] = []
    private var pending: [PendingSample] = []

    init(sampleCapacity: Int = 0, frameCapacity: Int = 0) {
        pending.reserveCapacity(sampleCapacity)
        frames.reserveCapacity(frameCapacity)
    }

    /// The number of samples appended so far.
    var sampleCount: Int { pending.count }

    /// Append one record: its timestamp, its frames, and the raw thread-state and flags bytes.
    mutating func append(timestamp: UInt64, frames recordFrames: UnsafeBufferPointer<UInt>, threadState: UInt8, flags: UInt8) {
        let start = frames.count
        frames.append(contentsOf: recordFrames)
        pending.append(PendingSample(timestamp: timestamp, range: start..<frames.count, threadState: threadState, flags: flags))
    }

    func build() -> ProfilingResult {
        let shared = frames
        let samples = pending.map { record in
            ProfilingSample(
                timestamp: record.timestamp,
                frames: StackFrames(storage: shared, range: record.range),
                threadState: ProfilingSample.ThreadState(rawValue: record.threadState) ?? .unknown,
                flags: ProfilingSample.Flags(rawValue: record.flags)
            )
        }
        return ProfilingResult(samples: samples, frames: shared)
    }
}
