//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// The worker policy between the harness and the engine: the harness's ``WorkerPolicy`` goes to the engine as
// `ProfilingConfiguration.workerPolicy`, and the run's ``WorkerPolicyReport`` comes from the engine's statistics, plus
// the realtime parameters from the engine's test-only reader declared in ProfilingHarnessC's profharness_support.h.
// The engine's default policy is realtime; interactive is no longer the default.

#if !os(watchOS)
    import EmbraceProfiling
    import ProfilingHarnessC

    extension WorkerPolicy {
        /// The engine's configuration value for the policy.
        var engineValue: ProfilingConfiguration.WorkerPolicy {
            switch self {
            case .realtime: return .realtime
            case .interactive: return .interactive
            }
        }
    }

    extension AppliedWorkerPolicy {
        /// The report's value for the policy the engine says its worker applied.
        init(_ applied: ProfilingEngine.AppliedWorkerPolicy) {
            switch applied {
            case .realtime: self = .realtime
            case .interactive: self = .interactive
            case .unchanged: self = .unchanged
            }
        }
    }

    extension WorkerPolicyReport {
        /// The run's worker scheduling. `requested` is the policy the run asked for (nil: the engine's default,
        /// realtime); `statistics` the engine's statistics for the run's session, or nil when the run never started the
        /// engine, since the engine's statistics would then describe an earlier run's session. Statistics whose
        /// session asked for another policy than `requested`, or whose worker has not applied one yet, leave out
        /// everything but `requested`.
        init(requested: WorkerPolicy?, statistics: ProfilingEngine.Statistics?) {
            guard let statistics, statistics.workerPolicyRequested == requested?.engineValue,
                let applied = statistics.workerPolicyApplied.map(AppliedWorkerPolicy.init)
            else {
                self.init(requested: requested)
                return
            }
            let realtimeRequested = (requested ?? .realtime) == .realtime
            let realtimeApplied = applied == .realtime
            var period: UInt64 = 0
            var computation: UInt64 = 0
            var constraint: UInt64 = 0
            if realtimeRequested { emb_sampler_get_worker_realtime_parameters_for_testing(&period, &computation, &constraint) }
            self.init(
                requested: requested, applied: applied, realtimeKernReturn: realtimeRequested ? Int(statistics.workerRealtimeKernReturn) : nil,
                realtimeAtExit: statistics.workerRealtimeAtExit, realtimeDemotedSamples: realtimeApplied ? statistics.workerRealtimeDemotedSamples : nil,
                realtimePeriodNanoseconds: realtimeRequested ? period : nil, realtimeComputationNanoseconds: realtimeRequested ? computation : nil,
                realtimeConstraintNanoseconds: realtimeRequested ? constraint : nil)
        }
    }
#endif
