//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if os(macOS)

    import Darwin
    import Foundation

    /// The S1 suite's knobs, read once per test process.
    ///
    /// The suite runs only when stress tests are enabled, in either of two ways:
    /// - the environment variable `EMBRACE_RUN_STRESS=1`, as CI's nightly job sets it
    ///   (`EMBRACE_RUN_STRESS=1 swift test --filter EmbraceProfilingStressTests`; through `xcodebuild` the
    ///   variable is `TEST_RUNNER_EMBRACE_RUN_STRESS=1`);
    /// - compiling with `-DEMBRACE_RUN_STRESS`, for a runner that cannot pass environment variables
    ///   (`swift test -Xswiftc -DEMBRACE_RUN_STRESS --filter EmbraceProfilingStressTests`).
    ///
    /// Other variables: `EMBRACE_STRESS_SEED` (hex with `0x`, or decimal) fixes the seed;
    /// `EMBRACE_S1_ITERATIONS` sets every shard's iteration count for a local soak and lifts the 90 s
    /// shard cap; `EMBRACE_STRESS_ARTIFACTS` is where failing iterations are saved;
    /// `EMBRACE_STRESS_HELPER` is the helper's path; `EMBRACE_STRESS_RECOVER_ONLY=<dir>` checks a saved
    /// iteration directory without the helper. Compiling with `-DEMBRACE_S1_QUICK` runs a few iterations
    /// per shard, for a quick local check.
    enum S1Settings {
        static let environment = ProcessInfo.processInfo.environment

        static var isEnabled: Bool {
            #if EMBRACE_RUN_STRESS
                return true
            #else
                return environment["EMBRACE_RUN_STRESS"] == "1"
            #endif
        }

        #if EMBRACE_S1_QUICK
            static let defaultUniformIterations = 6
            static let defaultAnchoredIterations = 10
            static let defaultHookedIterations = 9
        #else
            static let defaultUniformIterations = 50
            static let defaultAnchoredIterations = 80
            static let defaultHookedIterations = 60
        #endif

        /// A soak's iteration count for every shard, from `EMBRACE_S1_ITERATIONS`.
        static let iterationOverride: Int? = environment["EMBRACE_S1_ITERATIONS"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }

        static func iterations(for policy: KillPolicy) -> Int {
            if let iterationOverride { return iterationOverride }
            switch policy {
            case .uniform: return defaultUniformIterations
            case .anchored: return defaultAnchoredIterations
            case .hooked: return defaultHookedIterations
            }
        }

        /// Whether this run does fewer iterations than the nightly one, so the bucket minimums cannot be
        /// expected to hold.
        static var isReducedRun: Bool {
            iterations(for: .uniform) < 50 || iterations(for: .anchored) < 80 || iterations(for: .hooked) < 60
        }

        /// A shard stops starting iterations after this long, so it never reaches the 120 s per-test
        /// allowance `run-xcodebuild` sets. A soak (`EMBRACE_S1_ITERATIONS`) runs under `swift test`, which
        /// has no allowance, so it has no cap.
        static let shardTimeCapNs: UInt64? = iterationOverride == nil ? 90_000_000_000 : nil

        static let minimumKillsPerBucket = 5
        /// README criterion 5: the share of recovered samples holding a marker address, pooled over a run.
        static let minimumMarkerShare = 0.95

        /// The helper's arguments: the spec's defaults, which make the ring wrap in about a second.
        static let intervalMs = 10
        static let bufferBytes = 131_073
        static let depth = 200
        /// The ring's data region: the buffer size rounded up to a page, as the store sizes it.
        static var dataCapacityBytes: Int {
            let page = Int(getpagesize())
            return (bufferBytes + page - 1) / page * page
        }

        /// `uniform` kills land in 0 to 2.5 s after the spawn; `anchored` kills sleep 0 to 1,500 us after
        /// the marker.
        static let uniformKillWindowNs: UInt64 = 2_500_000_000
        static let anchoredMaxJitterUs: UInt64 = 1_500
        /// The longest wait for an anchored marker before the iteration fails.
        static let markerTimeoutNs: UInt64 = 10_000_000_000

        /// `hooked` kills at a write point land on the n-th ring write, n in 1 through this: twice the
        /// roughly 88 records the helper's ring holds, so about half land before the first wrap and half
        /// after.
        static let hookedMaxWriteHits: UInt64 = 176
        /// `hooked` kills at the finalize point land on the n-th finalize, n in 1 through this, so in the
        /// first to the fifth churn session (every third skips the finalize).
        static let hookedMaxFinalizeHits: UInt64 = 4
        /// The longest wait for a hook to fire: startup and slack, plus 20 ms per hit (writes come every
        /// 10 ms, finalizes every 100 to 300 ms but there are at most 4 of them).
        static func hookTimeoutNs(hits: Int) -> UInt64 { 5_000_000_000 + UInt64(hits) * 20_000_000 }

        static let seed: UInt64 = {
            if let text = environment["EMBRACE_STRESS_SEED"] {
                let parsed = text.hasPrefix("0x") ? UInt64(text.dropFirst(2), radix: 16) : UInt64(text)
                if let parsed { return parsed }
                print("S1 EMBRACE_STRESS_SEED=\(text) does not parse; drawing a seed")
            }
            var system = SystemRandomNumberGenerator()
            return system.next()
        }()

        static var seedText: String { String(format: "0x%016llx", seed) }

        static let artifactsDirectory: URL = {
            if let path = environment["EMBRACE_STRESS_ARTIFACTS"], !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("embrace-stress", isDirectory: true)
                .appendingPathComponent(seedText, isDirectory: true)
        }()

        /// Each iteration's scratch directory lives under here and is removed once it is checked.
        static let workDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("embrace-stress-work", isDirectory: true)
            .appendingPathComponent("\(seedText)-\(getpid())", isDirectory: true)

        static let helperName = "EmbraceProfilingStressHelper"
    }

    enum KillPolicy: String {
        /// `steady` mode, killed at a random instant after the spawn.
        case uniform
        /// `churn` mode, killed a random few microseconds after a drawn stage marker.
        case anchored
        /// The helper kills itself from a test-only kill point (DECISIONS TS-8) on its n-th hit: `steady`
        /// for the ring write's points, `churn` for the finalize's.
        case hooked
    }

    /// A test-only kill point (DECISIONS TS-8), by the name the helper's `--kill-at` takes.
    enum HookPoint: String, CaseIterable {
        /// In a ring write, after the eviction is published (reached on every write, whether or not anything was
        /// evicted) and before the new record is started.
        case afterEviction = "after-eviction"
        /// In a ring write, after the record is sealed and before `write_pos` advances.
        case beforePublish = "before-publish"
        /// In the finalize, after the metadata page is made writable and before the tombstone is stored.
        case versionUnprotected = "version-unprotected"

        var isWritePoint: Bool { self != .versionUnprotected }
    }

    /// SplitMix64: the suite's own generator, so a seed means the same draws on every platform and build.
    struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next() -> UInt64 {
            state = state &+ 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }

        /// A value in `0..<bound`. The modulo bias is irrelevant at these bounds.
        mutating func next(below bound: UInt64) -> UInt64 {
            next() % bound
        }
    }

    /// Finds the helper executable, in order: `EMBRACE_STRESS_HELPER`; beside the test bundle, where
    /// `swift test` puts executables (`.build/<triple>/debug/`); then in each ancestor of that directory,
    /// one level each, for `xcodebuild`'s `DerivedData/.../Build/Products/<Config>/` and layouts that nest
    /// the bundle deeper. Returns the first executable file found, and every path tried.
    enum HelperLocator {
        static func locate(testBundle: Bundle) -> (url: URL?, tried: [String]) {
            var tried: [String] = []
            let fileManager = FileManager.default
            func check(_ url: URL) -> URL? {
                tried.append(url.path)
                var isDirectory: ObjCBool = false
                guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue,
                    fileManager.isExecutableFile(atPath: url.path)
                else { return nil }
                return url
            }

            if let path = S1Settings.environment["EMBRACE_STRESS_HELPER"], !path.isEmpty,
                let found = check(URL(fileURLWithPath: path))
            {
                return (found, tried)
            }
            var directory = testBundle.bundleURL.deletingLastPathComponent()
            if let found = check(directory.appendingPathComponent(S1Settings.helperName)) {
                return (found, tried)
            }
            while directory.path != "/" && !directory.path.isEmpty {
                directory = directory.deletingLastPathComponent()
                if let found = check(directory.appendingPathComponent(S1Settings.helperName)) {
                    return (found, tried)
                }
            }
            return (nil, tried)
        }
    }

#endif
