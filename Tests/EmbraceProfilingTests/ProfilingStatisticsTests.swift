//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    @testable import EmbraceProfiling
    import EmbraceProfilingSampler
    import XCTest

    /// ``ProfilingEngine/statistics`` and its value types. The C counters themselves are covered by
    /// SamplerStatsTests; these check the Swift mapping and the histogram arithmetic.
    final class ProfilingStatisticsTests: XCTestCase {

        private var engine: ProfilingEngine { ProfilingEngine.shared }

        override func setUp() {
            super.setUp()
            engine.resetForTesting()
        }

        override func tearDown() {
            engine.resetForTesting()
            super.tearDown()
        }

        private func sampleCount() -> Int {
            guard case .success(let result, _) = engine.retrieveSamples(from: 0, through: UInt64.max) else { return -1 }
            return result.samples.count
        }

        /// Starts a session with the default configuration, waits for `samples` samples, stops it, and
        /// waits for the worker to be joined, so the counters are final.
        private func runSession(samples: Int, configuration: ProfilingConfiguration = .default) {
            XCTAssertEqual(engine.start(configuration: configuration), .started)
            XCTAssertTrue(waitUntil { sampleCount() >= samples })
            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))
        }

        // MARK: - Engine

        func test_statistics_beforeAnyStart_areZero() {
            XCTAssertEqual(engine.statistics, .zero)
            XCTAssertNil(engine.statistics.suspension.p50Nanoseconds)
        }

        func test_statistics_afterARun_matchTheSamples() {
            runSession(samples: 3)

            let stats = engine.statistics
            XCTAssertEqual(stats.samplesWritten, UInt64(sampleCount()), "the default buffer evicts nothing here")
            XCTAssertGreaterThanOrEqual(stats.samplesWritten, 3)
            XCTAssertEqual(stats.samplesAttempted, stats.samplesWritten + stats.samplesDroppedEmpty)
            XCTAssertEqual(Set(stats.walkEndReasons.keys), Set(ProfilingEngine.WalkEndReason.allCases))
            XCTAssertEqual(stats.walkEndReasons.values.reduce(0, +), stats.samplesAttempted)
            XCTAssertEqual(stats.walkEndReasons[.threadStateUnavailable], 0)
            XCTAssertEqual(stats.walkEndReasons[.invalidArguments], 0)
            XCTAssertEqual(stats.suspension.count, stats.samplesAttempted)
            XCTAssertGreaterThan(stats.suspension.maxNanoseconds, 0)
            XCTAssertEqual(stats.samplesExternallySuspended, 0, "nothing else suspends the test runner's main thread")
            guard let p50 = stats.suspension.p50Nanoseconds, let p99 = stats.suspension.p99Nanoseconds else {
                return XCTFail("a run with suspensions has percentiles")
            }
            XCTAssertLessThanOrEqual(p50, p99)
            XCTAssertLessThanOrEqual(p99, stats.suspension.maxNanoseconds)
        }

        func test_statistics_resetWhenTheNextSessionStarts() {
            runSession(samples: 3)
            let first = engine.statistics
            XCTAssertEqual(engine.statistics, first, "a stopped session's counters stay put")

            // start() reuses the in-memory ring but resets it, so its sample count is the second session's.
            runSession(samples: 1)
            XCTAssertEqual(engine.statistics.samplesWritten, UInt64(sampleCount()))
        }

        /// The worker's scheduling goes with the counters: realtime unless the configuration asks otherwise (or the
        /// kernel refuses it), reset by the next start.
        func test_statistics_reportTheWorkerPolicy() throws {
            runSession(samples: 2)
            let first = engine.statistics
            XCTAssertNil(first.workerPolicyRequested, "the default configuration leaves it to the engine")
            #if os(macOS) || targetEnvironment(simulator)
                XCTAssertEqual(first.workerRealtimeKernReturn, KERN_SUCCESS, "the Mac's kernel grants realtime")
            #endif
            if first.workerRealtimeKernReturn == KERN_SUCCESS {
                XCTAssertEqual(first.workerPolicyApplied, .realtime)
                XCTAssertEqual(first.workerRealtimeAtExit, true)
                XCTAssertEqual(first.workerRealtimeDemotedSamples, 0)
                XCTAssertFalse(first.workerWasDemoted)
            } else {
                XCTAssertEqual(first.workerPolicyApplied, .interactive, "the fallback")
            }

            runSession(samples: 2, configuration: try ProfilingConfiguration(workerPolicy: .interactive))
            let second = engine.statistics
            XCTAssertEqual(second.workerPolicyRequested, .interactive)
            XCTAssertEqual(second.workerPolicyApplied, .interactive)
            XCTAssertEqual(second.workerRealtimeKernReturn, KERN_SUCCESS)
            XCTAssertNil(second.workerRealtimeAtExit)
            XCTAssertEqual(second.workerRealtimeDemotedSamples, 0)
            XCTAssertFalse(second.workerWasDemoted)
        }

        /// Asking for realtime explicitly while a default session runs finds that session: the engine compares
        /// the policy as it runs, though the two configurations are not equal values.
        func test_start_explicitRealtimeOverADefaultSession_isAlreadyActive() throws {
            XCTAssertEqual(engine.start(), .started)
            XCTAssertTrue(waitUntil { sampleCount() >= 1 })
            let explicit = try ProfilingConfiguration(workerPolicy: .realtime)
            guard case .alreadyActive = engine.start(configuration: explicit) else {
                return XCTFail("an explicit realtime over the default is the same session")
            }
            guard case .configMismatch = engine.start(configuration: try ProfilingConfiguration(workerPolicy: .interactive)) else {
                return XCTFail("interactive over realtime is a different session")
            }
            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))
            XCTAssertNil(engine.statistics.workerPolicyRequested, "the running session's request, as given")
        }

        // MARK: - Mapping

        func test_workerPolicy_mapsBothWays() {
            XCTAssertEqual(ProfilingConfiguration.WorkerPolicy.samplerValue(nil), EMB_SAMPLER_WORKER_POLICY_DEFAULT)
            for policy in ProfilingConfiguration.WorkerPolicy.allCases {
                XCTAssertEqual(ProfilingConfiguration.WorkerPolicy(ProfilingConfiguration.WorkerPolicy.samplerValue(policy)), policy)
            }
            XCTAssertNil(ProfilingConfiguration.WorkerPolicy(EMB_SAMPLER_WORKER_POLICY_DEFAULT))
            XCTAssertNil(ProfilingConfiguration.WorkerPolicy(EMB_SAMPLER_WORKER_POLICY_UNCHANGED), "never a request")
            XCTAssertNil(ProfilingConfiguration.WorkerPolicy(emb_sampler_worker_policy_t(rawValue: 4)))

            XCTAssertEqual(ProfilingEngine.AppliedWorkerPolicy(EMB_SAMPLER_WORKER_POLICY_REALTIME), .realtime)
            XCTAssertEqual(ProfilingEngine.AppliedWorkerPolicy(EMB_SAMPLER_WORKER_POLICY_INTERACTIVE), .interactive)
            XCTAssertEqual(ProfilingEngine.AppliedWorkerPolicy(EMB_SAMPLER_WORKER_POLICY_UNCHANGED), .unchanged, "could set neither")
            XCTAssertNil(ProfilingEngine.AppliedWorkerPolicy(EMB_SAMPLER_WORKER_POLICY_DEFAULT), "nothing applied yet")
            XCTAssertNil(ProfilingEngine.AppliedWorkerPolicy(emb_sampler_worker_policy_t(rawValue: 4)))
        }

        func test_walkEndReason_mapsEveryCValue() {
            let mapped = (0..<EMB_WALK_END_COUNT.rawValue).compactMap {
                ProfilingEngine.WalkEndReason(emb_stack_walk_end_t(rawValue: $0))
            }
            XCTAssertEqual(mapped.count, ProfilingEngine.WalkEndReason.allCases.count)
            XCTAssertEqual(Set(mapped), Set(ProfilingEngine.WalkEndReason.allCases))
            XCTAssertNil(ProfilingEngine.WalkEndReason(EMB_WALK_END_COUNT))
        }

        func test_statistics_fromRawCounters_copiesEveryField() {
            var raw = emb_sampler_stats_t()
            raw.samples_attempted = 10
            raw.samples_written = 8
            raw.samples_dropped_empty = 2
            raw.walks_truncated = 3
            raw.walk_end_reason.0 = 5  // NULL_FP
            raw.walk_end_reason.5 = 3  // MAX_FRAMES
            raw.walk_end_reason.6 = 2  // GET_STATE_FAILED
            raw.suspend_ns_total = 40_000
            raw.suspend_ns_max = 9_000
            raw.suspend_ns_histogram.3 = 6
            raw.suspend_ns_histogram.4 = 4
            raw.interval_overruns = 1
            raw.samples_externally_suspended = 4
            raw.async_frames_walked = 12
            raw.worker_policy_requested = EMB_SAMPLER_WORKER_POLICY_REALTIME
            raw.worker_policy_applied = EMB_SAMPLER_WORKER_POLICY_INTERACTIVE
            raw.worker_realtime_kern_return = KERN_INVALID_ARGUMENT
            raw.worker_realtime_demoted_samples = 7
            raw.worker_realtime_at_exit = 2

            let stats = ProfilingEngine.Statistics(raw)
            XCTAssertEqual(stats.samplesAttempted, 10)
            XCTAssertEqual(stats.samplesWritten, 8)
            XCTAssertEqual(stats.samplesDroppedEmpty, 2)
            XCTAssertEqual(stats.walksTruncated, 3)
            XCTAssertEqual(stats.walkEndReasons[.nullFramePointer], 5)
            XCTAssertEqual(stats.walkEndReasons[.maxFrames], 3)
            XCTAssertEqual(stats.walkEndReasons[.threadStateUnavailable], 2)
            XCTAssertEqual(stats.walkEndReasons[.outOfBounds], 0)
            XCTAssertEqual(stats.suspension.totalNanoseconds, 40_000)
            XCTAssertEqual(stats.suspension.maxNanoseconds, 9_000)
            XCTAssertEqual(stats.suspension.histogram, [0, 0, 0, 6, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
            XCTAssertEqual(stats.intervalOverruns, 1)
            XCTAssertEqual(stats.samplesExternallySuspended, 4)
            XCTAssertEqual(stats.asyncFramesWalked, 12)
            XCTAssertEqual(stats.workerPolicyRequested, .realtime)
            XCTAssertEqual(stats.workerPolicyApplied, .interactive)
            XCTAssertEqual(stats.workerRealtimeKernReturn, KERN_INVALID_ARGUMENT)
            XCTAssertEqual(stats.workerRealtimeDemotedSamples, 7)
            XCTAssertEqual(stats.workerRealtimeAtExit, false)
            XCTAssertTrue(stats.workerWasDemoted)
        }

        func test_statistics_realtimeAtExit_zeroIsNotKnown() {
            XCTAssertNil(ProfilingEngine.Statistics(emb_sampler_stats_t()).workerRealtimeAtExit)
            XCTAssertEqual(ProfilingEngine.Statistics.realtimeAtExit(1), true)
            XCTAssertEqual(ProfilingEngine.Statistics.realtimeAtExit(2), false)
            XCTAssertNil(ProfilingEngine.Statistics.realtimeAtExit(-1))
        }

        // MARK: - SuspensionStatistics

        private func suspension(_ buckets: [Int: UInt64], total: UInt64 = 0, max: UInt64) -> ProfilingEngine.SuspensionStatistics {
            var histogram = [UInt64](repeating: 0, count: ProfilingEngine.SuspensionStatistics.bucketCount)
            for (bucket, count) in buckets { histogram[bucket] = count }
            return ProfilingEngine.SuspensionStatistics(totalNanoseconds: total, maxNanoseconds: max, histogram: histogram)
        }

        func test_bucketUpperBounds_doubleFromOneMicrosecond() {
            typealias S = ProfilingEngine.SuspensionStatistics
            XCTAssertEqual(S.bucketUpperBoundNanoseconds(0), 1_000)
            XCTAssertEqual(S.bucketUpperBoundNanoseconds(1), 2_000)
            XCTAssertEqual(S.bucketUpperBoundNanoseconds(14), 16_384_000)
            XCTAssertNil(S.bucketUpperBoundNanoseconds(15), "the last bucket is open-ended")
            XCTAssertNil(S.bucketUpperBoundNanoseconds(-1))
        }

        func test_percentiles_areTheUpperBoundOfTheBucketHoldingTheRank() {
            // 90 suspensions of 4-8 µs, 9 of 32-64 µs, 1 of 1-2 ms.
            let s = suspension([3: 90, 6: 9, 11: 1], max: 1_500_000)
            XCTAssertEqual(s.count, 100)
            XCTAssertEqual(s.p50Nanoseconds, 8_000)
            XCTAssertEqual(s.estimatedPercentileNanoseconds(0.90), 8_000, "rank 90 is the last 4-8 µs one")
            XCTAssertEqual(s.estimatedPercentileNanoseconds(0.91), 64_000)
            XCTAssertEqual(s.p99Nanoseconds, 64_000)
            XCTAssertEqual(s.estimatedPercentileNanoseconds(1.0), 1_500_000, "capped at the max, not the bucket's 2 ms")
            XCTAssertEqual(s.estimatedPercentileNanoseconds(0), 8_000, "the smallest suspension's bucket")
        }

        /// 0.07 x 100 is 7.000000000000001 in floating point; the rank is still 7, not 8.
        func test_percentiles_exactRanks_areNotPushedUpByRoundingError() {
            let s = suspension([2: 7, 5: 93], max: 30_000)
            XCTAssertEqual(s.estimatedPercentileNanoseconds(0.07), 4_000)
            XCTAssertEqual(s.estimatedPercentileNanoseconds(0.08), 30_000, "bucket 5, capped at the max")
        }

        func test_percentiles_inTheOpenEndedBucket_areTheMax() {
            let s = suspension([15: 2], max: 40_000_000)
            XCTAssertEqual(s.p50Nanoseconds, 40_000_000)
        }

        func test_percentiles_withNoSuspensions_orOutOfRange_areNil() {
            XCTAssertNil(suspension([:], max: 0).p99Nanoseconds)
            XCTAssertNil(suspension([:], max: 0).meanNanoseconds)
            XCTAssertNil(suspension([2: 1], max: 3_000).estimatedPercentileNanoseconds(1.5))
            XCTAssertNil(suspension([2: 1], max: 3_000).estimatedPercentileNanoseconds(-0.1))
        }

        func test_mean_isTotalOverCount() {
            XCTAssertEqual(suspension([2: 3, 4: 1], total: 20_000, max: 9_000).meanNanoseconds, 5_000)
        }
    }

#endif
