//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import EmbraceProfilingTestSupportSwift
    import Foundation
    import XCTest

    @testable import EmbraceProfiling

    /// What the C race hooks reach. A hook is a C function pointer and cannot capture, so its state
    /// lives here; each test's setUp starts it fresh.
    private enum RaceHookState {
        /// Signalled to let a worker held by `holdWorkerInStarting` go on.
        static var releaseWorker = DispatchSemaphore(value: 0)
        /// Whether `releaseHeldWorkerAndWaitForExit` saw the held worker exit.
        static var startHookSawWorkerExit = false
    }

    /// Worker hook: holds the new worker in STARTING until `releaseWorker` is signalled. The 10 s cap only
    /// keeps a broken test from hanging the run.
    private let holdWorkerInStarting: @convention(c) () -> Void = {
        _ = RaceHookState.releaseWorker.wait(timeout: .now() + 10)
    }

    /// One-shot start hook: clears both hooks, releases the held worker (a stop has moved its session to
    /// STOPPING), and returns once that worker has exited to ZOMBIE, so the emb_sampler_start it runs in
    /// reaps it and wins a fresh session. Nothing else reaps meanwhile: the test thread is inside that start.
    private let releaseHeldWorkerAndWaitForExit: @convention(c) () -> Void = {
        emb_sampler_set_start_hook_for_testing(nil)
        emb_sampler_set_worker_starting_hook_for_testing(nil)
        RaceHookState.releaseWorker.signal()
        RaceHookState.startHookSawWorkerExit = waitUntil { emb_sampler_get_state() == EMB_SAMPLER_ZOMBIE }
    }

    /// Races the engine cannot be driven into by timing alone, forced with the sampler's test-only hooks
    /// (emb_sampler_testing.h).
    final class ProfilingEngineRaceTests: XCTestCase {
        private var engine: ProfilingEngine { ProfilingEngine.shared }
        private var dir: URL!

        override func setUp() {
            super.setUp()
            RaceHookState.releaseWorker = DispatchSemaphore(value: 0)
            RaceHookState.startHookSawWorkerExit = false
            engine.resetForTesting()
            dir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("embprof-race-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        override func tearDown() {
            // Release a worker a failed test left held, so the reset's stop can finish.
            emb_sampler_set_start_hook_for_testing(nil)
            emb_sampler_set_worker_starting_hook_for_testing(nil)
            RaceHookState.releaseWorker.signal()
            engine.resetForTesting()
            if let dir { try? FileManager.default.removeItem(at: dir) }
            super.tearDown()
        }

        private func sessionID(_ byte: UInt8) -> ProfilingSessionID {
            ProfilingSessionID(hexString: String(repeating: String(format: "%02x", byte), count: 16))!
        }

        private func path(of id: ProfilingSessionID) -> String {
            dir.appendingPathComponent(ProfilingEngine.sessionFileName(for: id)).path
        }

        /// The engine sees the previous session still stopping and keeps its backing, but that session's
        /// worker exits before emb_sampler_start reaps, so the C start wins a fresh session on the kept
        /// backing. The engine stops it and reports `.previousSessionStopping`, without creating the
        /// caller's file or replacing the session it describes.
        func test_start_whenStoppingWorkerExitsDuringStart_returnsPreviousSessionStopping_andMakesNoFile() throws {
            let first = sessionID(0xA1)
            let second = sessionID(0xA2)

            emb_sampler_set_worker_starting_hook_for_testing(holdWorkerInStarting)
            XCTAssertEqual(engine.start(storage: .file(directory: dir, sessionId: first), paused: true), .started)
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_STARTING)
            engine.stop()
            XCTAssertEqual(emb_sampler_get_state(), EMB_SAMPLER_STOPPING, "the held worker keeps the session stopping")

            emb_sampler_set_start_hook_for_testing(releaseHeldWorkerAndWaitForExit)
            let result = engine.start(storage: .file(directory: dir, sessionId: second), paused: true)

            XCTAssertTrue(RaceHookState.startHookSawWorkerExit, "the held worker exited inside emb_sampler_start")
            XCTAssertEqual(result, .previousSessionStopping)
            XCTAssertFalse(FileManager.default.fileExists(atPath: path(of: second)), "no file for the refused session")
            XCTAssertEqual(engine.activeSession,
                           ProfilingEngine.ActiveSession(configuration: .default,
                                                         storage: .file(directory: dir, sessionId: first), paused: true))

            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))
            XCTAssertTrue(FileManager.default.fileExists(atPath: path(of: first)))
        }

        /// While the worker has not reached RUNNING, a second start (same or different configuration)
        /// reports the session as already active, pause is accepted, and a stop ends the session without
        /// a sample once the worker goes on.
        func test_workerHeldInStarting_startsReportAlreadyActive_andStopEndsWithoutSamples() throws {
            let config = try ProfilingConfiguration(samplingIntervalMs: 10, minSamplingIntervalMs: 1)
            let other = try ProfilingConfiguration(samplingIntervalMs: 20, minSamplingIntervalMs: 1)

            emb_sampler_set_worker_starting_hook_for_testing(holdWorkerInStarting)
            XCTAssertEqual(engine.start(configuration: config), .started)
            XCTAssertEqual(engine.state, .starting)

            let active = ProfilingEngine.ActiveSession(configuration: config, storage: .inMemory, paused: false)
            XCTAssertEqual(engine.start(configuration: config), .alreadyActive(active))
            XCTAssertEqual(engine.start(configuration: other), .alreadyActive(active),
                           "STARTING cannot compare configurations, so a different one is not a mismatch")
            XCTAssertTrue(engine.pause())

            engine.stop()
            XCTAssertEqual(engine.state, .stopping)

            emb_sampler_set_worker_starting_hook_for_testing(nil)
            RaceHookState.releaseWorker.signal()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))
            XCTAssertEqual(engine.state, .idle)

            let retrieved = engine.retrieveSamples(from: 0, through: .max)
            guard case let .success(result, isComplete) = retrieved else {
                return XCTFail("expected .success, got \(retrieved)")
            }
            XCTAssertEqual(result.samples.count, 0, "the worker never reached RUNNING, so it took no sample")
            XCTAssertTrue(isComplete)
        }
    }

#endif
