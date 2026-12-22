//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfiling
    import XCTest

    @testable import ProfilingHarness

    final class AsyncFramesTests: XCTestCase {
        struct FakeResolver: SymbolResolver {
            let table: [UInt: ResolvedSymbol]
            func resolve(_ address: UInt) -> ResolvedSymbol? { table[address] }
        }

        func test_isAsyncFunction_recognizesAsyncSignaturesAndResumeFunctions() {
            let async = [
                "$s11A2Scenarios17a2AsyncMarkerLoopyy16ProfilingHarness15ScenarioContextCYaF",  // async func
                "$s11A2Scenarios17a2AsyncMarkerLoopyy16ProfilingHarness15ScenarioContextCYaFTY2_",  // suspend resume partial function
                "$s4main3fooSiyYaKF",  // async throws
                // An async closure in a sync function.
                "$s11A2Scenarios011ConcurrencyB0O11startStream_8countersy16ProfilingHarness15ScenarioContextC_AA0A8CountersCtFZyyYaYbScMYccfU2_",
                "$sxIeghHr_xs5Error_pIegHrzo_lTRTQ0_",  // a reabstraction thunk's resume function, by its suffix
                "$sxIeghHr_xs5Error_pIegHrzo_lTR",  // the thunk itself: its type is @async
                // The concurrency runtime's own async entry points: a C name, or the C++ Impl it jumps to.
                "swift_task_switch",
                "_ZL21swift_task_switchImplPN5swift12AsyncContextEPU14swiftasynccallFvU19swift_async_contextS1_ENS_11ExecutorRefE",
                "_ZL26swift_task_future_waitImplP12OpaqueValuePN5swift12AsyncContextE",
                "swift_continuation_await"
            ]
            for symbol in async { XCTAssertTrue(SwiftAsyncSymbols.isAsyncFunction(symbol), "\(symbol): \(SwiftAsyncSymbols.demangle(symbol) ?? "-")") }
            let sync = [
                "$s4main3fooyyF",
                // View.task is sync; only the closure it takes is async.
                "$s7SwiftUI4ViewPAAE4task2id4name8priority4file4line_Qrqd___SSSgScPSSSiyyYaYAcntSQRd__lF",
                "$s4main3fooyyYaFyycfU_",  // a sync closure in an async function
                "$s4main9TQ0_thingyyF",  // TQ0_ inside an identifier, not at the end
                "main",
                "profharness_marker_leaf",
                "_dispatch_main_queue_callback_4CF",
                "$sIeg_ytIegr_TR",  // a sync reabstraction thunk
                // Runtime functions around an async entry point that are not async themselves.
                "_ZL17swift_job_runImplPN5swift3JobENS_11ExecutorRefE",
                "_ZN5swift9AsyncTask26flagAsAndEnqueueOnExecutorENS_11ExecutorRefE",
                "swift_task_enqueueGlobal",
                "swift_task_switchX",
                "_ZL99swift_task_switch"  // a length past the end
            ]
            for symbol in sync { XCTAssertFalse(SwiftAsyncSymbols.isAsyncFunction(symbol), "\(symbol): \(SwiftAsyncSymbols.demangle(symbol) ?? "-")") }
            XCTAssertFalse(SwiftAsyncSymbols.isAsyncFunction(nil))
        }

        func test_demangledSignature_asyncOnlyOutsideBracketsAndBeforeAClosuresIn() {
            let cases: [(String, Bool)] = [
                ("A2Scenarios.a2AsyncMarkerLoop(ProfilingHarness.ScenarioContext) async -> ()", true),
                ("main.foo() async throws -> Swift.Int", true),
                ("(1) suspend resume partial function for main.foo() async -> ()", true),
                ("closure #1 @Swift.MainActor () async -> () in A2Scenarios.f() -> ()", true),
                ("partial apply forwarder for closure #2 () async -> () in main.bar() -> ()", true),
                ("closure #1 () -> () in main.foo() async -> ()", false),
                ("SwiftUI.View.task<A where A: Swift.Equatable>(id: A, _: @isolated(any) () async -> ()) -> some", false),
                ("main.make() -> () async -> ()", false),
                ("main.foo() -> ()", false),
                // A reabstraction thunk is async when the type it converts to is.
                (
                    "reabstraction thunk helper <A> from @escaping @callee_guaranteed @Sendable @async () -> (@out A)"
                        + " to @escaping @callee_guaranteed @async () -> (@out A, @error @owned Swift.Error)", true
                ),
                ("partial apply forwarder for reabstraction thunk helper from @escaping @callee_guaranteed () -> () to @escaping @callee_guaranteed @async () -> ()", true),
                ("reabstraction thunk helper from @escaping @callee_guaranteed () -> () to @escaping @callee_guaranteed () -> (@out ())", false),
                (
                    "reabstraction thunk helper from @callee_guaranteed (@guaranteed @escaping @callee_guaranteed @async () -> ()) -> ()"
                        + " to @callee_guaranteed (@in_guaranteed @escaping @callee_guaranteed @async () -> ()) -> ()", false
                ),
                // An operator's < and > are no brackets.
                ("static A2.Version.< infix(A2.Version, A2.Version) async -> Swift.Bool", true),
                ("static A2.Version.< infix(A2.Version, A2.Version) -> Swift.Bool", false),
                ("A2.>>> infix<A>(A, A) async throws -> A", true),
                ("static Swift.Comparable...< infix(A, A) -> Swift.Range<A>", false),
                ("static A2.Version.> prefix(A2.Version) async -> A2.Version", true)
            ]
            for (text, expected) in cases { XCTAssertEqual(SwiftAsyncSymbols.demangledSignatureIsAsync(text), expected, text) }
        }

        func test_symbolSplitReliable_whenTheSymbolsFindTheEnginesFramesWithinTolerance() {
            func reliable(_ bySymbol: Int, _ walked: UInt64?, classified: Int = 800, notClassified: Int = 0) -> Bool? {
                AsyncFrameAnalysis.symbolSplitReliable(bySymbol: bySymbol, walked: walked, classified: classified, notClassified: notClassified)
            }
            XCTAssertEqual(reliable(93, 93), true)
            XCTAssertEqual(reliable(14, 97), false, "actorHop on iOS 17.5 before the runtime's entry points were known")
            XCTAssertEqual(reliable(80, 97), true, "within 20%")
            XCTAssertEqual(reliable(120, 97), false, "too many is as unreliable as too few")
            XCTAssertEqual(reliable(10, 11), true)
            XCTAssertEqual(reliable(1, 3), true, "within 2 frames")
            XCTAssertEqual(reliable(0, 3), false)
            XCTAssertEqual(reliable(0, 0), true)
            XCTAssertEqual(reliable(50, 100, classified: 400, notClassified: 400), true, "the engine's count is scaled to the classified samples")
            XCTAssertNil(reliable(10, nil))
        }

        func test_collector_countsDistinctStacks_andStopsKeepingNewOnesAtItsLimit() {
            var collector = StackCollector(limit: 2)
            collector.add(HarnessSample(timestamp: 1, frames: [1, 2]))
            collector.add(HarnessSample(timestamp: 2, frames: [1, 2]))
            collector.add(HarnessSample(timestamp: 3, frames: [1, 2], flags: ProfilingSample.Flags.truncated.rawValue))
            collector.add(HarnessSample(timestamp: 4, frames: [3]))
            collector.add(HarnessSample(timestamp: 5, frames: [1, 2]))
            collector.add(HarnessSample(timestamp: 6, frames: []))
            XCTAssertEqual(collector.counts.count, 2)
            XCTAssertEqual(collector.counts[StackCollector.Key(frames: [1, 2], isTruncated: false)], 3)
            XCTAssertEqual(collector.counts[StackCollector.Key(frames: [1, 2], isTruncated: true)], 1)
            XCTAssertEqual(collector.samplesKept, 4)
            XCTAssertEqual(collector.samplesNotKept, 1, "the third distinct stack is past the limit; an empty sample is not a stack")
        }

        func test_report_splitsReachingMainByAsyncFrames_andSetsTheSymbolCountBesideTheEngines() throws {
            // Frame 0 is looked up as is, the others one byte back.
            let resolver = FakeResolver(table: [
                0x1000: ResolvedSymbol(image: "ProfilingHarness", symbol: "profharness_marker_leaf"),
                0x2000: ResolvedSymbol(image: "A2", symbol: "$s2A24loopyyYaFTY1_"),
                0x3000: ResolvedSymbol(image: "libswift_Concurrency.dylib", symbol: "swift_job_run"),
                0x4000: ResolvedSymbol(image: "A2", symbol: "main"),
                0x5000: ResolvedSymbol(image: "dyld", symbol: "start"),
                0x6000: ResolvedSymbol(image: "A2", symbol: "$s2A24bodyyyYaF"),
                0x7000: ResolvedSymbol(image: "A2", symbol: "$s2A24syncyyF")
            ])
            var collector = StackCollector()
            // Async and reaching main: marker, the async loop, the job runner, main, dyld.
            for timestamp in 0..<6 { collector.add(HarnessSample(timestamp: UInt64(timestamp), frames: [0x1000, 0x2001, 0x3001, 0x4001, 0x5001])) }
            // Async, PC in the async body (frame 0 counts), cut off in the runtime.
            for timestamp in 0..<2 { collector.add(HarnessSample(timestamp: UInt64(timestamp), frames: [0x6000, 0x3001])) }
            // Sync and reaching main.
            collector.add(HarnessSample(timestamp: 9, frames: [0x7000, 0x4001, 0x5001]))
            // An async function as the deepest frame is not counted: the engine never checks its record.
            collector.add(HarnessSample(timestamp: 10, frames: [0x7000, 0x2001]))
            let stacks = CollectedStacks(collector, resolver: resolver)

            let report = AsyncFrameAnalysis.report(stacks, asyncFramesWalked: 8, samplesWritten: 10)
            XCTAssertEqual(report.samplesClassified, 10)
            XCTAssertEqual(report.samplesNotClassified, 0)
            XCTAssertEqual(report.distinctStacks, 4)
            XCTAssertEqual(report.asyncFramesWalked, 8)
            XCTAssertEqual(try XCTUnwrap(report.asyncFramesPerSample), 0.8, accuracy: 1e-9)
            XCTAssertEqual(report.asyncFramesBySymbol, 8)
            XCTAssertEqual(report.symbolSplitReliable, true)
            XCTAssertEqual(report.asyncSamples, 8)
            XCTAssertEqual(try XCTUnwrap(report.asyncSampleShare), 0.8, accuracy: 1e-9)
            XCTAssertEqual(report.asyncReachesMain, 6)
            XCTAssertEqual(try XCTUnwrap(report.asyncReachesMainShare), 0.75, accuracy: 1e-9)
            XCTAssertEqual(report.syncSamples, 2)
            XCTAssertEqual(report.syncReachesMain, 1)
            XCTAssertEqual(report.asyncTerminalImages, ["libswift_Concurrency.dylib": 2])
            XCTAssertEqual(report.topAsyncSymbols, ["A2`$s2A24loopyyYaFTY1_": 6, "A2`$s2A24bodyyyYaF": 2])
            XCTAssertEqual(report.rule, SwiftAsyncSymbols.rule)
        }

        func test_collectedStacks_resolvesFramesAndJudgesReachingMain() throws {
            let resolver = FakeResolver(table: [
                0x4000: ResolvedSymbol(image: "A2", symbol: "main"),
                0x7000: ResolvedSymbol(image: "A2", symbol: "$s2A24syncyyF")
            ])
            var collector = StackCollector()
            collector.add(HarnessSample(timestamp: 1, frames: [0x7000, 0x4001]))
            collector.add(HarnessSample(timestamp: 2, frames: [0x7000, 0x4001], flags: ProfilingSample.Flags.truncated.rawValue))
            let stacks = CollectedStacks(collector, resolver: resolver)
            XCTAssertEqual(stacks.samplesKept, 2)
            let complete = try XCTUnwrap(stacks.stacks.first { !$0.isTruncated })
            XCTAssertEqual(stacks.symbol(complete, frame: 0)?.symbol, "$s2A24syncyyF", "frame 0 is the PC, looked up as is")
            XCTAssertEqual(stacks.symbol(complete, frame: 1)?.symbol, "main", "a return address is looked up at its call")
            XCTAssertTrue(stacks.reachesMain(complete))
            XCTAssertFalse(stacks.reachesMain(try XCTUnwrap(stacks.stacks.first { $0.isTruncated })), "a truncated walk never reaches main")
        }
    }
#endif
