//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    @testable import EmbraceProfiling
    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import Foundation

    /// Test-only helpers shared by the profiling test targets (`EmbraceProfilingTests` and
    /// `EmbraceProfilingStressTests`). A regular target, so it can be imported by both; it reaches the
    /// engine's internals through `@testable import`, which needs a build with testability enabled, as
    /// every test build has.
    extension ProfilingEngine {

        /// TEST-ONLY: Allocate the ring buffer without starting the sampler.
        /// Allows writing synthetic data via ``writeSampleForTesting(timestamp:frames:)``
        /// then reading via ``retrieveSamples(from:through:)``.
        /// Acquires the backing gate. Returns false on allocation failure or gate contention.
        public func allocateBufferForTesting(
            configuration: ProfilingConfiguration = .default
        ) -> Bool {
            guard acquireBackingGate() else { return false }
            defer { releaseBackingGate() }

            guard !emb_sampler_is_active() else { return false }

            // Reuse an in-memory ring of the same capacity; otherwise replace whatever backing exists.
            if let existing = ringBuffer, let session = activeSession, session.storage == .inMemory,
                session.configuration.bufferCapacityBytes == configuration.bufferCapacityBytes
            {
                guard emb_ring_buffer_reset(existing) else { return false }
            } else {
                tearDownBacking()
                guard setUpInMemoryBuffer(configuration: configuration) == nil else { return false }
            }

            activeSession = ActiveSession(configuration: configuration, storage: .inMemory, paused: false)
            return true
        }

        /// TEST-ONLY: Whether ``state`` is `.faulted`, whatever the reason.
        public var isFaultedForTesting: Bool {
            if case .faulted = state { return true }
            return false
        }

        /// TEST-ONLY: Write a synthetic sample directly to the ring buffer.
        /// Buffer must have been allocated (via ``allocateBufferForTesting(configuration:)`` or ``start(configuration:storage:paused:)``).
        /// Does NOT acquire the gate. Caller must ensure no concurrent access.
        public func writeSampleForTesting(
            timestamp: UInt64,
            frames: [UInt],
            threadState: UInt8 = 0,
            flags: UInt8 = 0
        ) -> Bool {
            guard let ringBuffer else { return false }

            return frames.withUnsafeBufferPointer { buf in
                guard let baseAddress = buf.baseAddress else { return false }
                return baseAddress.withMemoryRebound(to: uintptr_t.self, capacity: frames.count) { ptr in
                    emb_ring_buffer_write(ringBuffer, timestamp, ptr, frames.count, threadState, flags)
                        == EMB_RING_WRITE_OK
                }
            }
        }

        /// TEST-ONLY: Reset the engine to a clean initial state.
        /// Stops sampler if active (with polling wait), tears down the backing (ring buffer or
        /// store, and the read buffer), resets C sampler state, and re-caches the real main thread
        /// as the sampler's target (a test may have cleared it or pointed it at a test thread).
        /// Acquires the backing gate. Also clears the sampler's race hooks; a worker a hook is holding
        /// must be released by its test first.
        public func resetForTesting() {
            emb_sampler_set_start_hook_for_testing(nil)
            emb_sampler_set_worker_starting_hook_for_testing(nil)
            emb_sampler_stop()

            let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 5_000_000_000
            while emb_sampler_is_active() {
                if clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadline { break }
                // timed-wait: the poll interval; the loop ends as soon as the sampler is inactive.
                usleep(1000)
            }

            guard !emb_sampler_is_active() else {
                preconditionFailure("resetForTesting: sampler still active after 5s timeout")
            }

            // Best-effort gate acquisition: if it times out we still clean up
            // since we've already stopped the sampler.
            let gateAcquired = acquireBackingGate()

            tearDownBacking()

            emb_sampler_reset_for_testing()
            Self.recacheMainThreadForTesting()

            if gateAcquired {
                releaseBackingGate()
            }
        }

        /// TEST-ONLY: Point the sampler's cached main-thread port back at the real main thread,
        /// resolving it on the main thread. Call only while the sampler is inactive.
        public static func recacheMainThreadForTesting() {
            let recache = {
                let main = pthread_self()
                emb_sampler_set_main_thread_for_testing(pthread_mach_thread_np(main), main)
            }
            if Thread.isMainThread {
                recache()
            } else {
                DispatchQueue.main.sync(execute: recache)
            }
        }
    }
#endif
