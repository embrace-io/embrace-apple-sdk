//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    @testable import EmbraceProfiling
    import Darwin
    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import EmbraceProfilingTestSupportSwift
    import XCTest

    final class ProfilingEngineTests: XCTestCase {

        // MARK: - Helpers

        private var engine: ProfilingEngine { ProfilingEngine.shared }

        /// Poll until `isCapturing` becomes the expected value, or time out.
        private func waitForCapturing(
            _ expected: Bool,
            timeout: TimeInterval = 5
        ) -> Bool {
            waitUntil(timeout: timeout) { engine.isCapturing == expected }
        }

        /// Poll until `emb_sampler_is_active()` returns false, or time out.
        /// Unlike `waitForCapturing(false)`, this waits for STOPPING/ZOMBIE
        /// cleanup to complete (required before restarting the sampler).
        private func waitForFullStop(timeout: TimeInterval = 5) -> Bool {
            waitUntil(timeout: timeout) { !emb_sampler_is_active() }
        }

        /// The number of samples a full-range retrieve returns, or -1 if it does not succeed.
        private func sampleCount() -> Int {
            guard case .success(let result, _) = engine.retrieveSamples(from: 0, through: UInt64.max) else { return -1 }
            return result.samples.count
        }

        /// Poll until a full-range retrieve returns at least `count` samples.
        private func waitForSamples(atLeast count: Int) -> Bool {
            waitUntil { sampleCount() >= count }
        }

        override func setUp() {
            super.setUp()
            engine.resetForTesting()
        }

        override func tearDown() {
            engine.resetForTesting()
            super.tearDown()
        }

        // MARK: Configuration Validation

        func test_start_withDefaultConfig_returnsStarted() {
            let result = engine.start()
            XCTAssertEqual(result, .started)
            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        /// Asserts that building a configuration throws exactly `expected`.
        private func assertRejected(
            _ make: @autoclosure () throws -> ProfilingConfiguration,
            with expected: ProfilingConfiguration.ValidationError,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            XCTAssertThrowsError(try make(), file: file, line: line) { error in
                XCTAssertEqual(error as? ProfilingConfiguration.ValidationError, expected, file: file, line: line)
            }
        }

        func test_configuration_zeroInterval_throws() {
            assertRejected(try ProfilingConfiguration(samplingIntervalMs: 0),
                           with: .samplingIntervalTooShort(samplingIntervalMs: 0, minimum: 10))
        }

        func test_configuration_zeroMinInterval_throws() {
            assertRejected(try ProfilingConfiguration(minSamplingIntervalMs: 0),
                           with: .minSamplingIntervalOutOfRange(minSamplingIntervalMs: 0, validRange: 1..<50))
        }

        func test_configuration_minExceedsInterval_throws() {
            assertRejected(try ProfilingConfiguration(samplingIntervalMs: 50, minSamplingIntervalMs: 100),
                           with: .minSamplingIntervalOutOfRange(minSamplingIntervalMs: 100, validRange: 1..<25))
        }

        func test_configuration_zeroMaxFrames_throws() {
            assertRejected(try ProfilingConfiguration(maxFramesPerSample: 0),
                           with: .maxFramesOutOfRange(maxFramesPerSample: 0, validRange: 1...1024))
        }

        func test_configuration_zeroBufferCapacity_throws() {
            assertRejected(try ProfilingConfiguration(bufferCapacityBytes: 0),
                           with: .bufferCapacityOutOfRange(bufferCapacityBytes: 0, validRange: 131_073...10_485_760))
        }

        func test_configuration_maxFramesExceedsLimit_throws() {
            assertRejected(try ProfilingConfiguration(maxFramesPerSample: 1025),
                           with: .maxFramesOutOfRange(maxFramesPerSample: 1025, validRange: 1...1024))
        }

        func test_configuration_bufferCapacityExceedsLimit_throws() {
            assertRejected(try ProfilingConfiguration(bufferCapacityBytes: 10_485_761),  // 10 MB + 1
                           with: .bufferCapacityOutOfRange(bufferCapacityBytes: 10_485_761, validRange: 131_073...10_485_760))
        }

        // MARK: Lifecycle

        func test_isCapturing_falseBeforeStart() {
            XCTAssertFalse(engine.isCapturing)
        }

        func test_start_stop_lifecycle() {
            let result = engine.start()
            XCTAssertEqual(result, .started)
            XCTAssertTrue(waitForCapturing(true),
                "Engine should reach capturing state")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false),
                "Engine should stop capturing")
        }

        func test_start_whileRunning_returnsAlreadyActive() {
            XCTAssertEqual(engine.start(), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertEqual(engine.start(), .alreadyActive(ProfilingEngine.ActiveSession(configuration: .default, storage: .inMemory, paused: false)))

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        /// A start whose sampling configuration differs from the running session's is refused and told
        /// which session is running.
        func test_start_differentConfigurationWhileRunning_returnsConfigMismatch() throws {
            let config = try ProfilingConfiguration(samplingIntervalMs: 100, minSamplingIntervalMs: 10)
            let other = try ProfilingConfiguration(samplingIntervalMs: 200, minSamplingIntervalMs: 10)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitUntil { self.engine.state == .running(paused: false) })

            let active = ProfilingEngine.ActiveSession(configuration: config, storage: .inMemory, paused: false)
            XCTAssertEqual(engine.start(configuration: other), .configMismatch(active: active))

            engine.stop()
            XCTAssertTrue(waitForFullStop())
        }

        /// `paused` is part of what a running session is compared against, like the configuration.
        func test_start_differentPausedWhileRunning_returnsConfigMismatch() throws {
            let config = try ProfilingConfiguration(samplingIntervalMs: 100, minSamplingIntervalMs: 10)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitUntil { self.engine.state == .running(paused: false) })

            let active = ProfilingEngine.ActiveSession(configuration: config, storage: .inMemory, paused: false)
            XCTAssertEqual(engine.start(configuration: config, paused: true), .configMismatch(active: active))

            engine.stop()
            XCTAssertTrue(waitForFullStop())
        }

        /// flush and finalizeStorage say when there is no file to act on.
        func test_flushAndFinalize_inMemory_reportNotFileBacked() {
            XCTAssertEqual(engine.flush(), .notFileBacked, "never started")
            XCTAssertEqual(engine.finalizeStorage(), .notFileBacked, "never started")

            XCTAssertTrue(engine.allocateBufferForTesting())
            XCTAssertEqual(engine.flush(), .notFileBacked, "in-memory buffer")
            XCTAssertEqual(engine.finalizeStorage(), .notFileBacked, "in-memory buffer")
        }

        func test_waitUntilInactive_whenIdle_returnsAtOnce() {
            XCTAssertTrue(engine.waitUntilInactive(timeout: 0))
        }

        /// state follows a session from start to a reaped stop, and waitUntilInactive does the reaping.
        func test_state_followsSessionLifecycle() {
            XCTAssertEqual(engine.state, .idle)

            XCTAssertEqual(engine.start(paused: true), .started)
            let afterStart = engine.state
            XCTAssertTrue(afterStart == .starting || afterStart == .running(paused: true), "got \(afterStart)")

            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 3))
            XCTAssertEqual(engine.state, .idle)
        }

        func test_stop_whenNotRunning_isNoop() {
            // Should not crash or produce errors.
            engine.stop()
            XCTAssertFalse(engine.isCapturing)
        }

        // MARK: Fault Injection

        func test_state_idleByDefault() {
            XCTAssertEqual(engine.state, .idle)
        }

        func test_start_whenFaulted_returnsFaultedWithReason() {
            _injectFault("test engine fault")

            XCTAssertEqual(engine.start(), .faulted(reason: "test engine fault"))
        }

        func test_retrieveSamples_whenFaulted_returnsFaulted() {
            XCTAssertTrue(engine.allocateBufferForTesting())
            engine.resetForTesting()
            // Re-allocate after reset (reset destroys the buffer).
            XCTAssertTrue(engine.allocateBufferForTesting())

            _injectFault("retrieve fault test")

            XCTAssertEqual(engine.retrieveSamples(from: 0, through: UInt64.max),
                .faulted(reason: "retrieve fault test"))
        }

        func test_resetForTesting_clearsFaultedState() {
            _injectFault("to be cleared")
            XCTAssertEqual(engine.state, .faulted(reason: "to be cleared"))

            engine.resetForTesting()

            XCTAssertEqual(engine.state, .idle)

            let result = engine.start()
            XCTAssertEqual(result, .started)
            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        // MARK: Deterministic Sample Write/Retrieve

        func test_allocateBufferForTesting_succeeds() {
            XCTAssertTrue(engine.allocateBufferForTesting())
        }

        func test_writeSample_withoutBuffer_returnsFalse() {
            // No buffer allocated. Write should fail.
            XCTAssertFalse(engine.writeSampleForTesting(
                timestamp: 1000, frames: [0x1000, 0x2000]))
        }

        func test_writeSamples_thenRetrieve_roundtrips() {
            XCTAssertTrue(engine.allocateBufferForTesting())

            let testSamples: [(ts: UInt64, frames: [UInt])] = [
                (100, [0xAAAA, 0xBBBB, 0xCCCC]),
                (200, [0x1111, 0x2222]),
                (300, [0xDEAD, 0xBEEF, 0xCAFE, 0xBABE]),
            ]

            for sample in testSamples {
                XCTAssertTrue(engine.writeSampleForTesting(
                    timestamp: sample.ts, frames: sample.frames))
            }

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let profilingResult, let isComplete) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }

            XCTAssertEqual(profilingResult.samples.count, 3)
            XCTAssertTrue(isComplete)

            for (i, sample) in profilingResult.samples.enumerated() {
                XCTAssertEqual(sample.timestamp, testSamples[i].ts)
                let frames = sample.frames
                XCTAssertEqual(Array(frames), testSamples[i].frames,
                    "Frames for sample \(i) should round-trip")
            }
        }

        func test_writeSamples_withFlags_retrieveExposesFlags() {
            XCTAssertTrue(engine.allocateBufferForTesting())

            XCTAssertTrue(engine.writeSampleForTesting(timestamp: 100, frames: [0xA1]))
            XCTAssertTrue(engine.writeSampleForTesting(
                timestamp: 200, frames: [0xB1, 0xB2], flags: UInt8(EMB_RECORD_FLAG_TRUNCATED)))
            XCTAssertTrue(engine.writeSampleForTesting(
                timestamp: 300, frames: [0xC1],
                flags: UInt8(EMB_RECORD_FLAG_IDLE | EMB_RECORD_FLAG_SWAPPED)))

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }

            let expected: [ProfilingSample.Flags] = [[], .truncated, [.idle, .swapped]]
            XCTAssertEqual(pr.samples.map { $0.flags }, expected)
        }

        func test_retrieveSamples_timeRangeFiltering() {
            XCTAssertTrue(engine.allocateBufferForTesting())

            for ts: UInt64 in [100, 200, 300, 400, 500] {
                XCTAssertTrue(engine.writeSampleForTesting(
                    timestamp: ts, frames: [UInt(ts)]))
            }

            // Retrieve only timestamps 200..400.
            let result = engine.retrieveSamples(from: 200, through: 400)
            guard case .success(let profilingResult, _) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }

            XCTAssertEqual(profilingResult.samples.count, 3,
                "Should return samples with timestamps 200, 300, 400")
            guard profilingResult.samples.count == 3 else { return }  // the count assertion above has failed
            XCTAssertEqual(profilingResult.samples[0].timestamp, 200)
            XCTAssertEqual(profilingResult.samples[1].timestamp, 300)
            XCTAssertEqual(profilingResult.samples[2].timestamp, 400)
        }

        func test_retrieveSamples_beforeStart_returnsNotStarted() {
            // No buffer, no start. Should return notStarted.
            XCTAssertEqual(engine.retrieveSamples(from: 0, through: UInt64.max), .notStarted)
        }

        func test_retrieveSamples_sampleFrames_areEachSamplesOwn() {
            XCTAssertTrue(engine.allocateBufferForTesting())

            // Write samples with varying frame counts.
            let framesA: [UInt] = [0xA1, 0xA2]
            let framesB: [UInt] = [0xB1, 0xB2, 0xB3, 0xB4, 0xB5]
            let framesC: [UInt] = [0xC1]

            XCTAssertTrue(engine.writeSampleForTesting(timestamp: 10, frames: framesA))
            XCTAssertTrue(engine.writeSampleForTesting(timestamp: 20, frames: framesB))
            XCTAssertTrue(engine.writeSampleForTesting(timestamp: 30, frames: framesC))

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }

            XCTAssertEqual(pr.samples.count, 3)
            guard pr.samples.count == 3 else { return }  // the count assertion above has failed
            XCTAssertEqual(Array(pr.samples[0].frames), framesA)
            XCTAssertEqual(Array(pr.samples[1].frames), framesB)
            XCTAssertEqual(Array(pr.samples[2].frames), framesC)
        }

        // MARK: Real Sampler Integration

        func test_realSampler_capturesSamples() throws {
            // Start at 20 Hz (50ms interval).
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10)

            XCTAssertEqual(engine.start(configuration: config), .started)

            XCTAssertTrue(waitForSamples(atLeast: 3), "the sampler should capture samples at 20 Hz")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }

            XCTAssertGreaterThanOrEqual(pr.samples.count, 3,
                "Expected at least the 3 samples seen while running, got \(pr.samples.count)")

            // Verify timestamps are strictly increasing.
            for i in pr.samples.indices.dropFirst() {  // empty-safe, unlike 1..<count
                XCTAssertGreaterThan(pr.samples[i].timestamp, pr.samples[i - 1].timestamp)
            }

            // Verify each sample has non-empty frames.
            for (i, sample) in pr.samples.enumerated() {
                let frames = sample.frames
                XCTAssertFalse(frames.isEmpty,
                    "Sample \(i) should have at least one frame")
            }
        }

        // MARK: Buffer Reuse & Resize

        func test_start_sameCapacity_clearsOldSamples() throws {
            // Allocate buffer and write synthetic data.
            XCTAssertTrue(engine.allocateBufferForTesting())
            XCTAssertTrue(engine.writeSampleForTesting(
                timestamp: 100, frames: [0xAAAA]))

            // Verify the synthetic data is readable.
            let beforeResult = engine.retrieveSamples(from: 100, through: 100)
            guard case .success(let before, _) = beforeResult else {
                return XCTFail("Expected .success, got \(beforeResult)")
            }
            XCTAssertEqual(before.samples.count, 1)

            // Start with same default capacity (1MB). This resets the buffer.
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10)
            XCTAssertEqual(engine.start(configuration: config), .started)
            engine.stop()
            XCTAssertTrue(waitForCapturing(false))

            // The old synthetic sample (ts=100) should be gone.
            let result = engine.retrieveSamples(from: 100, through: 100)
            guard case .success(let after, _) = result else {
                return XCTFail("Expected .success, got \(result)")
            }
            XCTAssertEqual(after.samples.count, 0,
                "Old samples should be cleared after restart with same capacity")
        }

        func test_start_differentCapacity_succeeds() throws {
            let config1 = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10,
                bufferCapacityBytes: 1_048_576)
            let config2 = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10,
                bufferCapacityBytes: 2_097_152)

            // Start with capacity A.
            XCTAssertEqual(engine.start(configuration: config1), .started)
            engine.stop()
            XCTAssertTrue(waitForFullStop(),
                "Sampler must be fully inactive before restarting with different capacity")

            // Restart with capacity B (destroys old buffer, creates new).
            XCTAssertEqual(engine.start(configuration: config2), .started)
            XCTAssertTrue(waitForCapturing(true))

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        func test_start_restartSameCapacity_succeeds() throws {
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10)

            // First start.
            XCTAssertEqual(engine.start(configuration: config), .started)
            engine.stop()
            XCTAssertTrue(waitForFullStop(),
                "Sampler must be fully inactive before restarting")

            // Second start with same capacity (reuses buffer via reset).
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForCapturing(true))

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        // MARK: Retrieve While Running

        func test_retrieveSamples_whileRunning_succeeds() throws {
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(waitForSamples(atLeast: 2))

            // Retrieve while the sampler is still actively writing.
            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success while running, got \(result)")
                engine.stop()
                _ = waitForCapturing(false)
                return
            }

            XCTAssertGreaterThan(pr.samples.count, 0,
                "Should capture samples while still running")

            // Timestamps should be in order.
            for i in pr.samples.indices.dropFirst() {  // empty-safe, unlike 1..<count
                XCTAssertGreaterThan(
                    pr.samples[i].timestamp,
                    pr.samples[i - 1].timestamp)
            }

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        // MARK: Concurrent ProfilingEngine Access

        func test_concurrentStart_atMostOneSucceeds() throws {
            let group = DispatchGroup()
            let queue = DispatchQueue(
                label: "test.engine.concurrent.start", attributes: .concurrent)
            var startedCount = 0
            var alreadyActiveCount = 0
            var busyCount = 0
            var otherCount = 0
            let lock = NSLock()

            let config = try ProfilingConfiguration(
                samplingIntervalMs: 100, minSamplingIntervalMs: 10)

            let threadCount = 10
            for _ in 0..<threadCount {
                group.enter()
                queue.async {
                    let result = self.engine.start(configuration: config)
                    lock.lock()
                    switch result {
                    case .started: startedCount += 1
                    case .alreadyActive: alreadyActiveCount += 1
                    case .busy: busyCount += 1
                    default: otherCount += 1
                    }
                    lock.unlock()
                    group.leave()
                }
            }

            group.wait()

            XCTAssertLessThanOrEqual(startedCount, 1,
                "At most one concurrent start should succeed")
            XCTAssertEqual(
                startedCount + alreadyActiveCount + busyCount,
                threadCount,
                "All calls should be started/alreadyActive/busy"
                    + " (unexpected: \(otherCount))")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        func test_concurrentRetrieveSamples_noCorruption() {
            XCTAssertTrue(engine.allocateBufferForTesting())

            // Write deterministic samples.
            for ts: UInt64 in stride(from: 100, through: 1000, by: 100) {
                XCTAssertTrue(engine.writeSampleForTesting(
                    timestamp: ts, frames: [UInt(ts)]))
            }

            let group = DispatchGroup()
            let queue = DispatchQueue(
                label: "test.engine.concurrent.retrieve", attributes: .concurrent)
            var successCount = 0
            var busyCount = 0
            var corruptionCount = 0
            let lock = NSLock()

            let threadCount = 10
            for _ in 0..<threadCount {
                group.enter()
                queue.async {
                    let result = self.engine.retrieveSamples(
                        from: 0, through: UInt64.max)
                    lock.lock()
                    switch result {
                    case .success(let pr, _):
                        successCount += 1
                        // Verify data integrity for each successful read.
                        for sample in pr.samples {
                            let frames = sample.frames
                            if frames.count == 1 {
                                if frames.first != UInt(sample.timestamp) {
                                    corruptionCount += 1
                                    break
                                }
                            }
                        }
                    case .busy:
                        busyCount += 1
                    default:
                        break
                    }
                    lock.unlock()
                    group.leave()
                }
            }

            group.wait()

            // The gate serializes access, so most calls succeed sequentially.
            // Some may get .busy if the gate times out under heavy contention.
            XCTAssertGreaterThan(successCount, 0,
                "At least one concurrent retrieve should succeed")
            XCTAssertEqual(successCount + busyCount, threadCount,
                "All calls should return .success or .busy")
            XCTAssertEqual(corruptionCount, 0,
                "Frame data should match timestamps (no corruption)")
        }

        // MARK: Eviction Through ProfilingEngine

        func test_eviction_oldSamplesEvictedWhenBufferFills() throws {
            // Use the smallest valid buffer so eviction occurs quickly.
            let config = try ProfilingConfiguration(bufferCapacityBytes: 131073)
            XCTAssertTrue(engine.allocateBufferForTesting(configuration: config))

            // Each record: header (16 bytes) + 10 frames × 8 bytes = 96 bytes.
            // 131073 / 96 ≈ 1365 records fit before eviction.
            let frames: [UInt] = (1...10).map { UInt($0) }
            let totalWrites = 2000

            for i in 0..<totalWrites {
                XCTAssertTrue(engine.writeSampleForTesting(
                    timestamp: UInt64(i + 1) * 1000, frames: frames))
            }

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }

            XCTAssertGreaterThan(pr.samples.count, 0, "Should have surviving samples")
            XCTAssertLessThan(pr.samples.count, totalWrites,
                "Some samples should have been evicted")
            let earliest = try XCTUnwrap(pr.samples.first)
            XCTAssertGreaterThan(earliest.timestamp, 1000,
                "Earliest samples should have been evicted")

            // All surviving samples should be ordered and have intact frames.
            for i in pr.samples.indices.dropFirst() {
                XCTAssertGreaterThan(pr.samples[i].timestamp,
                    pr.samples[i - 1].timestamp)
            }
            for sample in pr.samples {
                XCTAssertEqual(Array(sample.frames), frames,
                    "Frame data should survive eviction intact")
            }
        }

        // MARK: Concurrent Start + Retrieve

        func test_concurrentRetrieveWhileRunning_noCorruption() throws {
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 100, minSamplingIntervalMs: 5)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(waitForSamples(atLeast: 1))

            let group = DispatchGroup()
            let queue = DispatchQueue(
                label: "test.engine.concurrent.retrieve.running",
                attributes: .concurrent)
            var corruptionCount = 0
            var successCount = 0
            let lock = NSLock()

            let iterations = 50
            for _ in 0..<iterations {
                group.enter()
                queue.async {
                    let result = self.engine.retrieveSamples(
                        from: 0, through: UInt64.max)
                    lock.lock()
                    if case .success(let pr, _) = result {
                        successCount += 1
                        // Verify timestamps are strictly ordered.
                        if pr.samples.count > 1 {
                            for i in 1..<pr.samples.count {
                                if pr.samples[i].timestamp
                                    <= pr.samples[i - 1].timestamp
                                {
                                    corruptionCount += 1
                                    break
                                }
                            }
                        }
                        // Verify frame ranges don't exceed the frames array.
                        for sample in pr.samples {
                            if sample.frameRange.upperBound > pr.frames.count {
                                corruptionCount += 1
                                break
                            }
                        }
                    }
                    lock.unlock()
                    group.leave()
                }
            }

            group.wait()

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))

            XCTAssertGreaterThan(successCount, 0,
                "At least some concurrent retrieves should succeed")
            XCTAssertEqual(corruptionCount, 0,
                "No data corruption during concurrent retrieve while running")
        }

        // MARK: Start During Shutdown

        func test_start_immediatelyAfterStop_handlesGracefully() throws {
            // Start, then immediately stop + start again. The second start
            // should get either .started (if shutdown completed) or
            // .previousSessionStopping (if still shutting down, including when the worker
            // exits mid-call). Never an error, and never .alreadyActive: the
            // previous session is stopping and nothing runs for the caller.
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10)

            for _ in 0..<20 {
                XCTAssertEqual(engine.start(configuration: config), .started)
                XCTAssertTrue(waitForCapturing(true))

                engine.stop()
                // Don't wait for full stop. Immediately try to start again.
                let result = engine.start(configuration: config)
                switch result {
                case .started, .previousSessionStopping, .busy:
                    break // All acceptable outcomes during shutdown race.
                default:
                    XCTFail("Unexpected result during shutdown race: \(result)")
                }

                // Clean up for next iteration.
                engine.stop()
                XCTAssertTrue(waitForCapturing(false))
                // Wait for full cleanup so next iteration starts clean.
                XCTAssertTrue(waitForFullStop())
            }
        }

        // MARK: Configuration Boundary Values (valid edge)

        func test_start_maxFramesAtLimit_succeeds() throws {
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 100, minSamplingIntervalMs: 10,
                maxFramesPerSample: 1024)
            XCTAssertEqual(engine.start(configuration: config), .started)
            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        func test_start_bufferCapacityAtLimit_succeeds() throws {
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 100, minSamplingIntervalMs: 10,
                bufferCapacityBytes: 10_485_760)  // Exactly 10 MB
            XCTAssertEqual(engine.start(configuration: config), .started)
            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        func test_configuration_minIntervalEqualsInterval_throws() {
            assertRejected(try ProfilingConfiguration(samplingIntervalMs: 50, minSamplingIntervalMs: 50),
                           with: .minSamplingIntervalOutOfRange(minSamplingIntervalMs: 50, validRange: 1..<25))
        }

        // MARK: Empty Retrieve After Start

        func test_retrieveSamples_afterStartPaused_returnsEmptySuccess() throws {
            // The "startup profiling" pattern: start early, retrieve later. Started paused, the worker
            // writes nothing, so the retrieve is deterministically empty (an unpaused worker samples
            // as soon as it is running, so emptiness could not be asserted without a race).
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 1000, minSamplingIntervalMs: 100)
            XCTAssertEqual(engine.start(configuration: config, paused: true), .started)

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success (empty), got \(result)")
                return
            }
            XCTAssertEqual(pr.samples.count, 0,
                "A session started paused has written no samples")

            engine.stop()
            XCTAssertTrue(waitForFullStop())
        }

        // MARK: Inverted Time Range

        func test_retrieveSamples_invertedTimeRange_returnsEmptySuccess() {
            XCTAssertTrue(engine.allocateBufferForTesting())

            // Write some samples.
            for ts: UInt64 in [100, 200, 300, 400, 500] {
                XCTAssertTrue(engine.writeSampleForTesting(
                    timestamp: ts, frames: [UInt(ts)]))
            }

            // Retrieve with start > end (inverted range).
            let result = engine.retrieveSamples(from: 500, through: 100)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }
            XCTAssertEqual(pr.samples.count, 0,
                "Inverted time range should return empty success")
        }

        // MARK: Samples Persist After Stop

        func test_retrieveSamples_persistAfterStop_multipleRetrievals() throws {
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(waitForSamples(atLeast: 2))

            engine.stop()
            // The worker may land one more sample before it exits; the two retrieves below must come
            // after it has, so wait for it to be gone and not just for capturing to read false.
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))

            // First retrieval after stop.
            let result1 = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr1, _) = result1 else {
                XCTFail("Expected .success, got \(result1)")
                return
            }
            XCTAssertGreaterThan(pr1.samples.count, 0,
                "Should have samples after stop")

            // Second retrieval. Samples should still be there.
            let result2 = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr2, _) = result2 else {
                XCTFail("Expected .success on second retrieve, got \(result2)")
                return
            }
            XCTAssertEqual(pr1.samples.count, pr2.samples.count,
                "Same samples should be returned on repeated retrieval")
            for i in 0..<pr1.samples.count {
                XCTAssertEqual(pr1.samples[i].timestamp, pr2.samples[i].timestamp,
                    "Timestamps should match between retrievals at index \(i)")
            }
        }

        // MARK: Three-Way Contention

        func test_concurrentStartStopRetrieve_noCorruption() throws {
            let group = DispatchGroup()
            let queue = DispatchQueue(
                label: "test.engine.threeway", attributes: .concurrent)

            let config = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10)
            var faultSeen = false
            let lock = NSLock()

            // Thread 1: Repeated start attempts.
            group.enter()
            queue.async {
                for _ in 0..<30 {
                    let result = self.engine.start(configuration: config)
                    lock.lock()
                    if case .faulted = result { faultSeen = true }
                    lock.unlock()
                    // timed-wait: paces this thread's calls against the others; nothing waits on it.
                    Thread.sleep(forTimeInterval: 0.005)
                }
                group.leave()
            }

            // Thread 2: Repeated stop calls.
            group.enter()
            queue.async {
                for _ in 0..<30 {
                    self.engine.stop()
                    // timed-wait: paces this thread's calls against the others; nothing waits on it.
                    Thread.sleep(forTimeInterval: 0.005)
                }
                group.leave()
            }

            // Thread 3: Repeated retrieve calls.
            group.enter()
            queue.async {
                for _ in 0..<30 {
                    let result = self.engine.retrieveSamples(
                        from: 0, through: UInt64.max)
                    lock.lock()
                    if case .faulted = result { faultSeen = true }
                    lock.unlock()
                    // timed-wait: paces this thread's calls against the others; nothing waits on it.
                    Thread.sleep(forTimeInterval: 0.005)
                }
                group.leave()
            }

            group.wait()

            XCTAssertFalse(faultSeen,
                "No faulted state should occur during three-way contention")
            XCTAssertFalse(engine.isFaultedForTesting,
                "Engine should not be faulted after contention test")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        // MARK: Frame Address Validation

        func test_realSampler_frameAddressesArePlausible() throws {
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(waitForSamples(atLeast: 2))

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }

            XCTAssertGreaterThan(pr.samples.count, 0)

            for (i, sample) in pr.samples.enumerated() {
                let frames = sample.frames
                XCTAssertFalse(frames.isEmpty,
                    "Sample \(i) should have frames")
                for (j, addr) in frames.enumerated() {
                    // Frame addresses should be non-zero and in a plausible
                    // range for user-space code (above 4KB page-zero guard).
                    XCTAssertNotEqual(addr, 0,
                        "Sample \(i) frame \(j) should not be zero")
                    XCTAssertGreaterThan(addr, 0x1000,
                        "Sample \(i) frame \(j) should be above page-zero guard")
                }
            }
        }

        // MARK: Stop During Retrieve

        func test_stop_duringRetrieve_noCorruption() throws {
            // A running sampler with samples in its ring, so stop() has a live worker to stop while
            // retrieves read the ring it is writing.
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForSamples(atLeast: 3))

            let group = DispatchGroup()
            let lock = NSLock()
            var results: [ProfilingEngine.RetrieveResult] = []

            // Retrieve repeatedly on a background thread (a bounded number of times) while the main
            // thread stops the sampler. stop() doesn't acquire the gate, so this exercises the
            // interaction between the non-gated stop and gated retrieve.
            group.enter()
            DispatchQueue.global().async {
                for _ in 0..<50 {
                    let result = self.engine.retrieveSamples(from: 0, through: UInt64.max)
                    lock.lock()
                    results.append(result)
                    lock.unlock()
                }
                group.leave()
            }

            engine.stop()

            XCTAssertEqual(group.wait(timeout: .now() + 30), .success, "retrieves must finish")
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))

            lock.lock()
            let collected = results
            lock.unlock()
            XCTAssertEqual(collected.count, 50)

            // Every retrieve returned valid data (or was told to retry); none crashed or corrupted.
            for result in collected {
                switch result {
                case .success(let pr, _):
                    // If we got data, timestamps must be ordered.
                    if pr.samples.count > 1 {
                        for i in 1..<pr.samples.count {
                            XCTAssertGreaterThan(
                                pr.samples[i].timestamp,
                                pr.samples[i - 1].timestamp)
                        }
                    }
                case .busy:
                    break  // Acceptable under contention.
                default:
                    XCTFail("Unexpected retrieve result: \(result)")
                }
            }

            // The samples captured before stop() are still all there once the worker has exited.
            guard case .success(let final, _) = engine.retrieveSamples(from: 0, through: UInt64.max) else {
                return XCTFail("Expected .success after stop")
            }
            XCTAssertGreaterThanOrEqual(final.samples.count, 3)
        }

        // MARK: Zero-Frame Sample Frames

        func test_sampleFrames_zeroFrameSample_isEmpty() throws {
            XCTAssertTrue(engine.allocateBufferForTesting())

            // Write a sample by constructing a zero-frame record.
            // The C layer supports zero-frame records (header only).
            let emptyFrames: [UInt] = []
            XCTAssertTrue(engine.writeSampleForTesting(
                timestamp: 42, frames: emptyFrames))

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }

            XCTAssertEqual(pr.samples.count, 1)
            let frames = try XCTUnwrap(pr.samples.first).frames
            XCTAssertTrue(frames.isEmpty,
                "a zero-frame sample's frames should be empty")
        }

        // MARK: Singleton Identity

        func test_shared_returnsSameInstance() {
            let a = ProfilingEngine.shared
            let b = ProfilingEngine.shared
            XCTAssertTrue(a === b,
                "ProfilingEngine.shared must always return the same instance")
        }

        // MARK: High-Throughput Stress

        func test_highThroughputRetrieve_duringActiveSampling() throws {
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 100, minSamplingIntervalMs: 5)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(waitForSamples(atLeast: 1))

            // Hammer retrieve from multiple threads.
            let group = DispatchGroup()
            let queue = DispatchQueue(
                label: "test.engine.hightp", attributes: .concurrent)
            var corruptionCount = 0
            var successCount = 0
            let lock = NSLock()

            let totalCalls = 200
            for _ in 0..<totalCalls {
                group.enter()
                queue.async {
                    let result = self.engine.retrieveSamples(
                        from: 0, through: UInt64.max)
                    lock.lock()
                    if case .success(let pr, _) = result {
                        successCount += 1
                        if pr.samples.count > 1 {
                            for i in 1..<pr.samples.count {
                                if pr.samples[i].timestamp
                                    <= pr.samples[i - 1].timestamp
                                {
                                    corruptionCount += 1
                                    break
                                }
                            }
                        }
                        for sample in pr.samples {
                            if sample.frameRange.upperBound > pr.frames.count {
                                corruptionCount += 1
                                break
                            }
                        }
                    }
                    lock.unlock()
                    group.leave()
                }
            }

            group.wait()

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))

            XCTAssertGreaterThan(successCount, 0,
                "At least some high-throughput retrieves should succeed")
            XCTAssertEqual(corruptionCount, 0,
                "No corruption during high-throughput retrieve stress test")
        }

        // MARK: Fault Injection with nil reason

        func test_injectFault_nilReason_reportsNoReasonGiven() {
            emb_sampler_inject_fault_for_testing(nil)

            // The C layer should use "no reason given" fallback.
            XCTAssertEqual(engine.state, .faulted(reason: "no reason given"))

            // start should return faulted with the fallback reason.
            XCTAssertEqual(engine.start(), .faulted(reason: "no reason given"))
        }

        // MARK: Non-Main-Thread Start

        func test_start_fromNonMainThread_withoutCachedMainThread_fails() {
            // Clear cached main thread info to simulate the case where the
            // constructor ran on a non-main thread (e.g. dlopen from background).
            // Restored before the test ends, so no later test depends on this one's order.
            emb_sampler_set_main_thread_for_testing(0, nil)
            defer { ProfilingEngine.recacheMainThreadForTesting() }

            let expectation = expectation(description: "start from background")
            var result: ProfilingEngine.StartResult?

            DispatchQueue.global().async {
                result = self.engine.start()
                expectation.fulfill()
            }

            wait(for: [expectation], timeout: 5)
            XCTAssertEqual(result, .samplerStartFailed(.noMainThread),
                "Starting from non-main thread without cached info should fail")
        }

        // MARK: Start Under Gate Contention

        // retrieveSamples holds the backing gate for its whole read, so from Swift a start that races it either
        // gets the gate (and resets the idle ring, since no reader can be inside it) or times out on the gate.
        // The ring-level reset retry for a reader inside the ring cannot be reached from here; the ring tests
        // cover reset against a held reader.
        func test_start_sameCapacity_whileRetrieveLoopRuns_returnsStartedOrBusy() throws {
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10)

            // Allocate buffer and write data so each retrieve has something to read.
            XCTAssertTrue(engine.allocateBufferForTesting(configuration: config))
            for ts: UInt64 in stride(from: 100, through: 5000, by: 100) {
                XCTAssertTrue(engine.writeSampleForTesting(
                    timestamp: ts, frames: Array(repeating: UInt(ts), count: 20)))
            }

            final class StopFlag: @unchecked Sendable {
                private let lock = NSLock()
                private var _stop = false
                var isSet: Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    return _stop
                }
                func set() {
                    lock.lock()
                    _stop = true
                    lock.unlock()
                }
            }
            let stop = StopFlag()
            let group = DispatchGroup()

            group.enter()
            DispatchQueue.global().async {
                while !stop.isSet {
                    _ = self.engine.retrieveSamples(from: 0, through: UInt64.max)
                }
                group.leave()
            }

            for _ in 0..<10 {
                let result = engine.start(configuration: config)
                switch result {
                case .started:
                    engine.stop()
                    XCTAssertTrue(waitForFullStop())
                case .busy:
                    break
                default:
                    XCTFail("Expected .started or .busy while a retrieve loop runs, got \(result)")
                }
            }

            stop.set()
            group.wait()

            // With the reader gone the gate is free, so a start must succeed.
            XCTAssertEqual(engine.start(configuration: config), .started)
            engine.stop()
            XCTAssertTrue(waitForFullStop())
            XCTAssertFalse(engine.isFaultedForTesting,
                "Engine should not fault during gate contention")
        }

        // MARK: Corrupted frame_count Defense-in-Depth

        // The ring stores up to UInt16.max frames a record, but the engine caps a sample at EMB_MAX_STACK_FRAMES.
        // A record above the cap stops the parse there: the samples before it come back, nothing after it does,
        // and the result says it is incomplete.
        func test_retrieveSamples_recordAboveFrameCap_returnsEarlierSamplesIncomplete() {
            XCTAssertTrue(engine.allocateBufferForTesting())

            XCTAssertTrue(engine.writeSampleForTesting(
                timestamp: 100, frames: [0xAAAA, 0xBBBB]))
            XCTAssertTrue(engine.writeSampleForTesting(
                timestamp: 200, frames: Array(repeating: 0xCCCC, count: Int(EMB_MAX_STACK_FRAMES) + 1)))
            XCTAssertTrue(engine.writeSampleForTesting(
                timestamp: 300, frames: [0xDDDD]))

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, let isComplete) = result else {
                return XCTFail("Expected .success, got \(result)")
            }
            XCTAssertFalse(isComplete, "a parse that stopped short must not report complete")
            XCTAssertEqual(pr.samples.count, 1)
            XCTAssertEqual(pr.samples.first?.timestamp, 100)
            XCTAssertEqual(pr.samples.first.map { Array($0.frames) }, [0xAAAA, 0xBBBB])
        }

        // MARK: Flags and Thread State End to End

        /// With one frame allowed, every real sample keeps only the PC and is flagged truncated, since the
        /// sampled thread always has callers.
        func test_realSampler_maxFramesOne_everySampleTruncated() throws {
            let config = try ProfilingConfiguration(samplingIntervalMs: 10, minSamplingIntervalMs: 1, maxFramesPerSample: 1)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForSamples(atLeast: 3))
            engine.stop()
            XCTAssertTrue(waitForFullStop())

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                return XCTFail("Expected .success, got \(result)")
            }
            XCTAssertGreaterThanOrEqual(pr.samples.count, 3)
            for sample in pr.samples {
                XCTAssertEqual(sample.frames.count, 1)
                XCTAssertTrue(sample.flags.contains(.truncated), "sample at \(sample.timestamp) not flagged truncated")
            }
        }

        /// A thread that spins on the CPU is sampled as running. The sampler targets a spinning test thread
        /// in place of the main thread for this test.
        func test_realSampler_spinningThread_samplesAreRunning() throws {
            let thread = try XCTUnwrap(emb_test_thread_create(10))
            defer { emb_test_thread_destroy(thread) }
            let port = emb_test_thread_get_port(thread)
            emb_sampler_set_main_thread_for_testing(port, try XCTUnwrap(pthread_from_mach_thread_np(port)))
            defer { ProfilingEngine.recacheMainThreadForTesting() }

            let config = try ProfilingConfiguration(samplingIntervalMs: 10, minSamplingIntervalMs: 1)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForSamples(atLeast: 3))
            // Stopped and reaped before the defers restore the main thread and end the test thread.
            engine.stop()
            XCTAssertTrue(waitForFullStop())

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                return XCTFail("Expected .success, got \(result)")
            }
            XCTAssertGreaterThanOrEqual(pr.samples.count, 3)
            XCTAssertEqual(Set(pr.samples.map(\.threadState)), [.running])
        }

        // MARK: Minimum Valid Configuration Boundaries

        func test_start_minimumInterval_succeeds() throws {
            // samplingIntervalMs=10, minSamplingIntervalMs=4 is the most
            // aggressive valid configuration. Verify it starts and captures.
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 10, minSamplingIntervalMs: 4)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(waitForSamples(atLeast: 3), "the sampler should capture samples at 100 Hz")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }
            XCTAssertGreaterThan(pr.samples.count, 0,
                "Should capture samples at the minimum 10 ms interval")
        }

        func test_start_minimumMaxFrames_succeeds() throws {
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 100, minSamplingIntervalMs: 10,
                maxFramesPerSample: 1)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(waitForSamples(atLeast: 2))

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }
            XCTAssertGreaterThan(pr.samples.count, 0,
                "Should capture samples with maxFrames=1")
            for (i, sample) in pr.samples.enumerated() {
                let frames = sample.frames
                XCTAssertLessThanOrEqual(frames.count, 1,
                    "Sample \(i) should have at most 1 frame")
            }
        }

        func test_start_minimumBufferCapacity_succeeds() throws {
            // bufferCapacityBytes just above 128 KB minimum; gets rounded up to a page boundary.
            let config = try ProfilingConfiguration(
                samplingIntervalMs: 100, minSamplingIntervalMs: 10,
                bufferCapacityBytes: 131073)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(waitForSamples(atLeast: 2))

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))

            let result = engine.retrieveSamples(from: 0, through: UInt64.max)
            guard case .success(let pr, _) = result else {
                XCTFail("Expected .success, got \(result)")
                return
            }
            // With a single-page buffer, some samples may be evicted, but
            // we should still get at least one.
            XCTAssertGreaterThan(pr.samples.count, 0,
                "Should capture samples even with minimum buffer capacity")
        }

        // MARK: High-Pressure Concurrent Lifecycle

        func test_highPressure_concurrentStartStopRetrieve() throws {
            let group = DispatchGroup()
            let queue = DispatchQueue(
                label: "test.engine.highpressure", attributes: .concurrent)

            let config = try ProfilingConfiguration(
                samplingIntervalMs: 50, minSamplingIntervalMs: 10)
            var faultSeen = false
            var corruptionSeen = false
            let lock = NSLock()

            let iterations = 100

            // Thread 1: Rapid start attempts.
            group.enter()
            queue.async {
                for _ in 0..<iterations {
                    let result = self.engine.start(configuration: config)
                    lock.lock()
                    if case .faulted = result { faultSeen = true }
                    lock.unlock()
                    // timed-wait: paces this thread's calls against the others; nothing waits on it.
                    Thread.sleep(forTimeInterval: 0.001)
                }
                group.leave()
            }

            // Thread 2: Rapid stop calls.
            group.enter()
            queue.async {
                for _ in 0..<iterations {
                    self.engine.stop()
                    // timed-wait: paces this thread's calls against the others; nothing waits on it.
                    Thread.sleep(forTimeInterval: 0.001)
                }
                group.leave()
            }

            // Threads 3-6: Rapid retrieve calls.
            for _ in 0..<4 {
                group.enter()
                queue.async {
                    for _ in 0..<iterations {
                        let result = self.engine.retrieveSamples(
                            from: 0, through: UInt64.max)
                        lock.lock()
                        if case .faulted = result { faultSeen = true }
                        if case .success(let pr, _) = result, pr.samples.count > 1 {
                            for i in 1..<pr.samples.count {
                                if pr.samples[i].timestamp
                                    <= pr.samples[i - 1].timestamp
                                {
                                    corruptionSeen = true
                                    break
                                }
                            }
                            for sample in pr.samples {
                                if sample.frameRange.upperBound > pr.frames.count {
                                    corruptionSeen = true
                                    break
                                }
                            }
                        }
                        lock.unlock()
                        // timed-wait: paces this thread's calls against the others; nothing waits on it.
                        Thread.sleep(forTimeInterval: 0.001)
                    }
                    group.leave()
                }
            }

            group.wait()

            XCTAssertFalse(faultSeen,
                "No faulted state should occur during high-pressure contention")
            XCTAssertFalse(corruptionSeen,
                "No data corruption should occur during high-pressure contention")
            XCTAssertFalse(engine.isFaultedForTesting,
                "Engine should not be faulted after high-pressure test")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        // MARK: - Private helpers

        /// Inject a fault at the C level. Wraps the C test-only API.
        private func _injectFault(_ reason: String) {
            // The C function copies the reason into a static buffer via strlcpy,
            // so it's safe to pass Swift's temporary C string bridging directly.
            emb_sampler_inject_fault_for_testing(reason)
        }
    }

#endif
