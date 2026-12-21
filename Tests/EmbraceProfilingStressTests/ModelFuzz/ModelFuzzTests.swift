//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    @testable import EmbraceProfiling
    import EmbraceProfilingTestSupportSwift
    import Foundation
    import XCTest

    /// S2: random sequences of every public engine call, on one or several threads, each result checked
    /// against what the code and USAGE.md allow from the state it happened in
    /// (`specs/.../stress/s2-api-model-fuzz.md`). ``EngineModel`` is the model, ``FreeModeChecker`` the rule
    /// for unsynchronised threads.
    ///
    /// Every test skips unless stress tests are enabled (see ``S2Settings``). Each method runs 40 sequences
    /// (the free case 24), stops starting new ones at 90 s, and fails if it finished fewer than 3/8 of them
    /// or reached too little (no start, no sample read back, no state change). Each sequence prints its replay
    /// string before it runs. A failing one writes its log under `EMBRACE_STRESS_ARTIFACTS` and, in serial
    /// and token modes, is shrunk to a minimal op list printed as Swift, ready for ``ModelFuzzRegressions``.
    /// The engine-free checks of the checkers themselves are in ``ModelFuzzCheckerTests``.
    final class ModelFuzzTests: XCTestCase {
        private var methodStartNs: UInt64 = 0

        override func setUp() {
            super.setUp()
            methodStartNs = FuzzExecutor.now()
        }

        override func tearDown() {
            RaceHooks.clearAll()
            if S2Settings.isEnabled {
                ProfilingEngine.shared.resetForTesting()
            }
            super.tearDown()
        }

        // MARK: - The test cases

        /// 1. Serial, no hooks: establishes the table. Two methods of 20 sequences.
        func test_s2_1a_serialNoHooks() throws { try runCase(.serialNoHooks, mode: .serial, threads: 1, caseIndex: 1, shard: 0) }
        func test_s2_1b_serialNoHooks() throws { try runCase(.serialNoHooks, mode: .serial, threads: 1, caseIndex: 1, shard: 1) }

        /// 2. Serial with the start-entry hook, the held worker and the buffer holds in the mix.
        func test_s2_2_serialHooks() throws { try runCase(.serialHooks, mode: .serial, threads: 1, caseIndex: 2, shard: 0) }

        /// 3. Token, 3 threads, hooks on. Two methods of 20 sequences.
        func test_s2_3a_tokenHooks() throws { try runCase(.tokenHooks, mode: .token, threads: 3, caseIndex: 3, shard: 0) }
        func test_s2_3b_tokenHooks() throws { try runCase(.tokenHooks, mode: .token, threads: 3, caseIndex: 3, shard: 1) }

        /// 4. Free, 4 threads, five times the ops, 10 ms intervals: a deadlock, a `.corrupt`, a crash or an
        /// illegal result under real races.
        func test_s2_4_free() throws {
            try runCase(.free, mode: .free, threads: 4, caseIndex: 4, shard: 0, opScale: 5, faultTailEvery: nil, sequences: 24)
        }

        /// 5. Every sequence ends with `injectFault` and a tail of ops that meet the FAULTED column; serial and
        /// token alternate. (Cases 1 to 3 and 6 also end 1 sequence in 10 this way.)
        func test_s2_5_faultTail() throws {
            try runCase(.serialHooks, mode: .serial, threads: 1, caseIndex: 5, shard: 0, faultTailEvery: 1, alternateToken: true)
        }

        /// 6. File-heavy: 70% of starts file-backed, reused ids, and every listed file recovered after each
        /// sequence (every sequence's quiescence does that; here most files are real).
        func test_s2_6_fileHeavy() throws { try runCase(.fileHeavy, mode: .serial, threads: 1, caseIndex: 6, shard: 0) }

        /// The fuzz itself: a deliberately broken table entry is caught and shrunk to fewer than 10 ops.
        func test_s2_7_mutationIsCaughtAndShrunk() throws {
            try skipUnlessEnabled()
            let mutation = ModelMutation.isActiveWhileRunningIsFalse
            for seq in 0..<5 {
                var rng = SplitMix64(seed: S2Settings.seed ^ 0x6d75_7461 ^ UInt64(seq))
                let plan = SequencePlan.make(profile: .serialNoHooks, mode: .serial, threads: 1, seqSeed: rng.next(), opCount: 150, faultTail: false)
                let result = FuzzRunner.run(plan, mutation: mutation)
                guard let first = result.violations.first else { continue }
                XCTAssertEqual(first.failureClass, "isActive: illegal true", "\(first)")
                // A replay can miss when the worker's timing differs (a start that met a stopping worker the
                // first time, say); then try the next sequence.
                guard let shrunk = shrinkAndReport(plan, result, mutation: mutation, expectFailure: true) else { continue }
                XCTAssertLessThan(shrunk.ops.count, 10, "shrunk to \(shrunk.ops.swiftLiteral)")
                XCTAssertGreaterThan(shrunk.reproductions, 0)
                return
            }
            XCTFail("the mutation was not caught and shrunk in 5 sequences")
        }

        /// Shrunk sequences from earlier failures, and the races the unit tests force by hand, replayed in
        /// serial mode. Each must pass the model and reach the results it pins.
        func test_s2_8_regressions() throws {
            try skipUnlessEnabled()
            for regression in ModelFuzzRegressions.sequences {
                let plan = SequencePlan.serial(regression.ops, caseName: "regression-\(regression.name)")
                let result = FuzzRunner.run(plan)
                var failures = result.violations.map(\.description)
                for expected in regression.expected {
                    guard let entry = result.entries.first(where: { $0.index == expected.index }) else {
                        failures.append("op #\(expected.index) did not run; expected \(expected.describe)")
                        continue
                    }
                    if !expected.matches(entry.observed) {
                        failures.append("op #\(expected.index) returned \(entry.observed); expected \(expected.describe)")
                    }
                }
                let log = result.entries.map { "  " + $0.line }.joined(separator: "\n")
                print("S2 regression \(regression.name): \(failures.isEmpty ? "ok" : "FAIL")\n" + log)
                if !failures.isEmpty {
                    XCTFail("regression \(regression.name):\n" + failures.joined(separator: "\n") + "\n" + log)
                }
            }
        }

        /// Replays one sequence from the replay string a run printed: `EMBRACE_S2_REPLAY=<case>/<mode>/<threads>/<seed>/<ops>/<faultTail>`.
        func test_s2_replay() throws {
            guard let text = S2Settings.environment["EMBRACE_S2_REPLAY"], !text.isEmpty else {
                throw XCTSkip("set EMBRACE_S2_REPLAY=<the replay string a sequence printed> to replay it")
            }
            guard let plan = SequencePlan.fromReplay(text) else { return XCTFail("EMBRACE_S2_REPLAY=\(text) does not parse") }
            let result = FuzzRunner.run(plan)
            print("S2 replay \(text): \(result.entries.count) ops, \(result.violations.count) violations")
            if !result.violations.isEmpty { shrinkAndReport(plan, result) }
        }

        /// Runs a saved log through the checkers without the engine (`EMBRACE_S2_CHECK_LOG=<file>`): the free-mode
        /// rule for a free log, the model for a serial or token one. For trying a checker fix on a failure.
        func test_s2_checkLog() throws {
            guard let path = S2Settings.environment["EMBRACE_S2_CHECK_LOG"], !path.isEmpty else {
                throw XCTSkip("set EMBRACE_S2_CHECK_LOG=<a saved S2 log> to check it offline")
            }
            let log = try SequenceLog.read(from: path)
            let violations: [Violation]
            if log.mode == .free {
                violations = FreeModeChecker.check(log.entries)
            } else {
                var model = EngineModel()
                violations = log.entries.flatMap { model.apply($0) }
            }
            print("S2 check-log \(path): \(log.entries.count) entries, \(violations.count) violations")
            for violation in violations { XCTFail(violation.description) }
        }

        // MARK: - Running a case

        struct SettingsError: Error, CustomStringConvertible {
            var errors: [String]
            var description: String { "S2 settings do not parse: " + errors.joined(separator: "; ") }
        }

        private func skipUnlessEnabled() throws {
            guard S2Settings.isEnabled else {
                throw XCTSkip("S2 runs only with stress tests enabled: EMBRACE_RUN_STRESS=1, or a build with -DEMBRACE_RUN_STRESS")
            }
            let errors = S2Settings.validate()
            if !errors.isEmpty { throw SettingsError(errors: errors) }
        }

        /// What a failing sequence's shrink may spend: up to 60 s, but under the time cap only what is left
        /// before the method's deadline, and at least 5 s.
        private var shrinkBudgetNs: UInt64 {
            guard S2Settings.methodTimeCapNs != nil else { return 60_000_000_000 }
            let elapsed = FuzzExecutor.now() - methodStartNs
            let left = S2Settings.methodDeadlineNs > elapsed ? S2Settings.methodDeadlineNs - elapsed : 0
            return min(60_000_000_000, max(5_000_000_000, left))
        }

        private func emit(_ text: String) {
            print(text)
            fflush(stdout)  // so a crash or a killed job still leaves the line in the CI log
        }

        private func runCase(
            _ profile: FuzzProfile, mode: FuzzMode, threads: Int, caseIndex: UInt64, shard: UInt64,
            opScale: Int = 1, faultTailEvery: Int? = 10, alternateToken: Bool = false, sequences defaultSequences: Int = 40
        ) throws {
            try skipUnlessEnabled()
            let opCount = S2Settings.opsPerSequence * opScale
            let sequences = S2Settings.sequencesPerMethod(defaultCount: defaultSequences)
            let minimum = S2Settings.minimumSequences(defaultCount: defaultSequences)
            emit(
                "S2 seed=\(S2Settings.hex(S2Settings.seed)) case=\(profile.name) mode=\((S2Settings.modeOverride ?? mode).rawValue) ops=\(opCount) sequences=\(sequences) minimum=\(minimum)"
            )

            let startNs = methodStartNs
            var stats = RunStats()
            var failed = false
            for seq in 0..<sequences {
                if let cap = S2Settings.methodTimeCapNs, FuzzExecutor.now() - startNs >= cap {
                    emit("S2 case=\(profile.name) stopped at the time cap after \(seq) sequences")
                    break
                }
                var seqMode = S2Settings.modeOverride ?? mode
                if alternateToken && S2Settings.modeOverride == nil && seq % 2 == 1 { seqMode = .token }
                let seqThreads: Int
                switch seqMode {
                case .serial: seqThreads = 1
                case .token: seqThreads = mode == .token ? threads : 3
                case .free: seqThreads = mode == .free ? threads : 4
                }
                var rng = SplitMix64(seed: S2Settings.seed ^ (caseIndex << 40) ^ (shard << 32) ^ UInt64(seq))
                let seqSeed = rng.next()
                // Free threads get no hooks, holds or fault tail: each is unsafe there (see FuzzProfile.freeSafe).
                let seqProfile = seqMode == .free ? profile.freeSafe : profile
                let faultTail = seqMode != .free && (faultTailEvery.map { seq % $0 == $0 - 1 } ?? false)
                let plan = SequencePlan.make(
                    profile: seqProfile, mode: seqMode, threads: seqThreads, seqSeed: seqSeed, opCount: opCount, faultTail: faultTail)
                // Printed first, so a crash or a killed job still leaves the sequence to replay.
                emit("S2 seq=\(seq) replay=\(plan.replay) running")
                let result = FuzzRunner.run(plan)
                stats.add(result)
                emit(
                    "S2 seq=\(seq) replay=\(plan.replay) entries=\(result.entries.count) ms=\(result.durationNs / 1_000_000) stateChanges=\(result.observerChanges) \(result.violations.isEmpty ? "ok" : "FAIL")"
                )
                if !result.violations.isEmpty {
                    shrinkAndReport(plan, result)
                    failed = true
                    break
                }
            }
            emit("S2 case=\(profile.name) sequences=\(stats.sequences) ops=\(stats.ops) seconds=\(Double(FuzzExecutor.now() - startNs) / 1e9)\n\(stats.summary)")
            if !failed { checkFloors(stats, minimumSequences: minimum, case: profile.name) }
        }

        /// A green method must have covered something: enough sequences, and in them a started session, a
        /// state change, and samples read back from memory and from files. A start that always fails, a
        /// sampler that never runs, or a directory that cannot be written would otherwise pass every check.
        private func checkFloors(_ stats: RunStats, minimumSequences: Int, case name: String) {
            XCTAssertGreaterThanOrEqual(stats.sequences, minimumSequences, "\(name): only \(stats.sequences) sequences ran before the time cap")
            XCTAssertGreaterThan(stats.count("start", ".started"), 0, "\(name): no start returned .started")
            XCTAssertGreaterThan(stats.stateChanges, 0, "\(name): the observer saw no C state change")
            // A quick build or a short soak runs too few ops to promise samples in every method.
            guard stats.ops >= 4_000 else { return }
            XCTAssertGreaterThan(stats.samplesRetrieved, 0, "\(name): no retrieve returned a sample")
            XCTAssertGreaterThan(stats.samplesRecovered, 0, "\(name): no recover returned a sample")
        }

        /// Prints and fails on a failing sequence: its first violations, the ops leading to the first, the log's
        /// path, and (serial and token) the sequence shrunk to a minimal op list.
        @discardableResult
        private func shrinkAndReport(
            _ plan: SequencePlan, _ result: SequenceResult, mutation: ModelMutation? = nil,
            expectFailure: Bool = false
        ) -> FuzzRunner.ShrinkResult? {
            let first = result.violations[0]
            var message = "S2 \(plan.replay): \(first)\n"
            if result.violations.count > 1 {
                message += "other violations:\n" + result.violations.dropFirst().prefix(5).map { "  \($0)" }.joined(separator: "\n") + "\n"
            }
            let upTo = first.index.map { $0 + 1 } ?? result.entries.count
            let context = result.entries.filter { $0.index < upTo }.sorted { $0.t0 < $1.t0 }.suffix(20)
            message += "ops leading to it:\n" + context.map { "  " + $0.line }.joined(separator: "\n") + "\n"
            let log = SequenceLog(
                caseName: plan.caseName, mode: plan.mode, threads: plan.threads, seqSeed: plan.seqSeed,
                replay: plan.replay, entries: result.entries)
            if let url = log.write(to: S2Settings.artifactsDirectory) { message += "log: \(url.path)\n" }

            var shrunk: FuzzRunner.ShrinkResult?
            if plan.mode != .free && !result.hung {
                let ops = plan.ordered.prefix(min(upTo, plan.ordered.count)).map(\.op)
                shrunk = FuzzRunner.shrink(ops, failureClass: first.failureClass, mutation: mutation, caseName: plan.caseName, budgetNs: shrinkBudgetNs)
                if let shrunk {
                    message +=
                        "shrunk to \(shrunk.ops.count) ops in \(shrunk.probes) probes, reproduced \(shrunk.reproductions)/\(shrunk.finalRuns):\n\(shrunk.ops.swiftLiteral)\n"
                } else {
                    message += "did not reproduce in a serial replay of \(ops.count) ops, so it was not shrunk\n"
                }
            }
            emit(message)
            if !expectFailure { XCTFail(message) }
            return shrunk
        }
    }

    /// How often each op returned each result over a method's sequences, so a run shows which paths it reached.
    struct RunStats {
        var sequences = 0
        var ops = 0
        var results: [String: [String: Int]] = [:]
        var samplesRetrieved = 0
        var samplesRecovered = 0
        var maxFrames = 0
        var stateChanges = 0

        func count(_ kind: String, _ result: String) -> Int { results[kind]?[result] ?? 0 }

        mutating func add(_ result: SequenceResult) {
            sequences += 1
            ops += result.entries.count
            stateChanges += result.observerChanges
            for entry in result.entries {
                results[entry.op.kind, default: [:]][entry.observed.caseName, default: 0] += 1
                switch entry.observed {
                case let .retrieved(summary, _):
                    samplesRetrieved += summary.count
                    maxFrames = max(maxFrames, summary.maxFrames)
                case let .recovered(summary, _):
                    samplesRecovered += summary.count
                case let .recoveredAll(map):
                    for case let .recovered(summary, _) in map.values { samplesRecovered += summary.count }
                default:
                    break
                }
            }
        }

        var summary: String {
            "  samples retrieved \(samplesRetrieved) (max frames \(maxFrames)), recovered \(samplesRecovered), C state changes seen \(stateChanges)\n"
                + results.keys.sorted().map { kind in
                    "  \(kind): " + results[kind]!.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
                }.joined(separator: "\n")
        }
    }

#endif
