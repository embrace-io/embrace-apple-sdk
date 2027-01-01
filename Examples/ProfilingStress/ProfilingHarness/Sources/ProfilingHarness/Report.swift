//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// The report schema. Every type here is Codable, and `Examples/ProfilingStress/report-schema.json` is
// generated from them (`swift run profharness-schema`; ReportTests fails when the two drift). When
// you change a field, bump `HarnessReport.currentSchemaVersion` if a reader could misread an old report,
// fill the field in `HarnessReport.example`, and regenerate the schema.

#if !os(watchOS)
    import Foundation

    /// One run's report: the JSON object written to `profiling-reports/<timestamp>-<scenario>.json` and
    /// printed as `PROFHARNESS_REPORT <json>`.
    public struct HarnessReport: Codable, Equatable, Sendable {
        /// The version of this schema. Bumped when a field changes meaning or type, or is removed.
        public static let currentSchemaVersion = 1

        public var schemaVersion: Int
        /// When the report was written (ISO 8601, UTC).
        public var createdAt: String
        public var outcome: RunOutcomeKind
        /// True when the run completed (or crashMidSession killed itself on purpose), no criterion and no
        /// scenario check failed, and no error was recorded (``failureReasons`` is empty).
        public var passed: Bool
        /// Why ``passed`` is false: the outcome, each failed criterion and scenario check, and each error. Empty
        /// when the run passed.
        public var failureReasons: [String]
        public var app: AppInfo
        public var device: DeviceInfo
        public var run: RunInfo
        /// The engine's statistics for the run. Absent when the scenario does not sample (recoverCheck).
        public var statistics: EngineStatisticsReport?
        /// How long the runner's incremental retrieves took. Absent when the runner did not retrieve its session's
        /// samples (recoverCheck, lifecycle, and reports from before the field).
        public var retrieval: RetrievalReport?
        public var watchdog: WatchdogReport
        public var invariants: InvariantsReport
        public var stackQuality: StackQualityReport
        public var footprint: FootprintReport
        /// The thermal state over the run. Absent when the run never started, and in reports from before the field.
        public var thermal: ThermalReport?
        /// README pass criteria 1-6.
        public var criteria: [CriterionResult]
        /// Checks specific to the scenario (idle's idle share, lifecycle's call results, ...).
        public var scenarioChecks: [ScenarioCheck]
        /// Free-form facts the scenario recorded (allocated MB, recovered sessions, call counts, ...).
        public var scenarioDetails: [String: String]
        /// Problems that kept the harness or the scenario from doing its job (an engine that would not start or
        /// stop, a scenario thread that did not end, a directory that could not be read, ...). Any error fails
        /// the run.
        public var errors: [String]
    }

    /// How the run ended.
    public enum RunOutcomeKind: String, Codable, CaseIterable, Sendable, SchemaEnum {
        /// The scenario ran its course and the engine stopped.
        case completed
        /// crashMidSession: the report was written just before the process killed itself. It can pass.
        case killedOnPurpose
        /// The watchdog detected a deadlock; the process aborts after writing this report.
        case deadlock
        /// The run could not start: an invalid configuration, or the engine refused to start.
        case harnessError
    }

    // MARK: - App and device

    /// The app under test.
    public struct AppInfo: Codable, Equatable, Sendable {
        public var name: String
        public var bundleIdentifier: String?
        public var version: String?
        public var build: String?
        /// The app's architecture, as A1-A11 name it: `uikit-objc`, `swiftui-concurrency`, `unity-il2cpp`, ...
        public var architecture: String
        /// The versions of the app's runtime(s): `{"unity": "6000.0.23f1", "il2cpp": "..."}`.
        public var runtimeVersions: [String: String]
        /// The versions of third-party SDKs the app links: `{"sentry-cocoa": "8.40.0"}`.
        public var sdkVersions: [String: String]
        /// The embrace-apple-sdk commit the engine was built from, as the app's build passes it in.
        public var engineCommit: String?
        /// True when the harness runs inside an app extension (A10).
        public var isAppExtension: Bool

        public init(
            name: String, bundleIdentifier: String? = nil, version: String? = nil, build: String? = nil, architecture: String,
            runtimeVersions: [String: String] = [:], sdkVersions: [String: String] = [:], engineCommit: String? = nil, isAppExtension: Bool = false
        ) {
            self.name = name
            self.bundleIdentifier = bundleIdentifier
            self.version = version
            self.build = build
            self.architecture = architecture
            self.runtimeVersions = runtimeVersions
            self.sdkVersions = sdkVersions
            self.engineCommit = engineCommit
            self.isAppExtension = isAppExtension
        }

        /// The main bundle's name, identifier and versions, with the architecture and versions the app names.
        public static func current(
            architecture: String, engineCommit: String? = nil, runtimeVersions: [String: String] = [:], sdkVersions: [String: String] = [:]
        ) -> AppInfo {
            let bundle = Bundle.main
            let info = bundle.infoDictionary ?? [:]
            let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? ProcessInfo.processInfo.processName
            return AppInfo(
                name: name,
                bundleIdentifier: bundle.bundleIdentifier,
                version: info["CFBundleShortVersionString"] as? String,
                build: info["CFBundleVersion"] as? String,
                architecture: architecture,
                runtimeVersions: runtimeVersions,
                sdkVersions: sdkVersions,
                engineCommit: engineCommit,
                isAppExtension: HarnessEnvironment.isAppExtension)
        }
    }

    /// `ProcessInfo.ThermalState`, by name.
    public enum ThermalStateName: String, Codable, CaseIterable, Sendable, SchemaEnum {
        case nominal
        case fair
        case serious
        case critical
        case unknown
    }

    /// The device the run was on.
    public struct DeviceInfo: Codable, Equatable, Sendable {
        /// The model identifier (`iPhone17,1`, `Mac15,6`; on a simulator, the simulated model's).
        public var model: String
        /// `hw.model`: the board on iOS (`D93AP`), the model on macOS.
        public var hardwareModel: String?
        /// The chip, where the harness can tell (`A18 Pro`, `Apple M3 Pro`).
        public var chip: String?
        /// Whether README criterion 2's suspension budget applies: A12 or newer, and any Mac. Never on a
        /// simulator, which runs on the host's CPU.
        public var suspensionBudgetApplies: Bool
        public var isSimulator: Bool
        /// `iOS`, `tvOS`, `macOS`.
        public var osName: String
        public var osVersion: String
        /// `kern.osversion`, the OS build (`23A344`).
        public var osBuild: String?
        public var processorCount: Int
        public var activeProcessorCount: Int
        public var physicalMemoryBytes: UInt64
        public var lowPowerModeAtStart: Bool
        public var lowPowerModeAtEnd: Bool
        public var thermalStateAtStart: ThermalStateName
        public var thermalStateAtEnd: ThermalStateName
    }

    // MARK: - Run

    /// The engine configuration the run used.
    public struct ConfigurationReport: Codable, Equatable, Sendable {
        public var samplingIntervalMs: UInt32
        public var minSamplingIntervalMs: UInt32
        public var maxFramesPerSample: UInt32
        public var bufferCapacityBytes: UInt32
    }

    /// What was run, how, and for how long.
    public struct RunInfo: Codable, Equatable, Sendable {
        public var scenario: String
        /// False for a scenario the app registered.
        public var scenarioIsBuiltIn: Bool
        public var storage: StorageKind
        public var configuration: ConfigurationReport
        public var requestedDurationSeconds: Double
        /// From the run's start to its report.
        public var durationSeconds: Double
        /// From the engine's start to its stop: the time the runner's session was sampling. Absent when the
        /// runner did not start the engine.
        public var samplingDurationSeconds: Double?
        /// ISO 8601, UTC.
        public var startedAt: String
        public var endedAt: String
        public var exitWhenDone: Bool
        /// crashMidSession's way of dying.
        public var crashKind: CrashKind?
        /// The seed of the scenario's random choices; pass it as `-ProfSeed` to repeat them.
        public var seed: UInt64
        /// Where the scenario name came from: `arguments`, `environment`, `appGroup`, `json` or `api`.
        public var optionsSource: String
        /// The engine worker's scheduling. Absent in reports from before the option.
        public var workerPolicy: WorkerPolicyReport?
        /// `-ProfEngine`: `off` when the runner never started the engine, so nothing was sampled and the criteria that
        /// need samples are not applicable. Absent in reports from before the option, which all ran with it on.
        public var engine: EngineMode?
        /// `-ProfScenarioOptions`, as given (each value as text). Absent when the run passed none, and in reports from
        /// before the option.
        public var scenarioOptions: [String: String]?
    }

    /// The scheduling the engine's worker ran under (the engine's `ProfilingEngine.AppliedWorkerPolicy`).
    public enum AppliedWorkerPolicy: String, Codable, CaseIterable, Sendable, SchemaEnum {
        /// The realtime time-constraint policy.
        case realtime
        /// `QOS_CLASS_USER_INTERACTIVE`: asked for, or what the worker fell back to when the kernel refused realtime.
        case interactive
        /// The worker could set neither, so it ran with the scheduling it was created with. Not expected.
        case unchanged
    }

    /// The engine worker's scheduling for the run: what the run asked for through `ProfilingConfiguration.workerPolicy`,
    /// and what the worker applied, read from the engine's statistics. The engine's default is realtime, not
    /// interactive.
    public struct WorkerPolicyReport: Codable, Equatable, Sendable {
        /// The policy the run asked for. Absent when it asked for none, so the engine ran its own default, realtime.
        public var requested: WorkerPolicy?
        /// What the worker applied: the request (realtime for no request), `interactive` when the kernel refused
        /// realtime (``realtimeKernReturn`` says why), or `unchanged` when the worker could set neither. Absent when no
        /// worker of this run applied one (the engine never started).
        public var applied: AppliedWorkerPolicy?
        /// `thread_policy_set`'s `kern_return_t` for a realtime request, explicit or the default (0 is `KERN_SUCCESS`).
        public var realtimeKernReturn: Int?
        /// For an applied realtime policy, whether the worker was still scheduled as realtime when it exited; false
        /// means it ran timeshare then (the kernel had demoted it, most likely because the app was in the
        /// background). One reading at exit, so a demotion the kernel lifted before then doesn't show. Absent when
        /// not known.
        public var realtimeAtExit: Bool?
        /// For an applied realtime policy, the samples after which the worker found the kernel had demoted it to
        /// timeshare (the engine's `workerRealtimeDemotedSamples`). Most likely the app was in the background.
        public var realtimeDemotedSamples: UInt64?
        /// The time-constraint parameters the worker asked for, for a realtime request.
        public var realtimePeriodNanoseconds: UInt64?
        public var realtimeComputationNanoseconds: UInt64?
        public var realtimeConstraintNanoseconds: UInt64?

        public init(
            requested: WorkerPolicy? = nil, applied: AppliedWorkerPolicy? = nil, realtimeKernReturn: Int? = nil, realtimeAtExit: Bool? = nil,
            realtimeDemotedSamples: UInt64? = nil, realtimePeriodNanoseconds: UInt64? = nil, realtimeComputationNanoseconds: UInt64? = nil,
            realtimeConstraintNanoseconds: UInt64? = nil
        ) {
            self.requested = requested
            self.applied = applied
            self.realtimeKernReturn = realtimeKernReturn
            self.realtimeAtExit = realtimeAtExit
            self.realtimeDemotedSamples = realtimeDemotedSamples
            self.realtimePeriodNanoseconds = realtimePeriodNanoseconds
            self.realtimeComputationNanoseconds = realtimeComputationNanoseconds
            self.realtimeConstraintNanoseconds = realtimeConstraintNanoseconds
        }
    }

    // MARK: - Engine statistics

    /// W0b's suspension statistics.
    public struct SuspensionReport: Codable, Equatable, Sendable {
        public var count: UInt64
        public var totalNanoseconds: UInt64
        public var maxNanoseconds: UInt64
        public var meanNanoseconds: UInt64?
        /// Estimated from the histogram: an upper bound within a factor of two, capped at the max.
        public var p50Nanoseconds: UInt64?
        public var p99Nanoseconds: UInt64?
        /// The 99.9th percentile, estimated the same way. Reported for long runs' tail, never judged. Under 1,000
        /// suspensions it is the largest one.
        public var p999Nanoseconds: UInt64?
        /// 16 log2 buckets of microseconds: [0] < 1 µs, [k] 2^(k-1)-2^k µs, [15] ≥ 16.4 ms.
        public var histogram: [UInt64]
    }

    /// The externally-suspended share of one sub-window of the run (coexistence.md calibrates on these).
    public struct SubWindowReport: Codable, Equatable, Sendable {
        public var index: Int
        /// Seconds from the session's start to the sub-window's.
        public var startSeconds: Double
        public var samples: Int
        public var externallySuspended: Int
        /// Nil when the sub-window has no samples.
        public var share: Double?
    }

    /// W0b's statistics for the run, plus the externally-suspended share per sub-window.
    public struct EngineStatisticsReport: Codable, Equatable, Sendable {
        public var samplesAttempted: UInt64
        public var samplesWritten: UInt64
        public var samplesDroppedEmpty: UInt64
        public var walksTruncated: UInt64
        /// Keyed by `ProfilingEngine.WalkEndReason` case name.
        public var walkEndReasons: [String: UInt64]
        public var suspension: SuspensionReport
        public var intervalOverruns: UInt64
        public var samplesExternallySuspended: UInt64
        public var asyncFramesWalked: UInt64
        /// `samplesExternallySuspended ÷ samplesWritten`; nil with no samples.
        public var externallySuspendedShare: Double?
        public var subWindowSeconds: Double
        /// From the retrieved samples' flags; empty when the runner did not retrieve the session's samples.
        public var externallySuspendedSubWindows: [SubWindowReport]
        /// From the retrieved samples' timestamps: the longest time between two consecutive samples, which shows
        /// whether sampling stopped for a while (the app suspended in the background, or the worker starved). Absent
        /// when the runner retrieved fewer than two samples, and in reports from before the field.
        public var largestSampleGap: SampleGapReport?
    }

    /// The longest time between two consecutive samples of the runner's session. A stop that never resumed has no
    /// sample after it, so it shows in the sample count (``SampleCountExpectation``), not here.
    public struct SampleGapReport: Codable, Equatable, Sendable {
        public var nanoseconds: UInt64
        /// Seconds from the session's start to the sample before the gap.
        public var startSeconds: Double
        /// Gaps of a second or more, the longest included.
        public var gapsOverOneSecond: Int
    }

    /// The runner's incremental retrieves, once a second and once after the engine stops, timed: in a long run,
    /// whether retrieving keeps up and what it costs.
    public struct RetrievalReport: Codable, Equatable, Sendable {
        /// Retrieves that returned samples (or none). `skipped` counts those that returned busy or notStarted and
        /// were left to the next tick.
        public var retrieves: Int
        public var skipped: Int
        public var samples: Int
        /// The most samples one retrieve returned.
        public var maxSamples: Int
        /// `retrieveSamples` itself.
        public var engineTotalMs: Double
        public var engineMaxMs: Double
        /// The harness's work on each retrieve's samples: converting them, the invariant checks, stack quality and
        /// the sub-windows.
        public var harnessTotalMs: Double
        public var harnessMaxMs: Double
    }

    // MARK: - Watchdog

    public enum WatchdogEventKind: String, Codable, CaseIterable, Sendable, SchemaEnum {
        /// No reply for the stall threshold (250 ms).
        case stall
        /// No reply for the deadlock threshold (2 s), with the main thread suspended on the last
        /// `suspendedReadsThreshold` consecutive reads.
        case deadlock
    }

    /// One stall or deadlock the watchdog saw.
    public struct WatchdogEventReport: Codable, Equatable, Sendable {
        public var kind: WatchdogEventKind
        /// Seconds from the run's start to the unanswered ping.
        public var startSeconds: Double
        /// How long the ping went unanswered, to within one ping interval; for an event still going on when
        /// the report was written, how long so far.
        public var durationMs: Double
        public var ongoing: Bool
        /// The main thread's suspend count when the stall was detected (-1: unreadable).
        public var suspendCountAtDetection: Int
        /// The main thread was seen suspended on `suspendedReadsThreshold` consecutive reads at some point in
        /// the event: an F1 event (README criterion 3).
        public var mainThreadSuspended: Bool
        /// Reads of the suspend count during the event, one per ping interval, and how many were non-zero.
        public var suspendCountReads: Int
        public var suspendedReads: Int
        /// The longest run of consecutive non-zero reads.
        public var maxConsecutiveSuspendedReads: Int
        /// The engine's state at detection (`running`, `stopping`, ...).
        public var engineState: String
        /// The thermal state at ``startSeconds``, from ``HarnessReport/thermal``. Absent when the timeline can't say,
        /// and in reports from before the field.
        public var thermalState: ThermalStateName?
    }

    /// The watchdog's pings, replies and events.
    public struct WatchdogReport: Codable, Equatable, Sendable {
        public var pingIntervalMs: Double
        public var stallThresholdMs: Double
        public var deadlockThresholdMs: Double
        /// Consecutive suspended reads, one per ping interval, that make a stall F1 (and, past the deadlock
        /// threshold, a deadlock).
        public var suspendedReadsThreshold: Int
        /// Zero means the watchdog never ran, which fails criterion 3.
        public var pingsSent: UInt64
        public var pingsAnswered: UInt64
        /// Pings the kernel refused to queue. Any is an error.
        public var pingSendFailures: UInt64
        public var maxReplyLatencyMs: Double
        /// Reply latencies in log2 buckets of milliseconds: [0] < 1 ms, [k] 2^(k-1)-2^k ms, [15] ≥ 16.4 s.
        public var replyLatencyHistogram: [UInt64]
        public var stallCount: Int
        /// Stalls with the main thread suspended (F1).
        public var suspendedStallCount: Int
        /// Events past the first 512, counted in `stallCount` and `suspendedStallCount` but not listed.
        public var eventsDropped: Int
        /// False when the watchdog thread did not stop within 2 s of the run's end; its events and counts are
        /// then left out (an error).
        public var stoppedCleanly: Bool
        /// The abort guard, which aborts a deadlocked run even if the watchdog is stuck, was running.
        public var abortGuardArmed: Bool
        public var events: [WatchdogEventReport]
    }

    // MARK: - Invariants

    public enum InvariantCheck: String, Codable, CaseIterable, Sendable, SchemaEnum {
        /// A sample's timestamp was lower than the one before it.
        case timestampsOrdered
        /// A timestamp was outside the session's window.
        case timestampInWindow
        /// A sample had no frames, or more than `maxFramesPerSample`.
        case frameCountInRange
        /// A sample flagged truncated had fewer than `maxFramesPerSample` frames.
        case truncatedFlagConsistent
        /// An incremental retrieve returned a sample an earlier one had returned.
        case incrementalOverlap
        /// The incremental retrieves together returned fewer samples than the engine wrote.
        case incrementalSkip
        /// The sample count was outside the tolerance around duration ÷ interval.
        case sampleCount
        /// `isComplete` was not what the way the session ended implies.
        case isCompleteAsExpected
        /// An API returned a result the engine's docs do not allow in that situation (lifecycle), or a
        /// faulted or corrupt result.
        case resultAllowed
        /// A recovered or listed session file was not where recovery said, or was left behind.
        case sessionFiles
    }

    public struct InvariantViolation: Codable, Equatable, Sendable {
        public var check: InvariantCheck
        /// The retrieve or recovery it came from (`live retrieve 3`, `recovery 1a2b...`).
        public var source: String
        public var detail: String

        public init(check: InvariantCheck, source: String, detail: String) {
            self.check = check
            self.source = source
            self.detail = detail
        }
    }

    /// The invariant checks on every `RetrieveResult` and `SessionRecoveryResult` of the run.
    public struct InvariantsReport: Codable, Equatable, Sendable {
        public var resultsChecked: Int
        public var samplesChecked: Int
        public var violationCount: Int
        /// The first violations (at most 100); `violationCount` counts them all.
        public var violations: [InvariantViolation]
        /// The `sampleCount` check's bounds for the runner's session. Absent when the runner did not sample.
        public var expectedSampleCount: SampleCountExpectation?

        public init(
            resultsChecked: Int, samplesChecked: Int, violationCount: Int, violations: [InvariantViolation],
            expectedSampleCount: SampleCountExpectation? = nil
        ) {
            self.resultsChecked = resultsChecked
            self.samplesChecked = samplesChecked
            self.violationCount = violationCount
            self.violations = violations
            self.expectedSampleCount = expectedSampleCount
        }
    }

    /// The `sampleCount` invariant's tolerance around `samplingDuration ÷ interval`.
    public struct SampleCountExpectation: Codable, Equatable, Sendable {
        /// `samplingDuration ÷ interval`.
        public var nominal: Double
        /// At least half of nominal: the floor below which the worker was starved.
        public var minimum: Int
        /// At most 10% over nominal, plus two.
        public var maximum: Int
        public var actual: Int
        /// The rule, in words, for a reader of the report.
        public var rule: String
    }

    // MARK: - Stack quality

    /// Stack quality, computed after the run from the retrieved samples.
    public struct StackQualityReport: Codable, Equatable, Sendable {
        public var samplesAnalyzed: Int
        /// Samples considered for the marker check: all of them in marker and runtimeMarker, none otherwise.
        public var markerSamples: Int
        public var markerHits: Int
        /// Share of `markerSamples` with a frame inside a marker function.
        public var markerHitRate: Double?
        /// Time spent inside the marker functions ÷ the sampling duration (README criterion 5's duty cycle).
        public var markerDutyCycle: Double?
        public var markerSeconds: Double?
        /// Samples whose walk reached main: the deepest frame is `main` or in dyld, or resolves to no image
        /// with such a frame just above it (``StackQualityAccumulator/reachesMain(deepest:aboveDeepest:)``).
        public var reachesMainCount: Int
        public var reachesMainShare: Double?
        /// For walks that don't reach main: the image of the deepest frame (`(truncated)` for walks cut at
        /// `maxFramesPerSample`, `(unresolved)` where `dladdr` found no image).
        public var terminalImages: [String: Int]
        /// The most frequent deepest frames, `image`symbol` (`(unresolved) below image`symbol` when `dladdr`
        /// found no image, `(unresolved) below (unresolved) below image`symbol` when it placed neither of the two
        /// deepest), at most 20.
        public var deepestSymbols: [String: Int]
        /// W0b's walk end reasons for the run, by case name.
        public var walkEndReasons: [String: UInt64]
        /// Samples with fewer than 3 frames: the PC and at most one unreliable frame.
        public var shortWalks: Int
        public var truncatedWalks: Int
        /// Share of samples with the `idle` flag (Mach `TH_FLAGS_IDLE`).
        public var idleFlagShare: Double?
        /// Samples by thread run state (`running`, `waiting`, ...).
        public var threadStates: [String: Int]
        /// How much of the run was in Swift async code, and whether those samples reached main as often as the rest.
        /// Absent unless the scenario collects its stacks (``Scenario/collectsStacks``), and in reports from before the
        /// field.
        public var asyncFrames: AsyncFramesReport?
    }

    /// The samples inside Swift async code (README Q2, A2). The engine's `asyncFramesWalked` counts the frame records
    /// it walked through a tagged (async) frame pointer for the whole run; the per-sample split comes from the
    /// samples' symbols after the run (``SwiftAsyncSymbols``), and `asyncFramesBySymbol` beside `asyncFramesWalked`
    /// says how well the symbols found the frames the tag marked.
    public struct AsyncFramesReport: Codable, Equatable, Sendable {
        /// Samples whose stack was kept and classified.
        public var samplesClassified: Int
        /// Samples left out because the run had more distinct stacks than the collector keeps.
        public var samplesNotClassified: Int
        public var distinctStacks: Int
        /// The engine's count (W0b), for the whole run. Absent when the engine's statistics are.
        public var asyncFramesWalked: UInt64?
        /// `asyncFramesWalked ÷ samplesWritten`: the engine's own measure, which needs no symbols.
        public var asyncFramesPerSample: Double?
        /// The same count from the symbols of the classified samples' frames.
        public var asyncFramesBySymbol: Int
        /// False when `asyncFramesBySymbol` is far from `asyncFramesWalked` (scaled to the classified samples): more
        /// than 20% of it, or 2 frames if more (``AsyncFrameAnalysis/agreementTolerance``). The symbols then miss or
        /// invent enough tagged frames that the split below doesn't tell async samples from the rest. Absent without
        /// the engine's count, and in reports from before the field.
        public var symbolSplitReliable: Bool?
        /// Samples with at least one async frame by symbol, and their share of the classified samples.
        public var asyncSamples: Int
        public var asyncSampleShare: Double?
        /// Of the async samples, those whose walk reached main (the stack-quality rule).
        public var asyncReachesMain: Int
        public var asyncReachesMainShare: Double?
        /// The classified samples with no async frame, and how many of those reached main.
        public var syncSamples: Int
        public var syncReachesMain: Int
        public var syncReachesMainShare: Double?
        /// For async samples that don't reach main: the image of the deepest frame (`(truncated)`, `(unresolved)`).
        public var asyncTerminalImages: [String: Int]
        /// The topmost async frame of the async samples, `image`symbol`, at most 10: where the time is attributed.
        public var topAsyncSymbols: [String: Int]
        /// How a frame is classified as async, in words.
        public var rule: String
    }

    // MARK: - Footprint

    /// The process's memory footprint (`phys_footprint`) over the run.
    public struct FootprintReport: Codable, Equatable, Sendable {
        public var startBytes: UInt64
        public var endBytes: UInt64
        /// The largest of the once-a-second readings.
        public var peakBytes: UInt64
        /// Memory-pressure warnings the process received during the run.
        public var memoryWarnings: Int
        /// `os_proc_available_memory()` at the end, on iOS and tvOS devices; absent elsewhere.
        public var availableBytesAtEnd: UInt64?
    }

    // MARK: - Thermal

    /// A thermal state and when it began.
    public struct ThermalChangeReport: Codable, Equatable, Sendable {
        /// Seconds from the run's start.
        public var atSeconds: Double
        public var state: ThermalStateName

        public init(atSeconds: Double, state: ThermalStateName) {
            self.atSeconds = atSeconds
            self.state = state
        }
    }

    /// The suspensions of the runner's session while the device was in one thermal state.
    public struct ThermalSuspensionReport: Codable, Equatable, Sendable {
        public var count: UInt64
        /// The buckets of ``SuspensionReport/histogram``.
        public var histogram: [UInt64]
        /// The lower bound of the highest bucket with a suspension: the longest one took at least this long, and,
        /// below the open-ended last bucket (16384), less than twice it (less than 1 µs for 0). Absent with no
        /// suspensions.
        public var maxBucketLowerMicroseconds: UInt64?

        public init(histogram: [UInt64]) {
            self.count = histogram.reduce(0, +)
            self.histogram = histogram
            self.maxBucketLowerMicroseconds = histogram.lastIndex { $0 > 0 }.map { $0 == 0 ? 0 : UInt64(1) << UInt64($0 - 1) }
        }
    }

    /// The thermal state over the run, to tell whether long suspensions and stalls happen while the device is hot.
    public struct ThermalReport: Codable, Equatable, Sendable {
        /// The state at the run's start (at 0), then each change, at most 256 entries.
        public var changes: [ThermalChangeReport]
        /// Changes past those listed, still counted in ``secondsInState`` and ``suspensionsByState``.
        public var changesDropped: Int
        /// Seconds in each state the run was in, keyed by ``ThermalStateName`` raw value.
        public var secondsInState: [String: Double]
        /// The session's suspensions by the state they happened in, keyed by ``ThermalStateName`` raw value. A change
        /// is seen by notification or within a second, so suspensions right at it may count for the state before.
        /// Absent unless the runner sampled with one session of its own: a scenario that restarts sessions resets the
        /// engine's statistics.
        public var suspensionsByState: [String: ThermalSuspensionReport]?
    }

    // MARK: - Criteria

    public enum CheckStatus: String, Codable, CaseIterable, Sendable, SchemaEnum {
        case pass
        case fail
        /// Not measured in this scenario or on this device.
        case notApplicable
        /// Measured and reported, but not a pass or fail (yet).
        case informational
    }

    /// One README pass criterion.
    public struct CriterionResult: Codable, Equatable, Sendable {
        /// The README's number, 1-6.
        public var number: Int
        public var name: String
        public var status: CheckStatus
        public var detail: String
    }

    /// One check specific to the scenario.
    public struct ScenarioCheck: Codable, Equatable, Sendable {
        public var name: String
        public var status: CheckStatus
        public var detail: String

        public init(name: String, status: CheckStatus, detail: String) {
            self.name = name
            self.status = status
            self.detail = detail
        }
    }

    // MARK: - Example

    extension HarnessReport {
        /// A report with every field present and every collection non-empty. The schema is generated from
        /// it, so a field left out here is missing from the schema.
        public static let example = HarnessReport(
            schemaVersion: currentSchemaVersion,
            createdAt: "2026-12-17T12:00:00.000Z",
            outcome: .completed,
            passed: true,
            failureReasons: ["criterion 3: 1 stall(s), 1 with the main thread suspended"],
            app: AppInfo(
                name: "ProfilingStressUIKit", bundleIdentifier: "io.embrace.profilingstress.uikit", version: "1.0", build: "1",
                architecture: "uikit-objc", runtimeVersions: ["objc": "system"], sdkVersions: ["sentry-cocoa": "8.40.0"],
                engineCommit: "0a6b8291", isAppExtension: false),
            device: DeviceInfo(
                model: "iPhone17,1", hardwareModel: "D93AP", chip: "A18 Pro", suspensionBudgetApplies: true, isSimulator: false,
                osName: "iOS", osVersion: "26.2.0", osBuild: "23C55", processorCount: 6, activeProcessorCount: 6,
                physicalMemoryBytes: 8_589_934_592, lowPowerModeAtStart: false, lowPowerModeAtEnd: false,
                thermalStateAtStart: .nominal, thermalStateAtEnd: .fair),
            run: RunInfo(
                scenario: "marker", scenarioIsBuiltIn: true, storage: .memory,
                configuration: ConfigurationReport(samplingIntervalMs: 10, minSamplingIntervalMs: 1, maxFramesPerSample: 500, bufferCapacityBytes: 1_048_576),
                requestedDurationSeconds: 10, durationSeconds: 10.4, samplingDurationSeconds: 10.0,
                startedAt: "2026-12-17T11:59:49.600Z", endedAt: "2026-12-17T12:00:00.000Z", exitWhenDone: true,
                crashKind: .sigkill, seed: 42, optionsSource: "arguments",
                workerPolicy: WorkerPolicyReport(
                    requested: .realtime, applied: .realtime, realtimeKernReturn: 0, realtimeAtExit: true, realtimeDemotedSamples: 0,
                    realtimePeriodNanoseconds: 10_000_000, realtimeComputationNanoseconds: 500_000, realtimeConstraintNanoseconds: 1_000_000),
                engine: .on, scenarioOptions: ["loadPercent": "60", "rateHz": "120"]),
            statistics: EngineStatisticsReport(
                samplesAttempted: 1000, samplesWritten: 1000, samplesDroppedEmpty: 0, walksTruncated: 0,
                walkEndReasons: ["nullFramePointer": 1000],
                suspension: SuspensionReport(
                    count: 1000, totalNanoseconds: 9_000_000, maxNanoseconds: 40000, meanNanoseconds: 9000,
                    p50Nanoseconds: 16000, p99Nanoseconds: 32000, p999Nanoseconds: 40000, histogram: [0, 0, 0, 0, 100, 800, 99, 1, 0, 0, 0, 0, 0, 0, 0, 0]),
                intervalOverruns: 0, samplesExternallySuspended: 0, asyncFramesWalked: 0, externallySuspendedShare: 0,
                subWindowSeconds: 3,
                externallySuspendedSubWindows: [SubWindowReport(index: 0, startSeconds: 0, samples: 300, externallySuspended: 0, share: 0)],
                largestSampleGap: SampleGapReport(nanoseconds: 14_200_000, startSeconds: 4.31, gapsOverOneSecond: 0)),
            retrieval: RetrievalReport(
                retrieves: 11, skipped: 0, samples: 1000, maxSamples: 101, engineTotalMs: 5.5, engineMaxMs: 0.9, harnessTotalMs: 12.1,
                harnessMaxMs: 1.6),
            watchdog: WatchdogReport(
                pingIntervalMs: 10, stallThresholdMs: 250, deadlockThresholdMs: 2000, suspendedReadsThreshold: 5,
                pingsSent: 900, pingsAnswered: 900, pingSendFailures: 0, maxReplyLatencyMs: 7.5,
                replyLatencyHistogram: [100, 200, 300, 300, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
                stallCount: 1, suspendedStallCount: 0, eventsDropped: 0, stoppedCleanly: true, abortGuardArmed: true,
                events: [
                    WatchdogEventReport(
                        kind: .stall, startSeconds: 3.2, durationMs: 300, ongoing: false, suspendCountAtDetection: 0, mainThreadSuspended: false,
                        suspendCountReads: 6, suspendedReads: 0, maxConsecutiveSuspendedReads: 0, engineState: "running", thermalState: .nominal)
                ]),
            invariants: InvariantsReport(
                resultsChecked: 11, samplesChecked: 1000, violationCount: 1,
                violations: [InvariantViolation(check: .sampleCount, source: "live retrieve 11", detail: "1000 samples, expected 500...1102")],
                expectedSampleCount: SampleCountExpectation(
                    nominal: 1000, minimum: 500, maximum: 1102, actual: 1000, rule: ResultInvariants.sampleCountRule)),
            stackQuality: StackQualityReport(
                samplesAnalyzed: 1000, markerSamples: 1000, markerHits: 990, markerHitRate: 0.99, markerDutyCycle: 0.98, markerSeconds: 9.8,
                reachesMainCount: 1000, reachesMainShare: 1, terminalImages: ["libswiftCore.dylib": 1],
                deepestSymbols: ["dyld`start": 1000], walkEndReasons: ["nullFramePointer": 1000], shortWalks: 0, truncatedWalks: 0,
                idleFlagShare: 0, threadStates: ["running": 1000],
                asyncFrames: AsyncFramesReport(
                    samplesClassified: 1000, samplesNotClassified: 0, distinctStacks: 40, asyncFramesWalked: 980, asyncFramesPerSample: 0.98,
                    asyncFramesBySymbol: 980, symbolSplitReliable: true, asyncSamples: 980, asyncSampleShare: 0.98, asyncReachesMain: 979, asyncReachesMainShare: 0.999, syncSamples: 20,
                    syncReachesMain: 20, syncReachesMainShare: 1, asyncTerminalImages: ["libswift_Concurrency.dylib": 1],
                    topAsyncSymbols: ["A2`$s11A2Scenarios17a2AsyncMarkerLoopyyYaFTY1_": 980], rule: SwiftAsyncSymbols.rule)),
            footprint: FootprintReport(startBytes: 20_000_000, endBytes: 22_000_000, peakBytes: 23_000_000, memoryWarnings: 0, availableBytesAtEnd: 2_000_000_000),
            thermal: ThermalReport(
                changes: [ThermalChangeReport(atSeconds: 0, state: .nominal), ThermalChangeReport(atSeconds: 8, state: .fair)],
                changesDropped: 0,
                secondsInState: ["nominal": 8, "fair": 2.4],
                suspensionsByState: [
                    "nominal": ThermalSuspensionReport(histogram: [0, 0, 0, 0, 80, 640, 79, 1, 0, 0, 0, 0, 0, 0, 0, 0]),
                    "fair": ThermalSuspensionReport(histogram: [0, 0, 0, 0, 20, 160, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0])
                ]),
            criteria: [CriterionResult(number: 1, name: "No crash, engine fault or deadlock", status: .pass, detail: "no fault")],
            scenarioChecks: [ScenarioCheck(name: "markerHitRate", status: .pass, detail: "99.0% of samples contain the marker")],
            scenarioDetails: ["markerSlices": "1666"],
            errors: ["none"])
    }
#endif
