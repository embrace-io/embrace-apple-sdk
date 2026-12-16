//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    @testable import EmbraceProfiling
    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport

    extension ProfilingEngine {

        /// TEST-ONLY: Allocate the ring buffer without starting the sampler.
        /// Allows writing synthetic data via ``writeSampleForTesting(timestamp:frames:)``
        /// then reading via ``retrieveSamples(from:through:)``.
        /// Acquires the backing gate. Returns false on allocation failure or gate contention.
        func allocateBufferForTesting(
            configuration: ProfilingConfiguration = .default
        ) -> Bool {
            guard acquireBackingGate() else { return false }
            defer { releaseBackingGate() }

            guard !emb_sampler_is_active() else { return false }

            // Tear down any existing buffer if capacity changed.
            if let existing = ringBuffer {
                if configuration.bufferCapacityBytes == activeSession?.configuration.bufferCapacityBytes {
                    if !emb_ring_buffer_reset(existing) {
                        return false
                    }
                } else {
                    emb_ring_buffer_destroy(existing)
                    if let ptr = readBuffer { free(ptr) }
                    ringBuffer = nil
                    readBuffer = nil
                    readBufferSize = 0
                }
            }

            if ringBuffer == nil {
                guard let buffer = emb_ring_buffer_create(Int(configuration.bufferCapacityBytes), nil) else {
                    return false
                }
                ringBuffer = buffer

                let capacity = emb_ring_buffer_capacity(buffer)
                guard let newReadBuffer = malloc(capacity) else {
                    emb_ring_buffer_destroy(buffer)
                    ringBuffer = nil
                    return false
                }
                readBuffer = UnsafeMutableRawPointer(newReadBuffer)
                readBufferSize = capacity
            }

            activeSession = ActiveSession(configuration: configuration, storage: .inMemory, paused: false)
            return true
        }

        /// TEST-ONLY: Whether ``state`` is `.faulted`, whatever the reason.
        var isFaultedForTesting: Bool {
            if case .faulted = state { return true }
            return false
        }

        /// TEST-ONLY: Write a synthetic sample directly to the ring buffer.
        /// Buffer must have been allocated (via ``allocateBufferForTesting(configuration:)`` or ``start(configuration:storage:paused:)``).
        /// Does NOT acquire the gate. Caller must ensure no concurrent access.
        func writeSampleForTesting(timestamp: UInt64, frames: [UInt],
                                   threadState: UInt8 = 0, flags: UInt8 = 0) -> Bool {
            guard let ringBuffer else { return false }

            return frames.withUnsafeBufferPointer { buf in
                guard let baseAddress = buf.baseAddress else { return false }
                return baseAddress.withMemoryRebound(to: uintptr_t.self, capacity: frames.count) { ptr in
                    emb_ring_buffer_write(ringBuffer, timestamp, ptr, frames.count,
                                          threadState, flags) == EMB_RING_WRITE_OK
                }
            }
        }

        /// TEST-ONLY: Reset the engine to a clean initial state.
        /// Stops sampler if active (with polling wait), destroys ring buffer,
        /// deallocates read buffer, resets C sampler state.
        /// Acquires the backing gate.
        func resetForTesting() {
            emb_sampler_stop()

            let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 5_000_000_000
            while emb_sampler_is_active() {
                if clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadline { break }
                usleep(1000)
            }

            guard !emb_sampler_is_active() else {
                preconditionFailure("resetForTesting: sampler still active after 5s timeout")
            }

            // Best-effort gate acquisition: if it times out we still clean up
            // since we've already stopped the sampler.
            let gateAcquired = acquireBackingGate()

            if let s = store {
                emb_profile_store_destroy(s)  // frees the attached ring-buffer wrapper + unmaps
                store = nil
                ringBuffer = nil
            } else if let rb = ringBuffer {
                emb_ring_buffer_destroy(rb)
                ringBuffer = nil
            }
            if let rb = readBuffer {
                free(rb)
                readBuffer = nil
            }
            readBufferSize = 0
            activeSession = nil
            activeSessionFileName = nil

            emb_sampler_reset_for_testing()

            if gateAcquired {
                releaseBackingGate()
            }
        }
    }
#endif
