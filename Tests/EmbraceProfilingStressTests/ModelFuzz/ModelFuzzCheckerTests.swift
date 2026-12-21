//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import XCTest

    /// The S2 checkers on hand-written logs, without the engine, so they run in the normal suite. Each
    /// illegal log must be caught (several were accepted before ops' transitions were limited to once each,
    /// in order), and each legal race must pass, so the fuzz can neither go green on a wrong engine nor
    /// fail a right one here.
    final class ModelFuzzCheckerTests: XCTestCase {
        private let session = SessionDesc(config: .a, fileName: nil, paused: false)

        private func entry(
            _ index: Int, thread: Int, _ op: FuzzOp, _ before: CState, _ after: CState, _ observed: Observed,
            t0: UInt64, t1: UInt64, fileName: String? = nil
        ) -> LogEntry {
            LogEntry(
                index: index, thread: thread, op: op, t0: t0, t1: t1, tb: t0, before: before.rawValue, after: after.rawValue,
                observed: observed, fileName: fileName)
        }

        private func classes(_ violations: [Violation]) -> [String] { violations.map(\.failureClass) }

        // MARK: - Free mode

        func test_free_isActiveFalseWhileRunning_withOnlyAStartOverlapping_isCaught() {
            let log = [
                entry(0, thread: 0, .isActive, .running, .running, .bool(false), t0: 100, t1: 300),
                entry(0, thread: 1, .start(.a, .memory, paused: false), .running, .running, .alreadyActive(session), t0: 150, t1: 250)
            ]
            XCTAssertEqual(classes(FreeModeChecker.check(log)), ["isActive: illegal false"])
        }

        func test_free_pauseAppliedWhileStopped_withAWinningStartOverlapping_isCaught() {
            // The start leaves STOPPED for good: it cannot also bring the state back for the pause's last read.
            let log = [
                entry(0, thread: 0, .pause, .stopped, .stopped, .bool(true), t0: 100, t1: 300),
                entry(0, thread: 1, .start(.a, .memory, paused: false), .stopped, .starting, .started, t0: 150, t1: 250)
            ]
            XCTAssertEqual(classes(FreeModeChecker.check(log)), ["pause: illegal true"])
        }

        func test_free_aStartedResultNeedsTheStartToWin() {
            let log = [entry(0, thread: 0, .start(.a, .memory, paused: false), .running, .running, .started, t0: 100, t1: 200)]
            XCTAssertEqual(classes(FreeModeChecker.check(log)), ["start: illegal .started"])
        }

        func test_free_aStateChangeNoOpCanMake_isCaught() {
            let log = [entry(0, thread: 0, .state, .running, .starting, .state(.running(paused: false)), t0: 100, t1: 200)]
            XCTAssertEqual(classes(FreeModeChecker.check(log)), ["state: state path"])
        }

        func test_free_stopThenRestartAroundAnIsActive_isLegal() {
            // A stop, the worker's exit, a reap and a fresh start all happen while isActive runs, so it can see
            // the sampler inactive between two RUNNING reads.
            let log = [
                entry(0, thread: 0, .isActive, .running, .running, .bool(false), t0: 100, t1: 400),
                entry(0, thread: 1, .stop, .running, .stopping, .done, t0: 150, t1: 160),
                entry(0, thread: 2, .start(.a, .memory, paused: false), .stopping, .starting, .started, t0: 170, t1: 250)
            ]
            XCTAssertEqual(classes(FreeModeChecker.check(log)), [])
        }

        func test_free_busyWithNoGatedOpOverlapping_isCaught() {
            let log = [
                entry(0, thread: 0, .retrieve(.all), .stopped, .stopped, .retrieveBusy, t0: 100, t1: 200),
                entry(0, thread: 1, .isActive, .stopped, .stopped, .bool(false), t0: 150, t1: 160)
            ]
            XCTAssertEqual(classes(FreeModeChecker.check(log)), ["retrieve: illegal .retrieveBusy"])
        }

        func test_free_environmentFailure_isCaught() {
            let log = [
                entry(0, thread: 0, .start(.a, .newFile, paused: false), .stopped, .stopped, .environmentFailure("storageSetupFailed"), t0: 100, t1: 200)
            ]
            XCTAssertEqual(classes(FreeModeChecker.check(log)), ["start: illegal .environmentFailure"])
        }

        func test_free_unreadable_isLegalOnlyWhileAStartRecreatesTheFile() {
            let recover = entry(0, thread: 0, .recover(0), .stopped, .stopped, .unreadable("truncated"), t0: 100, t1: 200, fileName: "f")
            XCTAssertEqual(classes(FreeModeChecker.check([recover])), ["recover: illegal .unreadable"])

            var overlapped = recover
            overlapped.after = CState.starting.rawValue
            let recreating = entry(0, thread: 1, .start(.a, .reusedFile(0), paused: false), .stopped, .starting, .started, t0: 120, t1: 180, fileName: "f")
            XCTAssertEqual(classes(FreeModeChecker.check([overlapped, recreating])), [])
        }

        func test_free_badSamples_areCaught() {
            let summary = SampleSummary(count: 3, minFrames: 1, maxFrames: 2, ordered: false)
            let log = [entry(0, thread: 0, .retrieve(.all), .stopped, .stopped, .retrieved(summary, isComplete: true), t0: 100, t1: 200)]
            XCTAssertEqual(classes(FreeModeChecker.check(log)), ["retrieve: retrieve data"])
        }

        // MARK: - Paths

        func test_paths_eachOpMovesTheStateOnlyOnceAndInOrder() {
            let start = ProgramInstance(program: .start(won: OpProgram.Won.allCases), fresh: true)
            // A fresh start can reap and then win, but not first stop the session it has not started yet.
            XCTAssertEqual(Transitions.between(.running, .running, instances: [start]), CStates(.running))
            XCTAssertTrue(Transitions.reachable(.zombie, .running, instances: [start]))
            // One that may be anywhere in its program can stop its own session, but then it is done.
            let anywhere = ProgramInstance(program: start.program, fresh: false)
            XCTAssertTrue(Transitions.reachable(.running, .zombie, instances: [anywhere]))
            XCTAssertFalse(Transitions.reachable(.running, .starting, instances: [anywhere]))
            XCTAssertTrue(Transitions.reachable(.running, .starting, instances: [anywhere, anywhere]))
        }

        // MARK: - Observer

        func test_observer_catchesAChangeNoInFlightOpCanMake() {
            XCTAssertNotNil(StateObserver.check(from: .running, to: .stopping, window: [.state], hooks: false))
            XCTAssertNotNil(StateObserver.check(from: .stopped, to: .starting, window: [.stop, .isActive], hooks: false))
            XCTAssertNotNil(StateObserver.check(from: .running, to: .starting, window: [.start(.a, .memory, paused: false)], hooks: false))
        }

        func test_observer_acceptsTheWorkerAndOpsInFlight() {
            XCTAssertNil(StateObserver.check(from: .stopping, to: .zombie, window: [], hooks: false))
            XCTAssertNil(StateObserver.check(from: .running, to: .stopping, window: [.stop], hooks: false))
            XCTAssertNil(StateObserver.check(from: .zombie, to: .stopped, window: [.isActive], hooks: false))
            let twoStarts: [FuzzOp] = [.start(.a, .memory, paused: false), .start(.b, .memory, paused: false)]
            XCTAssertNil(StateObserver.check(from: .running, to: .starting, window: twoStarts, hooks: false))
            // With hooks, a start's entry hook can stop the session before the start itself reaps and wins.
            XCTAssertNil(StateObserver.check(from: .running, to: .starting, window: [twoStarts[0]], hooks: true))
        }

        // MARK: - Serial model

        func test_model_catchesAnIllegalResultAndAnEnvironmentFailure() {
            var model = EngineModel()
            XCTAssertEqual(classes(model.apply(entry(0, thread: 0, .start(.a, .memory, paused: false), .stopped, .starting, .started, t0: 100, t1: 200))), [])
            XCTAssertEqual(classes(model.apply(entry(1, thread: 0, .isActive, .running, .running, .bool(false), t0: 300, t1: 400))), ["isActive: illegal false"])

            var fresh = EngineModel()
            let failure = entry(0, thread: 0, .start(.a, .newFile, paused: false), .stopped, .stopped, .environmentFailure("storageSetupFailed"), t0: 100, t1: 200)
            XCTAssertEqual(classes(fresh.apply(failure)), ["start: illegal .environmentFailure"])
        }
    }

#endif
