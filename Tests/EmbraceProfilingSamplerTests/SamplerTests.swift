//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import XCTest

    final class SamplerTests: XCTestCase {

        // MARK: - Helpers

        /// Create a ring buffer suitable for testing. Caller must destroy.
        private func makeBuffer() -> OpaquePointer {
            let buf = emb_ring_buffer_create(1024 * 1024, nil)
            XCTAssertNotNil(buf)
            return buf!
        }

        override func setUp() {
            super.setUp()
            emb_sampler_reset_for_testing()
        }

        override func tearDown() {
            emb_sampler_stop()
            _ = waitForSamplerToStop()
            emb_sampler_reset_for_testing()
            super.tearDown()
        }

        // MARK: - Validation tests

        func test_start_withNullBuffer_returnsInvalidArgs() {
            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(emb_sampler_start(nil, config, nil), EMB_SAMPLER_START_INVALID_ARGS)
        }

        func test_start_withZeroInterval_returnsInvalidArgs() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 0, min_sampling_interval_ms: 0,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_INVALID_ARGS)
        }

        func test_start_withZeroMaxFrames_returnsInvalidArgs() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 0, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_INVALID_ARGS)
        }

        func test_start_minIntervalExceedsInterval_returnsInvalidArgs() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 200,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_INVALID_ARGS)
        }

        func test_start_zeroMinInterval_returnsInvalidArgs() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 0,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_INVALID_ARGS)
        }

        /// The shared validator enforces the same rules as ProfilingConfiguration's initializer.
        func test_configValidate_enforcesEachRule() {
            func status(interval: UInt32 = 100, minInterval: UInt32 = 10,
                        maxFrames: UInt32 = 128, minFrames: UInt32 = 0) -> emb_sampler_config_status_t {
                var config = emb_sampler_config_t(
                    sampling_interval_ms: interval, min_sampling_interval_ms: minInterval,
                    max_frames: maxFrames, min_frames: minFrames, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
                return emb_sampler_config_validate(&config)
            }

            XCTAssertEqual(emb_sampler_config_validate(nil), EMB_SAMPLER_CONFIG_NULL)
            XCTAssertEqual(status(), EMB_SAMPLER_CONFIG_OK)

            XCTAssertEqual(status(interval: 9, minInterval: 1), EMB_SAMPLER_CONFIG_INTERVAL_TOO_SHORT)
            XCTAssertEqual(status(interval: 10, minInterval: 4), EMB_SAMPLER_CONFIG_OK)

            XCTAssertEqual(status(minInterval: 0), EMB_SAMPLER_CONFIG_MIN_INTERVAL_OUT_OF_RANGE)
            XCTAssertEqual(status(minInterval: 49), EMB_SAMPLER_CONFIG_OK)
            XCTAssertEqual(status(minInterval: 50), EMB_SAMPLER_CONFIG_MIN_INTERVAL_OUT_OF_RANGE,
                "min must be strictly below interval / 2")
            XCTAssertEqual(status(interval: 11, minInterval: 5), EMB_SAMPLER_CONFIG_MIN_INTERVAL_OUT_OF_RANGE,
                "interval / 2 is integer division (11 / 2 == 5)")

            XCTAssertEqual(status(maxFrames: 0), EMB_SAMPLER_CONFIG_MAX_FRAMES_OUT_OF_RANGE)
            XCTAssertEqual(status(maxFrames: 1024), EMB_SAMPLER_CONFIG_OK)
            XCTAssertEqual(status(maxFrames: 1025), EMB_SAMPLER_CONFIG_MAX_FRAMES_OUT_OF_RANGE)

            XCTAssertEqual(status(maxFrames: 8, minFrames: 8), EMB_SAMPLER_CONFIG_OK)
            XCTAssertEqual(status(maxFrames: 8, minFrames: 9), EMB_SAMPLER_CONFIG_MIN_FRAMES_EXCEEDS_MAX)
        }

        func test_start_minFramesAboveMaxFrames_returnsInvalidArgs() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 8, min_frames: 9, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            var err: Int32 = -1
            XCTAssertEqual(emb_sampler_start(buf, config, &err), EMB_SAMPLER_START_INVALID_ARGS)
            XCTAssertEqual(err, 0, "err_out is set only for THREAD_CREATE_FAILED")
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_STOPPED, "a rejected config reverts to STOPPED")
        }

        func test_start_maxFramesExceedingLimit_clamps() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            // C layer clamps max_frames to EMB_MAX_STACK_FRAMES (1024).
            func config(maxFrames: UInt32) -> emb_sampler_config_t {
                emb_sampler_config_t(
                    sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                    max_frames: maxFrames, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            }
            XCTAssertEqual(emb_sampler_start(buf, config(maxFrames: 2000), nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForSamplerRunning())

            // The running session's stored config compares equal to 1024 and to any request it clamps to 1024,
            // and unequal to anything below the limit.
            XCTAssertEqual(emb_sampler_start(buf, config(maxFrames: 1024), nil), EMB_SAMPLER_START_ALREADY_RUNNING)
            XCTAssertEqual(emb_sampler_start(buf, config(maxFrames: 2000), nil), EMB_SAMPLER_START_ALREADY_RUNNING)
            XCTAssertEqual(emb_sampler_start(buf, config(maxFrames: 1023), nil), EMB_SAMPLER_START_CONFIG_MISMATCH)

            // Stop before defer destroys the buffer while the worker is still running.
            emb_sampler_stop()
            _ = waitForSamplerToStop()
        }

        // MARK: - Lifecycle tests

        func test_startStop_lifecycle() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertFalse(emb_sampler_is_active())

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(emb_sampler_is_active())

            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())
            XCTAssertFalse(emb_sampler_is_active())
        }

        func test_start_whenAlreadyRunning_sameConfig_returnsAlreadyRunning() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForSamplerRunning(),
                "Sampler should reach RUNNING state")

            // Idempotent: same config+buffer changes nothing, and says so with ALREADY_RUNNING rather
            // than OK, which only a call that started a fresh session returns.
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_ALREADY_RUNNING)
            XCTAssertTrue(emb_sampler_is_active())

            emb_sampler_stop()
            _ = waitForSamplerToStop()
        }

        func test_start_whenAlreadyRunning_differentConfig_returnsConfigMismatch() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForSamplerRunning(),
                "Sampler should reach RUNNING state")

            // Different config returns CONFIG_MISMATCH.
            let otherConfig = emb_sampler_config_t(
                sampling_interval_ms: 200, min_sampling_interval_ms: 20,
                max_frames: 64, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(emb_sampler_start(buf, otherConfig, nil), EMB_SAMPLER_START_CONFIG_MISMATCH)

            emb_sampler_stop()
            _ = waitForSamplerToStop()
        }

        func test_start_whenAlreadyRunning_differentBuffer_returnsConfigMismatch() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }
            let buf2 = makeBuffer()
            defer { emb_ring_buffer_destroy(buf2) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForSamplerRunning(),
                "Sampler should reach RUNNING state")

            // Same config but different buffer returns CONFIG_MISMATCH.
            XCTAssertEqual(emb_sampler_start(buf2, config, nil), EMB_SAMPLER_START_CONFIG_MISMATCH)

            emb_sampler_stop()
            _ = waitForSamplerToStop()
        }

        /// A start while the previous session is STOPPING returns BUSY, never ALREADY_RUNNING, and once
        /// the worker is reaped the next start is a fresh session and returns OK.
        ///
        /// A paused worker with a 1 s interval sleeps in mach_wait_until after its first tick and only
        /// sees the stop when it wakes, which holds STOPPING open for up to about two seconds (the wake-up
        /// comes up to an interval past its deadline). A stop that lands in
        /// the microseconds between that first tick and the sleep ends STOPPING at once instead, and the
        /// start then wins a fresh session (OK); such a cycle is stopped and retried.
        func test_start_whileStopping_returnsBusy_thenOKOnceReaped() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 1000, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: true, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            var sawBusy = false
            for _ in 0..<5 where !sawBusy {
                XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
                XCTAssertTrue(waitForSamplerRunning())

                emb_sampler_stop()
                let result = emb_sampler_start(buf, config, nil)
                switch result {
                case EMB_SAMPLER_START_BUSY:
                    sawBusy = true
                case EMB_SAMPLER_START_OK:
                    emb_sampler_stop()  // the worker had already exited, so this started a fresh session
                default:
                    XCTFail("Expected BUSY (or OK if the worker had already exited), got \(result.rawValue)")
                }
                XCTAssertTrue(waitForSamplerToStop(timeout: 5.0))
            }
            XCTAssertTrue(sawBusy, "start never caught the sampler in STOPPING")

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)

            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop(timeout: 5.0))
        }

        func test_stop_whenNotRunning_isNoop() {
            // Stop without ever starting (should be a no-op).
            emb_sampler_stop()
            XCTAssertFalse(emb_sampler_is_active())
        }

        func test_isActive_zombieState_triggersCleanupToStopped() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 50, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForSamplerRunning())

            emb_sampler_stop()

            // Wait for the worker thread to exit (ZOMBIE state).
            // Poll get_state() directly. Do NOT use is_active(), which
            // would trigger cleanup and hide the ZOMBIE state.
            _ = waitUntil {
                let state = emb_sampler_get_state()
                return state == EMB_SAMPLER_ZOMBIE || state == EMB_SAMPLER_STOPPED
            }

            // The state should be ZOMBIE (worker exited, not yet reaped).
            // Note: On very fast machines the cleanup may have already been
            // triggered by a preceding is_active() call, so also accept STOPPED.
            let state = emb_sampler_get_state()
            XCTAssertTrue(
                state == EMB_SAMPLER_ZOMBIE || state == EMB_SAMPLER_STOPPED,
                "Expected ZOMBIE or STOPPED after stop, got \(state.rawValue)")

            if state == EMB_SAMPLER_ZOMBIE {
                // Now call is_active() which should trigger cleanup_previous_session.
                XCTAssertFalse(emb_sampler_is_active(),
                    "is_active() should return false after cleanup")
                XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_STOPPED,
                    "State should be STOPPED after is_active() cleans up ZOMBIE")
            }

            // Verify the sampler can restart cleanly after the cleanup.
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            emb_sampler_stop()
            _ = waitForSamplerToStop()
        }

        func test_stop_duringStarting_transitionsCleanly() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            // Rapidly start then stop, trying to catch STARTING state.
            // The worker thread may be in STARTING when stop() is called,
            // exercising the STARTING→STOPPING→ZOMBIE path.
            for _ in 0..<50 {
                let result = emb_sampler_start(buf, config, nil)
                if result == EMB_SAMPLER_START_BUSY {
                    _ = waitForSamplerToStop()
                    continue
                }
                XCTAssertEqual(result, EMB_SAMPLER_START_OK)

                // Stop immediately without waiting for RUNNING.
                emb_sampler_stop()
                _ = waitForSamplerToStop()

                // Verify clean state after each cycle.
                XCTAssertFalse(emb_sampler_is_active())
                XCTAssertNotEqual(emb_sampler_get_state(), EMB_SAMPLER_FAULTED,
                    "Should not fault during STARTING→STOPPING transition")
            }
        }

        // MARK: - State query tests

        func test_getState_stoppedInitially() {
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_STOPPED)
        }

        func test_getState_runningAfterStart() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForSamplerRunning())
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_RUNNING)

            // Stop before defer destroys the buffer while the worker is still running.
            emb_sampler_stop()
            _ = waitForSamplerToStop()
        }

        // MARK: - Fault injection tests

        func test_injectFault_setsStateAndReason() {
            emb_sampler_inject_fault_for_testing("test fault")
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_FAULTED)
            XCTAssertEqual(String(cString: emb_sampler_get_fault_reason()), "test fault")
            XCTAssertEqual(emb_sampler_get_fault_kern_return(), KERN_SUCCESS,
                "A fault that is not a failed Mach call records no kern_return_t")
        }

        func test_faultKernReturn_successWhenNotFaulted() {
            XCTAssertEqual(emb_sampler_get_fault_kern_return(), KERN_SUCCESS)
        }

        func test_faultReason_nilWhenNotFaulted() {
            XCTAssertNil(emb_sampler_get_fault_reason())
        }

        func test_injectFault_withNilReason_setsNoReasonGiven() {
            emb_sampler_inject_fault_for_testing(nil)
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_FAULTED)
            let reason = emb_sampler_get_fault_reason()
            XCTAssertNotNil(reason, "Fault reason should never be NULL")
            XCTAssertEqual(String(cString: reason!), "no reason given")
        }

        func test_start_whenFaulted_returnsFaulted() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            emb_sampler_inject_fault_for_testing("injected")

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_FAULTED)
        }

        func test_stop_whenFaulted_isNoOp() {
            emb_sampler_inject_fault_for_testing("injected")
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_FAULTED)
            emb_sampler_stop()
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_FAULTED,
                "stop() on a faulted sampler must not change state")
        }

        func test_isActive_falseWhenFaulted() {
            emb_sampler_inject_fault_for_testing("injected")
            XCTAssertFalse(emb_sampler_is_active())
        }

        func test_threadSuspendFailure_causesFault() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            // Set main thread to an invalid Mach port. When the worker tries
            // thread_suspend on this dead port, it will fail and fault.
            emb_sampler_set_main_thread_for_testing(mach_port_t(bitPattern: -1), pthread_self())
            defer {
                // Restore valid main thread info for subsequent tests.
                if pthread_main_np() != 0 {
                    let mainMach = pthread_mach_thread_np(pthread_self())
                    emb_sampler_set_main_thread_for_testing(mainMach, pthread_self())
                }
            }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 50, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)

            // Wait for the sampler to fault (worker hits thread_suspend failure).
            XCTAssertTrue(waitUntil { emb_sampler_get_state() == EMB_SAMPLER_FAULTED })

            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_FAULTED,
                "Sampler should enter FAULTED state after thread_suspend fails")
            XCTAssertNotNil(emb_sampler_get_fault_reason(),
                "Fault reason should be set")
            if let reason = emb_sampler_get_fault_reason() {
                XCTAssertEqual(String(cString: reason), "thread_suspend failed",
                    "The reason names the failed call, not a cause the code never checked")
            }
            XCTAssertNotEqual(emb_sampler_get_fault_kern_return(), KERN_SUCCESS,
                "The failed thread_suspend's kern_return_t is recorded")

            // Attempting to restart should return FAULTED.
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_FAULTED,
                "Starting a faulted sampler should return FAULTED")
        }

        /// Fills `buf` exactly with 64-byte records (6 frames; 64 divides every page size), so the oldest
        /// record sits at data offset 0 and the next write must evict it, then gives that record a
        /// frame_count whose record would be larger than the whole ring.
        private func fillAndPoisonOldestHeader(_ buf: OpaquePointer) {
            let capacity = emb_ring_buffer_capacity(buf)
            XCTAssertEqual(capacity % 64, 0)
            let frames = [UInt](repeating: 0xAB, count: 6)
            for i in 0..<(capacity / 64) {
                XCTAssertEqual(ringWrite(buf, UInt64(i + 1), frames, frames.count), EMB_RING_WRITE_OK)
            }
            guard let data = emb_ring_buffer_data_for_testing(buf) else { return XCTFail("no data region") }
            (data + 4).withMemoryRebound(to: UInt16.self, capacity: 1) { $0.pointee = 0xFFFF }
        }

        func test_ringCorruption_faultsWithCorruptionReason() {
            let buf = emb_ring_buffer_create(Int(getpagesize()), nil)!
            defer { emb_ring_buffer_destroy(buf) }
            fillAndPoisonOldestHeader(buf)

            let config = emb_sampler_config_t(
                sampling_interval_ms: 10, min_sampling_interval_ms: 1,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)

            XCTAssertTrue(waitUntil { emb_sampler_get_state() == EMB_SAMPLER_FAULTED })
            XCTAssertEqual(emb_sampler_get_fault_reason().map { String(cString: $0) }, "ring buffer corruption detected")
            XCTAssertEqual(emb_sampler_get_fault_kern_return(), KERN_SUCCESS, "no Mach call failed")
            XCTAssertEqual(testReadRange(buf, 0, UINT64_MAX).count, 0, "the ring dropped everything it could not trust")
        }

        /// A record larger than the ring fails the write, which faults the sampler. The largest record the
        /// sampler writes is 1024 frames (8208 bytes), which fits any real ring on a 16 KB-page device, so
        /// the ring's recorded capacity is shrunk to 1 KB through the test-support accessor to make the
        /// record too large on every page size. The sampled thread is a 700-deep test thread, so its
        /// record is about 5.6 KB.
        func test_ringWriteFailure_faultsWithWriteFailedReason() throws {
            let page = Int(getpagesize())
            let buf = emb_ring_buffer_create(page, nil)!
            defer { emb_ring_buffer_destroy(buf) }

            // Shrink the recorded capacity, and put it back before the buffer is destroyed (destroy
            // unmaps 2 × capacity). This defer runs after the sampler is stopped, below.
            let realCapacity = emb_ring_buffer_capacity(buf)
            let shrunk = emb_ring_buffer_set_capacity_for_testing(buf, 1024)
            defer {
                if shrunk { XCTAssertTrue(emb_ring_buffer_set_capacity_for_testing(buf, realCapacity)) }
            }
            XCTAssertTrue(shrunk, "the test-support mirror of the ring layout no longer matches")
            guard shrunk else { return }

            let thread = try XCTUnwrap(emb_test_thread_create(700))
            defer { emb_test_thread_destroy(thread) }
            let port = emb_test_thread_get_port(thread)
            emb_sampler_set_main_thread_for_testing(port, try XCTUnwrap(pthread_from_mach_thread_np(port)))
            defer { emb_sampler_set_main_thread_for_testing(0, nil) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 10, min_sampling_interval_ms: 1,
                max_frames: UInt32(EMB_MAX_STACK_FRAMES), min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)

            XCTAssertTrue(waitUntil { emb_sampler_get_state() == EMB_SAMPLER_FAULTED })
            XCTAssertEqual(emb_sampler_get_fault_reason().map { String(cString: $0) },
                           "ring buffer write failed (buffer corrupt or misconfigured)")
            XCTAssertEqual(emb_sampler_get_fault_kern_return(), KERN_SUCCESS, "no Mach call failed")

            // The worker has exited on its fault; make sure of it before the capacity is restored.
            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())
        }

        func test_faulted_thenReset_thenStart_succeeds() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            emb_sampler_inject_fault_for_testing("injected")
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_FAULTED)

            XCTAssertTrue(emb_sampler_reset_for_testing())
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_STOPPED)

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)

            // Stop before defer destroys the buffer while the worker is still running.
            emb_sampler_stop()
            _ = waitForSamplerToStop()
        }

        // MARK: - Reset tests

        func test_resetForTesting_fromStopped_returnsTrue() {
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_STOPPED)
            XCTAssertTrue(emb_sampler_reset_for_testing())
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_STOPPED)
        }

        func test_resetForTesting_fromFaulted_returnsTrue() {
            emb_sampler_inject_fault_for_testing("injected")
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_FAULTED)
            XCTAssertTrue(emb_sampler_reset_for_testing())
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_STOPPED)
        }

        func test_resetForTesting_whileRunning_returnsFalse() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForSamplerRunning())

            XCTAssertFalse(emb_sampler_reset_for_testing())
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_RUNNING)

            // Stop before defer destroys the buffer while the worker is still running.
            emb_sampler_stop()
            _ = waitForSamplerToStop()
        }

        // MARK: - Main thread override test

        func test_setMainThread_allowsSamplingTestThread() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            // Create a test thread with a known stack depth.
            guard let testThread = emb_test_thread_create(20) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(testThread) }

            let port = emb_test_thread_get_port(testThread)
            let pth = pthread_from_mach_thread_np(port)
            emb_sampler_set_main_thread_for_testing(port, pth!)

            let config = emb_sampler_config_t(
                sampling_interval_ms: 50, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForRecords(buf, atLeast: 2))
            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())

            // Clear override before assertions (cleanup).
            emb_sampler_set_main_thread_for_testing(0, nil)

            let records = testReadRange(buf, 0, UInt64.max)
            XCTAssertGreaterThanOrEqual(records.count, 2,
                "Should keep the 2 samples waited for above")
            for record in records {
                XCTAssertGreaterThanOrEqual(record.frame_count, 15,
                    "Samples redirected to the 20-deep test thread should have ≥15 frames")
                XCTAssertEqual(record.flags & UInt8(EMB_RECORD_FLAG_EXTERNALLY_SUSPENDED), 0,
                    "nothing else suspends the test thread here")
            }
        }

        /// A thread something else already holds suspended (a GC, another profiler) is still sampled,
        /// and every such sample carries the externally-suspended flag. Mach suspend counts nest, so the
        /// sampler's own suspend and resume leave the outside suspension in place.
        func test_externallySuspendedThread_isSampledAndFlagged() throws {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }
            let testThread = try XCTUnwrap(emb_test_thread_create(20))
            defer { emb_test_thread_destroy(testThread) }

            let port = emb_test_thread_get_port(testThread)
            let pth = try XCTUnwrap(pthread_from_mach_thread_np(port))
            emb_sampler_set_main_thread_for_testing(port, pth)
            defer { emb_sampler_set_main_thread_for_testing(0, nil) }

            XCTAssertEqual(thread_suspend(port), KERN_SUCCESS)
            // The drift floor must stay under half the interval (emb_sampler_config_validate).
            let config = emb_sampler_config_t(
                sampling_interval_ms: 50, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            let gotRecords = waitForRecords(buf, atLeast: 3)
            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())

            var info = thread_basic_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
            let infoResult = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                }
            }
            XCTAssertEqual(thread_resume(port), KERN_SUCCESS)  // before any assertion can return early
            XCTAssertEqual(infoResult, KERN_SUCCESS)
            XCTAssertEqual(info.suspend_count, 1, "the sampler's suspends and resumes must balance")

            XCTAssertTrue(gotRecords)
            let records = testReadRange(buf, 0, UInt64.max)
            XCTAssertGreaterThanOrEqual(records.count, 3)
            for record in records {
                XCTAssertNotEqual(record.flags & UInt8(EMB_RECORD_FLAG_EXTERNALLY_SUSPENDED), 0)
                XCTAssertGreaterThanOrEqual(record.frame_count, 15, "a suspended thread's stack is still walked")
            }
        }

        // MARK: - Sampling verification

        func test_capturesSamplesAtExpectedRate() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            // 10 Hz sampling: one record every 100 ms. The rate is read from the records' own
            // timestamps, not from a count after a wall-clock sleep, so a slow runner that fits fewer
            // samples into a second does not fail it.
            let intervalNs: UInt64 = 100_000_000
            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForRecords(buf, atLeast: 6), "Expected six samples within the timeout")
            emb_sampler_stop()
            _ = waitForSamplerToStop()

            let timestamps = testReadRange(buf, 0, UInt64.max).map { $0.timestamp_ns }
            guard timestamps.count >= 6 else {
                return XCTFail("Expected at least 6 samples, got \(timestamps.count)")
            }
            // The deadlines are one interval apart and each wake-up comes up to 100 ms past its own
            // (SA-18), so single gaps range from 10 to 200 ms, but the first sample is immediate and
            // the mean over the span is within 100 ms / (count - 1) above the interval; a loaded
            // runner only lengthens it, hence the wide upper bound.
            let mean = (timestamps.last! - timestamps.first!) / UInt64(timestamps.count - 1)
            XCTAssertGreaterThanOrEqual(mean, intervalNs * 8 / 10,
                "Mean gap \(mean) ns is well below the 100 ms interval")
            XCTAssertLessThanOrEqual(mean, intervalNs * 3,
                "Mean gap \(mean) ns is far above the 100 ms interval")
        }

        func test_wakeUpsAreJittered_andKeepTheFloor() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            // 10 ms with a 1 ms floor: each wake-up comes up to 10 ms past its deadline, so gaps
            // spread over 1-20 ms with a standard deviation near 4 ms. A worker that wakes on time
            // (realtime, the default) has one in the tens of microseconds, and never a gap far below
            // the interval.
            let config = emb_sampler_config_t(
                sampling_interval_ms: 10, min_sampling_interval_ms: 1,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForRecords(buf, atLeast: 80), "Expected 80 samples within the timeout")
            emb_sampler_stop()
            _ = waitForSamplerToStop()

            let timestamps = testReadRange(buf, 0, UInt64.max).map { Double($0.timestamp_ns) / 1e6 }
            guard timestamps.count >= 80 else {
                return XCTFail("Expected at least 80 samples, got \(timestamps.count)")
            }
            let gaps = zip(timestamps.dropFirst(), timestamps).map { $0.0 - $0.1 }
            let mean = gaps.reduce(0, +) / Double(gaps.count)
            let deviation = (gaps.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(gaps.count)).squareRoot()
            XCTAssertGreaterThan(deviation, 1.5, "gaps barely vary (sd \(deviation) ms): the wake-ups are not jittered")
            // One gap in eight is under 5 ms, so 79 gaps all above it happen about once in 40,000 runs;
            // without jitter, none would be under it.
            XCTAssertLessThan(gaps.min() ?? .infinity, 5, "no gap is far below the 10 ms interval: the wake-ups are not jittered")
            // Wake-ups are at least the floor apart; the sample's timestamp is read a few us after waking.
            XCTAssertGreaterThanOrEqual(gaps.min() ?? 0, 0.9, "a gap of \(gaps.min() ?? 0) ms is below the 1 ms floor")
        }

        // MARK: - Stress / edge cases

        func test_repeatedStartStop_noLeaks() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 50, min_sampling_interval_ms: 10,
                max_frames: 64, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            for _ in 0..<50 {
                // start() may return BUSY if the previous session is still
                // stopping. Poll until it succeeds.
                var result: emb_sampler_start_result_t
                repeat {
                    result = emb_sampler_start(buf, config, nil)
                    if result == EMB_SAMPLER_START_BUSY {
                        // timed-wait: retry interval while the previous session is reaped.
                        Thread.sleep(forTimeInterval: 0.001)
                    }
                } while result == EMB_SAMPLER_START_BUSY
                XCTAssertEqual(result, EMB_SAMPLER_START_OK)

                // timed-wait: lets the worker run a tick or so; nothing is asserted about the window.
                Thread.sleep(forTimeInterval: 0.01)
                emb_sampler_stop()
                XCTAssertTrue(waitForSamplerToStop())
            }
        }

        // MARK: - Long-running session

        func test_longRunningSession_noCorruption() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            // Run at 100 Hz until 100 samples are in, about a second.
            let config = emb_sampler_config_t(
                sampling_interval_ms: 10, min_sampling_interval_ms: 4,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForRecords(buf, atLeast: 100, timeout: 10))
            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())

            let records = testReadRange(buf, 0, UInt64.max)

            XCTAssertGreaterThanOrEqual(records.count, 100,
                "Expected at least the 100 samples seen while running, got \(records.count)")

            // Timestamps must be strictly increasing.
            for i in 1..<records.count {
                XCTAssertGreaterThan(
                    records[i].timestamp_ns,
                    records[i - 1].timestamp_ns,
                    "Timestamps must be strictly increasing at index \(i)")
            }

            // Every sample must have at least one frame.
            for (i, record) in records.enumerated() {
                XCTAssertGreaterThan(record.frame_count, 0,
                    "Sample \(i) should have at least one frame")
            }

            // Verify the sampler didn't fault during the long run.
            XCTAssertNotEqual(emb_sampler_get_state(), EMB_SAMPLER_FAULTED,
                "Sampler should not fault during a long-running session")
        }

        // MARK: - Multiple start/collect/stop cycles

        func test_multipleStartCollectStopCycles() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 50, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            for cycle in 0..<5 {
                // Reset the ring buffer between cycles so each starts clean.
                XCTAssertTrue(emb_ring_buffer_reset(buf),
                    "Cycle \(cycle): buffer reset should succeed")

                // Start, run, stop.
                var result: emb_sampler_start_result_t
                repeat {
                    result = emb_sampler_start(buf, config, nil)
                    if result == EMB_SAMPLER_START_BUSY {
                        // timed-wait: retry interval while the previous session is reaped.
                        Thread.sleep(forTimeInterval: 0.001)
                    }
                } while result == EMB_SAMPLER_START_BUSY
                XCTAssertEqual(result, EMB_SAMPLER_START_OK,
                    "Cycle \(cycle): start should succeed")

                XCTAssertTrue(waitForRecords(buf, atLeast: 3),
                    "Cycle \(cycle): should capture samples")
                emb_sampler_stop()
                XCTAssertTrue(waitForSamplerToStop(),
                    "Cycle \(cycle): stop should complete")

                // Collect and verify.
                let records = testReadRange(buf, 0, UInt64.max)
                XCTAssertGreaterThan(records.count, 0,
                    "Cycle \(cycle): should have captured samples")

                for i in 1..<records.count {
                    XCTAssertGreaterThan(
                        records[i].timestamp_ns,
                        records[i - 1].timestamp_ns,
                        "Cycle \(cycle): timestamps must increase at index \(i)")
                }
            }
        }

        // MARK: - Main thread resolution

        func test_start_afterCacheClear_resolvesFromMainThread() {
            // This test verifies that emb_sampler_start can re-resolve
            // main thread info after the cache is cleared.
            // Only meaningful when running on the main thread.
            guard pthread_main_np() != 0 else {
                // Not on main thread; skip (some test runners use background threads).
                return
            }

            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            // Clear the cached main thread info.
            emb_sampler_set_main_thread_for_testing(0, nil)
            defer {
                // Restore: re-cache from main thread so subsequent tests work.
                if pthread_main_np() != 0 {
                    let mainMach = pthread_mach_thread_np(pthread_self())
                    emb_sampler_set_main_thread_for_testing(mainMach, pthread_self())
                }
            }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            // Start from main thread should re-resolve and succeed.
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)

            emb_sampler_stop()
            _ = waitForSamplerToStop()
        }

        func test_start_fromNonMainThread_withoutCache_returnsNoMainThread() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            // Clear the cached main thread info.
            emb_sampler_set_main_thread_for_testing(0, nil)
            defer {
                // Restore cache for subsequent tests.
                if pthread_main_np() != 0 {
                    let mainMach = pthread_mach_thread_np(pthread_self())
                    emb_sampler_set_main_thread_for_testing(mainMach, pthread_self())
                }
            }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 100, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            // Start from a background thread without cache should fail.
            let group = DispatchGroup()
            var bgResult: emb_sampler_start_result_t = EMB_SAMPLER_START_OK
            group.enter()
            DispatchQueue.global().async {
                bgResult = emb_sampler_start(buf, config, nil)
                group.leave()
            }
            group.wait()

            XCTAssertEqual(bgResult, EMB_SAMPLER_START_NO_MAIN_THREAD,
                "Start from non-main thread without cached main thread should fail")
        }

        // MARK: - Pause/resume tests

        func test_pause_beforeStart_returnsFalse() {
            XCTAssertFalse(emb_sampler_pause())
            XCTAssertFalse(emb_sampler_is_paused())
        }

        func test_resume_beforeStart_returnsFalse() {
            XCTAssertFalse(emb_sampler_resume())
        }

        func test_pause_resume_whileRunning_togglesFlag() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 50, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil,
                start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForSamplerRunning())
            XCTAssertFalse(emb_sampler_is_paused())

            XCTAssertTrue(emb_sampler_pause())
            XCTAssertTrue(emb_sampler_is_paused())

            XCTAssertTrue(emb_sampler_resume())
            XCTAssertFalse(emb_sampler_is_paused())

            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())
        }

        func test_startPaused_writesNoSamples() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 50, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil,
                start_paused: true, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForSamplerRunning())
            XCTAssertTrue(emb_sampler_is_paused())

            // timed-wait: a window of several sampling intervals in which no record may be written.
            Thread.sleep(forTimeInterval: 0.25)

            let records = testReadRange(buf, 0, UInt64.max)
            XCTAssertEqual(records.count, 0,
                "No records should be written while start-paused")

            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())
        }

        func test_pause_stopsSampleWrites() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 50, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil,
                start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForSamplerRunning())
            XCTAssertTrue(waitForRecords(buf, atLeast: 2))

            XCTAssertTrue(emb_sampler_pause())
            guard let baseline = settledRecordCount(buf) else {
                return XCTFail("the record count never settled after pause")
            }
            XCTAssertGreaterThan(baseline, 0)

            // timed-wait: a window in which no record may be written.
            Thread.sleep(forTimeInterval: 0.25)
            let afterPause = testReadRange(buf, 0, UInt64.max).count
            XCTAssertEqual(afterPause, baseline,
                "Sample count must not grow while paused")

            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())
        }

        func test_resetForTesting_clearsPauseFlag() {
            let buf = makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }

            let config = emb_sampler_config_t(
                sampling_interval_ms: 50, min_sampling_interval_ms: 10,
                max_frames: 128, min_frames: 0, fallback_walker: nil,
                start_paused: true, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForSamplerRunning())
            XCTAssertTrue(emb_sampler_is_paused())

            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())

            XCTAssertTrue(emb_sampler_reset_for_testing())
            XCTAssertFalse(emb_sampler_is_paused(),
                "reset_for_testing must clear the pause flag")
        }
    }

#endif
