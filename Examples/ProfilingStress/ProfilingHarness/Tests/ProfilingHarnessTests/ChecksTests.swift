//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfiling
    import ProfilingHarnessC
    import XCTest

    @testable import ProfilingHarness

    final class ChecksTests: XCTestCase {
        let truncated = ProfilingSample.Flags.truncated.rawValue
        let suspended = ProfilingSample.Flags.externallySuspended.rawValue
        let idle = ProfilingSample.Flags.idle.rawValue

        private func samples(_ timestamps: [UInt64], frames: [UInt] = [0x1000, 0x2000, 0x3000]) -> [HarnessSample] {
            timestamps.map { HarnessSample(timestamp: $0, frames: frames) }
        }

        // MARK: Per-result invariants

        func test_resultInvariants_cleanResult() {
            var log = InvariantLog()
            ResultInvariants.check(samples([100, 200, 200, 300]), isComplete: true, expectComplete: true, window: 0...1000, maxFrames: 3, source: "t", into: &log)
            XCTAssertEqual(log.count, 0)
            XCTAssertEqual(log.resultsChecked, 1)
            XCTAssertEqual(log.samplesChecked, 4)
        }

        func test_resultInvariants_eachViolation() {
            var log = InvariantLog()
            let bad = [
                HarnessSample(timestamp: 500, frames: [1, 2, 3]),
                HarnessSample(timestamp: 400, frames: [1]),  // out of order
                HarnessSample(timestamp: 2000, frames: [1, 2]),  // outside the window
                HarnessSample(timestamp: 2001, frames: []),  // no frames (and outside)
                HarnessSample(timestamp: 900, frames: [1, 2, 3, 4]),  // too many (and out of order)
                HarnessSample(timestamp: 950, frames: [1, 2], flags: truncated)  // truncated but not full
            ]
            ResultInvariants.check(bad, isComplete: false, expectComplete: true, window: 0...1000, maxFrames: 3, source: "t", into: &log)
            let checks = log.violations.map(\.check)
            XCTAssertEqual(checks.filter { $0 == .timestampsOrdered }.count, 2)
            XCTAssertEqual(checks.filter { $0 == .timestampInWindow }.count, 2)
            XCTAssertEqual(checks.filter { $0 == .frameCountInRange }.count, 2)
            XCTAssertEqual(checks.filter { $0 == .truncatedFlagConsistent }.count, 1)
            XCTAssertEqual(checks.filter { $0 == .isCompleteAsExpected }.count, 1)
            XCTAssertEqual(log.count, 8)
        }

        func test_resultInvariants_truncatedOnAFullStackIsFine() {
            var log = InvariantLog()
            ResultInvariants.check([HarnessSample(timestamp: 1, frames: [1, 2, 3], flags: truncated)], isComplete: true, expectComplete: nil, window: 0...10, maxFrames: 3, source: "t", into: &log)
            XCTAssertEqual(log.count, 0)
        }

        func test_invariantLog_keepsTheFirstHundredAndCountsAll() {
            var log = InvariantLog()
            for index in 0..<150 { log.record(.sampleCount, source: "t", "\(index)") }
            XCTAssertEqual(log.count, 150)
            XCTAssertEqual(log.violations.count, InvariantLog.limit)
            var merged = InvariantLog()
            merged.record(.timestampsOrdered, source: "m", "first")
            merged.merge(log)
            XCTAssertEqual(merged.count, 151)
            XCTAssertEqual(merged.violations.count, InvariantLog.limit)
            XCTAssertEqual(merged.report.violationCount, 151)
        }

        func test_expectedSampleRange() {
            // 10 s at 10 ms is 1000 samples: at least half, at most 10% over plus two.
            XCTAssertEqual(ResultInvariants.expectedSampleRange(durationNs: 10_000_000_000, intervalMs: 10), 500...1102)
            XCTAssertEqual(ResultInvariants.expectedSampleRange(durationNs: 0, intervalMs: 10), 0...2)
        }

        // MARK: Incremental retrieves

        func test_incremental_cleanSession() {
            var checker = IncrementalRetrieveChecker(sessionStart: 1_000, maxFrames: 3)
            var log = InvariantLog()
            XCTAssertEqual(checker.nextFrom, 1_000)
            checker.ingest(samples([10_000_000, 20_000_000]), isComplete: true, readAt: 25_000_000, into: &log)
            XCTAssertEqual(checker.nextFrom, 20_000_001)
            checker.ingest([], isComplete: true, readAt: 26_000_000, into: &log)
            checker.ingest(samples([30_000_000]), isComplete: true, readAt: 35_000_000, into: &log)
            checker.finish(samplesWritten: 3, samplingDurationNs: 30_000_000, intervalMs: 10, into: &log)
            XCTAssertEqual(log.count, 0, "\(log.violations)")
            XCTAssertEqual(checker.totalSamples, 3)
            XCTAssertEqual(checker.retrieves, 3)
        }

        func test_incremental_largestGapSpansRetrieves() {
            var checker = IncrementalRetrieveChecker(sessionStart: 1_000_000_000, maxFrames: 3)
            var log = InvariantLog()
            XCTAssertNil(checker.largestGap)
            checker.ingest(samples([1_010_000_000]), isComplete: true, readAt: 1_020_000_000, into: &log)
            XCTAssertNil(checker.largestGap, "one sample has no gap")
            // 1.5 s between the last sample of one retrieve and the first of the next, then a 1.2 s gap inside one.
            checker.ingest(samples([1_020_000_000, 1_030_000_000]), isComplete: true, readAt: 1_040_000_000, into: &log)
            checker.ingest(samples([2_530_000_000, 2_540_000_000, 3_740_000_000]), isComplete: true, readAt: 3_750_000_000, into: &log)
            XCTAssertEqual(log.count, 0, "\(log.violations)")
            XCTAssertEqual(checker.largestGap, SampleGapReport(nanoseconds: 1_500_000_000, startSeconds: 0.03, gapsOverOneSecond: 2))
        }

        func test_incremental_overlap() {
            var checker = IncrementalRetrieveChecker(sessionStart: 0, maxFrames: 3)
            var log = InvariantLog()
            checker.ingest(samples([100, 200]), isComplete: true, readAt: 300, into: &log)
            checker.ingest(samples([200, 300]), isComplete: true, readAt: 400, into: &log)
            XCTAssertEqual(log.violations.map(\.check), [.incrementalOverlap])
        }

        func test_incremental_skipAndSampleCount() {
            var checker = IncrementalRetrieveChecker(sessionStart: 0, maxFrames: 3)
            var log = InvariantLog()
            checker.ingest(samples([100, 200]), isComplete: true, readAt: 300, into: &log)
            // The engine wrote 5; the retrieves saw 2. 1 s at 10 ms expects 50...112.
            checker.finish(samplesWritten: 5, samplingDurationNs: 1_000_000_000, intervalMs: 10, into: &log)
            XCTAssertEqual(Set(log.violations.map(\.check)), [.incrementalSkip, .sampleCount])
        }

        func test_incremental_incompleteLiveReadIsAViolation() {
            var checker = IncrementalRetrieveChecker(sessionStart: 0, maxFrames: 3)
            var log = InvariantLog()
            checker.ingest(samples([100]), isComplete: false, readAt: 300, into: &log)
            XCTAssertEqual(log.violations.map(\.check), [.isCompleteAsExpected])
        }

        // MARK: Marker range

        static func address(of function: @convention(c) (UInt32) -> Void) -> UInt {
            unsafeBitCast(function, to: UInt.self)
        }

        static func address(ofWork function: @convention(c) (UInt64) -> Void) -> UInt {
            unsafeBitCast(function, to: UInt.self)
        }

        func test_markerRange_frameZeroIsThePCAndTheRestAreReturnAddresses() {
            let range = MarkerRange(start: 0x1000, end: 0x2000)
            XCTAssertTrue(range.contains(frameIndex: 0, address: 0x1000))
            XCTAssertFalse(range.contains(frameIndex: 0, address: 0x2000))
            // A return address just past the section's last call still points into it.
            XCTAssertTrue(range.contains(frameIndex: 1, address: 0x2000))
            XCTAssertFalse(range.contains(frameIndex: 1, address: 0x1000))
            XCTAssertTrue(range.containsAny([0x9000, 0x1800, 0x9100]))
            XCTAssertFalse(range.containsAny([0x9000, 0x9100]))
        }

        func test_markerRange_current_containsTheMarkerFunctions() throws {
            let range = try XCTUnwrap(MarkerRange.current())
            let spin = Self.address(of: profharness_marker_spin)
            let leaf = Self.address(of: profharness_marker_leaf)
            let work = Self.address(ofWork: profharness_marker_work)
            XCTAssertTrue(range.contains(frameIndex: 0, address: spin))
            XCTAssertTrue(range.contains(frameIndex: 0, address: leaf))
            XCTAssertTrue(range.contains(frameIndex: 0, address: work))
            XCTAssertLessThan(range.end - range.start, 4096, "the section holds only the three markers")
        }

        /// The work marker runs a fixed number of iterations, whatever the clock says, and counts its time as leaf time.
        func test_markerWork_countsAsLeafTime_andScalesWithIterations() {
            var before = profharness_marker_totals_t()
            profharness_marker_totals(&before)
            profharness_marker_work(0)
            profharness_marker_work(2_000_000)
            var after = profharness_marker_totals_t()
            profharness_marker_totals(&after)
            XCTAssertEqual(after.leaf_calls - before.leaf_calls, 2)
            XCTAssertGreaterThan(after.leaf_ns - before.leaf_ns, 0)
            // Ten times the iterations take several times as long (the fastest of three, so a preemption doesn't decide it).
            func fastest(_ iterations: UInt64) -> UInt64 {
                (0..<3).map { _ in
                    let start = profharness_now_ns()
                    profharness_marker_work(iterations)
                    return profharness_now_ns() - start
                }.min() ?? 0
            }
            let short = fastest(200_000)
            let long = fastest(2_000_000)
            XCTAssertGreaterThan(Double(long), 4 * Double(short), "short \(short) ns, long \(long) ns")
        }

        // MARK: Stack quality

        struct FakeResolver: SymbolResolver {
            let table: [UInt: ResolvedSymbol]
            func resolve(_ address: UInt) -> ResolvedSymbol? { table[address] }
        }

        func test_stackQuality_markerReachesMainAndTerminalImages() {
            let marker = MarkerRange(start: 0x1000, end: 0x2000)
            var accumulator = StackQualityAccumulator(markerRange: marker, countsMarker: true)
            // Deepest frames are return addresses, looked up at address - 1.
            let resolver = FakeResolver(table: [
                0x5000: ResolvedSymbol(image: "dyld", symbol: "start"),
                0x6000: ResolvedSymbol(image: "App", symbol: "main"),
                0x7000: ResolvedSymbol(image: "UnityFramework", symbol: "il2cpp_frame"),
                0x8000: ResolvedSymbol(image: "dyld_sim", symbol: "start_sim"),
                0x9000: ResolvedSymbol(image: "libswiftCore.dylib", symbol: "start")
            ])
            accumulator.add(HarnessSample(timestamp: 1, frames: [0x1100, 0x3000, 0x5001]))  // marker, reaches dyld start
            accumulator.add(HarnessSample(timestamp: 2, frames: [0x3000, 0x1801, 0x6001]))  // marker as a return address, reaches main
            accumulator.add(HarnessSample(timestamp: 3, frames: [0x3000, 0x7001]))  // no marker, ends in Unity
            accumulator.add(HarnessSample(timestamp: 4, frames: [0x3000, 0x8001], flags: idle))  // simulator dyld
            accumulator.add(HarnessSample(timestamp: 5, frames: [0x1100, 0x9001], threadState: ProfilingSample.ThreadState.waiting.rawValue))  // `start` outside dyld
            accumulator.add(HarnessSample(timestamp: 6, frames: [0x1100, 0x2, 0x3], flags: truncated))  // truncated: no deepest frame
            accumulator.add(HarnessSample(timestamp: 7, frames: [0xAAAA]))  // one frame, unresolvable
            accumulator.add(HarnessSample(timestamp: 8, frames: [0x3000, 0x5001, 0xBBBB]))  // unresolvable below dyld: reaches main
            accumulator.add(HarnessSample(timestamp: 9, frames: [0x3000, 0x7001, 0xBBBB]))  // unresolvable below Unity: does not
            // iOS 17.5-26 simulators: dyld_sim and the host's dyld, neither placed by dladdr, below main.
            accumulator.add(HarnessSample(timestamp: 10, frames: [0x3000, 0x6001, 0xCCCC, 0xDDDD]))  // reaches main
            accumulator.add(HarnessSample(timestamp: 11, frames: [0x3000, 0x6001, 0xCCCC, 0xDDDD], flags: truncated))  // truncated: not counted
            accumulator.add(HarnessSample(timestamp: 12, frames: [0x3000, 0x7001, 0xCCCC, 0xDDDD]))  // two unresolvable below Unity: does not

            let report = accumulator.report(resolver: resolver, walkEndReasons: ["nullFramePointer": 12], markerSeconds: 0.9, samplingSeconds: 1)
            XCTAssertEqual(report.samplesAnalyzed, 12)
            XCTAssertEqual(report.markerSamples, 12)
            XCTAssertEqual(report.markerHits, 4)
            XCTAssertEqual(report.markerHitRate ?? 0, 4.0 / 12.0, accuracy: 1e-9)
            XCTAssertEqual(report.markerDutyCycle ?? 0, 0.9, accuracy: 1e-9)
            XCTAssertEqual(report.reachesMainCount, 5)
            XCTAssertEqual(report.reachesMainShare ?? 0, 5.0 / 12.0, accuracy: 1e-9)
            XCTAssertEqual(report.terminalImages, ["UnityFramework": 1, "libswiftCore.dylib": 1, "(truncated)": 2, "(unresolved)": 3])
            XCTAssertEqual(report.deepestSymbols["dyld`start"], 1)
            XCTAssertEqual(report.deepestSymbols["(unresolved)"], 1)
            XCTAssertEqual(report.deepestSymbols["(unresolved) below dyld`start"], 1)
            XCTAssertEqual(report.deepestSymbols["(unresolved) below UnityFramework`il2cpp_frame"], 1)
            XCTAssertEqual(report.deepestSymbols["(unresolved) below (unresolved) below App`main"], 1)
            XCTAssertEqual(report.deepestSymbols["(unresolved) below (unresolved) below UnityFramework`il2cpp_frame"], 1)
            XCTAssertEqual(report.shortWalks, 4)
            XCTAssertEqual(report.truncatedWalks, 2)
            XCTAssertEqual(report.idleFlagShare ?? 0, 1.0 / 12.0, accuracy: 1e-9)
            XCTAssertEqual(report.threadStates, ["running": 11, "waiting": 1])
            XCTAssertEqual(report.walkEndReasons, ["nullFramePointer": 12])
        }

        func test_stackQuality_noMarkerScenario() {
            var accumulator = StackQualityAccumulator(markerRange: MarkerRange(start: 0x1000, end: 0x2000), countsMarker: false)
            accumulator.add(HarnessSample(timestamp: 1, frames: [0x1100, 0x5001]))
            let report = accumulator.report(resolver: FakeResolver(table: [:]), walkEndReasons: [:], markerSeconds: 1, samplingSeconds: 1)
            XCTAssertEqual(report.markerSamples, 0)
            XCTAssertNil(report.markerHitRate)
            XCTAssertNil(report.markerDutyCycle)
        }

        func test_reachesMain_rule() {
            let main = ResolvedSymbol(image: "MyApp", symbol: "main")
            let dyld = ResolvedSymbol(image: "dyld", symbol: "dyld-internal")
            let uikit = ResolvedSymbol(image: "UIKitCore", symbol: "start")
            XCTAssertTrue(StackQualityAccumulator.reachesMain(deepest: main, aboveDeepest: nil))
            XCTAssertTrue(StackQualityAccumulator.reachesMain(deepest: dyld, aboveDeepest: uikit))
            XCTAssertTrue(StackQualityAccumulator.reachesMain(deepest: ResolvedSymbol(image: "dyld_sim", symbol: "start_sim"), aboveDeepest: nil))
            XCTAssertTrue(StackQualityAccumulator.reachesMain(deepest: nil, aboveDeepest: dyld))
            XCTAssertFalse(StackQualityAccumulator.reachesMain(deepest: uikit, aboveDeepest: dyld), "a resolvable non-entry frame below dyld is not main")
            XCTAssertFalse(StackQualityAccumulator.reachesMain(deepest: nil, aboveDeepest: uikit))
            XCTAssertFalse(StackQualityAccumulator.reachesMain(deepest: ResolvedSymbol(image: "MyApp", symbol: nil), aboveDeepest: main))
            XCTAssertFalse(StackQualityAccumulator.reachesMain(deepest: nil, aboveDeepest: nil))
            // iOS 17.5-26 simulators: below main, dyld_sim and the host's dyld, neither of which dladdr places.
            XCTAssertTrue(StackQualityAccumulator.reachesMain(deepest: nil, aboveDeepest: nil, twoAboveDeepest: main))
            XCTAssertFalse(StackQualityAccumulator.reachesMain(deepest: nil, aboveDeepest: nil, twoAboveDeepest: uikit))
            XCTAssertFalse(StackQualityAccumulator.reachesMain(deepest: nil, aboveDeepest: nil, twoAboveDeepest: dyld), "only main counts above two unplaced frames")
            XCTAssertFalse(StackQualityAccumulator.reachesMain(deepest: nil, aboveDeepest: nil, twoAboveDeepest: nil))
            XCTAssertFalse(StackQualityAccumulator.reachesMain(deepest: nil, aboveDeepest: uikit, twoAboveDeepest: main), "a resolvable non-entry frame below main")
            XCTAssertFalse(StackQualityAccumulator.reachesMain(deepest: uikit, aboveDeepest: nil, twoAboveDeepest: main))
        }

        func test_dladdrResolver_findsAKnownFunction() throws {
            let address = Self.address(of: profharness_marker_spin)
            let resolved = try XCTUnwrap(DladdrResolver().resolve(address))
            XCTAssertEqual(resolved.symbol, "profharness_marker_spin")
            XCTAssertNil(DladdrResolver().resolve(0))
        }

        // MARK: Sub-windows

        func test_subWindows_externallySuspendedSharePerThreeSeconds() {
            let second: UInt64 = 1_000_000_000
            var windows = SubWindowAccumulator(sessionStart: 10 * second)
            windows.add(HarnessSample(timestamp: 10 * second, frames: [1], flags: suspended))
            windows.add(HarnessSample(timestamp: 11 * second, frames: [1]))
            windows.add(HarnessSample(timestamp: 12 * second + 999, frames: [1]))
            windows.add(HarnessSample(timestamp: 13 * second, frames: [1]))  // window 1
            windows.add(HarnessSample(timestamp: 19 * second + 1, frames: [1], flags: suspended))  // window 3
            windows.add(HarnessSample(timestamp: 5 * second, frames: [1], flags: suspended))  // before the session: ignored
            let report = windows.report
            XCTAssertEqual(report.map(\.index), [0, 1, 2, 3])
            XCTAssertEqual(report.map(\.samples), [3, 1, 0, 1])
            XCTAssertEqual(report.map(\.externallySuspended), [1, 0, 0, 1])
            XCTAssertEqual(report[0].share ?? 0, 1.0 / 3.0, accuracy: 1e-9)
            XCTAssertNil(report[2].share)
            XCTAssertEqual(report[3].startSeconds, 9)
        }

        // MARK: Retrieval timing

        func test_retrievalTally_sumsAndKeepsTheWorst() {
            var tally = RetrievalTally()
            tally.add(samples: 100, engineNs: 400_000, harnessNs: 1_200_000)
            tally.skip()
            tally.add(samples: 0, engineNs: 50_000, harnessNs: 10_000)
            tally.add(samples: 180, engineNs: 900_000, harnessNs: 2_000_000)
            let report = tally.report
            XCTAssertEqual(report.retrieves, 3)
            XCTAssertEqual(report.skipped, 1)
            XCTAssertEqual(report.samples, 280)
            XCTAssertEqual(report.maxSamples, 180)
            XCTAssertEqual(report.engineTotalMs, 1.35, accuracy: 1e-9)
            XCTAssertEqual(report.engineMaxMs, 0.9, accuracy: 1e-9)
            XCTAssertEqual(report.harnessTotalMs, 3.21, accuracy: 1e-9)
            XCTAssertEqual(report.harnessMaxMs, 2.0, accuracy: 1e-9)
        }
    }
#endif
