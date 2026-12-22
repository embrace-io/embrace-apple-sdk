//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import XCTest

    /// The worker's scheduling (DECISIONS.md SA-17): the caller's choice in emb_sampler_config_t.worker_policy,
    /// realtime by default, the fallback to USER_INTERACTIVE when the kernel refuses realtime, and what the worker
    /// reports in emb_sampler_stats_t. Every run samples a test thread (redirected with
    /// emb_sampler_set_main_thread_for_testing).
    final class SamplerWorkerPolicyTests: XCTestCase {

        private func config(_ policy: emb_sampler_worker_policy_t) -> emb_sampler_config_t {
            emb_sampler_config_t(
                sampling_interval_ms: 10, min_sampling_interval_ms: 2,
                max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: policy)
        }

        private var thread: OpaquePointer?

        override func setUp() {
            super.setUp()
            emb_sampler_reset_for_testing()
        }

        override func tearDown() {
            emb_sampler_stop()
            _ = waitForSamplerToStop()
            emb_sampler_set_main_thread_for_testing(0, nil)
            emb_sampler_reset_for_testing()
            if let thread { emb_test_thread_destroy(thread) }
            thread = nil
            super.tearDown()
        }

        private func stats() -> emb_sampler_stats_t {
            var out = emb_sampler_stats_t()
            emb_sampler_get_stats(&out)
            return out
        }

        private func realtimeParameters() -> (period: UInt64, computation: UInt64, constraint: UInt64) {
            var period: UInt64 = 0
            var computation: UInt64 = 0
            var constraint: UInt64 = 0
            emb_sampler_get_worker_realtime_parameters_for_testing(&period, &computation, &constraint)
            return (period, computation, constraint)
        }

        /// Points the sampler at a test thread, created once per test.
        private func useTestThread() throws {
            let current = try thread ?? XCTUnwrap(emb_test_thread_create(20))
            thread = current
            let port = emb_test_thread_get_port(current)
            emb_sampler_set_main_thread_for_testing(port, try XCTUnwrap(pthread_from_mach_thread_np(port)))
        }

        /// Runs a session under `policy` until the buffer holds `records` records, then stops it and waits for
        /// the worker to be joined. Returns the stats read after the join, and the record count.
        private func run(_ policy: emb_sampler_worker_policy_t, records: Int = 5) throws -> (stats: emb_sampler_stats_t, records: Int) {
            let buf = try XCTUnwrap(emb_ring_buffer_create(1024 * 1024, nil))
            defer { emb_ring_buffer_destroy(buf) }
            try useTestThread()

            XCTAssertEqual(emb_sampler_start(buf, config(policy), nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForRecords(buf, atLeast: records), "the worker samples under policy \(policy.rawValue)")
            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())
            return (stats(), testReadRange(buf, 0, UInt64.max).count)
        }

        /// A realtime request (DEFAULT or REALTIME) ran realtime, or, where the kernel refused it, fell back to
        /// USER_INTERACTIVE and said why. Either way the parameters follow the 10 ms interval.
        private func assertRealtimeOrFallback(_ s: emb_sampler_stats_t, file: StaticString = #filePath, line: UInt = #line) {
            if s.worker_realtime_kern_return == KERN_SUCCESS {
                XCTAssertEqual(s.worker_policy_applied, EMB_SAMPLER_WORKER_POLICY_REALTIME, file: file, line: line)
                XCTAssertNotEqual(s.worker_realtime_at_exit, 0, "the worker read its scheduling back as it exited", file: file, line: line)
            } else {
                XCTAssertEqual(s.worker_policy_applied, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE, file: file, line: line)
                XCTAssertEqual(s.worker_realtime_at_exit, 0, file: file, line: line)
                XCTAssertEqual(s.worker_realtime_demoted_samples, 0, file: file, line: line)
            }
            print(
                "SAMPLER_WORKER_POLICY realtime kr=\(s.worker_realtime_kern_return) applied=\(s.worker_policy_applied.rawValue)"
                    + " atExit=\(s.worker_realtime_at_exit) demoted=\(s.worker_realtime_demoted_samples)")
            let rt = realtimeParameters()
            XCTAssertEqual(rt.period, 10_000_000, "the sampling interval", file: file, line: line)
            XCTAssertEqual(rt.computation, 500_000, file: file, line: line)
            XCTAssertEqual(rt.constraint, 1_000_000, file: file, line: line)
        }

        func test_beforeAnyStart_nothingIsRecorded() {
            let s = stats()
            XCTAssertEqual(s.worker_policy_requested, EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(s.worker_policy_applied, EMB_SAMPLER_WORKER_POLICY_DEFAULT, "nothing applied")
            XCTAssertEqual(s.worker_realtime_kern_return, KERN_SUCCESS)
            XCTAssertEqual(s.worker_realtime_at_exit, 0)
            XCTAssertEqual(s.worker_realtime_demoted_samples, 0)
        }

        func test_zeroedConfig_asksForTheDefault() {
            XCTAssertEqual(emb_sampler_config_t().worker_policy, EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(EMB_SAMPLER_WORKER_POLICY_DEFAULT.rawValue, 0)
        }

        func test_validate_rejectsAnUnknownPolicy() throws {
            for policy in [EMB_SAMPLER_WORKER_POLICY_DEFAULT, EMB_SAMPLER_WORKER_POLICY_REALTIME, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE] {
                var c = config(policy)
                XCTAssertEqual(emb_sampler_config_validate(&c), EMB_SAMPLER_CONFIG_OK, "\(policy.rawValue)")
            }
            var unknown = config(emb_sampler_worker_policy_t(rawValue: 3))
            XCTAssertEqual(emb_sampler_config_validate(&unknown), EMB_SAMPLER_CONFIG_WORKER_POLICY_UNKNOWN)

            let buf = try XCTUnwrap(emb_ring_buffer_create(1024 * 1024, nil))
            defer { emb_ring_buffer_destroy(buf) }
            XCTAssertEqual(emb_sampler_start(buf, unknown, nil), EMB_SAMPLER_START_INVALID_ARGS)
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_STOPPED)
        }

        func test_default_isRealtime() throws {
            let result = try run(EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(result.stats.worker_policy_requested, EMB_SAMPLER_WORKER_POLICY_DEFAULT, "recorded as given")
            assertRealtimeOrFallback(result.stats)
        }

        func test_realtime_isApplied() throws {
            let result = try run(EMB_SAMPLER_WORKER_POLICY_REALTIME)
            XCTAssertEqual(result.stats.worker_policy_requested, EMB_SAMPLER_WORKER_POLICY_REALTIME)
            assertRealtimeOrFallback(result.stats)
        }

        func test_interactive_isApplied() throws {
            let result = try run(EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
            XCTAssertEqual(result.stats.worker_policy_requested, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
            XCTAssertEqual(result.stats.worker_policy_applied, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
            XCTAssertEqual(result.stats.worker_realtime_kern_return, KERN_SUCCESS)
            XCTAssertEqual(result.stats.worker_realtime_at_exit, 0, "no realtime, nothing read at exit")
            XCTAssertEqual(result.stats.worker_realtime_demoted_samples, 0)
            XCTAssertEqual(realtimeParameters().period, 0, "no realtime parameters unless realtime was asked for")
        }

        /// The kernel refusing realtime leaves the worker at USER_INTERACTIVE, not at the creating thread's QoS,
        /// and records the refusal; the worker still samples.
        func test_refusedRealtime_fallsBackToInteractive() throws {
            emb_sampler_set_worker_realtime_refusal_for_testing(KERN_INVALID_ARGUMENT)
            for policy in [EMB_SAMPLER_WORKER_POLICY_DEFAULT, EMB_SAMPLER_WORKER_POLICY_REALTIME] {
                let result = try run(policy)
                XCTAssertEqual(result.stats.worker_policy_requested, policy)
                XCTAssertEqual(result.stats.worker_policy_applied, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
                XCTAssertEqual(result.stats.worker_realtime_kern_return, KERN_INVALID_ARGUMENT)
                XCTAssertEqual(result.stats.worker_realtime_at_exit, 0)
                XCTAssertEqual(result.stats.worker_realtime_demoted_samples, 0)
                XCTAssertGreaterThanOrEqual(result.records, 5)
            }
        }

        /// The policy is the session's: starting with another while one runs is a config mismatch that leaves the
        /// running session's alone, and the next start applies its own config's.
        func test_policyIsChosenPerSession() throws {
            let buf = try XCTUnwrap(emb_ring_buffer_create(1024 * 1024, nil))
            defer { emb_ring_buffer_destroy(buf) }
            try useTestThread()

            XCTAssertEqual(emb_sampler_start(buf, config(EMB_SAMPLER_WORKER_POLICY_INTERACTIVE), nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForRecords(buf, atLeast: 2))
            XCTAssertEqual(emb_sampler_start(buf, config(EMB_SAMPLER_WORKER_POLICY_DEFAULT), nil), EMB_SAMPLER_START_CONFIG_MISMATCH)
            XCTAssertEqual(emb_sampler_start(buf, config(EMB_SAMPLER_WORKER_POLICY_INTERACTIVE), nil), EMB_SAMPLER_START_ALREADY_RUNNING)
            XCTAssertEqual(stats().worker_policy_requested, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
            XCTAssertEqual(stats().worker_policy_applied, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())

            let next = try run(EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(next.stats.worker_policy_requested, EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            assertRealtimeOrFallback(next.stats)
        }

        /// The scheduling fields follow the counters: kept after a stop, reset by the next start.
        func test_schedulingFields_resetOnStart_keptAfterStop() throws {
            let first = try run(EMB_SAMPLER_WORKER_POLICY_REALTIME)
            let kept = stats()
            XCTAssertEqual(kept.worker_policy_requested, first.stats.worker_policy_requested)
            XCTAssertEqual(kept.worker_policy_applied, first.stats.worker_policy_applied)
            XCTAssertEqual(kept.worker_realtime_at_exit, first.stats.worker_realtime_at_exit)

            let second = try run(EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
            XCTAssertEqual(second.stats.worker_policy_applied, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
            XCTAssertEqual(second.stats.worker_realtime_at_exit, 0, "the realtime session's reading is gone")
            XCTAssertEqual(second.stats.worker_realtime_demoted_samples, 0)
            XCTAssertEqual(realtimeParameters().period, 0)
        }

        func test_reset_clearsTheRefusalAndTheRecord() throws {
            emb_sampler_set_worker_realtime_refusal_for_testing(KERN_FAILURE)
            XCTAssertEqual(try run(EMB_SAMPLER_WORKER_POLICY_DEFAULT).stats.worker_realtime_kern_return, KERN_FAILURE)
            XCTAssertTrue(emb_sampler_reset_for_testing())
            XCTAssertEqual(stats().worker_policy_applied, EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertEqual(stats().worker_realtime_kern_return, KERN_SUCCESS)

            let result = try run(EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            XCTAssertNotEqual(result.stats.worker_realtime_kern_return, KERN_FAILURE, "the refusal was cleared")
            assertRealtimeOrFallback(result.stats)
        }
    }
#endif
