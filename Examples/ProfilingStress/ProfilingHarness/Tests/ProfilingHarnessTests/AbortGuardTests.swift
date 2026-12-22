//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import ProfilingHarnessC
    import XCTest

    /// The abort guard's decision, driven with a synthetic clock: when it aborts for a stuck watchdog, and when
    /// it must not.
    final class AbortGuardTests: XCTestCase {
        let ms: UInt64 = 1_000_000
        let stale = PROFHARNESS_GUARD_STALE_NS
        let tick = PROFHARNESS_GUARD_TICK_NS

        /// Wakes every tick from `from` to `through` (exclusive) with `heartbeat(now)`; returns the first action
        /// that is not wait, with its time.
        private func run(
            _ state: inout profharness_guard_state_t, from: UInt64, through: UInt64, watching: Bool = true, abortAt: UInt64 = 0,
            heartbeat: (UInt64) -> UInt64
        ) -> (UInt64, profharness_guard_action_t)? {
            var now = from
            while now < through {
                let action = profharness_guard_decide(&state, now, heartbeat(now), watching, abortAt, stale)
                if action != PROFHARNESS_GUARD_WAIT { return (now, action) }
                now += tick
            }
            return nil
        }

        func test_beatingWatchdog_neverAborts() {
            var state = profharness_guard_state_t()
            XCTAssertNil(run(&state, from: 1000 * ms, through: 60_000 * ms) { $0 / (10 * ms) })
        }

        func test_heartbeatStoppedFor3s_aborts() {
            var state = profharness_guard_state_t()
            let stopAt: UInt64 = 5000 * ms
            let result = run(&state, from: 1000 * ms, through: 20_000 * ms) { now in min(now, stopAt) / (10 * ms) }
            let (at, action) = try! XCTUnwrap(result)
            XCTAssertEqual(action, PROFHARNESS_GUARD_ABORT_HEARTBEAT)
            XCTAssertGreaterThanOrEqual(at, stopAt + stale - tick)
            XCTAssertLessThanOrEqual(at, stopAt + stale + tick)
        }

        func test_notWatching_neverAbortsForTheHeartbeat() {
            var state = profharness_guard_state_t()
            XCTAssertNil(run(&state, from: 1000 * ms, through: 20_000 * ms, watching: false) { _ in 7 })
        }

        func test_watchingStartsLate_theClockStartsThen() {
            var state = profharness_guard_state_t()
            XCTAssertNil(run(&state, from: 1000 * ms, through: 10_000 * ms, watching: false) { _ in 7 })
            // A stale heartbeat from before watching began does not count against the watchdog.
            let result = run(&state, from: 10_000 * ms, through: 20_000 * ms) { _ in 7 }
            let at = try! XCTUnwrap(result).0
            XCTAssertGreaterThanOrEqual(at, 10_000 * ms + stale)
        }

        func test_processSuspended_restartsTheClock() {
            // The app spent 30 s in the background: every thread was suspended, the guard's own wake-up included.
            var state = profharness_guard_state_t()
            XCTAssertEqual(profharness_guard_decide(&state, 1000 * ms, 5, true, 0, stale), PROFHARNESS_GUARD_WAIT)
            XCTAssertEqual(profharness_guard_decide(&state, 31_000 * ms, 5, true, 0, stale), PROFHARNESS_GUARD_WAIT, "not a stuck watchdog")
            // If the watchdog then never beats again, it is.
            let result = run(&state, from: 31_000 * ms + tick, through: 40_000 * ms) { _ in 5 }
            XCTAssertEqual(result?.1, PROFHARNESS_GUARD_ABORT_HEARTBEAT)
        }

        func test_trigger_abortsAtItsDeadline_whateverTheHeartbeat() {
            var state = profharness_guard_state_t()
            let deadline: UInt64 = 6000 * ms
            // The watchdog stops beating once it starts writing the deadlock report; only the deadline counts.
            let result = run(&state, from: 1000 * ms, through: 20_000 * ms, abortAt: deadline) { _ in 3 }
            XCTAssertEqual(result?.1, PROFHARNESS_GUARD_ABORT_TRIGGERED)
            XCTAssertGreaterThanOrEqual(result?.0 ?? 0, deadline)
            XCTAssertLessThan(result?.0 ?? 0, deadline + tick)
        }

        func test_arm_startsTheGuardThread() {
            XCTAssertTrue(profharness_abort_guard_arm())
            XCTAssertTrue(profharness_abort_guard_arm(), "once per process; arming again is harmless")
        }
    }
#endif
