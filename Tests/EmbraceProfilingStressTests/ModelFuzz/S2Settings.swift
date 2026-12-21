//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Foundation

    /// The S2 suite's knobs, read once per test process.
    ///
    /// The suite runs only when stress tests are enabled, as S1 does: `EMBRACE_RUN_STRESS=1` in the
    /// environment (through `xcodebuild`, `TEST_RUNNER_EMBRACE_RUN_STRESS=1`), or a build with
    /// `-DEMBRACE_RUN_STRESS` (`swift test -Xswiftc -DEMBRACE_RUN_STRESS --filter ModelFuzzTests`, or
    /// `SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) EMBRACE_RUN_STRESS'` for `xcodebuild`).
    ///
    /// Other variables (a value that does not parse fails every S2 test rather than being ignored):
    /// - `EMBRACE_STRESS_SEED` (hex with `0x`, or decimal) fixes the run's seed; each sequence's replay
    ///   string is printed before it runs, and `EMBRACE_S2_REPLAY=<replay string>` replays one sequence.
    /// - `EMBRACE_S2_MODE` (`serial`, `token` or `free`) runs every test case in that mode. In free mode a
    ///   case runs without its hooks, buffer holds and fault tails, which are unsafe on free threads.
    /// - `EMBRACE_S2_OPS` sets the ops per sequence (default 400; the free case runs 5 times as many).
    /// - `EMBRACE_S2_SEQUENCES` sets the sequences per test method for a local soak, and lifts the time
    ///   cap and the shorter budgets below.
    /// - `EMBRACE_STRESS_ARTIFACTS` is where a failing sequence's log is written.
    /// - `EMBRACE_S2_CHECK_LOG=<file>` runs a saved log through the checkers, without the engine.
    ///
    /// Compiling with `-DEMBRACE_S2_QUICK` runs 3 sequences of 150 ops per method, for a quick local check.
    ///
    /// Time: a method stops starting sequences at 90 s and must end within the 120 s per-test allowance
    /// `run-xcodebuild` sets, failure paths included. A sequence is reported as hung after 25 s (a normal
    /// one takes 1 to 3 s); quiescence has 10 s; the op threads of a hung sequence get 2 s to notice the
    /// cancel; a failing sequence's shrink gets what is left before 115 s (at least 5 s). Only a shrink
    /// probe that itself hangs can overrun.
    enum S2Settings {
        static let environment = ProcessInfo.processInfo.environment

        static var isEnabled: Bool {
            #if EMBRACE_RUN_STRESS
                return true
            #else
                return environment["EMBRACE_RUN_STRESS"] == "1"
            #endif
        }

        #if EMBRACE_S2_QUICK
            static let quick = true
            static let defaultOpsPerSequence = 150
        #else
            static let quick = false
            static let defaultOpsPerSequence = 400
        #endif

        /// Every environment value that did not parse.
        private(set) static var errors: [String] = []

        private static func positiveInt(_ name: String) -> Int? {
            guard let text = environment[name], !text.isEmpty else { return nil }
            guard let value = Int(text), value > 0 else {
                errors.append("\(name)=\(text) is not a positive integer")
                return nil
            }
            return value
        }

        static let sequenceOverride: Int? = positiveInt("EMBRACE_S2_SEQUENCES")

        /// The sequences a method runs: its own count (3 in a quick build), or the soak override.
        static func sequencesPerMethod(defaultCount: Int) -> Int {
            sequenceOverride ?? (quick ? 3 : defaultCount)
        }

        /// The fewest sequences a method may finish with: all of them under a soak or a quick build, which
        /// have no time cap to stop early; otherwise 3/8 of them, so a slow machine that hits the cap still
        /// covers enough, and one far slower fails rather than passing on a handful.
        static func minimumSequences(defaultCount: Int) -> Int {
            let count = sequencesPerMethod(defaultCount: defaultCount)
            return sequenceOverride != nil || quick ? count : max(1, count * 3 / 8)
        }

        static let opsPerSequence: Int = positiveInt("EMBRACE_S2_OPS") ?? defaultOpsPerSequence

        static let modeOverride: FuzzMode? = {
            guard let text = environment["EMBRACE_S2_MODE"], !text.isEmpty else { return nil }
            guard let mode = FuzzMode(rawValue: text) else {
                errors.append("EMBRACE_S2_MODE=\(text) is not serial, token or free")
                return nil
            }
            return mode
        }()

        private static var soak: Bool { sequenceOverride != nil }

        /// A method stops starting sequences after this long. A soak has no cap.
        static var methodTimeCapNs: UInt64? { soak ? nil : 90_000_000_000 }

        /// Where a method's failure handling (shrinking) must stop, counted from the method's start.
        static let methodDeadlineNs: UInt64 = 115_000_000_000

        /// A sequence that has not finished after this long is reported as a hang.
        static var sequenceDeadlineNs: UInt64 { soak ? 60_000_000_000 : 25_000_000_000 }

        /// How long quiescence may take.
        static let quiescenceDeadlineNs: UInt64 = 10_000_000_000

        /// How long a hung sequence's op threads get to see the cancel and return.
        static let hangDrainNs: UInt64 = 2_000_000_000

        /// How long the runner waits for every worker of a sequence, a leaked one included, to exit.
        static let workerExitTimeoutNs: UInt64 = 2_000_000_000

        /// How long the held-worker hook keeps a new worker in STARTING unless released first.
        static let heldWorkerCapNs: UInt64 = 50_000_000

        /// The start-entry hook's `waitForZombie` gives up after this long.
        static let hookWaitCapNs: UInt64 = 50_000_000

        static let seed: UInt64 = {
            if let text = environment["EMBRACE_STRESS_SEED"], !text.isEmpty {
                if let parsed = parseSeed(text) { return parsed }
                errors.append("EMBRACE_STRESS_SEED=\(text) is not a hex (0x...) or decimal 64-bit seed")
            }
            var system = SystemRandomNumberGenerator()
            return system.next()
        }()

        /// Reads every knob, so their errors are collected, and returns them.
        static func validate() -> [String] {
            _ = (sequenceOverride, opsPerSequence, modeOverride, seed)
            return errors
        }

        static func parseSeed(_ text: String) -> UInt64? {
            text.hasPrefix("0x") ? UInt64(text.dropFirst(2), radix: 16) : UInt64(text)
        }

        static func hex(_ value: UInt64) -> String { String(format: "0x%016llx", value) }

        static let artifactsDirectory: URL = {
            if let path = environment["EMBRACE_STRESS_ARTIFACTS"], !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("embrace-stress", isDirectory: true)
                .appendingPathComponent("s2-" + hex(seed), isDirectory: true)
        }()

        /// Each sequence's session directory lives under here and is removed once the sequence is checked.
        static let workDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("embrace-s2-work", isDirectory: true)
            .appendingPathComponent("\(hex(seed))-\(getpid())", isDirectory: true)
    }

#endif
