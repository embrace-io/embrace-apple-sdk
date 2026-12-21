//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    @testable import EmbraceProfiling
    import EmbraceProfilingTestSupportSwift
    import Foundation

    /// One sequence, ready to run: its ops, which thread runs each, and how to replay it.
    struct SequencePlan {
        var caseName: String
        var mode: FuzzMode
        var threads: Int
        var seqSeed: UInt64
        /// Serial and token: the global order, each op with the thread that runs it.
        var ordered: [(thread: Int, op: FuzzOp)] = []
        /// Free: each thread's ops.
        var perThread: [[FuzzOp]] = []
        var replay: String = ""
        /// Whether start-entry hooks can run, which lets a start stop or reap (for the observer).
        var hooks = false

        var opCount: Int { mode == .free ? perThread.reduce(0) { $0 + $1.count } : ordered.count }

        /// Thread `t` draws from `SplitMix64(seqSeed ^ t)`; token mode's order from its own stream.
        static func make(profile: FuzzProfile, mode: FuzzMode, threads: Int, seqSeed: UInt64, opCount: Int, faultTail: Bool) -> SequencePlan {
            var plan = SequencePlan(caseName: profile.name, mode: mode, threads: threads, seqSeed: seqSeed)
            plan.hooks = profile.hooks
            plan.replay = "\(profile.name)/\(mode.rawValue)/\(threads)/\(S2Settings.hex(seqSeed))/\(opCount)/\(faultTail ? 1 : 0)"
            let perThreadCount = max(1, opCount / threads)
            var lists: [[FuzzOp]] = (0..<threads).map { t in
                var rng = SplitMix64(seed: seqSeed ^ UInt64(t))
                return profile.draw(count: mode == .serial ? opCount : perThreadCount, rng: &rng)
            }
            var tailRng = SplitMix64(seed: seqSeed ^ 0x7a11_7a11_7a11_7a11)
            let tail = faultTail ? profile.drawFaultTail(rng: &tailRng) : []
            switch mode {
            case .serial:
                plan.ordered = (lists[0] + tail).map { (0, $0) }
            case .token:
                var orderRng = SplitMix64(seed: seqSeed ^ 0x70ce_70ce_70ce_70ce)
                var positions = Array(repeating: 0, count: threads)
                while positions.indices.contains(where: { positions[$0] < lists[$0].count }) {
                    let candidates = positions.indices.filter { positions[$0] < lists[$0].count }
                    let t = candidates[Int(orderRng.next(below: UInt64(candidates.count)))]
                    plan.ordered.append((t, lists[t][positions[t]]))
                    positions[t] += 1
                }
                for op in tail { plan.ordered.append((Int(orderRng.next(below: UInt64(threads))), op)) }
            case .free:
                if !tail.isEmpty { lists[0] += tail }
                plan.perThread = lists
            }
            return plan
        }

        /// A plan from a replay string (`case/mode/threads/seed/ops/faultTail`), as each sequence prints it.
        static func fromReplay(_ text: String) -> SequencePlan? {
            let parts = text.split(separator: "/").map(String.init)
            guard parts.count == 6, let profile = FuzzProfile.named(parts[0]), let mode = FuzzMode(rawValue: parts[1]),
                let threads = Int(parts[2]), let seed = S2Settings.parseSeed(parts[3]), let ops = Int(parts[4])
            else { return nil }
            return make(profile: profile, mode: mode, threads: threads, seqSeed: seed, opCount: ops, faultTail: parts[5] == "1")
        }

        /// A fixed list run in serial mode: a shrink probe or a regression.
        static func serial(_ ops: [FuzzOp], caseName: String) -> SequencePlan {
            let hooks = ops.contains {
                if case .armStartHook = $0 { return true }
                return false
            }
            return SequencePlan(
                caseName: caseName, mode: .serial, threads: 1, seqSeed: 0, ordered: ops.map { (0, $0) }, replay: "(fixed list)",
                hooks: hooks)
        }
    }

    extension FuzzProfile {
        static func named(_ name: String) -> FuzzProfile? {
            let base = name.hasSuffix(FuzzProfile.freeSafeSuffix) ? String(name.dropLast(FuzzProfile.freeSafeSuffix.count)) : name
            guard let profile = [FuzzProfile.serialNoHooks, .serialHooks, .tokenHooks, .free, .fileHeavy].first(where: { $0.name == base }) else {
                return nil
            }
            return base == name ? profile : profile.freeSafe
        }
    }

    struct SequenceResult {
        var violations: [Violation]
        var entries: [LogEntry]
        var hung: Bool
        var durationNs: UInt64
        var observerChanges: Int
    }

    /// Collects a sequence's log and checks it as it grows (serial, token) or at the end (free).
    private final class Collector {
        private let lock = NSLock()
        private var model: EngineModel?
        private var entries: [LogEntry] = []
        private var violations: [Violation] = []
        private var stoppedFlag = false

        init(mode: FuzzMode, mutation: ModelMutation?) {
            model = mode == .free ? nil : EngineModel(mutation: mutation)
        }

        /// Whether the sequence met its first violation, after which it runs no more ops.
        var stopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stoppedFlag
        }

        func record(_ entry: LogEntry) {
            lock.lock()
            defer { lock.unlock() }
            entries.append(entry)
            if model != nil, let found = model?.apply(entry), !found.isEmpty {
                violations += found
                stoppedFlag = true
            }
        }

        func add(_ found: [Violation]) {
            lock.lock()
            violations += found
            lock.unlock()
        }

        var snapshot: (entries: [LogEntry], violations: [Violation]) {
            lock.lock()
            defer { lock.unlock() }
            return (entries, violations)
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return entries.count
        }
    }

    /// Free mode's per-thread logs, readable at any moment, so a hang can still report what ran.
    private final class FreeLog {
        private let lock = NSLock()
        private var entries: [LogEntry] = []

        func append(_ entry: LogEntry) {
            lock.lock()
            entries.append(entry)
            lock.unlock()
        }

        var snapshot: [LogEntry] {
            lock.lock()
            defer { lock.unlock() }
            return entries.sorted { $0.t0 < $1.t0 }
        }
    }

    /// Set once a sequence is abandoned: every op loop checks it before its next op.
    private final class CancelFlag {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }

    /// Runs sequences against the engine. Every entry point runs on the main thread, which is the thread the
    /// sampler suspends: it pumps its run loop in 1 ms slices while op threads make the calls, so each tick
    /// catches it doing something.
    enum FuzzRunner {
        static func run(_ plan: SequencePlan, mutation: ModelMutation? = nil) -> SequenceResult {
            precondition(Thread.isMainThread, "the sampler samples the main thread, which must pump its run loop")
            let engine = ProfilingEngine.shared
            let startNs = FuzzExecutor.now()
            RaceHooks.clearAll()
            engine.resetForTesting()
            RaceHooks.installWorkerTracker()

            let directory = S2Settings.workDirectory.appendingPathComponent("\(plan.caseName)-\(S2Settings.hex(plan.seqSeed))-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                // Every file start would fail and every listing come back empty, which the model cannot
                // tell from a working engine; fail instead.
                return SequenceResult(
                    violations: [Violation(kind: "environment", detail: "could not create \(directory.path): \(error)")], entries: [], hung: false,
                    durationNs: FuzzExecutor.now() - startNs, observerChanges: 0)
            }
            defer { try? FileManager.default.removeItem(at: directory) }

            let tracker = InFlightTracker()
            let executor = FuzzExecutor(directory: directory, idTag: UInt32(truncatingIfNeeded: plan.seqSeed), tracker: tracker)
            let collector = Collector(mode: plan.mode, mutation: mutation)
            let freeLog = FreeLog()
            let cancel = CancelFlag()
            let observer = StateObserver(tracker: tracker, hooks: plan.hooks)
            observer.start()

            let group = DispatchGroup()
            var unblock: () -> Void = {}
            switch plan.mode {
            case .serial:
                spawn(group, name: "S2 op thread 0") {
                    for (index, item) in plan.ordered.enumerated() {
                        if collector.stopped || cancel.isSet { break }
                        collector.record(executor.execute(item.op, thread: item.thread, index: index))
                    }
                }
            case .token:
                unblock = runToken(plan, executor: executor, collector: collector, cancel: cancel, group: group)
            case .free:
                for t in 0..<plan.threads {
                    spawn(group, name: "S2 op thread \(t)") {
                        for (index, op) in plan.perThread[t].enumerated() {
                            if cancel.isSet { break }
                            freeLog.append(executor.execute(op, thread: t, index: index))
                        }
                    }
                }
            }

            guard pump(until: group, deadlineNs: startNs + S2Settings.sequenceDeadlineNs) else {
                // Name the stuck ops before anything moves, then stop the op threads and drop every hold so
                // they can return rather than keep calling the engine into the next test.
                let stuck = tracker.current
                cancel.set()
                unblock()
                executor.releaseAll()
                let drained = pump(until: group, deadlineNs: FuzzExecutor.now() + S2Settings.hangDrainNs)
                let (logged, violations) = collector.snapshot
                let entries = plan.mode == .free ? freeLog.snapshot : logged
                let last: [String] = entries.sorted { $0.t1 < $1.t1 }.suffix(10).map { "  " + $0.line }
                let inFlight: [String] = stuck.isEmpty ? ["  (nothing)"] : stuck.map { "  " + $0.line }
                let ending = drained ? "the op threads returned after the cancel" : "the op threads were still stuck 2 s after the cancel and holds were released"
                var lines: [String] = ["the sequence did not finish in \(S2Settings.sequenceDeadlineNs / 1_000_000_000) s", "in flight:"]
                lines += inFlight
                lines.append("last ops to return:")
                lines += last
                lines.append(ending)
                let detail = lines.joined(separator: "\n")
                _ = observer.stop()
                return SequenceResult(
                    violations: violations + [Violation(kind: "hang", detail: detail)], entries: entries, hung: true,
                    durationNs: FuzzExecutor.now() - startNs, observerChanges: 0)
            }
            if plan.mode == .free {
                for entry in freeLog.snapshot { collector.record(entry) }
            }

            // Quiescence: release every hold, stop, and check that the engine comes back to rest with no
            // leaked gate and that every session reads back cleanly.
            let quiet = DispatchGroup()
            spawn(quiet, name: "S2 quiescence") {
                collector.add(quiesce(executor: executor, collector: collector))
            }
            if !pump(until: quiet, deadlineNs: FuzzExecutor.now() + S2Settings.quiescenceDeadlineNs) {
                let stuck = tracker.current.map { "  " + $0.line }.joined(separator: "\n")
                executor.releaseAll()
                collector.add([Violation(kind: "hang", detail: "quiescence did not finish in \(S2Settings.quiescenceDeadlineNs / 1_000_000_000) s; in flight:\n\(stuck)")])
                _ = observer.stop()
                let (entries, violations) = collector.snapshot
                return SequenceResult(
                    violations: violations, entries: entries, hung: true, durationNs: FuzzExecutor.now() - startNs, observerChanges: 0)
            }
            if plan.mode == .free {
                // The run and the quiescence together: the quiescence ops overlap nothing, so each meets the
                // free rule's table at rest.
                collector.add(FreeModeChecker.check(collector.snapshot.entries))
            }

            let observed = observer.stop()
            collector.add(observed.violations)
            // Every worker this sequence started has exited: joined, or (after an injected fault, which
            // leaks it on purpose) gone on its own. A live one could write into the next sequence's buffer.
            switch RaceHooks.waitForWorkersToExit(timeoutNs: S2Settings.workerExitTimeoutNs) {
            case let alive? where !alive.isEmpty:
                collector.add([
                    Violation(
                        kind: "worker still alive",
                        detail: "worker threads \(alive) still run \(S2Settings.workerExitTimeoutNs / 1_000_000_000) s after quiescence\(executor.faultInjected ? " (a fault leaked them)" : "")")
                ])
            case nil:
                collector.add([Violation(kind: "environment", detail: "task_threads failed, so the workers' exit could not be checked")])
            default:
                break
            }
            let (entries, violations) = collector.snapshot
            return SequenceResult(
                violations: violations, entries: entries, hung: false,
                durationNs: FuzzExecutor.now() - startNs, observerChanges: observed.changes)
        }

        private final class TokenState {
            let lock = NSLock()
            var position = 0
            var finished = false
        }

        /// Token mode: thread t waits for its semaphore, runs the op at the shared position, and hands the
        /// token to the thread that runs the next one. Returns a closure that wakes every thread to exit.
        private static func runToken(
            _ plan: SequencePlan, executor: FuzzExecutor, collector: Collector, cancel: CancelFlag, group: DispatchGroup
        ) -> () -> Void {
            let semaphores = (0..<plan.threads).map { _ in DispatchSemaphore(value: 0) }
            let state = TokenState()
            func finish() {
                state.lock.lock()
                state.finished = true
                state.lock.unlock()
                semaphores.forEach { $0.signal() }
            }
            for t in 0..<plan.threads {
                spawn(group, name: "S2 op thread \(t)") {
                    while true {
                        semaphores[t].wait()
                        state.lock.lock()
                        let finished = state.finished
                        let index = state.position
                        state.lock.unlock()
                        if finished { return }
                        let item = plan.ordered[index]
                        collector.record(executor.execute(item.op, thread: t, index: index))
                        state.lock.lock()
                        state.position += 1
                        let next = state.position
                        state.lock.unlock()
                        if next < plan.ordered.count && !collector.stopped && !cancel.isSet {
                            semaphores[plan.ordered[next].thread].signal()
                        } else {
                            finish()
                            return
                        }
                    }
                }
            }
            if plan.ordered.isEmpty {
                finish()
            } else {
                semaphores[plan.ordered[0].thread].signal()
            }
            return finish
        }

        private static func spawn(_ group: DispatchGroup, name: String, _ body: @escaping () -> Void) {
            group.enter()
            let thread = Thread {
                body()
                group.leave()
            }
            thread.name = name
            thread.start()
        }

        /// Pumps the main run loop in 1 ms slices until `group` is done. Returns false at the deadline.
        static func pump(until group: DispatchGroup, deadlineNs: UInt64) -> Bool {
            let port = Port()
            RunLoop.current.add(port, forMode: .default)
            defer { RunLoop.current.remove(port, forMode: .default) }
            while group.wait(timeout: .now()) == .timedOut {
                if FuzzExecutor.now() >= deadlineNs { return false }
                _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.001))
            }
            return true
        }

        /// After the last op: release every hold, stop, wait until inactive, and check that the state is idle
        /// (or faulted), that no gated call is `.busy` (so no op leaked the gate), that the samples read back
        /// whole, and that every listed file recovers. The model (serial, token) or the free rule checks the
        /// same entries too.
        private static func quiesce(executor: FuzzExecutor, collector: Collector) -> [Violation] {
            var violations: [Violation] = []
            let ops: [FuzzOp] = [.releaseAll, .stop, .waitUntilInactive(.fiveSeconds), .state, .retrieve(.all), .flush, .list, .recoverAll]
            let base = collector.count
            let faulted = executor.faultInjected
            for (offset, op) in ops.enumerated() {
                let entry = executor.execute(op, thread: 0, index: base + offset)
                collector.record(entry)
                func fail(_ kind: String) {
                    violations.append(Violation(index: entry.index, op: op, kind: "quiescence \(kind)", detail: entry.line))
                }
                if entry.observed.isBusy {
                    fail("leaked gate")
                    continue
                }
                switch (op, entry.observed) {
                case (.waitUntilInactive, .bool(false)): fail("still active after 5 s")
                case (.state, .state(let state)):
                    let expected: StateObs = faulted ? .faulted : .idle
                    if state != expected { fail("state is not \(expected)") }
                case (.retrieve, .retrieved(_, let isComplete)):
                    if faulted { fail("retrieve read a faulted session") }
                    if !isComplete { fail("retrieve incomplete with no worker") }
                case (.retrieve, .retrieveFaulted):
                    if !faulted { fail("retrieve faulted with no fault") }
                case (.retrieve, .notStarted):
                    break  // the model or the free rule checks that no start set up a backing
                case (.retrieve, _): fail("retrieve \(entry.observed.caseName)")
                case (.list, .listed): break
                case (.list, _): fail("list \(entry.observed.caseName)")
                case (.recoverAll, .recoveredAll(let map)):
                    for (name, result) in map.sorted(by: { $0.key < $1.key }) {
                        switch result {
                        case .recovered(_, isComplete: true), .recoverFinalized: break
                        default: fail("recover \(name.prefix(8))… \(result)")
                        }
                    }
                default:
                    break
                }
            }
            if executor.engine.acquireBackingGate(timeoutNs: 1_000_000) {
                executor.engine.releaseBackingGate()
            } else {
                violations.append(Violation(kind: "quiescence leaked gate", detail: "the gate is still held after the last op"))
            }
            return violations
        }

        // MARK: - Shrinking

        struct ShrinkResult {
            var ops: [FuzzOp]
            var probes: Int
            /// How many of the final serial runs of `ops` reproduced the failure.
            var reproductions: Int
            /// How many final runs fit in the budget (up to 3).
            var finalRuns: Int
        }

        /// Delta debugging over the op list. Each probe resets the engine and replays the candidate on one
        /// thread in serial mode; a removal is kept if the same failure class (same op, same illegal result)
        /// comes back. Returns nil if the full list does not reproduce in 5 serial runs.
        /// Each phase runs at least one probe, then stops at `budgetNs`: up to 5 attempts at the full list, the
        /// removals, and up to 3 final runs.
        static func shrink(
            _ ops: [FuzzOp], failureClass: String, mutation: ModelMutation?, caseName: String,
            budgetNs: UInt64 = 60_000_000_000, maxProbes: Int = 400
        ) -> ShrinkResult? {
            let deadline = FuzzExecutor.now() + budgetNs
            var probes = 0
            var lastProbe: SequenceResult?
            func reproduces(_ candidate: [FuzzOp]) -> Bool {
                probes += 1
                let result = run(.serial(candidate, caseName: caseName + "-shrink"), mutation: mutation)
                lastProbe = result
                return result.violations.contains { $0.failureClass == failureClass }
            }
            // The worker's timing differs between runs, so a failure that needs it can take a few tries.
            guard (0..<5).contains(where: { attempt in (attempt == 0 || FuzzExecutor.now() < deadline) && reproduces(ops) }) else {
                if let lastProbe {
                    print(
                        "S2 shrink: the serial replay of \(ops.count) ops did not reproduce [\(failureClass)]; its last attempt found "
                            + (lastProbe.violations.isEmpty ? "nothing" : lastProbe.violations.map(\.description).joined(separator: "; "))
                            + "\n" + lastProbe.entries.suffix(12).map { "  " + $0.line }.joined(separator: "\n"))
                }
                return nil
            }

            var current = ops
            var granularity = 2
            while current.count >= 2 && probes < maxProbes && FuzzExecutor.now() < deadline {
                let chunk = Int((Double(current.count) / Double(granularity)).rounded(.up))
                var removedOne = false
                var start = 0
                while start < current.count {
                    let end = min(start + chunk, current.count)
                    let candidate = Array(current[..<start] + current[end...])
                    if !candidate.isEmpty && reproduces(candidate) {
                        current = candidate
                        granularity = max(granularity - 1, 2)
                        removedOne = true
                        break
                    }
                    start = end
                    if probes >= maxProbes || FuzzExecutor.now() >= deadline { break }
                }
                if !removedOne {
                    if granularity >= current.count { break }
                    granularity = min(granularity * 2, current.count)
                }
            }
            var finalRuns = 0
            var reproductions = 0
            while finalRuns < 3 && (finalRuns == 0 || FuzzExecutor.now() < deadline) {
                finalRuns += 1
                if reproduces(current) { reproductions += 1 }
            }
            return ShrinkResult(ops: current, probes: probes, reproductions: reproductions, finalRuns: finalRuns)
        }
    }

#endif
