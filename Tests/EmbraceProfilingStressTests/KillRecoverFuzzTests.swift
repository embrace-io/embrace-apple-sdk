//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if os(macOS)

    import Darwin
    import EmbraceProfiling
    import Foundation
    import XCTest

    /// S1: a helper process samples file-backed, the test `SIGKILL`s it at a random moment, recovers its
    /// files in this process and checks invariants I1 to I9 (`specs/.../stress/s1-kill-recover-fuzz.md`).
    ///
    /// Every test skips unless stress tests are enabled: `EMBRACE_RUN_STRESS=1` in the environment, or a
    /// build with `-DEMBRACE_RUN_STRESS`. See ``S1Settings`` for both and for the other knobs.
    ///
    /// - `uniform` shards (0 to 3) run `steady` helpers killed 0 to 2.5 s after the spawn.
    /// - `anchored` shards (4 to 7) run `churn` helpers killed 0 to 1,500 us after the k-th (1 to 3)
    ///   occurrence of a drawn stage marker.
    /// - `hooked` shards (8 and 9) run helpers that kill themselves from a test-only kill point (DECISIONS
    ///   TS-8) on its n-th hit: a ring write's (`steady`, n up to twice what the ring holds) or the
    ///   finalize's (`churn`, n up to 4). The test sends no kill unless the hook never fires, which fails
    ///   the iteration.
    ///
    /// Shard N draws from SplitMix64 seeded with seed + N. Kill timing is a race, so a seed does not repeat
    /// a kill instant: a failing iteration's files are the reproduction. They are saved, with the helper's
    /// log and events, under `EMBRACE_STRESS_ARTIFACTS`, and `EMBRACE_STRESS_RECOVER_ONLY=<that directory>`
    /// checks them again without the helper.
    ///
    /// XCTest runs a class's tests in name order, so the coverage test (`test_s1_zz_...`) runs after every
    /// shard and checks the buckets and the marker share pooled over the run.
    final class KillRecoverFuzzTests: XCTestCase {

        /// What the shards of this process saw, for the coverage test.
        private static var runStats = S1Stats()
        private static var completedShards: Set<Int> = []
        /// The iterations the completed shards set out to run, before the time cap.
        private static var plannedIterations = 0
        /// A full run must complete at least this share of its planned iterations, so a slow runner cannot
        /// quietly do far fewer under the shards' time cap.
        private static let minimumCompletedShare = 0.8
        private static let shardCount = 10

        // MARK: - Tests

        /// Locates the helper and launches it once (`steady`, killed after 100 ms). With stress tests
        /// enabled, a helper that cannot be found fails the test and prints every path tried.
        func test_s1_00_locateAndLaunchHelper() throws {
            try skipUnlessStressEnabled()
            let helper = try requireHelper()
            print("S1 helper=\(helper.path)")

            let directory = S1Settings.workDirectory.appendingPathComponent("locate-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let logURL = directory.appendingPathComponent("helper.log")
            let process = try HelperProcess.spawn(
                executable: helper, arguments: helperArguments(mode: "steady", directory: directory.appendingPathComponent("sessions"), seed: 1), logURL: logURL)
            process.pump(until: process.spawnedAt + 100_000_000)
            let reap = process.killAndReap()
            for problem in reap.problems {
                XCTFail(problem)
            }
            if let status = reap.status, !status.diedOfSIGKILL {
                XCTFail("the helper ended with \(status), not the SIGKILL the test sent\n\(helperLog(logURL))\n\(Self.crashReports(since: Date(timeIntervalSinceNow: -60)))")
            }
        }

        func test_s1_shard0_uniform() throws { try runShard(0, policy: .uniform) }
        func test_s1_shard1_uniform() throws { try runShard(1, policy: .uniform) }
        func test_s1_shard2_uniform() throws { try runShard(2, policy: .uniform) }
        func test_s1_shard3_uniform() throws { try runShard(3, policy: .uniform) }
        func test_s1_shard4_anchored() throws { try runShard(4, policy: .anchored) }
        func test_s1_shard5_anchored() throws { try runShard(5, policy: .anchored) }
        func test_s1_shard6_anchored() throws { try runShard(6, policy: .anchored) }
        func test_s1_shard7_anchored() throws { try runShard(7, policy: .anchored) }
        func test_s1_shard8_hooked() throws { try runShard(8, policy: .hooked) }
        func test_s1_shard9_hooked() throws { try runShard(9, policy: .hooked) }

        /// Checks, pooled over every shard of this run, that at least 80% of the planned iterations ran, that
        /// each bucket got at least 5 kills and that at least 95% of recovered samples hold a marker
        /// address, and prints the run's findings. Skips when
        /// not every shard ran in this process (a filtered run).
        func test_s1_zz_bucketCoverageAndMarkerShare() throws {
            try skipUnlessStressEnabled()
            let missing = Set(0..<Self.shardCount).subtracting(Self.completedShards).sorted()
            guard missing.isEmpty else {
                throw XCTSkip("shards \(missing) did not run in this process, so the run's buckets cannot be judged")
            }
            let stats = Self.runStats
            let planned = Self.plannedIterations
            print("S1 run seed=\(S1Settings.seedText) iterations=\(stats.iterations) of \(planned) planned, summary:\n\(stats.summary)")

            if !S1Settings.isReducedRun && Double(stats.iterations) < Self.minimumCompletedShare * Double(planned) {
                XCTFail("the shards completed \(stats.iterations) of \(planned) planned iterations, under \(Int(Self.minimumCompletedShare * 100))%: the time cap cut them short")
            }

            XCTAssertGreaterThanOrEqual(
                stats.markerShare, S1Settings.minimumMarkerShare,
                "I8: only \(stats.samplesWithMarker) of \(stats.samples) recovered samples hold a marker address")
            let thin = KillBucket.required.filter { (stats.killsPerBucket[$0] ?? 0) < S1Settings.minimumKillsPerBucket }
            guard !thin.isEmpty else { return }
            let message = "buckets with fewer than \(S1Settings.minimumKillsPerBucket) kills: " + thin.map { "\($0.rawValue)=\(stats.killsPerBucket[$0] ?? 0)" }.joined(separator: ", ")
            if S1Settings.isReducedRun {
                print("S1 \(message) (not failed: this run has fewer iterations than the nightly one)")
            } else {
                XCTFail(message)
            }
        }

        /// Runs I2 to I9 over a saved iteration directory (`EMBRACE_STRESS_RECOVER_ONLY`), without the helper.
        /// The directory is copied first, since the checks delete what they recover.
        func test_s1_recoverOnly() throws {
            guard let path = S1Settings.environment["EMBRACE_STRESS_RECOVER_ONLY"], !path.isEmpty else {
                throw XCTSkip("set EMBRACE_STRESS_RECOVER_ONLY=<saved iteration directory> to check one")
            }
            let report = try recoverOnly(path: path)
            for failure in report.failures {
                XCTFail(failure)
            }
        }

        /// Checks a saved iteration directory (its `sessions/`, `events.log` and `iteration.txt`, or a bare
        /// directory of session files) on a copy.
        private func recoverOnly(path: String) throws -> IterationReport {
            let fileManager = FileManager.default
            let source = URL(fileURLWithPath: path, isDirectory: true)
            let nested = source.appendingPathComponent("sessions", isDirectory: true)
            let sessionsSource = fileManager.fileExists(atPath: nested.path) ? nested : source

            var events: HelperEvents?
            if let text = try? String(contentsOf: source.appendingPathComponent("events.log"), encoding: .utf8) {
                events = HelperEvents(text: text)
            }
            var upperBound = UInt64.max
            if let text = try? String(contentsOf: source.appendingPathComponent("iteration.txt"), encoding: .utf8),
                let line = text.split(separator: "\n").first(where: { $0.hasPrefix("upperBoundNs=") }),
                let value = UInt64(line.dropFirst("upperBoundNs=".count))
            {
                upperBound = value
            }

            let work = S1Settings.workDirectory.appendingPathComponent("recover-only-\(UUID().uuidString)/sessions", isDirectory: true)
            defer { try? fileManager.removeItem(at: work.deletingLastPathComponent()) }
            try copySessionFiles(from: sessionsSource, to: work)
            let report = RecoveryCheck.check(sessionsDirectory: work, events: events, exitStatus: nil, upperBoundNs: upperBound)
            print("S1 recover-only \(path) events=\(events == nil ? "absent" : "present") result=\(report.result)")
            return report
        }

        // MARK: - Shards

        private struct IterationPlan {
            let policy: KillPolicy
            let helperSeed: UInt64
            /// `uniform`: when to kill, after the spawn.
            var killAfterNs: UInt64 = 0
            /// `anchored`: the stage marker, which occurrence of it, and the sleep after it.
            var stage: HelperStage = .preStart
            var occurrence = 1
            var jitterUs: UInt64 = 0
            /// `hooked`: the kill point and the hit the helper dies on.
            var hookPoint: HookPoint = .afterEviction
            var hookHits = 1

            static func draw(policy: KillPolicy, rng: inout SplitMix64) -> IterationPlan {
                var plan = IterationPlan(policy: policy, helperSeed: rng.next())
                switch policy {
                case .uniform:
                    plan.killAfterNs = rng.next(below: S1Settings.uniformKillWindowNs + 1)
                case .anchored:
                    let stages = HelperStage.allCases
                    plan.stage = stages[Int(rng.next(below: UInt64(stages.count)))]
                    plan.occurrence = 1 + Int(rng.next(below: 3))
                    plan.jitterUs = rng.next(below: S1Settings.anchoredMaxJitterUs + 1)
                case .hooked:
                    let points = HookPoint.allCases
                    plan.hookPoint = points[Int(rng.next(below: UInt64(points.count)))]
                    let maxHits = plan.hookPoint.isWritePoint ? S1Settings.hookedMaxWriteHits : S1Settings.hookedMaxFinalizeHits
                    plan.hookHits = 1 + Int(rng.next(below: maxHits))
                }
                return plan
            }

            var mode: String {
                switch policy {
                case .uniform: return "steady"
                case .anchored: return "churn"
                case .hooked: return hookPoint.isWritePoint ? "steady" : "churn"
                }
            }

            var killArguments: [String] {
                policy == .hooked ? ["--kill-at", hookPoint.rawValue, "--kill-after", "\(hookHits)"] : []
            }

            var description: String {
                switch policy {
                case .uniform:
                    return "mode=\(mode) policy=uniform killMs=\(String(format: "%.1f", Double(killAfterNs) / 1e6))"
                case .anchored:
                    return "mode=\(mode) policy=anchored stage=\(stage.rawValue) k=\(occurrence) jitterUs=\(jitterUs)"
                case .hooked:
                    return "mode=\(mode) policy=hooked point=\(hookPoint.rawValue) n=\(hookHits)"
                }
            }
        }

        private func runShard(_ shard: Int, policy: KillPolicy) throws {
            try skipUnlessStressEnabled()
            let helper = try requireHelper()
            print("S1 seed=\(S1Settings.seedText) shard=\(shard)")

            let iterations = S1Settings.iterations(for: policy)
            var rng = SplitMix64(seed: S1Settings.seed &+ UInt64(shard))
            var stats = S1Stats()
            let started = monotonicNow()
            let maxFailingIterations = 5

            for iteration in 0..<iterations {
                if let cap = S1Settings.shardTimeCapNs, monotonicNow() - started > cap {
                    print("S1 shard=\(shard) stopping after \(iteration) of \(iterations) iterations at the time cap")
                    break
                }
                let plan = IterationPlan.draw(policy: policy, rng: &rng)
                let report = try runIteration(shard: shard, iteration: iteration, plan: plan, helper: helper)
                stats.merge(report.stats)
                if stats.failedIterations >= maxFailingIterations {
                    print("S1 shard=\(shard) stopping after \(maxFailingIterations) failing iterations")
                    break
                }
            }

            let seconds = Double(monotonicNow() - started) / 1e9
            print("S1 shard=\(shard) policy=\(policy.rawValue) seconds=\(String(format: "%.1f", seconds)) summary:\n\(stats.summary)")
            Self.runStats.merge(stats)
            Self.plannedIterations += iterations
            Self.completedShards.insert(shard)
        }

        private func runIteration(shard: Int, iteration: Int, plan: IterationPlan, helper: URL) throws -> IterationReport {
            let fileManager = FileManager.default
            let name = "shard\(shard)-iter\(iteration)"
            let directory = S1Settings.workDirectory.appendingPathComponent(name, isDirectory: true)
            try? fileManager.removeItem(at: directory)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? fileManager.removeItem(at: directory) }
            let sessions = directory.appendingPathComponent("sessions", isDirectory: true)
            let logURL = directory.appendingPathComponent("helper.log")

            let spawnedWall = Date()
            let process = try HelperProcess.spawn(
                executable: helper, arguments: helperArguments(mode: plan.mode, directory: sessions, seed: plan.helperSeed) + plan.killArguments,
                logURL: logURL)

            var runFailures: [String] = []
            switch plan.policy {
            case .uniform:
                process.pump(until: process.spawnedAt + plan.killAfterNs)
            case .anchored:
                let seen = process.pump(until: process.spawnedAt + S1Settings.markerTimeoutNs) { events in
                    events.count(of: plan.stage) >= plan.occurrence
                }
                if seen {
                    // timed-wait: the drawn kill instant, 0 to 1,500 us after the marker, is what the test varies.
                    usleep(useconds_t(plan.jitterUs))
                } else {
                    runFailures.append("the helper did not write \(plan.stage.rawValue) \(plan.occurrence) times within 10 s")
                }
            case .hooked:
                // The helper must die by itself, from its hook. Neither mode ends on its own, so a helper
                // still alive at the deadline means the hook never fired, and the test's kill below fails
                // the iteration rather than standing in for the hook.
                let timeout = S1Settings.hookTimeoutNs(hits: plan.hookHits)
                if !process.waitForExit(until: process.spawnedAt + timeout) {
                    runFailures.append("hooked: the hook \(plan.hookPoint.rawValue) n=\(plan.hookHits) never fired within \(timeout / 1_000_000_000) s, so the test killed the helper")
                }
            }
            let reap = process.killAndReap()
            runFailures += reap.problems
            let events = process.events

            // Keep the files as the kill left them, before the checks delete them. A byte copy reads through
            // the page cache, which holds whatever the dead process had not written back.
            let evidence = directory.appendingPathComponent("evidence", isDirectory: true)
            try copySessionFiles(from: sessions, to: evidence.appendingPathComponent("sessions", isDirectory: true))

            let report = RecoveryCheck.check(
                sessionsDirectory: sessions, events: events, exitStatus: reap.status, upperBoundNs: reap.reapedAt, priorFailures: runFailures,
                hook: plan.policy == .hooked ? (plan.hookPoint, plan.hookHits) : nil)

            let line = "iter=\(iteration) \(plan.description) pid=\(process.pid) result=\(report.result)"
            print(line)
            fflush(stdout)  // so a CI log shows progress as it happens
            guard !report.failures.isEmpty else { return report }

            let saved = saveArtifacts(
                name: name, directory: directory, evidence: evidence, events: events,
                iterationText: [
                    "line=\(line)", "seed=\(S1Settings.seedText)", "shard=\(shard)", "iteration=\(iteration)",
                    "helperSeed=\(plan.helperSeed)", "upperBoundNs=\(reap.reapedAt)", "exitStatus=\(reap.status.map { "\($0)" } ?? "unknown")"
                ])
            var details = report.failures.joined(separator: "\n")
            if reap.status?.diedOfSIGKILL != true {
                details += "\n\(helperLog(logURL))\n\(Self.crashReports(since: spawnedWall))"
            }
            XCTFail("S1 seed=\(S1Settings.seedText) shard=\(shard) \(line)\nsaved to \(saved?.path ?? "(could not save)")\n\(details)")
            return report
        }

        // MARK: - Helpers

        private func skipUnlessStressEnabled() throws {
            try XCTSkipUnless(S1Settings.isEnabled, "stress tests run only with EMBRACE_RUN_STRESS=1 or a build with -DEMBRACE_RUN_STRESS")
        }

        private struct HelperNotFound: Error {}

        /// The helper's path. Not finding it fails the test, printing every path tried; it never skips.
        private func requireHelper() throws -> URL {
            let (url, tried) = HelperLocator.locate(testBundle: Bundle(for: Self.self))
            guard let url else {
                XCTFail("\(S1Settings.helperName) not found; tried:\n" + tried.joined(separator: "\n"))
                throw HelperNotFound()
            }
            return url
        }

        private func helperArguments(mode: String, directory: URL, seed: UInt64) -> [String] {
            [
                "--dir", directory.path, "--mode", mode, "--interval-ms", "\(S1Settings.intervalMs)",
                "--buffer-bytes", "\(S1Settings.bufferBytes)", "--depth", "\(S1Settings.depth)", "--seed", "\(seed)"
            ]
        }

        private func copySessionFiles(from source: URL, to destination: URL) throws {
            let fileManager = FileManager.default
            try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
            for name in (try? fileManager.contentsOfDirectory(atPath: source.path)) ?? [] {
                let data = try Data(contentsOf: source.appendingPathComponent(name))
                try data.write(to: destination.appendingPathComponent(name))
            }
        }

        /// Copies a failing iteration's files as the kill left them, the helper's log, its events and the
        /// iteration line to the artifacts directory, where `EMBRACE_STRESS_RECOVER_ONLY` can read them.
        private func saveArtifacts(name: String, directory: URL, evidence: URL, events: HelperEvents, iterationText: [String]) -> URL? {
            let fileManager = FileManager.default
            let destination = S1Settings.artifactsDirectory.appendingPathComponent(name, isDirectory: true)
            do {
                try? fileManager.removeItem(at: destination)
                try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
                try fileManager.copyItem(at: evidence.appendingPathComponent("sessions"), to: destination.appendingPathComponent("sessions"))
                let log = directory.appendingPathComponent("helper.log")
                if fileManager.fileExists(atPath: log.path) {
                    try fileManager.copyItem(at: log, to: destination.appendingPathComponent("helper.log"))
                }
                try (events.lines.joined(separator: "\n") + "\n").write(to: destination.appendingPathComponent("events.log"), atomically: true, encoding: .utf8)
                try (iterationText.joined(separator: "\n") + "\n").write(to: destination.appendingPathComponent("iteration.txt"), atomically: true, encoding: .utf8)
                return destination
            } catch {
                print("S1 could not save artifacts to \(destination.path): \(error)")
                return nil
            }
        }

        private func helperLog(_ url: URL) -> String {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? "(no helper log)"
            return "helper.log:\n" + String(text.suffix(8_000))
        }

        /// The helper's crash reports written since `date` (`print-crash-diagnostics.sh` covers only the
        /// test process). A report can take a few seconds to appear, so this polls briefly.
        private static func crashReports(since date: Date) -> String {
            let fileManager = FileManager.default
            let directory = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
            let deadline = Date(timeIntervalSinceNow: 10)
            var reports: [URL] = []
            repeat {
                let urls = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                reports = urls.filter { url in
                    guard url.lastPathComponent.hasPrefix(S1Settings.helperName), url.pathExtension == "ips" else { return false }
                    let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    return modified >= date.addingTimeInterval(-1)
                }
                if !reports.isEmpty { break }
                // timed-wait: polls, with a deadline, for a crash report ReportCrash writes asynchronously.
                usleep(250_000)
            } while Date() < deadline
            guard !reports.isEmpty else { return "no \(S1Settings.helperName) crash report in \(directory.path)" }
            return reports.prefix(2).map { url in
                let text = (try? String(contentsOf: url, encoding: .utf8)) ?? "(unreadable)"
                return "\(url.path):\n\(text.prefix(20_000))"
            }.joined(separator: "\n")
        }
    }

#endif
