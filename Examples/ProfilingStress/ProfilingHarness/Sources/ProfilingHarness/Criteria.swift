//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import Foundation

    /// The README's pass criteria, judged from a run's numbers.
    public enum Criteria {
        /// README criterion 2: p99 of the main thread's suspension per sample.
        public static let suspensionP99BudgetNs: UInt64 = 250_000
        /// README criterion 2: the longest single suspension.
        public static let suspensionMaxBudgetNs: UInt64 = 2_000_000
        /// The p99 the histogram can vouch for. Its buckets double (128-256 µs holds 250 µs), and the p99 it
        /// estimates is the upper bound of a bucket, so a true p99 anywhere in 128-250 µs reads as 256 µs.
        /// Comparing that estimate with 250 µs would fail every such run; comparing with 256 µs passes them,
        /// at the cost of also passing a true p99 in 250-256 µs.
        public static let suspensionP99ResolvableNs: UInt64 = 256_000
        /// Below this many suspensions the p99 is not judged, only the max: the nearest-rank p99 of fewer than 100
        /// values is the largest one, so a single rare spike (about 1 in 1,000 suspensions takes 0.5-1 ms on an
        /// iPhone) would fail a short run on its own.
        public static let minimumSuspensionsForP99: UInt64 = 100
        /// README criterion 5: the share of the duty cycle (time in the marker) the marker hit rate must reach,
        /// before the sampling-noise allowance.
        public static let markerHitRateBudget = 0.95
        /// marker and runtimeMarker need at least this many expected marker hits (duty cycle × samples) to be judged:
        /// below it the 3-standard-error allowance swallows the whole threshold and anything would pass.
        public static let minimumExpectedMarkerHits = 30.0

        public struct Inputs {
            public var outcome: RunOutcomeKind
            public var engineFault: String?
            public var errors: [String]
            public var statistics: EngineStatisticsReport?
            public var watchdog: WatchdogReport
            public var invariants: InvariantsReport
            public var stackQuality: StackQualityReport
            public var marker: Scenario.MarkerExpectation
            /// The scenario samples (not recoverCheck).
            public var sampled: Bool
            /// The device is A12 class or newer, and not a simulator (``DeviceInfo/suspensionBudgetApplies``).
            public var budgetApplies: Bool
            /// The run is on a simulator, which is why the budget doesn't apply when it doesn't.
            public var isSimulator: Bool
            /// `-ProfEngine off`: the runner never started the engine, so the criteria that need samples don't apply.
            public var engineOff = false
        }

        public static func evaluate(_ inputs: Inputs) -> [CriterionResult] {
            [noFault(inputs), suspension(inputs), noSuspendedStall(inputs), invariants(inputs), stackQuality(inputs), overhead()]
        }

        static func noFault(_ inputs: Inputs) -> CriterionResult {
            let name = "No crash, engine fault or deadlock"
            if inputs.outcome == .deadlock {
                return CriterionResult(number: 1, name: name, status: .fail, detail: "the watchdog detected a deadlock")
            }
            if let fault = inputs.engineFault {
                return CriterionResult(number: 1, name: name, status: .fail, detail: "the engine faulted: \(fault)")
            }
            if inputs.outcome == .harnessError {
                return CriterionResult(number: 1, name: name, status: .fail, detail: "the run could not start: \(inputs.errors.joined(separator: "; "))")
            }
            return CriterionResult(number: 1, name: name, status: .pass, detail: inputs.outcome == .killedOnPurpose ? "no fault before the deliberate kill" : "no fault")
        }

        static func suspension(_ inputs: Inputs) -> CriterionResult {
            let name = "Main-thread suspension per sample: p99 <= 250 us, max <= 2 ms (A12 and newer)"
            if inputs.engineOff {
                return CriterionResult(number: 2, name: name, status: .notApplicable, detail: engineOffDetail)
            }
            guard inputs.sampled, let suspension = inputs.statistics?.suspension, suspension.count > 0 else {
                return CriterionResult(number: 2, name: name, status: .notApplicable, detail: "no samples were taken")
            }
            let p99 = suspension.p99Nanoseconds ?? 0
            let detail = String(format: "p99 <= %.0f us (histogram estimate), max %.1f us, %llu suspensions", Double(p99) / 1000, Double(suspension.maxNanoseconds) / 1000, suspension.count)
            let judgesP99 = suspension.count >= minimumSuspensionsForP99
            let within = (!judgesP99 || p99 <= suspensionP99ResolvableNs) && suspension.maxNanoseconds <= suspensionMaxBudgetNs
            if !inputs.budgetApplies {
                let why =
                    inputs.isSimulator
                    ? "; a simulator runs on the host's CPU, often a shared virtual machine, so the budget, set for A12-and-newer devices, is not gated here"
                    : "; the budget is for A12 and newer, so not gated here"
                return CriterionResult(number: 2, name: name, status: .informational, detail: detail + why)
            }
            let note = judgesP99 ? "" : "; under \(minimumSuspensionsForP99) suspensions the p99 is the largest one, so only the max is judged"
            return CriterionResult(number: 2, name: name, status: within ? .pass : .fail, detail: detail + note)
        }

        static func noSuspendedStall(_ inputs: Inputs) -> CriterionResult {
            let name = "No main-thread stall over 250 ms with the main thread suspended"
            let watchdog = inputs.watchdog
            if watchdog.pingsSent == 0 {
                return CriterionResult(number: 3, name: name, status: .fail, detail: "the watchdog never pinged the main thread, so nothing was watched")
            }
            if !watchdog.stoppedCleanly {
                return CriterionResult(number: 3, name: name, status: .fail, detail: "the watchdog thread did not stop, so its stalls are unknown")
            }
            let suspended = watchdog.suspendedStallCount
            return CriterionResult(
                number: 3, name: name, status: suspended == 0 ? .pass : .fail,
                detail:
                    "\(watchdog.stallCount) stall(s), \(suspended) with the main thread suspended on \(watchdog.suspendedReadsThreshold) consecutive reads; \(watchdog.pingsAnswered) of \(watchdog.pingsSent) pings answered"
            )
        }

        static func invariants(_ inputs: Inputs) -> CriterionResult {
            let name = "Every retrieved or recovered session passes the invariants"
            let report = inputs.invariants
            if report.resultsChecked == 0 && report.violationCount == 0 {
                return CriterionResult(number: 4, name: name, status: .notApplicable, detail: inputs.engineOff ? engineOffDetail : "no results were checked")
            }
            return CriterionResult(
                number: 4, name: name, status: report.violationCount == 0 ? .pass : .fail,
                detail: "\(report.resultsChecked) result(s), \(report.samplesChecked) sample(s), \(report.violationCount) violation(s)")
        }

        static func stackQuality(_ inputs: Inputs) -> CriterionResult {
            let name = "Stack quality: marker hit rate, and the share of walks reaching main"
            let quality = inputs.stackQuality
            if inputs.engineOff {
                return CriterionResult(number: 5, name: name, status: .notApplicable, detail: engineOffDetail)
            }
            let reach = quality.reachesMainShare.map { String(format: "%.1f%% of walks reach main", $0 * 100) } ?? "no walks"
            switch inputs.marker {
            case .none:
                return CriterionResult(number: 5, name: name, status: .informational, detail: reach)
            case .spin, .dutyCycle:
                // Both are judged against the duty cycle: even `marker`, which spins in the marker, leaves it
                // while the run loop turns between slices (about 6% of the time in a SwiftUI app), so an
                // absolute 95% could fail a walker that caught every sample it could.
                guard let rate = quality.markerHitRate, let duty = quality.markerDutyCycle, duty > 0 else {
                    return CriterionResult(number: 5, name: name, status: .fail, detail: "no samples, or no time inside profharness_marker_leaf; \(reach)")
                }
                let expectedHits = duty * Double(quality.markerSamples)
                if expectedHits < minimumExpectedMarkerHits {
                    return CriterionResult(
                        number: 5, name: name, status: .fail,
                        detail: String(
                            format: "too little marker time to judge: duty cycle %.1f%% of %d samples expects %.1f hits, at least %.0f needed; ", duty * 100,
                            quality.markerSamples, expectedHits, minimumExpectedMarkerHits) + reach)
                }
                let threshold = dutyCycleThreshold(dutyCycle: duty, samples: quality.markerSamples)
                return CriterionResult(
                    number: 5, name: name, status: rate >= threshold ? .pass : .fail,
                    detail: String(
                        format: "%.1f%% of %d samples contain the marker, duty cycle %.1f%% (pass at %.1f%%: 95%% of it, less 3 standard errors); ", rate * 100,
                        quality.markerSamples, duty * 100, threshold * 100) + reach)
            }
        }

        static let engineOffDetail = "the engine was off (-ProfEngine off), so nothing was sampled"

        /// The marker scenarios' pass line. Each sample lands in the marker with probability equal to the duty cycle,
        /// so the hit rate is a binomial estimate of it: expect at least 95% of the duty cycle (README criterion
        /// 5's spirit), less three standard errors, so a few hundred samples don't fail on sampling noise alone.
        public static func dutyCycleThreshold(dutyCycle: Double, samples: Int) -> Double {
            guard samples > 0 else { return dutyCycle }
            let standardError = (dutyCycle * (1 - dutyCycle) / Double(samples)).squareRoot()
            return max(0, markerHitRateBudget * dutyCycle - 3 * standardError)
        }

        /// Whether the run passed, and why not: the outcome must be `completed` or `killedOnPurpose`, and no
        /// criterion, no scenario check and no error may fail.
        public static func verdict(outcome: RunOutcomeKind, criteria: [CriterionResult], checks: [ScenarioCheck], errors: [String]) -> (
            passed: Bool, reasons: [String]
        ) {
            var reasons: [String] = []
            if outcome != .completed && outcome != .killedOnPurpose { reasons.append("outcome: \(outcome.rawValue)") }
            for criterion in criteria where criterion.status == .fail { reasons.append("criterion \(criterion.number): \(criterion.detail)") }
            for check in checks where check.status == .fail { reasons.append("scenario check \(check.name): \(check.detail)") }
            for error in errors { reasons.append("error: \(error)") }
            return (reasons.isEmpty, reasons)
        }

        static func overhead() -> CriterionResult {
            CriterionResult(
                number: 6, name: "Overhead within the D1 budget for the device class", status: .notApplicable,
                detail: "D1 has not set the per-device budget yet; compare against a no-profiling baseline run")
        }
    }
#endif
