//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation  // URL / FileManager / String(format:) — used in the public API and file-backed paths

#if !os(watchOS)
    import Darwin
    import EmbraceAtomicsShim
    import EmbraceProfilingSampler
#endif

/// A sampling-based profiling engine that captures main thread stack traces
/// at configurable intervals.
///
/// The engine can be started before SDK initialization (e.g., for startup profiling)
/// and samples can be retrieved after the engine has stopped.
///
/// - Note: On watchOS this is a no-op; Mach thread APIs are unavailable.
///
/// Concurrency contract: four independent layers protect four different things.
/// The Swift gate (an atomic CAS flag, `gateIsAcquired`) protects the engine's mutable state
/// (`ringBuffer`, `readBuffer`, `readBufferSize`, `activeSession`, `store`, `activeSessionFileName`).
/// The C sampler's atomic state machine protects the sampler lifecycle. A relaxed atomic pause flag
/// decides whether the worker captures a tick. The ring buffer's own protocol (the `oldest_pos`
/// eviction check, with an advisory seqlock and fences) protects the sample data, so the writer and
/// readers never block each other. `start`, `retrieveSamples`, `flush`, `finalizeStorage`,
/// `recoverableSessions` and `delete` take the gate; `stop`, `pause`, `resume`, `recover` and the state
/// queries do not.
///
/// **IMPORTANT:** Do not replace the gate with `os_unfair_lock` or any lock with kernel ownership
/// tracking. The sampler worker thread calls `thread_suspend` on the main thread, which may be
/// holding the lock at that moment. A waiter on a tracked lock then blocks until the owner is resumed:
/// normally that waits out one suspension window, but if the worker faults between suspend and
/// resume the main thread stays suspended and the waiter blocks forever. The CAS gate's waiters sleep
/// in short steps and give up after about 10 ms (the call returns `.busy` or does nothing), so a
/// suspended owner costs a failed call, never a hang.
public final class ProfilingEngine: @unchecked Sendable {
    public static let shared = ProfilingEngine()

    /// File extension (without the leading dot) for a persisted profiling session file.
    internal static let sessionFileExtension = "embprof"

    /// The session the sampler is running, as the `start` that began it asked for it.
    public struct ActiveSession: Hashable, Sendable {
        /// The configuration the session was started with.
        public let configuration: ProfilingConfiguration
        /// Where the session keeps its samples.
        public let storage: ProfilingStorage
        /// The `paused` argument the session was started with. Whether it is paused now is ``ProfilingEngine/state``.
        public let paused: Bool
    }

    /// Why a buffer the engine needs could not be allocated, in either storage mode.
    public enum ResourceAllocationFailure: Hashable, Sendable {
        /// The in-memory ring buffer (a double-mapped VM region) could not be created. `kernReturn` is the
        /// `kern_return_t` of the Mach call that failed.
        case ringBuffer(kernReturn: Int32)
        /// The read buffer that ``ProfilingEngine/retrieveSamples(from:through:)`` copies into, `byteCount`
        /// bytes (the ring's capacity), could not be allocated. `errno` is what `malloc` set.
        case readBuffer(byteCount: Int, errno: Int32)
    }

    /// Why a file-backed session's storage could not be set up.
    public enum StorageFailure: Hashable, Sendable {
        /// The step of creating the session file's store that failed (the C `emb_profile_store_stage_t`).
        public enum Stage: Hashable, Sendable {
            /// The path or capacity was rejected.
            case invalidArguments
            /// `open(2)` of the session file failed (it refuses to follow a symlink).
            case open
            /// The file could not be put in data-protection class B, or reads back as class A.
            case protection
            /// Pre-sizing the file with `ftruncate(2)` failed (for example, a size the file system refuses).
            case ftruncate
            /// Reserving the address space failed.
            case reserve
            /// Mapping the data region, its alias or the footer failed.
            case map
            /// Allocating the store's bookkeeping failed.
            case alloc
            /// The C layer reported no stage, or one this build does not know.
            case unknown(rawValue: UInt32)
        }

        /// Creating `directory` failed. `description` and `code` are the thrown error's
        /// `localizedDescription` and `NSError` code.
        case createDirectory(description: String, code: Int)
        /// Creating the session file's store failed at `stage`. `errno` is the failing call's error
        /// number, 0 for a protection class read back as A. The store removed the file it created.
        case createStore(stage: Stage, errno: Int32)
        /// The store was created but returned no ring buffer. The engine removed the file.
        case storeBufferUnavailable
    }

    /// Why the C sampler refused to start.
    public enum SamplerStartFailure: Hashable, Sendable {
        /// The main thread's Mach port is not known: the module was loaded off the main thread and no
        /// `start` has run on it yet. Call `start` once from the main thread.
        case noMainThread
        /// The sampler's frame buffer could not be allocated.
        case noMemory
        /// The worker thread could not be created. `errno` is the error `pthread_create` returned.
        case threadCreateFailed(errno: Int32)
        /// The sampler rejected the engine's arguments. A bug in the engine, not something the caller can fix.
        case invalidArguments
    }

    /// Result of calling ``start(configuration:storage:paused:)``.
    public enum StartResult: Equatable, Sendable {
        /// This call started a fresh session.
        case started
        /// A session is already running with the same configuration and `paused` argument, or a previous
        /// start's session is still coming up (neither is compared then). Nothing was changed: this call's
        /// `storage` and `bufferCapacityBytes` were ignored. Carries the session that is running. Never
        /// returned for a session this call started, nor while a previous session is stopping (that is
        /// ``previousSessionStopping``).
        case alreadyActive(ActiveSession)
        /// Another call held the engine's gate past the timeout (a concurrent `start`, `retrieveSamples`,
        /// `flush`, `finalizeStorage`, listing or `delete`), or an in-memory restart with the same capacity
        /// could not reset the buffer because a reader was inside it. Nothing was changed. Retry shortly.
        case busy
        /// A previous session is still shutting down (stopping, or its worker not yet reaped). Nothing was
        /// started and no backing was set up for this call. Wait until ``isActive`` is `false`, then try again.
        case previousSessionStopping
        /// The sampler is running with a different configuration or `paused` argument. Carries the session
        /// that is running.
        case configMismatch(active: ActiveSession)
        /// A ring buffer or read buffer could not be allocated. The engine is left with no backing.
        case resourceAllocationFailed(ResourceAllocationFailure)
        /// File-backed only: the session's directory or file could not be set up. The engine is left with
        /// no backing.
        case storageSetupFailed(StorageFailure)
        /// The C sampler refused to start. A file this call created was removed.
        case samplerStartFailed(SamplerStartFailure)
        /// The sampler has entered an unrecoverable faulted state (bug or broken runtime). The associated
        /// string describes the fault, with the Mach error when a thread suspend or resume failed.
        case faulted(reason: String)
        /// Profiling is not supported on this platform (watchOS).
        case notSupported
    }

    /// Result of calling ``retrieveSamples(from:through:)``.
    public enum RetrieveResult: Equatable, Sendable {
        /// The samples in the range, oldest first (empty if none match). `isComplete` is `false` when the
        /// read returned fewer samples than the range held: it met a record it could not trust, or the
        /// writer evicted part of the range while it read. The samples returned are valid either way.
        case success(ProfilingResult, isComplete: Bool)
        /// Another call held the engine's gate past the timeout, or the buffer was being reset. Retry shortly.
        case busy
        /// The engine has no buffer: never started (always so on watchOS), or its backing was torn down.
        case notStarted
        /// The sampler has entered an unrecoverable faulted state (bug or broken runtime). The associated
        /// string describes the fault.
        case faulted(reason: String)
        /// The ring buffer's positions are inconsistent, so nothing could be read. A bug or memory
        /// corruption; the next start resets or replaces the buffer.
        case corrupt
    }

    /// The sampler's lifecycle state, as ``state`` reads it.
    public enum State: Equatable, Sendable {
        /// No session: never started, or stopped and reaped.
        case idle
        /// A `start` won and its worker has not reached `RUNNING` yet. ``pause()`` and ``resume()``
        /// already apply.
        case starting
        /// The worker is running. `paused` is the pause flag, which the worker honors from its next tick.
        case running(paused: Bool)
        /// Shutting down: a stop was requested, the worker has exited but has not been reaped yet, or
        /// another thread is reaping it. `start` returns ``StartResult/previousSessionStopping`` here.
        /// Reading `state` does not reap; ``isActive`` and ``waitUntilInactive(timeout:)`` do.
        case stopping
        /// The sampler is permanently faulted (bug or broken runtime). The associated string describes
        /// the fault, with the Mach error when a thread suspend or resume failed.
        case faulted(reason: String)
    }

    /// Result of calling ``flush()``.
    public enum FlushResult: Hashable, Sendable {
        /// Write-back of the session file's data and footer was scheduled (`msync(MS_ASYNC)`).
        case flushed
        /// The engine has no file-backed store (in-memory, not started, or watchOS). Nothing to flush.
        case notFileBacked
        /// Another call held the engine's gate past the timeout. Nothing was done.
        case busy
    }

    /// Result of calling ``finalizeStorage()``. Every case but ``finalized`` leaves the file as it was.
    public enum FinalizeResult: Hashable, Sendable {
        /// The tombstone was written: recovery reports nothing for this session.
        case finalized
        /// The engine has no file-backed store (in-memory, not started, or watchOS). Nothing to finalize.
        case notFileBacked
        /// The worker is still alive, so the tombstone could discard samples not yet retrieved. The
        /// session stays recoverable. Wait until ``isActive`` is `false`, retrieve, then finalize.
        case stillActive
        /// The sampler faulted, so nobody could retrieve the session's samples. The file stays recoverable
        /// for the next launch.
        case faulted
        /// Another call held the engine's gate past the timeout. The session stays recoverable; retry.
        case busy
        /// The file's metadata page could not be made writable, so no tombstone was written. The session
        /// stays recoverable, and the next launch lists it again with samples that were already retrieved.
        case writeFailed
    }

    /// The running session's configuration, storage and `paused` argument; nil when the engine has no backing.
    /// Settable only for the test target's `allocateBufferForTesting`; the engine sets it with the backing.
    internal var activeSession: ActiveSession?

    #if !os(watchOS)
        /// The ring buffer the sampler writes to. Read by the test target's synthetic-write helpers.
        internal private(set) var ringBuffer: OpaquePointer?
        private var readBuffer: UnsafeMutableRawPointer?
        private var readBufferSize: Int = 0
        /// File-backed store (persistent mode). nil for in-memory mode. When set, `ringBuffer`
        /// points into the store's mapping and is owned by the store, not the engine.
        private var store: OpaquePointer?
        /// Filename of the active file-backed session (so `recoverableSessions(in:)` skips it). nil if in-memory.
        internal private(set) var activeSessionFileName: String?
        /// Atomic gate. CAS-based, no kernel ownership tracking.
        private let gateIsAcquired: UnsafeMutablePointer<emb_atomic_bool_t>
    #endif

    /// Sleep interval between gate acquisition attempts (nanoseconds).
    private static let gateSleepNs: UInt64 = 100_000
    /// Maximum cumulative actual uptime before giving up (nanoseconds). 10ms.
    private static let gateTimeoutNs: UInt64 = 10_000_000
    /// The gate timeout for ``recoverableSessions(in:)`` and ``delete(_:)`` (nanoseconds), 250 ms. They run
    /// off the main thread at launch, where waiting out a concurrent `start` beats failing.
    static let recoveryGateTimeoutNs: UInt64 = 250_000_000

    /// The sampler's lifecycle state, from one read of the C state machine (plus the pause flag when it
    /// is running). Lock-free and cheap; safe on any thread.
    ///
    /// It does not reap an exited worker, so after ``stop()`` it stays ``State/stopping`` until something
    /// polls ``isActive`` (``waitUntilInactive(timeout:)`` does) or calls `start`.
    public var state: State {
        #if os(watchOS)
            return .idle
        #else
            let samplerState = emb_sampler_get_state()
            switch samplerState {
            case EMB_SAMPLER_STOPPED:
                return .idle
            case EMB_SAMPLER_STARTING:
                return .starting
            case EMB_SAMPLER_RUNNING:
                return .running(paused: emb_sampler_is_paused())
            case EMB_SAMPLER_STOPPING, EMB_SAMPLER_ZOMBIE, EMB_SAMPLER_REAPING:
                return .stopping
            case EMB_SAMPLER_FAULTED:
                return .faulted(reason: faultDescription() ?? Self.missingFaultReason)
            default:
                // Not a state the C sampler has; nothing about the engine can be trusted then.
                return .faulted(reason: "unknown sampler state \(samplerState.rawValue)")
            }
        #endif
    }

    /// Returns `true` if the profiling engine is actively capturing stack traces.
    ///
    /// Equivalent to `state == .running(paused: false)`. Returns
    /// `false` during transient states (`STARTING`, `STOPPING`), in `FAULTED`,
    /// when the engine has not been started, or while paused.
    /// To check whether the worker thread is still alive (for resource lifecycle
    /// purposes), use ``isActive``.
    public var isCapturing: Bool {
        #if os(watchOS)
            return false
        #else
            return emb_sampler_get_state() == EMB_SAMPLER_RUNNING
                && !emb_sampler_is_paused()
        #endif
    }

    /// Returns `true` if the sampler is STARTING, RUNNING or STOPPING.
    ///
    /// While `isActive` returns `true`, the worker thread may still be writing to the ring buffer.
    /// Use this (not ``isCapturing``) to determine when it is safe to destroy the ring buffer.
    /// It is `false` in the stopped, faulted, ZOMBIE (worker exited, not yet reaped) and REAPING states.
    /// Polling `isActive` reaps an exited worker synchronously on the calling thread: it joins the
    /// thread and frees the sampler's frame buffer before returning `false`. A thread that finds
    /// another one mid-reap also gets `false`, without waiting for that reap to finish.
    public var isActive: Bool {
        #if os(watchOS)
            return false
        #else
            return emb_sampler_is_active()
        #endif
    }

    /// Blocks the calling thread until ``isActive`` is `false` or `timeout` seconds have passed, polling
    /// every millisecond. Polling reaps the exited worker, so `true` means the worker has exited (joined
    /// here, or by another thread that is finishing the reap): the backing is quiet, and it is safe to
    /// finalize or to retrieve a finished session. A `start` right after may still return
    /// ``StartResult/previousSessionStopping`` if another thread has not finished that reap.
    ///
    /// - Important: This blocks. Do not call it on the main thread: a stopping worker can take up to two
    ///   sampling intervals to exit.
    /// - Returns: `true` once the sampler is inactive (at once if it already is), `false` on timeout.
    public func waitUntilInactive(timeout: TimeInterval) -> Bool {
        #if os(watchOS)
            return true
        #else
            // A NaN or negative timeout polls once; an enormous one is capped well below overflow.
            let timeoutNs = timeout > 0 ? UInt64(min(timeout, 1_000_000_000) * 1_000_000_000) : 0
            let deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + timeoutNs
            while emb_sampler_is_active() {
                if clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadlineNs { return false }
                usleep(1_000)
            }
            return true
        #endif
    }

    private init() {
        #if !os(watchOS)
            self.gateIsAcquired = .allocate(capacity: 1)
            emb_atomic_bool_init(gateIsAcquired, false)
        #endif
    }

    #if !os(watchOS)
    /// Try to acquire the backing gate — the CAS flag guarding the engine's backing store and buffers
    /// (`ringBuffer`, `readBuffer`, `store`, …). Unrelated to the C sampler's own run-state machine.
    /// Sleeps ``gateSleepNs`` between attempts, up to `timeoutNs` (``gateTimeoutNs`` when nil)
    /// cumulative actual elapsed time.
    ///
    /// Note: On iOS, timer coalescing may inflate `usleep(100)` to several
    /// milliseconds. Under contention, the effective behavior may be closer to
    /// 2-3 CAS attempts within the 10ms deadline rather than the ~100 attempts
    /// that the arithmetic suggests. This is acceptable because contention is
    /// expected to be extremely rare (only start/retrieve overlap).
    internal func acquireBackingGate(timeoutNs: UInt64? = nil) -> Bool {
        let deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + (timeoutNs ?? Self.gateTimeoutNs)
        while true {
            var expected: Bool = false
            if emb_atomic_bool_compare_exchange(gateIsAcquired, &expected, true, .acquire, .relaxed) {
                return true
            }
            if clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadlineNs {
                return false
            }
            usleep(useconds_t(Self.gateSleepNs / 1_000))
        }
    }

    /// Release the backing gate.
    internal func releaseBackingGate() {
        emb_atomic_bool_store(gateIsAcquired, false, .release)
    }

    /// The sampler's fault reason, or nil if it is not faulted. When the fault was a failed
    /// `thread_suspend` or `thread_resume`, the Mach error is appended, as in
    /// `thread_suspend failed (kern_return_t 268435459)`.
    private func faultDescription() -> String? {
        guard let cStr = emb_sampler_get_fault_reason() else { return nil }
        let reason = String(cString: cStr)
        let kr = emb_sampler_get_fault_kern_return()
        return kr == KERN_SUCCESS ? reason : "\(reason) (kern_return_t \(kr))"
    }
    #endif

    /// Start sampling.
    ///
    /// If another caller holds the engine's gate (a concurrent `start`, `retrieveSamples`
    /// and so on), this waits up to about 10 ms and then returns ``StartResult/busy`` rather
    /// than blocking further. Not suitable for hot-path use; uncontested acquisition is
    /// sub-microsecond.
    ///
    /// - Parameters:
    ///   - configuration: profiling parameters. Defaults are suitable for most use cases
    ///     (10 Hz, 1 MB buffer).
    ///   - storage: ``ProfilingStorage/inMemory`` (the default), or ``ProfilingStorage/file(directory:sessionId:)``
    ///     to persist the samples so they survive a crash or Jetsam kill; recover them at the next launch
    ///     with `recoverableSessions(in:)` and `recover(_:)`.
    ///   - paused: when `true`, the worker comes up alive but takes no sample until ``resume()``. Part of
    ///     what a running session is compared against, like `configuration`.
    /// - Returns: A ``StartResult`` indicating the outcome.
    ///
    /// - Important: A file-backed start performs synchronous filesystem work on the calling thread
    ///   (`createDirectory`, `ftruncate`, `mmap`) and never dispatches internally — call it off the main
    ///   thread. In-memory mode does no filesystem I/O.
    /// - Note: For a file-backed session, on a *clean* stop call ``finalizeStorage()`` after the worker
    ///   has exited (``waitUntilInactive(timeout:)``). Otherwise that session looks crash-like and is
    ///   listed by ``recoverableSessions(in:)`` on the next launch.
    @discardableResult
    public func start(configuration: ProfilingConfiguration = .default,
                      storage: ProfilingStorage = .inMemory,
                      paused: Bool = false) -> StartResult {
        #if os(watchOS)
            return .notSupported
        #else
            if let reason = faultDescription() {
                return .faulted(reason: reason)
            }

            guard acquireBackingGate() else {
                return .busy
            }
            defer { releaseBackingGate() }

            // Decide the backing. If a worker may still be writing to the current one, keep it untouched
            // and let emb_sampler_start() report the state.
            //
            // This snapshot only picks the backing; the result comes from emb_sampler_start()'s return
            // below, never from the snapshot. It is one-sided: while we hold the gate, "inactive" stays
            // inactive (only emb_sampler_start leaves STOPPED, and every Swift call to it holds the gate),
            // but "active" can end at any moment, because the gate does not stop the worker's own
            // STOPPING -> ZOMBIE step or anyone's is_active() reaping it. So with backingInUse true,
            // emb_sampler_start() may still win a fresh session on the kept backing; see the OK case.
            let backingInUse = emb_sampler_is_active()

            // is_active() is also false for REAPING (another thread is joining the old worker, e.g. one
            // polling isActive) and FAULTED. Neither can start, so emb_sampler_start would refuse, but
            // only after the code below had reset or replaced the backing and destroyed the previous
            // session's samples. Refuse first. STOPPED is stable while we hold the gate.
            if !backingInUse && emb_sampler_get_state() != EMB_SAMPLER_STOPPED {
                if let reason = faultDescription() {
                    return .faulted(reason: reason)
                }
                return .previousSessionStopping
            }

            let createdNewBacking: Bool
            // The session file this call created, if any. Only this file may be removed when the start
            // fails below: the previous session's file was torn down, never deleted, and stays on disk.
            var createdSessionFile: URL?
            if backingInUse {
                createdNewBacking = false
            } else if case let .file(directory, sessionId) = storage {
                // FILE-BACKED: a new session is a new file — always fresh, no reuse. Drop any prior
                // backing (in-memory buffer or a previous store) first.
                tearDownBacking()
                if let failure = setUpFileBackedBuffer(configuration: configuration,
                                                       directory: directory, sessionId: sessionId) {
                    return failure
                }
                createdSessionFile = activeSessionFileName.map { directory.appendingPathComponent($0) }
                createdNewBacking = true
            } else {
                // IN-MEMORY. If we were previously file-backed, drop the store first.
                if store != nil { tearDownBacking() }
                if let existing = ringBuffer,
                    configuration.bufferCapacityBytes == activeSession?.configuration.bufferCapacityBytes {
                    // Same-capacity restart: reuse the buffer. Retry briefly — the Dekker protocol in
                    // reset can fail if a concurrent reader is briefly inside read_range.
                    var resetOK = false
                    for _ in 0..<3 {
                        if emb_ring_buffer_reset(existing) { resetOK = true; break }
                        usleep(200)
                    }
                    if !resetOK { return .busy }
                    createdNewBacking = false
                } else {
                    // First start, or capacity changed → fresh in-memory buffer.
                    if ringBuffer != nil { tearDownBacking() }
                    if let failure = setUpInMemoryBuffer(configuration: configuration) {
                        return .resourceAllocationFailed(failure)
                    }
                    createdNewBacking = true
                }
            }

            let config = emb_sampler_config_t(
                sampling_interval_ms: configuration.samplingIntervalMs,
                min_sampling_interval_ms: configuration.minSamplingIntervalMs,
                max_frames: configuration.maxFramesPerSample,
                min_frames: configuration.minFramesPerSample,
                // No fallback walker yet: the frame-pointer walk covers nearly all stacks, and the
                // C hook is kept for wiring a KSCrash unwinder later. Until then
                // minFramesPerSample has no effect.
                fallback_walker: nil,
                start_paused: paused,
                worker_policy: ProfilingConfiguration.WorkerPolicy.samplerValue(configuration.workerPolicy)
            )

            var startErrno: Int32 = 0
            let startResult = emb_sampler_start(ringBuffer, config, &startErrno)

            if startResult != EMB_SAMPLER_START_OK, createdNewBacking {
                tearDownBacking()
                // The sampler never wrote to the file this call created, but its identity already says
                // "recoverable", so left on disk it would be listed by recoverableSessions(in:) next launch.
                if let createdSessionFile { removeSessionFile(at: createdSessionFile) }
            }

            switch startResult {
            case EMB_SAMPLER_START_OK:
                // OK always means this call started a fresh session.
                guard backingInUse else {
                    activeSession = ActiveSession(configuration: configuration, storage: storage, paused: paused)
                    return .started
                }
                // The worker we saw as active exited after the snapshot, so the fresh session is running
                // on the kept backing: the previous session's buffer or file, not the storage the caller
                // asked for. Stop it rather than report it as theirs. A worker still
                // in STARTING sees STOPPING and exits without sampling; one that already reached RUNNING
                // can write about one sample into the kept backing before it sees the stop. The backing
                // stays as it is (its new worker is alive), and activeSession still describes it.
                // From the caller's side the sampler was stopping when they called, so report that:
                // a retry once isActive is false sets up the backing they asked for.
                emb_sampler_stop()
                return .previousSessionStopping
            case EMB_SAMPLER_START_ALREADY_RUNNING:
                // Same sampler config and buffer. activeSession is left alone: it describes the
                // running session's backing, and the caller's storage and bufferCapacityBytes were not applied.
                return runningSessionResult { .alreadyActive($0) }
            case EMB_SAMPLER_START_IN_PROGRESS:
                // STARTING. Swift starts hold the gate until emb_sampler_start() returns, so this is a
                // previous start that already returned .started and whose worker has not reached RUNNING
                // yet. The C layer cannot compare configs in this state, so a different configuration
                // also reports .alreadyActive here rather than .configMismatch.
                return runningSessionResult { .alreadyActive($0) }
            case EMB_SAMPLER_START_BUSY:
                // STOPPING, ZOMBIE or REAPING: a previous session is going away, nothing runs for the
                // caller. With backingInUse false this is a reap another thread had not finished.
                return .previousSessionStopping
            case EMB_SAMPLER_START_CONFIG_MISMATCH:
                return runningSessionResult { .configMismatch(active: $0) }
            case EMB_SAMPLER_START_FAULTED:
                return .faulted(reason: faultDescription() ?? Self.missingFaultReason)
            case EMB_SAMPLER_START_NO_MAIN_THREAD:
                return .samplerStartFailed(.noMainThread)
            case EMB_SAMPLER_START_NO_MEMORY:
                return .samplerStartFailed(.noMemory)
            case EMB_SAMPLER_START_THREAD_CREATE_FAILED:
                // err_out 0: the worker was created but could not be resumed, and the sampler is now
                // FAULTED, which is permanent. Report it as such.
                if startErrno == 0, let reason = faultDescription() {
                    return .faulted(reason: reason)
                }
                return .samplerStartFailed(.threadCreateFailed(errno: startErrno))
            case EMB_SAMPLER_START_INVALID_ARGS:
                // A NULL buffer or a config emb_sampler_config_validate rejects: ProfilingConfiguration
                // validates the same rules and every path above leaves a buffer, so this is an engine bug.
                return .samplerStartFailed(.invalidArguments)
            default:
                // Not a value emb_sampler_start returns (3, the retired ERROR, included).
                if let reason = faultDescription() {
                    return .faulted(reason: reason)
                }
                return .samplerStartFailed(.invalidArguments)
            }
        #endif
    }

    #if !os(watchOS)
    /// Reported by `.faulted` when the C layer says FAULTED but gives no reason (it always gives one).
    private static let missingFaultReason = "no reason given"

    /// Wraps ``activeSession`` for a C result that says a session is running: ALREADY_RUNNING, IN_PROGRESS
    /// or CONFIG_MISMATCH. The sampler leaves STOPPED only through a `start` that returned `.started` and
    /// set activeSession, and the backing (with activeSession) is torn down only while it is inactive, so
    /// activeSession is set whenever those come back. Should that ever not hold, the call reports `.busy`
    /// rather than invent a session.
    private func runningSessionResult(_ make: (ActiveSession) -> StartResult) -> StartResult {
        guard let activeSession else { return .busy }
        return make(activeSession)
    }
    #endif

    #if !os(watchOS)
    /// Tear down whatever backing exists (in-memory ring buffer or file-backed store) + the read buffer.
    /// For a store, this frees the attached ring-buffer wrapper and unmaps the file; it does NOT delete
    /// the file or write a tombstone (use `finalizeStorage()` for a clean stop).
    internal func tearDownBacking() {
        if let s = store {
            emb_profile_store_destroy(s)  // frees the attached ring-buffer wrapper + unmaps
            store = nil
            ringBuffer = nil
        } else if let existing = ringBuffer {
            emb_ring_buffer_destroy(existing)
            ringBuffer = nil
        }
        if let ptr = readBuffer { free(ptr) }
        readBuffer = nil
        readBufferSize = 0
        activeSession = nil
        activeSessionFileName = nil
    }

    /// Create a fresh in-memory ring buffer + read buffer. Returns nil on success, or what could not be
    /// allocated (the engine is left with no new backing).
    internal func setUpInMemoryBuffer(configuration: ProfilingConfiguration) -> ResourceAllocationFailure? {
        var kr: kern_return_t = KERN_SUCCESS
        guard let buffer = emb_ring_buffer_create(Int(configuration.bufferCapacityBytes), &kr) else {
            return .ringBuffer(kernReturn: kr)
        }
        let capacity = emb_ring_buffer_capacity(buffer)
        guard let rb = malloc(capacity) else {
            let mallocErrno = errno
            emb_ring_buffer_destroy(buffer)
            return .readBuffer(byteCount: capacity, errno: mallocErrno)
        }
        ringBuffer = buffer
        readBuffer = UnsafeMutableRawPointer(rb)
        readBufferSize = capacity
        return nil
    }

    /// Create a file-backed store + read buffer in `directory`. Returns nil on success, or a failing
    /// `StartResult` on error (the engine is left with no backing).
    private func setUpFileBackedBuffer(configuration: ProfilingConfiguration,
                                       directory: URL,
                                       sessionId: ProfilingSessionID) -> StartResult? {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .storageSetupFailed(.createDirectory(description: error.localizedDescription, code: (error as NSError).code))
        }

        let fileName = Self.sessionFileName(for: sessionId)
        let path = directory.appendingPathComponent(fileName).path

        var err: Int32 = 0
        var stage = EMB_PROFILE_STORE_STAGE_NONE
        // A session id is always 16 bytes; the C parameter requires that many, never NULL.
        let sid = sessionId.bytes
        let storePtr: OpaquePointer? = path.withCString { cpath in
            emb_profile_store_create(cpath, Int(configuration.bufferCapacityBytes), sid, &err, &stage)
        }
        guard let storePtr else {
            // The store removes any file it created before it fails.
            return .storageSetupFailed(.createStore(stage: Self.storageStage(stage), errno: err))
        }
        // From here on the store has created the file and committed its identity, so each failure below
        // also removes the file: it holds no samples, and next launch would list it as recoverable.
        guard let buf = emb_profile_store_buffer(storePtr) else {
            emb_profile_store_destroy(storePtr)
            removeSessionFile(at: URL(fileURLWithPath: path))
            return .storageSetupFailed(.storeBufferUnavailable)
        }
        let capacity = emb_ring_buffer_capacity(buf)
        guard let rb = malloc(capacity) else {
            let mallocErrno = errno
            emb_profile_store_destroy(storePtr)
            removeSessionFile(at: URL(fileURLWithPath: path))
            return .resourceAllocationFailed(.readBuffer(byteCount: capacity, errno: mallocErrno))
        }
        store = storePtr
        ringBuffer = buf
        readBuffer = UnsafeMutableRawPointer(rb)
        readBufferSize = capacity
        activeSessionFileName = fileName
        return nil
    }

    /// The public form of the C store's failing stage.
    private static func storageStage(_ stage: emb_profile_store_stage_t) -> StorageFailure.Stage {
        switch stage {
        case EMB_PROFILE_STORE_STAGE_INVALID_ARGS: return .invalidArguments
        case EMB_PROFILE_STORE_STAGE_OPEN: return .open
        case EMB_PROFILE_STORE_STAGE_PROTECTION: return .protection
        case EMB_PROFILE_STORE_STAGE_FTRUNCATE: return .ftruncate
        case EMB_PROFILE_STORE_STAGE_RESERVE: return .reserve
        case EMB_PROFILE_STORE_STAGE_MAP: return .map
        case EMB_PROFILE_STORE_STAGE_ALLOC: return .alloc
        default: return .unknown(rawValue: UInt32(truncatingIfNeeded: stage.rawValue))
        }
    }

    /// The file name of a file-backed session: its id's hex string plus ``sessionFileExtension``.
    static func sessionFileName(for sessionId: ProfilingSessionID) -> String {
        sessionId.hexString + "." + sessionFileExtension
    }

    /// Remove a session file that a failed file-backed start created, after its store was destroyed.
    /// Best-effort: if the removal fails, the file is listed as recoverable next launch, as it was before
    /// the engine removed such files, and recovering it returns no samples.
    private func removeSessionFile(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
    #endif  // !os(watchOS)

    /// Flush persisted samples to disk (`msync(MS_ASYNC)`). No-op in in-memory mode. The host should
    /// call this on `willResignActive` / `didEnterBackground` (and `willTerminate`). Cheap,
    /// non-blocking, off the hot path.
    ///
    /// Process death (crash, `SIGKILL`, Jetsam) does not need it: the kernel owns the dirty
    /// `MAP_SHARED` pages and writes them back however the process dies. What `flush` adds is a
    /// narrower window for the cases the kernel cannot cover, device power loss or a kernel panic
    /// while the app is suspended, by starting write-back before the app goes idle.
    ///
    /// - Returns: ``FlushResult/flushed``, ``FlushResult/notFileBacked`` in in-memory mode, or
    ///   ``FlushResult/busy`` if the engine's gate was contended (e.g. a concurrent
    ///   `start`/`retrieveSamples`) and nothing was done.
    /// - Note: `msync` runs concurrently with the live sampler writing the same mapping — this is by
    ///   design. A page captured mid-write is just re-flushed later. After a power loss the control page
    ///   can be on disk ahead of the data pages; recovery then stops at the first record it cannot trust
    ///   (a zeroed page, or one whose timestamp runs backwards after the ring wrapped) and reports
    ///   `isComplete` false, so such a flush never surfaces as a corrupt sample.
    @discardableResult
    public func flush() -> FlushResult {
        #if os(watchOS)
            return .notFileBacked
        #else
            // Gate-protected: `store` is torn down (destroyed + niled) under the gate by start().
            // Without this, a background/terminate-thread flush could msync a freed/unmapped store.
            guard acquireBackingGate() else { return .busy }
            defer { releaseBackingGate() }
            guard let s = store else { return .notFileBacked }
            emb_profile_store_flush(s)
            return .flushed
        #endif
    }

    /// Mark the file-backed session cleanly finalized (writes the version-0 tombstone), so recovery
    /// reports nothing for it. Returns ``FinalizeResult/notFileBacked`` in in-memory mode. Call on a clean
    /// stop, after the worker has exited (``waitUntilInactive(timeout:)``). The host sequences this; the
    /// engine does not.
    ///
    /// - Important: This DISCARDS the session's on-disk samples — the tombstone marks the *entire* file
    ///   "disregard". Only call it once you have retrieved everything you need (e.g. via
    ///   ``retrieveSamples(from:through:)``); there is no recovery after finalize.
    /// - Important: This does nothing while sampling is still active and returns
    ///   ``FinalizeResult/stillActive``. Writing the tombstone before the worker has drained would
    ///   silently discard not-yet-reported samples, so if called early it leaves the session recoverable
    ///   (reported next launch) rather than lost. Conversely, if you never call it on a clean stop, that
    ///   session is listed by ``recoverableSessions(in:)`` next launch (a harmless false positive you can
    ///   ``delete(_:)``).
    /// - Important: This also does nothing once the sampler has faulted, and returns
    ///   ``FinalizeResult/faulted``. ``retrieveSamples(from:through:)`` returns `.faulted` then, so nobody
    ///   has read the session's samples; the file stays recoverable and ``recover(_:)`` returns what the
    ///   worker wrote before the fault on the next launch.
    /// - Returns: What happened; only ``FinalizeResult/finalized`` changed the file.
    @discardableResult
    public func finalizeStorage() -> FinalizeResult {
        #if os(watchOS)
            return .notFileBacked
        #else
            // Gate-protected for the same reason as flush(): guards against a concurrent store teardown.
            guard acquireBackingGate() else { return .busy }
            defer { releaseBackingGate() }
            guard let s = store else { return .notFileBacked }
            // Refuse to tombstone a live buffer (see note above) — leave it recoverable instead.
            guard !emb_sampler_is_active() else { return .stillActive }
            // Refuse after a fault too: is_active() is false in FAULTED, but retrieveSamples() refuses to
            // read a faulted session, so the tombstone would discard samples nobody has seen. FAULTED is
            // terminal for the process, so this check cannot race a transition back to an active state.
            guard emb_sampler_get_state() != EMB_SAMPLER_FAULTED else { return .faulted }
            return emb_profile_store_finalize(s) ? .finalized : .writeFailed
        #endif
    }

    /// Request the profiling engine to stop.
    ///
    /// This is non-blocking: it signals the worker thread to exit and
    /// returns immediately. To determine when it is safe to destroy the ring buffer (or when the worker
    /// has fully exited), poll ``isActive`` until it returns `false`, or call
    /// ``waitUntilInactive(timeout:)`` off the main thread. ``isCapturing``
    /// flips to `false` as soon as STOPPING begins and is not sufficient for this purpose.
    ///
    /// Samples captured before stopping remain available via ``retrieveSamples(from:through:)``.
    public func stop() {
        #if !os(watchOS)
            emb_sampler_stop()
        #endif
    }

    /// Pause the engine without tearing down the worker thread.
    ///
    /// While paused, the worker thread continues to wake on its configured
    /// cadence but skips the main-thread suspend, stack walk, and ring buffer
    /// write. Existing samples remain readable via
    /// ``retrieveSamples(from:through:)``.
    ///
    /// Pause/resume bypass the engine gate, so they are safe to call at high
    /// frequency (e.g. from span boundaries). The cost is a single relaxed
    /// atomic store per call.
    ///
    /// Observation latency is bounded by two sampling intervals: the worker
    /// observes the pause flag at the top of each loop iteration. A pause
    /// request mid-sleep takes effect at the next wake-up. The wake cadence does not depend on the
    /// flag, so pause/resume cycles cannot raise the sampling rate: the worker suspends the main thread
    /// at most once per wake-up. The interval is the target gap, not a hard floor: after a slow tick the
    /// worker catches up with shorter sleeps, never below ``ProfilingConfiguration/minSamplingIntervalMs``.
    ///
    /// Idempotent: pausing an already-paused engine returns `true`. Safe to
    /// call synchronously after ``start(configuration:storage:paused:)`` (the underlying C
    /// API accepts both `STARTING` and `RUNNING`).
    ///
    /// Nesting/refcounting (e.g. for overlapping spans) is the caller's
    /// responsibility; pause and resume are simple toggles, not counters.
    ///
    /// - Returns: `true` if the pause flag was set (engine is in `STARTING`
    ///   or `RUNNING`). `false` if the engine is not in a state where pause
    ///   is meaningful (not started, stopping, or faulted).
    @discardableResult
    public func pause() -> Bool {
        #if os(watchOS)
            return false
        #else
            return emb_sampler_pause()
        #endif
    }

    /// Resume sampling after a pause.
    ///
    /// See ``pause()`` for semantics. Resume is symmetric: a single relaxed
    /// atomic store, gate-free, safe at high frequency. The next sample is
    /// taken at the worker's next configured wake-up.
    ///
    /// Idempotent: resuming an already-running engine returns `true`. Safe
    /// to call synchronously after `start(configuration:storage:paused:)` with
    /// `paused: true`.
    ///
    /// - Returns: `true` if the pause flag was cleared (engine is in
    ///   `STARTING` or `RUNNING`). `false` if the engine is not in a state
    ///   where resume is meaningful.
    @discardableResult
    public func resume() -> Bool {
        #if os(watchOS)
            return false
        #else
            return emb_sampler_resume()
        #endif
    }

    /// Retrieve profiling samples within the given time range.
    ///
    /// Time values are in `CLOCK_MONOTONIC_RAW` nanoseconds, matching `EmbraceBacktrace` in EmbraceCore.
    ///
    /// Samples are returned in chronological order. The engine does not need to be running.
    /// Samples persist after ``stop()`` is called, until the next
    /// ``start(configuration:storage:paused:)`` that finds the sampler inactive and gets as far as
    /// setting up its backing: an in-memory restart with the same capacity resets the existing buffer,
    /// any other start replaces it, and a file-backed start always creates a new session file. This
    /// happens even if that start then fails (for example `.samplerStartFailed`). A start that returns
    /// before touching the backing (`.busy`, `.faulted`, or `.previousSessionStopping` for a worker
    /// that is not yet reaped) leaves the samples alone. A start that finds the sampler still active (it returns `.alreadyActive`, `.configMismatch`
    /// or `.previousSessionStopping`) leaves the samples alone, though in the rare `.previousSessionStopping`
    /// case where the old worker exits mid-call, about one sample of a session that start stops at once can
    /// be added.
    /// Retrieve what you need before starting again.
    ///
    /// - Note: This method acquires an internal gate using a sleep-based
    ///   spin loop (up to 10ms under contention). It is not suitable for
    ///   hot-path usage. Typical uncontested acquisition is sub-microsecond.
    ///   With only 1 reader, contention will be minimal and rare.
    ///
    /// - Parameters:
    ///   - startTime: Start of the time range (`CLOCK_MONOTONIC_RAW` nanoseconds).
    ///   - endTime: End of the time range (`CLOCK_MONOTONIC_RAW` nanoseconds).
    /// - Returns: A ``RetrieveResult`` indicating the outcome.
    public func retrieveSamples(from startTime: UInt64, through endTime: UInt64) -> RetrieveResult {
        #if os(watchOS)
            return .notStarted
        #else
            if let reason = faultDescription() {
                return .faulted(reason: reason)
            }

            guard acquireBackingGate() else { return .busy }
            defer { releaseBackingGate() }

            guard let ringBuffer, let readBuffer else {
                return .notStarted
            }

            let result = emb_ring_buffer_read_range(ringBuffer, startTime, endTime,
                                                    readBuffer.assumingMemoryBound(to: UInt8.self),
                                                    readBufferSize)

            // Whether the C read returned every record of the range; the parse below can still stop short.
            let readEveryRecord: Bool
            switch result.status {
            case EMB_RING_READ_OK:
                readEveryRecord = !result.stopped_early
            case EMB_RING_READ_TRUNCATED:
                // The output buffer was too small. It is the ring's capacity, so this does not happen.
                readEveryRecord = false
            case EMB_RING_READ_EMPTY:
                return .success(ProfilingResult(samples: [], frames: []), isComplete: true)
            case EMB_RING_READ_RESETTING:
                return .busy
            case EMB_RING_READ_CORRUPT:
                return .corrupt
            case EMB_RING_READ_BAD_ARGS:
                // A NULL buffer or an empty output: both exist above, so this means there is nothing to read.
                return .notStarted
            default:
                // Not a status this build knows: nothing it returned can be trusted.
                return .corrupt
            }

            guard result.record_count > 0 else {
                return .success(ProfilingResult(samples: [], frames: []), isComplete: readEveryRecord)
            }

            let headerSize = MemoryLayout<emb_ring_record_header_t>.size
            let rawBuffer = UnsafeRawPointer(readBuffer)

            // Valid data boundary: only records_offset..records_offset+total_bytes
            // contains data copied from the ring buffer. Checking against
            // readBufferSize would allow reading stale data beyond the copy range.
            let validEnd = Int(result.records_offset) + Int(result.total_bytes)

            // Pass 1: Walk records to count total frames for upfront allocation.
            var totalFrames = 0
            var offset = result.records_offset
            for _ in 0..<result.record_count {
                guard offset + headerSize <= validEnd else { break }
                let header = rawBuffer.load(fromByteOffset: offset, as: emb_ring_record_header_t.self)
                // Defense-in-depth: reject implausibly large frame_count values.
                // The C read path already bounds-checks via record_size > (write_pos -
                // scan_pos), but a corruption check is cheap.
                guard Int(header.frame_count) <= Int(EMB_MAX_STACK_FRAMES) else { break }
                let recordSize = Int(emb_ring_record_size(UInt32(header.frame_count)))
                guard offset + recordSize <= validEnd else { break }
                totalFrames += Int(header.frame_count)
                offset += recordSize
            }

            // Pass 2: Allocate once, then populate.
            var builder = ProfilingResultBuilder(sampleCapacity: result.record_count, frameCapacity: totalFrames)

            offset = result.records_offset
            for _ in 0..<result.record_count {
                guard offset + headerSize <= validEnd else { break }
                let header = rawBuffer.load(fromByteOffset: offset, as: emb_ring_record_header_t.self)
                guard Int(header.frame_count) <= Int(EMB_MAX_STACK_FRAMES) else { break }
                let frameCount = Int(header.frame_count)
                let recordSize = Int(emb_ring_record_size(UInt32(header.frame_count)))
                guard offset + recordSize <= validEnd else { break }

                // Invariant: uintptr_t and UInt are both 8 bytes on all supported
                // platforms (64-bit only). The _Static_assert in emb_ring_buffer.h
                // enforces this at the C layer. This assumingMemoryBound is safe
                // because the ring buffer stores uintptr_t values at this offset.
                let framesPtr = (rawBuffer + offset + headerSize)
                    .assumingMemoryBound(to: UInt.self)
                builder.append(timestamp: header.timestamp_ns,
                               frames: UnsafeBufferPointer(start: framesPtr, count: frameCount),
                               threadState: header.thread_state,
                               flags: header.flags)

                offset += recordSize
            }

            // Each pass stops at an implausible or overrunning record, so fewer samples than records means
            // the parse dropped the rest.
            return .success(builder.build(), isComplete: readEveryRecord && builder.sampleCount == result.record_count)
        #endif
    }

    // Note: ProfilingEngine is a singleton; deinit never runs.
    // If changed to non-singleton, deinit would need to:
    //   1. Call emb_sampler_stop(), then poll emb_sampler_is_active() until
    //      false (with a timeout to avoid unbounded blocking).
    //   2. Call tearDownBacking(), which destroys the store or the in-memory ring buffer (never call
    //      emb_ring_buffer_destroy on a file-backed ring: the store owns it and would free it again)
    //      and frees readBuffer.
    //   3. Deallocate the atomic gate:
    //      gateIsAcquired.deallocate()
}
