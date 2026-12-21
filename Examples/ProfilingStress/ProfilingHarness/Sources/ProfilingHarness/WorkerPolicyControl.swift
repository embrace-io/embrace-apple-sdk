//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// The engine's test-only worker scheduling switch, reached through the declarations in ProfilingHarnessC's
// profharness_support.h.

#if !os(watchOS)
    import ProfilingHarnessC

    extension WorkerPolicy {
        /// The engine's value for the policy (`EMB_SAMPLER_WORKER_POLICY_*`).
        var engineValue: Int32 {
            switch self {
            case .initiated: return PROFHARNESS_WORKER_POLICY_INITIATED
            case .interactive: return PROFHARNESS_WORKER_POLICY_INTERACTIVE
            case .realtime: return PROFHARNESS_WORKER_POLICY_REALTIME
            }
        }

        /// The policy for an engine value; nil for `NONE` and anything unknown.
        init?(engineValue: Int32) {
            switch engineValue {
            case PROFHARNESS_WORKER_POLICY_INITIATED: self = .initiated
            case PROFHARNESS_WORKER_POLICY_INTERACTIVE: self = .interactive
            case PROFHARNESS_WORKER_POLICY_REALTIME: self = .realtime
            default: return nil
            }
        }
    }

    enum WorkerPolicyControl {
        /// Asks the engine to schedule its next start's worker as `policy`, or, for nil, clears any earlier request so
        /// the engine runs its own default. False if the engine refused the value.
        static func request(_ policy: WorkerPolicy?) -> Bool {
            emb_sampler_set_worker_policy_for_testing(policy?.engineValue ?? PROFHARNESS_WORKER_POLICY_NONE)
        }

        /// What the engine's current or most recent session asked for and applied. `engineRan` false (the run never
        /// started the engine) leaves out what a session before this run applied.
        static func report(requested: WorkerPolicy?, engineRan: Bool) -> WorkerPolicyReport {
            var session: Int32 = PROFHARNESS_WORKER_POLICY_NONE
            var applied: Int32 = PROFHARNESS_WORKER_POLICY_NONE
            var kr: Int32 = 0
            var atExit: Int32 = -1
            emb_sampler_get_worker_policy_for_testing(&session, &applied, &kr, &atExit)
            var period: UInt64 = 0
            var computation: UInt64 = 0
            var constraint: UInt64 = 0
            emb_sampler_get_worker_realtime_parameters_for_testing(&period, &computation, &constraint)
            guard engineRan, WorkerPolicy(engineValue: session) == requested else {
                return WorkerPolicyReport(requested: requested)
            }
            let realtime = requested == .realtime
            return WorkerPolicyReport(
                requested: requested, applied: WorkerPolicy(engineValue: applied), realtimeKernReturn: realtime ? Int(kr) : nil,
                realtimeAtExit: atExit < 0 ? nil : atExit == 1, realtimePeriodNanoseconds: realtime ? period : nil,
                realtimeComputationNanoseconds: realtime ? computation : nil, realtimeConstraintNanoseconds: realtime ? constraint : nil)
        }
    }
#endif
