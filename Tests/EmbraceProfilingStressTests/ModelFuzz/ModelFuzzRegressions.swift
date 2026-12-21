//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    /// A result a regression must see at one op, so a timing change cannot quietly make it test something
    /// else.
    struct ExpectedResult {
        var index: Int
        var describe: String
        var matches: (Observed) -> Bool

        static func exactly(_ index: Int, _ observed: Observed) -> ExpectedResult {
            ExpectedResult(index: index, describe: observed.description) { $0 == observed }
        }

        static func alreadyActive(_ index: Int) -> ExpectedResult {
            ExpectedResult(index: index, describe: ".alreadyActive(any session)") {
                if case .alreadyActive = $0 { return true }
                return false
            }
        }

        static func noSamples(_ index: Int) -> ExpectedResult {
            ExpectedResult(index: index, describe: ".retrieved(0 samples, isComplete: true)") {
                if case let .retrieved(summary, isComplete) = $0 { return summary.count == 0 && isComplete }
                return false
            }
        }
    }

    struct Regression {
        var name: String
        var ops: [FuzzOp]
        var expected: [ExpectedResult]
    }

    /// Op lists `test_s2_8_regressions` replays in serial mode. Paste a shrunk sequence a failing run printed
    /// here, under a name that says what it caught, with the results that show it reached the path.
    enum ModelFuzzRegressions {
        static let sequences: [Regression] = [
            // The three races ProfilingEngineRaceTests forces by hand.
            Regression(
                name: "alreadyActiveWhileStarting",
                ops: [
                    .holdNextWorker,
                    .start(.a, .memory, paused: false),
                    .start(.b, .memory, paused: false),
                    .pause,
                    .stop,
                    .releaseWorker,
                    .waitUntilInactive(.fiftyMs),
                    .retrieve(.all)
                ],
                expected: [
                    .exactly(1, .started),
                    // The held worker is still STARTING: emb_sampler_start reports IN_PROGRESS, even for a
                    // different configuration.
                    .alreadyActive(2),
                    .exactly(3, .bool(true)),
                    .exactly(6, .bool(true)),
                    .noSamples(7)
                ]),
            Regression(
                name: "previousSessionStoppingOnKeptBacking",
                ops: [
                    .holdNextWorker,
                    .start(.a, .newFile, paused: true),
                    .stop,
                    .armStartHook(.waitForZombie),
                    .start(.a, .newFile, paused: true),
                    .waitUntilInactive(.fiftyMs),
                    .list
                ],
                expected: [
                    .exactly(1, .started),
                    // is_active() saw STOPPING and kept the backing; the hook let the worker exit, so
                    // emb_sampler_start reaped and won a fresh session, which the engine stopped.
                    .exactly(4, .previousSessionStopping),
                    .exactly(5, .bool(true)),
                    // The first session's file is still the active backing, and the second start made none.
                    .exactly(6, .listed([]))
                ]),
            Regression(
                name: "stopBeforeRunning",
                ops: [
                    .holdNextWorker,
                    .start(.c, .memory, paused: false),
                    .stop,
                    .releaseWorker,
                    .waitUntilInactive(.fiftyMs),
                    .state,
                    .retrieve(.all)
                ],
                expected: [
                    .exactly(1, .started),
                    .exactly(4, .bool(true)),
                    .exactly(5, .state(.idle)),
                    // The worker saw STOPPING before it ever reached RUNNING, so it never sampled.
                    .noSamples(6)
                ])
        ]
    }

#endif
