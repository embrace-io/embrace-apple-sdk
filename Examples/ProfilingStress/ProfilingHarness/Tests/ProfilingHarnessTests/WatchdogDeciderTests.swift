//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import XCTest

    @testable import ProfilingHarness

    /// Drives the watchdog's decisions with a synthetic clock and suspend counts, so stalls and deadlocks are
    /// tested without stalling or deadlocking anything.
    final class WatchdogDeciderTests: XCTestCase {
        let ms: UInt64 = 1_000_000

        /// Ticks every 10 ms from `from` to `through` (inclusive) with one ping sent at `pingAt` and never
        /// answered, reading `suspendCount(now)`. Returns the actions that were not `.none`, with their time.
        private func run(
            _ decider: inout WatchdogDecider, pingAt: UInt64, from: UInt64, through: UInt64, suspendCount: (UInt64) -> Int32
        ) -> [(UInt64, WatchdogDecider.Action)] {
            var actions: [(UInt64, WatchdogDecider.Action)] = []
            var now = from
            while now <= through {
                let tick = now
                let action = decider.observe(now: tick, pendingSince: pingAt, readSuspendCount: { suspendCount(tick) })
                if action != .none { actions.append((tick, action)) }
                now += 10 * ms
            }
            return actions
        }

        func test_answeredPings_neverStall() {
            var decider = WatchdogDecider()
            for tick in 0..<1000 {
                XCTAssertEqual(decider.observe(now: UInt64(tick) * 10 * ms, pendingSince: tick % 2 == 0 ? nil : UInt64(tick) * 10 * ms, readSuspendCount: { 1 }), .none)
            }
        }

        func test_noReplyFor249ms_isNotAStall_andReadsNothing() {
            var decider = WatchdogDecider()
            var reads = 0
            let action = decider.observe(
                now: 249 * ms, pendingSince: 0 + 1,
                readSuspendCount: {
                    reads += 1
                    return 1
                })
            XCTAssertEqual(action, .none)
            XCTAssertEqual(reads, 0)
        }

        func test_stall_mainNotSuspended_isTheAppsOwnWork() {
            var decider = WatchdogDecider()
            let actions = run(&decider, pingAt: 1 * ms, from: 1 * ms, through: 400 * ms) { _ in 0 }
            XCTAssertEqual(actions.count, 1)
            XCTAssertEqual(actions[0].1, .stallBegan(pingAt: 1 * ms, suspendCount: 0))
            XCTAssertGreaterThanOrEqual(actions[0].0 - 1 * ms, 250 * ms)
            XCTAssertEqual(decider.reads, 15)  // 251...391 ms
            XCTAssertEqual(decider.suspendedReads, 0)

            // Answered: the stall ends, about as long as the last tick that saw it.
            let ended = decider.observe(
                now: 410 * ms, pendingSince: nil,
                readSuspendCount: {
                    XCTFail("no read after the reply")
                    return 0
                })
            guard case let .stallEnded(pingAt, duration) = ended else { return XCTFail("\(ended)") }
            XCTAssertEqual(pingAt, 1 * ms)
            XCTAssertEqual(duration, 390 * ms + 5 * ms)
        }

        func test_stall_mainSuspendedOnFiveConsecutiveReads_isF1() {
            var decider = WatchdogDecider()
            let actions = run(&decider, pingAt: 0 + 1, from: 1, through: 400 * ms) { _ in 1 }
            XCTAssertEqual(actions.map(\.1), [.stallBegan(pingAt: 1, suspendCount: 1), .suspendedStall(pingAt: 1)])
            // Reads at 251, 261, ... ms: the fifth is at 291 ms.
            XCTAssertEqual(actions[1].0, 1 + 290 * ms)
            XCTAssertTrue(decider.suspendedReported)
            XCTAssertEqual(decider.maxConsecutiveSuspendedReads, decider.reads)
        }

        func test_stall_aSingleSuspendedRead_isNotF1() {
            // The sampler suspends the main thread for microseconds every interval; one read can land in it.
            var decider = WatchdogDecider()
            let start: UInt64 = 1
            let actions = run(&decider, pingAt: start, from: start, through: 1500 * ms) { now in now == start + 300 * ms ? 1 : 0 }
            XCTAssertEqual(actions.map(\.1), [.stallBegan(pingAt: start, suspendCount: 0)])
            XCTAssertEqual(decider.suspendedReads, 1)
            XCTAssertFalse(decider.suspendedReported)
        }

        func test_stall_fourConsecutiveSuspendedReads_areNotF1() {
            var decider = WatchdogDecider()
            let start: UInt64 = 1
            let suspended = (start + 400 * ms)...(start + 430 * ms)
            let actions = run(&decider, pingAt: start, from: start, through: 1500 * ms) { now in suspended.contains(now) ? 1 : 0 }
            XCTAssertEqual(actions.count, 1)
            XCTAssertEqual(decider.maxConsecutiveSuspendedReads, 4)
        }

        func test_stall_busyFirstThenSuspended_isF1() {
            // The stall began with the main thread running its own work, and the sampler suspended it later.
            var decider = WatchdogDecider()
            let start: UInt64 = 1
            let actions = run(&decider, pingAt: start, from: start, through: 1500 * ms) { now in now >= start + 800 * ms ? 1 : 0 }
            XCTAssertEqual(actions.map(\.1), [.stallBegan(pingAt: start, suspendCount: 0), .suspendedStall(pingAt: start)])
            XCTAssertEqual(actions[1].0, start + 840 * ms, "the fifth consecutive suspended read")
        }

        func test_F1_reportedOncePerStall_andAgainForTheNextStall() {
            var decider = WatchdogDecider()
            // Suspended in two separate runs of reads within one stall: one F1.
            let first = run(&decider, pingAt: 1, from: 1, through: 1000 * ms) { now in now < 500 * ms || now > 700 * ms ? 1 : 0 }
            XCTAssertEqual(first.filter { $0.1 == .suspendedStall(pingAt: 1) }.count, 1)
            // Answered, then a new stall: its own F1.
            guard case .stallEnded = decider.observe(now: 1010 * ms, pendingSince: nil, readSuspendCount: { 0 }) else { return XCTFail() }
            let second = run(&decider, pingAt: 1020 * ms, from: 1020 * ms, through: 1500 * ms) { _ in 1 }
            XCTAssertEqual(second.map(\.1), [.stallBegan(pingAt: 1020 * ms, suspendCount: 1), .suspendedStall(pingAt: 1020 * ms)])
        }

        func test_newPingAfterAStall_endsIt() {
            var decider = WatchdogDecider()
            _ = run(&decider, pingAt: 1, from: 1, through: 300 * ms) { _ in 0 }
            let action = decider.observe(now: 310 * ms, pendingSince: 305 * ms, readSuspendCount: { 0 })
            guard case .stallEnded(pingAt: 1, _) = action else { return XCTFail("\(action)") }
        }

        func test_deadlock_after2s_withFiveConsecutiveSuspendedReads() {
            var decider = WatchdogDecider()
            let actions = run(&decider, pingAt: 1, from: 1, through: 3000 * ms) { _ in 1 }
            XCTAssertEqual(actions.map(\.1), [.stallBegan(pingAt: 1, suspendCount: 1), .suspendedStall(pingAt: 1), .deadlock(pingAt: 1, suspendCount: 1)])
            XCTAssertGreaterThanOrEqual(actions[2].0 - 1, 2000 * ms)
            XCTAssertLessThan(actions[2].0 - 1, 2010 * ms, "reported at the first tick past 2 s")
        }

        func test_deadlock_needsTheLastFiveReadsSuspended() {
            // Suspended throughout, except one read 30 ms before the deadline's earliest tick: the five reads
            // after it must all be suspended first.
            var decider = WatchdogDecider()
            let start: UInt64 = 1
            let gap = start + 1980 * ms
            let actions = run(&decider, pingAt: start, from: start, through: 3000 * ms) { now in now == gap ? 0 : 1 }
            let deadlock = actions.first { if case .deadlock = $0.1 { return true } else { return false } }
            let at = try? XCTUnwrap(deadlock?.0)
            XCTAssertEqual(at, gap + 50 * ms, "the fifth consecutive suspended read after the unsuspended one")
        }

        func test_spinningMainThread_neverDeadlocks() {
            // A spinning main thread never replies but is not suspended; a read can still land inside the
            // sampler's own microsecond suspension now and then.
            var decider = WatchdogDecider()
            var tick = 0
            let actions = run(&decider, pingAt: 1, from: 1, through: 10_000 * ms) { _ in
                tick += 1
                return tick % 4 == 0 ? 1 : 0
            }
            XCTAssertFalse(actions.contains { if case .deadlock = $0.1 { return true } else { return false } })
            XCTAssertEqual(actions.count, 1, "one stall")
        }

        func test_deadlock_reportedOncePerStall() {
            var decider = WatchdogDecider()
            let actions = run(&decider, pingAt: 1, from: 1, through: 6000 * ms) { _ in 2 }
            XCTAssertEqual(actions.filter { if case .deadlock = $0.1 { return true } else { return false } }.count, 1)
        }

        func test_unreadableSuspendCount_isNotSuspended() {
            var decider = WatchdogDecider()
            let actions = run(&decider, pingAt: 1, from: 1, through: 3000 * ms) { _ in -1 }
            XCTAssertEqual(actions.map(\.1), [.stallBegan(pingAt: 1, suspendCount: -1)])
        }

        func test_deadlock_withoutAnEarlierF1_impliesIt() {
            // Suspended only from just before the deadline: F1 and the deadlock arrive together, as the deadlock.
            var decider = WatchdogDecider()
            let start: UInt64 = 1
            let actions = run(&decider, pingAt: start, from: start, through: 2500 * ms) { now in now >= start + 1960 * ms ? 1 : 0 }
            XCTAssertEqual(actions.map(\.1), [.stallBegan(pingAt: start, suspendCount: 0), .deadlock(pingAt: start, suspendCount: 1)])
            XCTAssertTrue(decider.suspendedReported)
        }

        func test_latencyBuckets() {
            XCTAssertEqual(Watchdog.latencyBucket(500_000), 0)
            XCTAssertEqual(Watchdog.latencyBucket(1 * ms), 1)
            XCTAssertEqual(Watchdog.latencyBucket(3 * ms), 2)
            XCTAssertEqual(Watchdog.latencyBucket(250 * ms), 8)
            XCTAssertEqual(Watchdog.latencyBucket(UInt64.max), 15)
        }
    }
#endif
