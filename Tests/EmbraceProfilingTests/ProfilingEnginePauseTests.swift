//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    @testable import EmbraceProfiling
    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import EmbraceProfilingTestSupportSwift
    import XCTest

    final class ProfilingEnginePauseTests: XCTestCase {

        // MARK: - Helpers

        private var engine: ProfilingEngine { ProfilingEngine.shared }

        private func waitForCapturing(
            _ expected: Bool,
            timeout: TimeInterval = 5
        ) -> Bool {
            waitUntil(timeout: timeout) { engine.isCapturing == expected }
        }

        /// Wait until the C sampler has fully exited (state is no longer active).
        /// `waitForCapturing(false)` succeeds the moment isCapturing flips false,
        /// which can be true while paused — use this when we want to wait for the
        /// worker thread to actually exit (e.g. after stop-from-paused).
        private func waitForFullStop(timeout: TimeInterval = 5) -> Bool {
            waitUntil(timeout: timeout) { !emb_sampler_is_active() }
        }

        /// Poll until a full-range retrieve returns at least `count` samples.
        private func waitForSamples(atLeast count: Int) -> Bool {
            waitUntil { currentSampleCount() >= count }
        }

        /// How long a window that must see no new sample lasts: four sampling intervals of ``fastConfig``.
        private static let quietWindow: TimeInterval = 0.2

        /// Configuration used throughout: 50ms cadence with 5ms drift floor.
        /// Fast enough for tests to observe sample growth in a few hundred ms,
        /// slow enough that pause observation latency (one cycle) is measurable.
        private static let fastConfig = try! ProfilingConfiguration(
            samplingIntervalMs: 50, minSamplingIntervalMs: 5)

        /// The worker is alive with its pause flag set: `.running(paused: true)`, or `.starting` with the
        /// flag already set. `state` reports no flag while starting, so this reads the C flag then; start
        /// sets it before the worker thread exists.
        private var isPausedWhileAlive: Bool {
            switch engine.state {
            case .running(let paused): return paused
            case .starting: return emb_sampler_is_paused()
            default: return false
            }
        }

        private func currentSampleCount() -> Int {
            switch engine.retrieveSamples(from: 0, through: UInt64.max) {
            case .success(let pr, _): return pr.samples.count
            default: return -1
            }
        }

        /// After `pause()`, the sample count once it has stopped moving: two reads two sampling intervals
        /// apart agree. The worker checks the pause flag once per tick, so a sample that raced `pause()`
        /// lands within one interval; a fixed settle window would assume the worker was scheduled in
        /// time, this waits until it provably was. Returns nil if the count never settled (or a read
        /// was busy) within `timeout`.
        private func settledSampleCount(timeout: TimeInterval = 5) -> Int? {
            var previous = currentSampleCount()
            var settled: Int?
            _ = waitUntil(timeout: timeout) {
                // timed-wait: two sampling intervals between reads; the loop ends once two reads agree.
                Thread.sleep(forTimeInterval: 0.1)
                let now = currentSampleCount()
                defer { previous = now }
                if now >= 0 && now == previous {
                    settled = now
                    return true
                }
                return false
            }
            return settled
        }

        override func setUp() {
            super.setUp()
            engine.resetForTesting()
        }

        override func tearDown() {
            engine.resetForTesting()
            super.tearDown()
        }

        // MARK: - Default state

        func test_state_idleByDefault() {
            XCTAssertEqual(engine.state, .idle)
        }

        func test_pause_beforeStart_returnsFalse() {
            XCTAssertFalse(engine.pause())
        }

        func test_resume_beforeStart_returnsFalse() {
            XCTAssertFalse(engine.resume())
        }

        // MARK: - Basic pause/resume

        func test_pause_whileCapturing_setsIsPaused() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))
            XCTAssertEqual(engine.state, .running(paused: false))

            XCTAssertTrue(engine.pause())
            XCTAssertEqual(engine.state, .running(paused: true))
            XCTAssertFalse(engine.isCapturing,
                "isCapturing must be false while paused")
            XCTAssertTrue(engine.isActive,
                "isActive must remain true while paused (worker still alive)")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        func test_resume_clearsIsPaused() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))
            XCTAssertTrue(engine.pause())
            XCTAssertEqual(engine.state, .running(paused: true))

            XCTAssertTrue(engine.resume())
            XCTAssertEqual(engine.state, .running(paused: false))

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        func test_pause_isIdempotent() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(engine.pause())
            XCTAssertTrue(engine.pause())  // Second call still returns true.
            XCTAssertEqual(engine.state, .running(paused: true))

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        func test_resume_isIdempotent() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(engine.resume())  // Already not paused.
            XCTAssertTrue(engine.resume())
            XCTAssertEqual(engine.state, .running(paused: false))

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        // MARK: - Sample growth

        func test_pause_stopsSampleGrowth() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(waitForSamples(atLeast: 2))
            XCTAssertTrue(engine.pause())

            guard let baseline = settledSampleCount() else {
                return XCTFail("the sample count never settled after pause()")
            }
            XCTAssertGreaterThan(baseline, 0,
                "Expected samples to have accumulated before pause")

            // timed-wait: a window in which no sample may be written.
            Thread.sleep(forTimeInterval: Self.quietWindow)
            let afterPause = currentSampleCount()
            XCTAssertEqual(afterPause, baseline,
                "Sample count must not grow while paused")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        func test_resume_resumesSampleGrowth() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))

            XCTAssertTrue(engine.pause())
            let beforeResume = currentSampleCount()

            XCTAssertTrue(engine.resume())
            // Two new samples, not one: a single sample that raced pause() could land after the baseline.
            XCTAssertTrue(waitForSamples(atLeast: beforeResume + 2),
                "Sample count must grow after resume")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        func test_multiplePauseResumeCycles_workCorrectly() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))

            for _ in 0..<5 {
                XCTAssertTrue(engine.pause())
                XCTAssertEqual(engine.state, .running(paused: true))
                // timed-wait: lets the worker see the pause on a tick; nothing is asserted about the window.
                Thread.sleep(forTimeInterval: 0.05)

                XCTAssertTrue(engine.resume())
                XCTAssertEqual(engine.state, .running(paused: false))
                // timed-wait: lets the worker see the resume on a tick; nothing is asserted about the window.
                Thread.sleep(forTimeInterval: 0.05)
            }

            // After all cycles, sampling should still be functional.
            let countA = currentSampleCount()
            XCTAssertTrue(waitForSamples(atLeast: countA + 1),
                "Sampling should continue after repeated pause/resume cycles")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        // MARK: - Pause-during-STARTING window

        func test_pause_immediatelyAfterStart_takesEffect() {
            // Synchronous start() then pause(): the worker is likely still in
            // STARTING when pause() runs. Pre-fix this returned false (pause
            // only accepted RUNNING) and the engine emitted samples until the
            // caller noticed and re-issued pause. With the C1 fix, pause()
            // accepts STARTING and takes effect from the worker's next loop
            // iteration onward.
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(engine.pause(),
                "pause() called immediately after start() must succeed even"
                + " when the worker is still in STARTING")

            XCTAssertTrue(waitUntil { engine.state == .running(paused: true) })
            XCTAssertFalse(engine.isCapturing)

            // The worker samples immediately on reaching RUNNING (the cadence sleep is at the
            // end of its loop), so it can win the race against this pause() and land exactly
            // one sample. That is inherent to starting unpaused and is not what this test
            // pins down — `paused: true` is the race-free way to begin at zero, covered
            // by test_resume_immediatelyAfterStartPaused_takesEffect. What must hold here is
            // that pause() is honoured rather than lost: at a 50ms cadence the quiet window below
            // would produce several samples if it were.
            guard let afterPause = settledSampleCount() else {
                return XCTFail("the sample count never settled after pause()")
            }
            XCTAssertLessThanOrEqual(afterPause, 1,
                "at most the single immediate sample may precede pause()")

            // timed-wait: a window in which no sample may be written.
            Thread.sleep(forTimeInterval: Self.quietWindow)
            XCTAssertEqual(currentSampleCount(), afterPause,
                "pause() applied during STARTING must stop all further sampling")

            engine.stop()
            XCTAssertTrue(waitForFullStop())
        }

        func test_resume_immediatelyAfterStartPaused_takesEffect() {
            // Symmetric companion: start with paused: true, then call
            // resume() synchronously. Without the C1 widening, resume would
            // return false and the engine would stay paused indefinitely.
            XCTAssertEqual(engine.start(configuration: Self.fastConfig, paused: true), .started)
            XCTAssertTrue(engine.resume(),
                "resume() called immediately after start(paused: true) must"
                + " succeed even when the worker is still in STARTING")

            XCTAssertTrue(waitForSamples(atLeast: 1),
                "Samples should accumulate: resume was applied during STARTING")
            XCTAssertEqual(engine.state, .running(paused: false))

            engine.stop()
            XCTAssertTrue(waitForFullStop())
        }

        // MARK: - start(paused: true)

        func test_startPaused_reportsPausedAndNotCapturing() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig, paused: true), .started)
            XCTAssertTrue(isPausedWhileAlive,
                "Pause flag is set in start() before pthread_create, so it's"
                + " observable as soon as start returns")

            // timed-wait: a window of several sampling intervals in which no sample may be written.
            Thread.sleep(forTimeInterval: Self.quietWindow)

            XCTAssertEqual(currentSampleCount(), 0,
                "No samples should have been written while start-paused")
            XCTAssertFalse(engine.isCapturing,
                "isCapturing must be false while paused, even after start")
            XCTAssertTrue(engine.isActive,
                "isActive must be true (worker thread is alive)")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        func test_startPaused_resumeCaptures() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig, paused: true), .started)
            XCTAssertTrue(isPausedWhileAlive)
            XCTAssertEqual(currentSampleCount(), 0)

            XCTAssertTrue(engine.resume())

            XCTAssertTrue(waitForSamples(atLeast: 1),
                "Samples should accumulate after resume from start-paused")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        // MARK: - Buffer persistence across pause

        func test_buffer_persistsAcrossPause() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))
            XCTAssertTrue(waitForSamples(atLeast: 2))

            // Pause first, then settle and snapshot the count: this avoids a
            // race where a sample lands between a pre-pause read and pause().
            XCTAssertTrue(engine.pause())
            guard let baseline = settledSampleCount() else {
                return XCTFail("the sample count never settled after pause()")
            }
            XCTAssertGreaterThan(baseline, 0,
                "Expected samples to have accumulated before pause")

            // The same samples remain readable on a subsequent retrieve.
            let secondRead = currentSampleCount()
            XCTAssertEqual(secondRead, baseline,
                "Existing samples must remain readable while paused")

            XCTAssertTrue(engine.resume())
            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        // MARK: - Stop while paused

        func test_stop_whilePaused_cleansUpCleanly() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))
            XCTAssertTrue(engine.pause())

            engine.stop()
            XCTAssertTrue(waitForFullStop(),
                "Worker thread should fully exit even when stopped from paused")

            // Samples should still be retrievable after stop-from-paused.
            switch engine.retrieveSamples(from: 0, through: UInt64.max) {
            case .success: break
            default: XCTFail("retrieveSamples should succeed after stop-from-paused")
            }
        }

        func test_state_idleAfterStopWhilePaused() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))
            XCTAssertTrue(engine.pause())
            XCTAssertEqual(engine.state, .running(paused: true))

            engine.stop()
            XCTAssertTrue(waitForFullStop())

            // state reports the pause flag only while running, so a residual
            // flag value on a stopped engine must not leak through.
            XCTAssertEqual(engine.state, .idle,
                "a stopped engine is idle, even if the underlying pause flag"
                + " was set before stop")
        }

        func test_pauseFlag_clearedAfterRestart() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))
            XCTAssertTrue(engine.pause())
            XCTAssertEqual(engine.state, .running(paused: true))

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))

            // Wait for full stop so we can restart.
            XCTAssertTrue(waitForFullStop())

            // Restart unpaused.
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))
            XCTAssertEqual(engine.state, .running(paused: false),
                "Pause flag should reset to start's paused argument on restart")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        // MARK: - Concurrency

        func test_pauseResume_fromBackgroundThread() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))

            let expectation = expectation(description: "pause/resume from background")
            DispatchQueue.global().async {
                XCTAssertTrue(self.engine.pause())
                XCTAssertEqual(self.engine.state, .running(paused: true))
                XCTAssertTrue(self.engine.resume())
                XCTAssertEqual(self.engine.state, .running(paused: false))
                expectation.fulfill()
            }
            wait(for: [expectation], timeout: 5)

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }

        func test_concurrentPauseResume_doesNotFault() {
            XCTAssertEqual(engine.start(configuration: Self.fastConfig), .started)
            XCTAssertTrue(waitForCapturing(true))

            let group = DispatchGroup()
            let queue = DispatchQueue(
                label: "test.engine.pause.concurrent", attributes: .concurrent)

            let iterations = 200
            for _ in 0..<iterations {
                group.enter()
                queue.async {
                    _ = self.engine.pause()
                    group.leave()
                }
                group.enter()
                queue.async {
                    _ = self.engine.resume()
                    group.leave()
                }
            }
            group.wait()

            XCTAssertFalse(engine.isFaultedForTesting,
                "Concurrent pause/resume must not fault the engine")

            // Settle on a known state and verify the engine still samples.
            XCTAssertTrue(engine.resume())
            let afterChurn = currentSampleCount()
            XCTAssertTrue(waitForSamples(atLeast: afterChurn + 1),
                "Sampling should be functional after concurrent pause/resume churn")

            engine.stop()
            XCTAssertTrue(waitForCapturing(false))
        }
    }

#endif
