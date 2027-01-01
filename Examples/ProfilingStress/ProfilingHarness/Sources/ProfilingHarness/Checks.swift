//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import Darwin
    import EmbraceProfiling
    import Foundation
    import ProfilingHarnessC

    /// One sample, as the checks see it: a plain value, so tests can build synthetic ones (the engine's
    /// `ProfilingSample` has no public initializer).
    public struct HarnessSample: Equatable, Sendable {
        public var timestamp: UInt64
        /// Top of the stack first; frame 0 is the PC, the rest are return addresses.
        public var frames: [UInt]
        /// `ProfilingSample.Flags.rawValue`.
        public var flags: UInt8
        /// `ProfilingSample.ThreadState.rawValue`.
        public var threadState: UInt8

        public init(timestamp: UInt64, frames: [UInt], flags: UInt8 = 0, threadState: UInt8 = ProfilingSample.ThreadState.running.rawValue) {
            self.timestamp = timestamp
            self.frames = frames
            self.flags = flags
            self.threadState = threadState
        }

        public init(_ sample: ProfilingSample) {
            self.init(timestamp: sample.timestamp, frames: Array(sample.frames), flags: sample.flags.rawValue, threadState: sample.threadState.rawValue)
        }

        public var isTruncated: Bool { flags & ProfilingSample.Flags.truncated.rawValue != 0 }
        public var isExternallySuspended: Bool { flags & ProfilingSample.Flags.externallySuspended.rawValue != 0 }
        public var isIdle: Bool { flags & ProfilingSample.Flags.idle.rawValue != 0 }
    }

    extension Array where Element == HarnessSample {
        public init(_ result: ProfilingResult) {
            self = result.samples.map(HarnessSample.init)
        }
    }

    /// When a sample was taken and what the main thread was doing, without its frames: what a scenario needs to match
    /// samples to moments of its own (A3's dropped frames).
    public struct SampleTime: Equatable, Sendable {
        /// `profharness_now_ns()`'s clock (`CLOCK_MONOTONIC_RAW`).
        public var timestamp: UInt64
        /// `ProfilingSample.Flags.rawValue`.
        public var flags: UInt8
        /// `ProfilingSample.ThreadState.rawValue`, read just before the thread was suspended.
        public var threadState: UInt8

        public init(timestamp: UInt64, flags: UInt8 = 0, threadState: UInt8 = ProfilingSample.ThreadState.running.rawValue) {
            self.timestamp = timestamp
            self.flags = flags
            self.threadState = threadState
        }

        public init(_ sample: HarnessSample) {
            self.init(timestamp: sample.timestamp, flags: sample.flags, threadState: sample.threadState)
        }

        public var isRunning: Bool { threadState == ProfilingSample.ThreadState.running.rawValue }
        public var isStateKnown: Bool { ProfilingSample.ThreadState(rawValue: threadState).map { $0 != .unknown } ?? false }
    }

    /// Keeps the run's ``SampleTime``s, in the order retrieved, up to a limit (16 bytes each; the default holds about
    /// 80 minutes at 10 ms).
    public struct SampleTimeCollector: Sendable {
        public static let defaultLimit = 500_000

        public let limit: Int
        public private(set) var times: [SampleTime] = []
        public private(set) var notKept = 0

        public init(limit: Int = SampleTimeCollector.defaultLimit) {
            self.limit = limit
        }

        public mutating func add(_ sample: HarnessSample) {
            guard times.count < limit else {
                notKept += 1
                return
            }
            times.append(SampleTime(sample))
        }
    }

    /// The address range of the marker functions' section, `[start, end)`.
    public struct MarkerRange: Equatable, Sendable {
        public var start: UInt
        public var end: UInt

        public init(start: UInt, end: UInt) {
            self.start = start
            self.end = end
        }

        /// The range in the loaded image, or nil when the section can't be found.
        public static func current() -> MarkerRange? {
            var start: UInt = 0
            var end: UInt = 0
            guard profharness_marker_range(&start, &end) else { return nil }
            return MarkerRange(start: start, end: end)
        }

        /// Whether frame `index`, holding `address`, is inside a marker. Frame 0 is the PC; every other frame
        /// is a return address, which points just past its call, so the call site is `address - 1`.
        public func contains(frameIndex index: Int, address: UInt) -> Bool {
            let site = index == 0 ? address : address &- 1
            return site >= start && site < end
        }

        /// Whether any frame of `frames` is inside a marker.
        public func containsAny(_ frames: [UInt]) -> Bool {
            frames.indices.contains { contains(frameIndex: $0, address: frames[$0]) }
        }
    }

    // MARK: - Invariants

    /// Collects invariant violations: all of them counted, the first `limit` kept.
    public struct InvariantLog: Sendable {
        public static let limit = 100
        public private(set) var violations: [InvariantViolation] = []
        public private(set) var count = 0
        public var resultsChecked = 0
        public var samplesChecked = 0

        public init() {}

        public mutating func record(_ check: InvariantCheck, source: String, _ detail: String) {
            count += 1
            if violations.count < Self.limit {
                violations.append(InvariantViolation(check: check, source: source, detail: detail))
            }
        }

        public mutating func merge(_ other: InvariantLog) {
            for violation in other.violations { record(violation.check, source: violation.source, violation.detail) }
            count += other.count - other.violations.count
            resultsChecked += other.resultsChecked
            samplesChecked += other.samplesChecked
        }

        public var report: InvariantsReport {
            InvariantsReport(resultsChecked: resultsChecked, samplesChecked: samplesChecked, violationCount: count, violations: violations)
        }
    }

    /// The invariants every result must satisfy, on its own (README criterion 4).
    public enum ResultInvariants {
        /// Checks one result's samples: timestamps non-decreasing and inside `window`, frame counts in
        /// `1...maxFrames`, the truncated flag only on a full stack, and `isComplete` as expected (nil: either).
        ///
        /// The spec's lower bound is `minFramesPerSample`, but that is only the threshold for a fallback walker
        /// the engine does not wire, and the engine writes any walk with at least one frame; a 1- or 2-frame
        /// walk is legal. Short walks are reported under stack quality instead.
        public static func check(
            _ samples: [HarnessSample], isComplete: Bool, expectComplete: Bool?, window: ClosedRange<UInt64>, maxFrames: Int,
            source: String, into log: inout InvariantLog
        ) {
            log.resultsChecked += 1
            log.samplesChecked += samples.count
            if let expectComplete, isComplete != expectComplete {
                log.record(.isCompleteAsExpected, source: source, "isComplete is \(isComplete), expected \(expectComplete)")
            }
            var previous: UInt64?
            for (index, sample) in samples.enumerated() {
                if let previous, sample.timestamp < previous {
                    log.record(.timestampsOrdered, source: source, "sample \(index) at \(sample.timestamp) ns follows one at \(previous) ns")
                }
                previous = sample.timestamp
                if !window.contains(sample.timestamp) {
                    log.record(.timestampInWindow, source: source, "sample \(index) at \(sample.timestamp) ns is outside \(window.lowerBound)...\(window.upperBound)")
                }
                if sample.frames.isEmpty || sample.frames.count > maxFrames {
                    log.record(.frameCountInRange, source: source, "sample \(index) has \(sample.frames.count) frames, expected 1...\(maxFrames)")
                }
                if sample.isTruncated && sample.frames.count != maxFrames {
                    log.record(.truncatedFlagConsistent, source: source, "sample \(index) is flagged truncated with \(sample.frames.count) of \(maxFrames) frames")
                }
            }
        }

        /// The sample count is within the tolerance around `duration ÷ interval`: at least half (a starved
        /// worker, the first interval's latency) and at most 10% over plus two (the worker's catch-up after a
        /// slow tick keeps the cadence; it never samples faster than that over a run).
        public static func expectedSampleRange(durationNs: UInt64, intervalMs: UInt32) -> ClosedRange<Int> {
            let expected = Double(durationNs) / (Double(intervalMs) * 1_000_000)
            let low = Int((expected * 0.5).rounded(.down))
            let high = Int((expected * 1.1).rounded(.up)) + 2
            return max(0, low)...max(low, high)
        }

        /// ``expectedSampleRange(durationNs:intervalMs:)`` in words, for the report.
        public static let sampleCountRule =
            "samples between 50% (floor) and 110% + 2 of samplingDuration / interval; below the floor the worker was starved"

        /// The `sampleCount` check's bounds and result, for the report.
        public static func sampleCountExpectation(durationNs: UInt64, intervalMs: UInt32, actual: Int) -> SampleCountExpectation {
            let range = expectedSampleRange(durationNs: durationNs, intervalMs: intervalMs)
            return SampleCountExpectation(
                nominal: Double(durationNs) / (Double(intervalMs) * 1_000_000), minimum: range.lowerBound, maximum: range.upperBound, actual: actual,
                rule: sampleCountRule)
        }
    }

    /// The invariants across a session's incremental retrieves: each one asks from just after the last
    /// sample it saw, so none may return a sample an earlier one returned (overlap), and together they must
    /// return every sample the engine wrote (skip).
    public struct IncrementalRetrieveChecker: Sendable {
        public let sessionStart: UInt64
        public let maxFrames: Int
        public private(set) var lastTimestamp: UInt64?
        public private(set) var totalSamples = 0
        public private(set) var retrieves = 0
        /// The longest time between consecutive samples, across retrieves, and the sample before it.
        public private(set) var largestGapNs: UInt64 = 0
        public private(set) var largestGapStart: UInt64?
        public private(set) var gapsOverOneSecond = 0

        public init(sessionStart: UInt64, maxFrames: Int) {
            self.sessionStart = sessionStart
            self.maxFrames = maxFrames
        }

        /// Where the next retrieve should start.
        public var nextFrom: UInt64 { lastTimestamp.map { $0 &+ 1 } ?? sessionStart }

        /// Checks one retrieve's samples, read at `readAt`.
        public mutating func ingest(_ samples: [HarnessSample], isComplete: Bool, readAt: UInt64, into log: inout InvariantLog) {
            retrieves += 1
            let source = "live retrieve \(retrieves)"
            ResultInvariants.check(
                samples, isComplete: isComplete, expectComplete: true, window: sessionStart...max(sessionStart, readAt), maxFrames: maxFrames,
                source: source, into: &log)
            if let lastTimestamp, let first = samples.first, first.timestamp <= lastTimestamp {
                log.record(.incrementalOverlap, source: source, "first sample at \(first.timestamp) ns, previous retrieve ended at \(lastTimestamp) ns")
            }
            totalSamples += samples.count
            var previous = lastTimestamp
            for sample in samples {
                if let previous, sample.timestamp > previous {
                    let gap = sample.timestamp - previous
                    if gap >= 1_000_000_000 { gapsOverOneSecond += 1 }
                    if gap > largestGapNs {
                        largestGapNs = gap
                        largestGapStart = previous
                    }
                }
                previous = max(previous ?? 0, sample.timestamp)
            }
            if let last = samples.last { lastTimestamp = max(lastTimestamp ?? 0, last.timestamp) }
        }

        /// The longest gap between consecutive samples so far; nil before two samples.
        public var largestGap: SampleGapReport? {
            guard let largestGapStart else { return nil }
            return SampleGapReport(
                nanoseconds: largestGapNs, startSeconds: Double(largestGapStart &- min(largestGapStart, sessionStart)) / 1e9,
                gapsOverOneSecond: gapsOverOneSecond)
        }

        /// Checks the whole session once the engine is inactive: no samples skipped, and the count within the
        /// tolerance for how long it sampled.
        public func finish(samplesWritten: UInt64, samplingDurationNs: UInt64, intervalMs: UInt32, into log: inout InvariantLog) {
            if UInt64(totalSamples) != samplesWritten {
                let check: InvariantCheck = UInt64(totalSamples) < samplesWritten ? .incrementalSkip : .incrementalOverlap
                log.record(check, source: "live retrieves", "retrieves returned \(totalSamples) samples, the engine wrote \(samplesWritten)")
            }
            let range = ResultInvariants.expectedSampleRange(durationNs: samplingDurationNs, intervalMs: intervalMs)
            if !range.contains(totalSamples) {
                log.record(
                    .sampleCount, source: "live retrieves",
                    "\(totalSamples) samples in \(String(format: "%.2f", Double(samplingDurationNs) / 1e9)) s at \(intervalMs) ms, expected \(range.lowerBound)...\(range.upperBound)")
            }
        }
    }

    /// Times the runner's incremental retrieves (``RetrievalReport``).
    public struct RetrievalTally: Sendable {
        public private(set) var retrieves = 0
        public private(set) var skipped = 0
        public private(set) var samples = 0
        public private(set) var maxSamples = 0
        public private(set) var engineTotalNs: UInt64 = 0
        public private(set) var engineMaxNs: UInt64 = 0
        public private(set) var harnessTotalNs: UInt64 = 0
        public private(set) var harnessMaxNs: UInt64 = 0

        public init() {}

        /// One retrieve that returned `samples` samples: `engineNs` in `retrieveSamples`, `harnessNs` in the harness's
        /// checks of them.
        public mutating func add(samples count: Int, engineNs: UInt64, harnessNs: UInt64) {
            retrieves += 1
            samples += count
            maxSamples = max(maxSamples, count)
            engineTotalNs &+= engineNs
            engineMaxNs = max(engineMaxNs, engineNs)
            harnessTotalNs &+= harnessNs
            harnessMaxNs = max(harnessMaxNs, harnessNs)
        }

        /// A retrieve that returned busy or notStarted.
        public mutating func skip() { skipped += 1 }

        public var report: RetrievalReport {
            RetrievalReport(
                retrieves: retrieves, skipped: skipped, samples: samples, maxSamples: maxSamples, engineTotalMs: Double(engineTotalNs) / 1e6,
                engineMaxMs: Double(engineMaxNs) / 1e6, harnessTotalMs: Double(harnessTotalNs) / 1e6, harnessMaxMs: Double(harnessMaxNs) / 1e6)
        }
    }

    // MARK: - Stack quality

    /// The image and symbol an address falls in.
    public struct ResolvedSymbol: Equatable, Sendable {
        /// The image's file name (`libdyld.dylib`, `MyApp`).
        public var image: String
        public var symbol: String?

        public init(image: String, symbol: String?) {
            self.image = image
            self.symbol = symbol
        }
    }

    /// Resolves addresses for the stack-quality numbers. Not async-safe; only ever called after the run.
    public protocol SymbolResolver {
        func resolve(_ address: UInt) -> ResolvedSymbol?
    }

    /// `dladdr`.
    public struct DladdrResolver: SymbolResolver {
        public init() {}

        public func resolve(_ address: UInt) -> ResolvedSymbol? {
            var info = Dl_info()
            guard let pointer = UnsafeRawPointer(bitPattern: address), dladdr(pointer, &info) != 0, let path = info.dli_fname else { return nil }
            let image = (String(cString: path) as NSString).lastPathComponent
            return ResolvedSymbol(image: image, symbol: info.dli_sname.map { String(cString: $0) })
        }
    }

    /// Accumulates what the stack-quality numbers need while samples arrive, without symbolicating: the
    /// marker check is an address-range test, and of each walk only its deepest frame is kept (counted by
    /// address), so `dladdr` runs once per distinct address after the run.
    public struct StackQualityAccumulator: Sendable {
        public let markerRange: MarkerRange?
        /// Whether samples count toward the marker hit rate (marker and runtimeMarker).
        public let countsMarker: Bool
        public private(set) var samples = 0
        public private(set) var markerSamples = 0
        public private(set) var markerHits = 0
        public private(set) var shortWalks = 0
        public private(set) var truncatedWalks = 0
        public private(set) var idleSamples = 0
        public private(set) var threadStates: [UInt8: Int] = [:]
        /// A walk's three deepest frames, as lookup addresses (frame 0 as is, a return address minus one).
        public struct WalkEnd: Hashable, Sendable {
            public var deepest: UInt
            public var aboveDeepest: UInt?
            public var twoAboveDeepest: UInt?
        }

        /// Walk ends → samples.
        public private(set) var walkEnds: [WalkEnd: Int] = [:]

        public init(markerRange: MarkerRange?, countsMarker: Bool) {
            self.markerRange = markerRange
            self.countsMarker = countsMarker
        }

        public mutating func add(_ sample: HarnessSample) {
            samples += 1
            if countsMarker {
                markerSamples += 1
                if let markerRange, markerRange.containsAny(sample.frames) { markerHits += 1 }
            }
            if sample.frames.count < 3 { shortWalks += 1 }
            if sample.isIdle { idleSamples += 1 }
            threadStates[sample.threadState, default: 0] += 1
            if sample.isTruncated {
                truncatedWalks += 1
            } else if !sample.frames.isEmpty {
                func lookup(_ index: Int) -> UInt { index == 0 ? sample.frames[0] : sample.frames[index] &- 1 }
                let last = sample.frames.count - 1
                let end = WalkEnd(deepest: lookup(last), aboveDeepest: last > 0 ? lookup(last - 1) : nil, twoAboveDeepest: last > 1 ? lookup(last - 2) : nil)
                walkEnds[end, default: 0] += 1
            }
        }

        /// Whether a frame is where a complete main-thread walk ends: `main`, or anywhere in dyld (dyld's
        /// `start`; `dladdr` names dyld's hidden symbols `dyld-internal`, and a simulator has dyld_sim).
        public static func isEntryFrame(_ symbol: ResolvedSymbol?) -> Bool {
            guard let symbol else { return false }
            return symbol.symbol == "main" || symbol.image.hasPrefix("dyld")
        }

        /// Whether a walk reached main: its deepest frame is an entry frame; or the deepest frame resolves to no
        /// image and the frame above it is an entry frame; or the two deepest frames resolve to no image and the
        /// frame above them is `main`. On every iOS simulator a complete walk ends `main`, then a frame in
        /// dyld_sim (which called `main`), then the host's dyld `start`. `dladdr` never places the host's dyld;
        /// the iOS 27 simulator places the dyld_sim frame (naming it `/usr/lib/dyld`, `dyld-internal`), and the
        /// iOS 17.5, 18.6 and 26 simulators place neither. Harness.md's rule (the deepest frame resolves to `main`
        /// or dyld's `start`) is an assumption A1 checks on a device; this is the rule as the simulators showed it.
        public static func reachesMain(deepest: ResolvedSymbol?, aboveDeepest: ResolvedSymbol?, twoAboveDeepest: ResolvedSymbol? = nil) -> Bool {
            if isEntryFrame(deepest) { return true }
            guard deepest == nil else { return false }
            if isEntryFrame(aboveDeepest) { return true }
            return aboveDeepest == nil && twoAboveDeepest?.symbol == "main"
        }

        static func name(_ symbol: ResolvedSymbol?) -> String {
            symbol.map { "\($0.image)`\($0.symbol ?? "?")" } ?? "(unresolved)"
        }

        public func report(resolver: SymbolResolver, walkEndReasons: [String: UInt64], markerSeconds: Double?, samplingSeconds: Double?) -> StackQualityReport {
            var reaches = 0
            var terminalImages: [String: Int] = [:]
            var deepestSymbols: [String: Int] = [:]
            var cache: [UInt: ResolvedSymbol?] = [:]
            func resolve(_ address: UInt?) -> ResolvedSymbol? {
                guard let address else { return nil }
                if let known = cache[address] { return known }
                let resolved = resolver.resolve(address)
                cache[address] = resolved
                return resolved
            }
            for (end, count) in walkEnds {
                let deepest = resolve(end.deepest)
                let above = resolve(end.aboveDeepest)
                let twoAbove = resolve(end.twoAboveDeepest)
                if Self.reachesMain(deepest: deepest, aboveDeepest: above, twoAboveDeepest: twoAbove) {
                    reaches += count
                } else {
                    terminalImages[deepest?.image ?? "(unresolved)", default: 0] += count
                }
                let name: String
                if deepest != nil || end.aboveDeepest == nil {
                    name = Self.name(deepest)
                } else if above != nil || end.twoAboveDeepest == nil {
                    name = "(unresolved) below \(Self.name(above))"
                } else {
                    name = "(unresolved) below (unresolved) below \(Self.name(twoAbove))"
                }
                deepestSymbols[name, default: 0] += count
            }
            if truncatedWalks > 0 { terminalImages["(truncated)"] = truncatedWalks }
            let topSymbols = deepestSymbols.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(20)
            var states: [String: Int] = [:]
            for (raw, count) in threadStates {
                states[Self.threadStateName(raw), default: 0] += count
            }
            var dutyCycle: Double?
            if let markerSeconds, let samplingSeconds, samplingSeconds > 0 { dutyCycle = min(1, markerSeconds / samplingSeconds) }
            return StackQualityReport(
                samplesAnalyzed: samples,
                markerSamples: markerSamples,
                markerHits: markerHits,
                markerHitRate: markerSamples > 0 ? Double(markerHits) / Double(markerSamples) : nil,
                markerDutyCycle: countsMarker ? dutyCycle : nil,
                markerSeconds: countsMarker ? markerSeconds : nil,
                reachesMainCount: reaches,
                reachesMainShare: samples > 0 ? Double(reaches) / Double(samples) : nil,
                terminalImages: terminalImages,
                deepestSymbols: Dictionary(uniqueKeysWithValues: topSymbols.map { ($0.key, $0.value) }),
                walkEndReasons: walkEndReasons,
                shortWalks: shortWalks,
                truncatedWalks: truncatedWalks,
                idleFlagShare: samples > 0 ? Double(idleSamples) / Double(samples) : nil,
                threadStates: states)
        }

        static func threadStateName(_ raw: UInt8) -> String {
            switch ProfilingSample.ThreadState(rawValue: raw) ?? .unknown {
            case .running: return "running"
            case .stopped: return "stopped"
            case .waiting: return "waiting"
            case .uninterruptible: return "uninterruptible"
            case .halted: return "halted"
            case .unknown: return "unknown"
            }
        }
    }

    /// The externally-suspended share per sub-window of a session (coexistence.md: 3 s sub-windows).
    public struct SubWindowAccumulator: Sendable {
        public static let defaultSeconds: Double = 3
        public let sessionStart: UInt64
        public let windowNs: UInt64
        public private(set) var windows: [Int: (samples: Int, suspended: Int)] = [:]

        public init(sessionStart: UInt64, seconds: Double = SubWindowAccumulator.defaultSeconds) {
            self.sessionStart = sessionStart
            self.windowNs = UInt64(seconds * 1e9)
        }

        public mutating func add(_ sample: HarnessSample) {
            guard sample.timestamp >= sessionStart, windowNs > 0 else { return }
            let index = Int((sample.timestamp - sessionStart) / windowNs)
            var entry = windows[index] ?? (0, 0)
            entry.samples += 1
            if sample.isExternallySuspended { entry.suspended += 1 }
            windows[index] = entry
        }

        /// Every sub-window from the first to the last one with a sample, empty ones included.
        public var report: [SubWindowReport] {
            guard let last = windows.keys.max() else { return [] }
            return (0...last).map { index in
                let entry = windows[index] ?? (0, 0)
                return SubWindowReport(
                    index: index, startSeconds: Double(index) * Double(windowNs) / 1e9, samples: entry.samples, externallySuspended: entry.suspended,
                    share: entry.samples > 0 ? Double(entry.suspended) / Double(entry.samples) : nil)
            }
        }
    }
#endif
