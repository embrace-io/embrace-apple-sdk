//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import XCTest

    /// The worker's scheduling (DECISIONS.md SA-17): USER_INTERACTIVE by default, and the TEST-ONLY switch to
    /// another policy, which the next start's worker applies, reports back, and samples under. Every run samples
    /// a test thread (redirected with emb_sampler_set_main_thread_for_testing).
    final class SamplerWorkerPolicyTests: XCTestCase {

        private let config = emb_sampler_config_t(
            sampling_interval_ms: 10, min_sampling_interval_ms: 2,
            max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false)

        override func setUp() {
            super.setUp()
            emb_sampler_reset_for_testing()
        }

        override func tearDown() {
            emb_sampler_stop()
            _ = waitForSamplerToStop()
            emb_sampler_set_main_thread_for_testing(0, nil)
            emb_sampler_reset_for_testing()
            super.tearDown()
        }

        private struct Status: Equatable {
            var requested: Int32
            var applied: Int32
            var realtimeKr: Int32
            var realtimeAtExit: Int32
        }

        private func status() -> Status {
            var out = Status(requested: 0, applied: 0, realtimeKr: 0, realtimeAtExit: 0)
            emb_sampler_get_worker_policy_for_testing(&out.requested, &out.applied, &out.realtimeKr, &out.realtimeAtExit)
            return out
        }

        /// Runs a session on a test thread under `policy` until the buffer holds `records` records, then stops it
        /// and waits for the worker to be joined. Returns the status read after the join, and the record count.
        private func run(_ policy: Int32, records: Int = 5) throws -> (status: Status, records: Int) {
            let buf = try XCTUnwrap(emb_ring_buffer_create(1024 * 1024, nil))
            defer { emb_ring_buffer_destroy(buf) }
            let thread = try XCTUnwrap(emb_test_thread_create(20))
            defer { emb_test_thread_destroy(thread) }
            let port = emb_test_thread_get_port(thread)
            let pth = try XCTUnwrap(pthread_from_mach_thread_np(port))
            emb_sampler_set_main_thread_for_testing(port, pth)

            XCTAssertTrue(emb_sampler_set_worker_policy_for_testing(policy))
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForRecords(buf, atLeast: records), "the worker samples under policy \(policy)")
            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())
            return (status(), testReadRange(buf, 0, UInt64.max).count)
        }

        func test_beforeAnyStart_nothingIsRecorded() {
            XCTAssertEqual(
                status(),
                Status(requested: EMB_SAMPLER_WORKER_POLICY_NONE, applied: EMB_SAMPLER_WORKER_POLICY_NONE, realtimeKr: KERN_SUCCESS, realtimeAtExit: -1))
        }

        func test_set_rejectsAnUnknownPolicy() {
            XCTAssertFalse(emb_sampler_set_worker_policy_for_testing(3))
            XCTAssertFalse(emb_sampler_set_worker_policy_for_testing(-2))
            XCTAssertTrue(emb_sampler_set_worker_policy_for_testing(EMB_SAMPLER_WORKER_POLICY_NONE), "NONE clears the override")
        }

        func test_default_isInteractive() throws {
            let result = try run(EMB_SAMPLER_WORKER_POLICY_NONE)
            XCTAssertEqual(result.status.requested, EMB_SAMPLER_WORKER_POLICY_NONE, "no override")
            XCTAssertEqual(result.status.applied, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
            XCTAssertEqual(result.status.realtimeAtExit, -1)
            var period: UInt64 = 1
            emb_sampler_get_worker_realtime_parameters_for_testing(&period, nil, nil)
            XCTAssertEqual(period, 0, "no realtime parameters unless realtime was asked for")
        }

        func test_initiated_isApplied() throws {
            let result = try run(EMB_SAMPLER_WORKER_POLICY_INITIATED)
            XCTAssertEqual(result.status.requested, EMB_SAMPLER_WORKER_POLICY_INITIATED)
            XCTAssertEqual(result.status.applied, EMB_SAMPLER_WORKER_POLICY_INITIATED)
            XCTAssertEqual(result.status.realtimeAtExit, -1)
        }

        func test_interactive_isApplied() throws {
            let result = try run(EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
            XCTAssertEqual(result.status.requested, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
            XCTAssertEqual(result.status.applied, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
        }

        /// Realtime is applied, or, where the kernel refuses it, falls back to the default, USER_INTERACTIVE, and
        /// says why. Either way the worker samples, and the parameters follow the interval.
        func test_realtime_isAppliedOrFallsBackToTheDefault() throws {
            let result = try run(EMB_SAMPLER_WORKER_POLICY_REALTIME)
            XCTAssertEqual(result.status.requested, EMB_SAMPLER_WORKER_POLICY_REALTIME)
            if result.status.realtimeKr == KERN_SUCCESS {
                XCTAssertEqual(result.status.applied, EMB_SAMPLER_WORKER_POLICY_REALTIME)
                XCTAssertNotEqual(result.status.realtimeAtExit, -1, "the worker read its policy back as it exited")
            } else {
                XCTAssertEqual(result.status.applied, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
                XCTAssertEqual(result.status.realtimeAtExit, -1)
            }
            print("SAMPLER_WORKER_POLICY realtime kr=\(result.status.realtimeKr) applied=\(result.status.applied) atExit=\(result.status.realtimeAtExit)")
            var period: UInt64 = 0
            var computation: UInt64 = 0
            var constraint: UInt64 = 0
            emb_sampler_get_worker_realtime_parameters_for_testing(&period, &computation, &constraint)
            XCTAssertEqual(period, 10_000_000, "the sampling interval")
            XCTAssertEqual(computation, 500_000)
            XCTAssertEqual(constraint, 1_000_000)
        }

        /// The policy is chosen at start: changing it while a session runs leaves that session's alone.
        func test_policyIsChosenAtStart() throws {
            let buf = try XCTUnwrap(emb_ring_buffer_create(1024 * 1024, nil))
            defer { emb_ring_buffer_destroy(buf) }
            let thread = try XCTUnwrap(emb_test_thread_create(20))
            defer { emb_test_thread_destroy(thread) }
            let port = emb_test_thread_get_port(thread)
            emb_sampler_set_main_thread_for_testing(port, try XCTUnwrap(pthread_from_mach_thread_np(port)))

            XCTAssertTrue(emb_sampler_set_worker_policy_for_testing(EMB_SAMPLER_WORKER_POLICY_INITIATED))
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForRecords(buf, atLeast: 2))
            XCTAssertTrue(emb_sampler_set_worker_policy_for_testing(EMB_SAMPLER_WORKER_POLICY_NONE))
            XCTAssertEqual(status().requested, EMB_SAMPLER_WORKER_POLICY_INITIATED)
            XCTAssertEqual(status().applied, EMB_SAMPLER_WORKER_POLICY_INITIATED)
            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())

            XCTAssertEqual(try run(EMB_SAMPLER_WORKER_POLICY_NONE).status.applied, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
        }

        func test_reset_setsThePolicyBackToTheDefault() throws {
            XCTAssertTrue(emb_sampler_set_worker_policy_for_testing(EMB_SAMPLER_WORKER_POLICY_INITIATED))
            XCTAssertTrue(emb_sampler_reset_for_testing())

            let buf = try XCTUnwrap(emb_ring_buffer_create(1024 * 1024, nil))
            defer { emb_ring_buffer_destroy(buf) }
            let thread = try XCTUnwrap(emb_test_thread_create(20))
            defer { emb_test_thread_destroy(thread) }
            let port = emb_test_thread_get_port(thread)
            emb_sampler_set_main_thread_for_testing(port, try XCTUnwrap(pthread_from_mach_thread_np(port)))
            XCTAssertEqual(emb_sampler_start(buf, config, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForRecords(buf, atLeast: 1))
            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())
            XCTAssertEqual(status().requested, EMB_SAMPLER_WORKER_POLICY_NONE)
            XCTAssertEqual(status().applied, EMB_SAMPLER_WORKER_POLICY_INTERACTIVE)
        }
    }
#endif
