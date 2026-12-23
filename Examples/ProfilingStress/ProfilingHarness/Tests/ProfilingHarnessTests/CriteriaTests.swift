//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import XCTest

    @testable import ProfilingHarness

    extension Criteria.Inputs {
        init(_ base: Criteria.Inputs, watchdog: WatchdogReport) {
            self = base
            self.watchdog = watchdog
        }
    }

    final class CriteriaTests: XCTestCase {

        private func inputs(
            outcome: RunOutcomeKind = .completed, fault: String? = nil, p99: UInt64 = 32_000, max: UInt64 = 40_000, count: UInt64 = 100,
            suspendedStalls: Int = 0, pingsSent: UInt64 = 900, watchdogStopped: Bool = true, violations: Int = 0, results: Int = 3,
            marker: Scenario.MarkerExpectation = .none, hitRate: Double? = nil, duty: Double? = nil, markerSamples: Int = 1000, budgetApplies: Bool = true,
            isSimulator: Bool = false, sampled: Bool = true
        ) -> Criteria.Inputs {
            var statistics = HarnessReport.example.statistics!
            statistics.suspension.p99Nanoseconds = p99
            statistics.suspension.maxNanoseconds = max
            statistics.suspension.count = count
            var watchdog = HarnessReport.example.watchdog
            watchdog.suspendedStallCount = suspendedStalls
            watchdog.pingsSent = pingsSent
            watchdog.stoppedCleanly = watchdogStopped
            let invariants = InvariantsReport(resultsChecked: results, samplesChecked: 100, violationCount: violations, violations: [])
            var quality = HarnessReport.example.stackQuality
            quality.markerHitRate = hitRate
            quality.markerDutyCycle = duty
            quality.markerSamples = markerSamples
            return Criteria.Inputs(
                outcome: outcome, engineFault: fault, errors: [], statistics: statistics, watchdog: watchdog, invariants: invariants, stackQuality: quality,
                marker: marker, sampled: sampled, budgetApplies: budgetApplies, isSimulator: isSimulator)
        }

        private func status(_ number: Int, _ inputs: Criteria.Inputs) -> CheckStatus {
            Criteria.evaluate(inputs).first { $0.number == number }!.status
        }

        func test_allSixCriteria_inOrder() {
            let results = Criteria.evaluate(inputs())
            XCTAssertEqual(results.map(\.number), [1, 2, 3, 4, 5, 6])
            XCTAssertEqual(results.map(\.status), [.pass, .pass, .pass, .pass, .informational, .notApplicable])
        }

        func test_criterion1_faultDeadlockAndHarnessError() {
            XCTAssertEqual(status(1, inputs(fault: "thread_suspend failed")), .fail)
            XCTAssertEqual(status(1, inputs(outcome: .deadlock)), .fail)
            XCTAssertEqual(status(1, inputs(outcome: .harnessError)), .fail)
            XCTAssertEqual(status(1, inputs(outcome: .killedOnPurpose)), .pass)
        }

        func test_criterion2_suspensionBudget() {
            // 256 us is the estimate for any true p99 in 128-256 us: it passes.
            XCTAssertEqual(status(2, inputs(p99: 256_000)), .pass)
            XCTAssertEqual(status(2, inputs(p99: 512_000)), .fail)
            XCTAssertEqual(status(2, inputs(max: 2_000_000)), .pass)
            XCTAssertEqual(status(2, inputs(max: 2_000_001)), .fail)
            XCTAssertEqual(status(2, inputs(p99: 512_000, budgetApplies: false)), .informational)
            XCTAssertEqual(status(2, inputs(count: 0)), .notApplicable)
            XCTAssertEqual(status(2, inputs(sampled: false)), .notApplicable)
        }

        func test_criterion2_onASimulator_isInformationalAndSaysWhy() {
            // CI's iOS 26.2 simulator on a 3-core virtual M1: p99 0.5-2 ms, max 3-14 ms in every scenario.
            let result = Criteria.evaluate(inputs(p99: 2_048_000, max: 14_000_000, count: 989, budgetApplies: false, isSimulator: true))
                .first { $0.number == 2 }!
            XCTAssertEqual(result.status, .informational)
            XCTAssertTrue(result.detail.contains("simulator runs on the host's CPU"), result.detail)
            let older = Criteria.evaluate(inputs(p99: 512_000, budgetApplies: false)).first { $0.number == 2 }!
            XCTAssertTrue(older.detail.contains("the budget is for A12 and newer"), older.detail)
        }

        func test_criterion2_underOneHundredSuspensions_judgesOnlyTheMax() {
            // The device's crashMidSession at 100 ms: 55 suspensions, one 537 us spike, so the p99 is that spike.
            XCTAssertEqual(status(2, inputs(p99: 537_000, max: 537_000, count: 55)), .pass)
            XCTAssertEqual(status(2, inputs(p99: 2_500_000, max: 2_500_000, count: 55)), .fail)
            XCTAssertEqual(status(2, inputs(p99: 537_000, max: 537_000, count: 99)), .pass)
            XCTAssertEqual(status(2, inputs(p99: 537_000, max: 537_000, count: 100)), .fail)
        }

        func test_criterion3_onlySuspendedStallsFail() {
            XCTAssertEqual(status(3, inputs(suspendedStalls: 1)), .fail)
            XCTAssertEqual(status(3, inputs(suspendedStalls: 0)), .pass)
        }

        func test_criterion3_failsWhenNothingWasWatched() {
            XCTAssertEqual(status(3, inputs(pingsSent: 0)), .fail, "a watchdog that never pinged saw no stall")
            XCTAssertEqual(status(3, inputs(watchdogStopped: false)), .fail, "a watchdog that did not stop has unknown stalls")
            XCTAssertEqual(status(3, Criteria.Inputs(inputs(), watchdog: Watchdog.notStarted(policy: WatchdogPolicy()))), .fail)
        }

        func test_criterion4_invariants() {
            XCTAssertEqual(status(4, inputs(violations: 1)), .fail)
            XCTAssertEqual(status(4, inputs(results: 0)), .notApplicable)
        }

        func test_criterion5_markerAndDutyCycle() {
            // marker is judged against its duty cycle too: the SwiftUI sample app's 94.0% hit rate at a 94.3% duty
            // cycle over 301 samples passes, though it is under an absolute 95%.
            XCTAssertEqual(status(5, inputs(marker: .spin, hitRate: 0.940, duty: 0.943, markerSamples: 301)), .pass)
            XCTAssertEqual(status(5, inputs(marker: .spin, hitRate: 0.85, duty: 0.943, markerSamples: 301)), .fail)
            XCTAssertEqual(status(5, inputs(marker: .spin, hitRate: nil, duty: 0.943)), .fail)
            XCTAssertEqual(status(5, inputs(marker: .spin, hitRate: 0.99, duty: nil)), .fail)
            // runtimeMarker: 95% of the duty cycle less 3 standard errors; the example has 1000 marker samples.
            XCTAssertEqual(Criteria.dutyCycleThreshold(dutyCycle: 0.5, samples: 1000), 0.475 - 3 * (0.25 / 1000).squareRoot(), accuracy: 1e-12)
            XCTAssertEqual(status(5, inputs(marker: .dutyCycle, hitRate: 0.43, duty: 0.5)), .pass)
            XCTAssertEqual(status(5, inputs(marker: .dutyCycle, hitRate: 0.42, duty: 0.5)), .fail)
            XCTAssertEqual(status(5, inputs(marker: .dutyCycle, hitRate: 0.5, duty: 0)), .fail)
        }

        func test_criterion5_dutyCycle_tooLittleMarkerTimeIsAFailNotAPass() {
            // 0.5% of 1000 samples expects 5 hits: 0.95 x 0.5% - 3 SE clamps to 0, where even no hit at all would
            // pass, so under 30 expected hits it fails as unjudgeable.
            XCTAssertEqual(Criteria.dutyCycleThreshold(dutyCycle: 0.005, samples: 1000), 0)
            let low = Criteria.evaluate(inputs(marker: .dutyCycle, hitRate: 0, duty: 0.005)).first { $0.number == 5 }!
            XCTAssertEqual(low.status, .fail)
            XCTAssertTrue(low.detail.hasPrefix("too little marker time to judge"), low.detail)
            XCTAssertEqual(status(5, inputs(marker: .dutyCycle, hitRate: 0.02, duty: 0.02)), .fail, "20 expected hits, though the hit rate matches")
            XCTAssertEqual(status(5, inputs(marker: .dutyCycle, hitRate: 0.3, duty: 0.3, markerSamples: 99)), .fail, "29.7 expected hits")
            // At the floor the 3-SE allowance applies as before: 30 expected hits of 100 samples.
            let threshold = Criteria.dutyCycleThreshold(dutyCycle: 0.3, samples: 100)
            XCTAssertEqual(threshold, 0.285 - 3 * (0.21 / 100).squareRoot(), accuracy: 1e-12)
            XCTAssertEqual(status(5, inputs(marker: .dutyCycle, hitRate: threshold, duty: 0.3, markerSamples: 100)), .pass)
            XCTAssertEqual(status(5, inputs(marker: .dutyCycle, hitRate: threshold - 0.001, duty: 0.3, markerSamples: 100)), .fail)
        }

        func test_engineOff_criteriaThatNeedSamplesAreNotApplicable() {
            var off = inputs(results: 0, marker: .dutyCycle, hitRate: nil, duty: nil, sampled: false)
            off.statistics = nil
            off.engineOff = true
            let results = Criteria.evaluate(off)
            XCTAssertEqual(results.map(\.status), [.pass, .notApplicable, .pass, .notApplicable, .notApplicable, .notApplicable])
            for number in [2, 4, 5] {
                XCTAssertTrue(results[number - 1].detail.contains("-ProfEngine off"), results[number - 1].detail)
            }
            XCTAssertTrue(Criteria.verdict(outcome: .completed, criteria: results, checks: [], errors: []).passed)

            // The watchdog is still judged: a suspended stall fails an engine-off run as any other.
            var stalled = off
            stalled.watchdog.suspendedStallCount = 1
            XCTAssertEqual(status(3, stalled), .fail)
            var unwatched = off
            unwatched.watchdog.pingsSent = 0
            XCTAssertEqual(status(3, unwatched), .fail)
        }

        func test_verdict_anyErrorFailsTheRun() {
            let passing = Criteria.evaluate(inputs())
            XCTAssertTrue(Criteria.verdict(outcome: .completed, criteria: passing, checks: [], errors: []).passed)
            let failed = Criteria.verdict(outcome: .completed, criteria: passing, checks: [], errors: ["a scenario thread did not end"])
            XCTAssertFalse(failed.passed)
            XCTAssertEqual(failed.reasons, ["error: a scenario thread did not end"])
        }

        func test_verdict_outcomeChecksAndCriteria() {
            let passing = Criteria.evaluate(inputs())
            XCTAssertTrue(Criteria.verdict(outcome: .killedOnPurpose, criteria: passing, checks: [], errors: []).passed, "crashMidSession can pass")
            XCTAssertFalse(Criteria.verdict(outcome: .killedOnPurpose, criteria: passing, checks: [], errors: ["sidecar"]).passed)
            XCTAssertEqual(Criteria.verdict(outcome: .deadlock, criteria: passing, checks: [], errors: []).reasons, ["outcome: deadlock"])
            XCTAssertFalse(Criteria.verdict(outcome: .harnessError, criteria: passing, checks: [], errors: []).passed)
            let check = ScenarioCheck(name: "samplingContinues", status: .fail, detail: "no samples after the hold")
            XCTAssertEqual(
                Criteria.verdict(outcome: .completed, criteria: passing, checks: [check], errors: []).reasons,
                ["scenario check samplingContinues: no samples after the hold"])
            let failing = Criteria.evaluate(inputs(suspendedStalls: 1))
            XCTAssertEqual(Criteria.verdict(outcome: .completed, criteria: failing, checks: [], errors: []).reasons.count, 1)
        }
    }
#endif
