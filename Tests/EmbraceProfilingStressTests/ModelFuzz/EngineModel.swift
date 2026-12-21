//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    @testable import EmbraceProfiling
    import Foundation

    /// The engine's backing as the model knows it: what `activeSession` describes, and the bound on the
    /// frame count of any sample in it.
    struct ModelBacking: Hashable {
        var config: FuzzConfig
        var paused: Bool
        var fileName: String?
        /// The largest `maxFramesPerSample` of any session that wrote to this buffer since it was set up or
        /// reset. Normally the session's own; a start that wins a fresh session on a kept backing and stops
        /// it at once can add a sample under its own configuration.
        var maxFramesBound: UInt32

        var session: SessionDesc { SessionDesc(config: config, fileName: fileName, paused: paused) }
        var capacity: UInt32 { config.configuration.bufferCapacityBytes }
    }

    /// A session file the sequence created, still on disk.
    struct ModelFile: Hashable {
        var finalized: Bool
        var maxFrames: UInt32
    }

    /// A deliberately broken rule, to check that the fuzz catches and shrinks a disagreement.
    enum ModelMutation: String {
        /// Claims `isActive` is false while RUNNING.
        case isActiveWhileRunningIsFalse
    }

    /// A model of `ProfilingEngine` for single-op-at-a-time modes (serial, token).
    ///
    /// The C state is a set, not one value, because the worker moves STARTING -> RUNNING and STOPPING ->
    /// ZOMBIE by itself. Each op is checked from the C state read just before it: every state the worker can
    /// reach from there (the closure) is a state the op may have met, and the engine's own steps (the fault
    /// check, the gate, `is_active()`'s reap, the start hook, `emb_sampler_start`'s reap and CAS) are walked
    /// from each. The op's result is legal if one of those walks produces it; the state read just after must
    /// be one that walk can leave. The rest of the model (pause flag, backing, files, holds) follows the walk
    /// that matched.
    ///
    /// The rules come from the code and `USAGE.md`; where they disagree the code is the oracle.
    struct EngineModel {
        var states = CStates(.stopped)
        /// The C pause flag; nil once a walk could have reset it to an unknown value.
        var pausedFlag: Bool? = false
        /// When the flag last became true, for "nothing evicts while paused".
        var pausedAtNs: UInt64 = 0
        var backing: ModelBacking?
        var files: [String: ModelFile] = [:]
        var readerHeld = false
        /// Whether the executor holds the resetting flag (it releases it on `setResetting(false)`).
        var resettingArmed = false
        /// The ring buffer's real flag: any `emb_ring_buffer_reset` attempt clears it.
        var resettingFlag = false
        var gateHeld = false
        var armedStartHook: StartHookAction?
        var faultInjected = false
        var mutation: ModelMutation?

        init(mutation: ModelMutation? = nil) {
            self.mutation = mutation
        }

        // MARK: - Outcomes

        /// One way an op can end: the result it returns, the C states it can leave, and what it does to the
        /// rest of the model.
        struct Outcome {
            var describe: String
            var accepts: (Observed) -> Bool
            var next: CStates
            var effect: ((inout EngineModel) -> Void)?

            init(_ observed: Observed, next: CStates, effect: ((inout EngineModel) -> Void)? = nil) {
                describe = observed.description
                accepts = { $0 == observed }
                self.next = next
                self.effect = effect
            }

            init(describe: String, next: CStates, effect: ((inout EngineModel) -> Void)? = nil, accepts: @escaping (Observed) -> Bool) {
                self.describe = describe
                self.accepts = accepts
                self.next = next
                self.effect = effect
            }
        }

        // MARK: - Applying an entry

        /// Checks one logged op against the model and advances the model. Returns what it broke.
        mutating func apply(_ entry: LogEntry) -> [Violation] {
            var violations: [Violation] = []
            func violation(_ kind: String, _ detail: String) {
                violations.append(Violation(index: entry.index, op: entry.op, kind: kind, detail: detail))
            }

            guard let before = CState(rawValue: entry.before), let after = CState(rawValue: entry.after) else {
                violation("unknown C state", "read \(entry.before) -> \(entry.after)")
                return violations
            }
            if !states.has(before) {
                violation("state before", "read \(before), the model allowed \(states)")
            }
            if entry.autoReleased {
                readerHeld = false
                resettingArmed = false
                resettingFlag = false
            }

            violations += dataViolations(entry)

            let met = CStates(before).closed
            if case let .recoveredAll(map) = entry.observed {
                for name in map.keys.sorted() {
                    let expected = recoverOutcomes(name: name, met: met)
                    if !expected.contains(where: { $0.accepts(map[name]!) }) {
                        violation("illegal recoverAll \(map[name]!.caseName)", "\(name): \(map[name]!), expected one of \(expected.map(\.describe))")
                    }
                }
                states = CStates(after).closed
                return violations
            }

            let outcomes = self.outcomes(for: entry, met: met)
            let matching = outcomes.filter { $0.accepts(entry.observed) }
            guard !matching.isEmpty else {
                let expected = Array(Set(outcomes.map(\.describe))).sorted()
                violation("illegal \(entry.observed.caseName)", "\(entry.observed) from \(met), expected one of \(expected)")
                armedStartHook = entry.op.kind == "start" ? nil : armedStartHook
                states = CStates(after).closed
                return violations
            }

            let next = matching.reduce(CStates()) { $0.union($1.next) }.closed
            if !next.has(after) {
                violation("state after", "read \(after) after \(entry.observed), the model allowed \(next)")
            }

            var results: [EngineModel] = []
            for outcome in matching {
                var copy = self
                outcome.effect?(&copy)
                results.append(copy)
            }
            var merged = results[0]
            for other in results.dropFirst() {
                if other.pausedFlag != merged.pausedFlag { merged.pausedFlag = nil }
                if let a = merged.backing, let b = other.backing, a != b {
                    merged.backing?.maxFramesBound = max(a.maxFramesBound, b.maxFramesBound)
                }
            }
            self = merged
            if entry.op.kind == "start" { armedStartHook = nil }
            states = CStates(after).closed
            return violations
        }

        /// Rules on returned samples that hold in every state.
        private func dataViolations(_ entry: LogEntry) -> [Violation] {
            var violations: [Violation] = []
            func check(_ summary: SampleSummary, bound: UInt32?, what: String) {
                guard summary.count > 0 else { return }
                if summary.minFrames < 1 {
                    violations.append(Violation(index: entry.index, op: entry.op, kind: "\(what) data", detail: "a sample with no frames"))
                }
                if let bound, summary.maxFrames > Int(bound) {
                    violations.append(Violation(index: entry.index, op: entry.op, kind: "\(what) data", detail: "\(summary.maxFrames) frames, over maxFramesPerSample \(bound)"))
                }
                if !summary.ordered {
                    violations.append(Violation(index: entry.index, op: entry.op, kind: "\(what) data", detail: "timestamps go backwards"))
                }
                if !summary.inRange {
                    violations.append(Violation(index: entry.index, op: entry.op, kind: "\(what) data", detail: "a timestamp outside the requested range"))
                }
            }
            switch entry.observed {
            case let .retrieved(summary, _):
                check(summary, bound: backing?.maxFramesBound, what: "retrieve")
            case let .recovered(summary, _):
                check(summary, bound: entry.fileName.flatMap { fileBound($0) }, what: "recover")
            case let .recoveredAll(map):
                for (name, observed) in map {
                    if case let .recovered(summary, _) = observed { check(summary, bound: fileBound(name), what: "recover") }
                }
            default:
                break
            }
            return violations
        }

        private func fileBound(_ name: String) -> UInt32? {
            if let backing, backing.fileName == name { return backing.maxFramesBound }
            return files[name]?.maxFrames
        }

        // MARK: - Per-op outcomes

        private func outcomes(for entry: LogEntry, met: CStates) -> [Outcome] {
            let same: (CState) -> CStates = { CStates($0).closed }
            switch entry.op {
            case .stop:
                return met.members.map { x in
                    Outcome(.done, next: (x == .running || x == .starting) ? CStates(.stopping).closed : same(x))
                }
            case .isActive:
                return met.members.map { x in
                    switch x {
                    case .starting, .stopping: return Outcome(.bool(true), next: same(x))
                    case .running: return Outcome(.bool(mutation != .isActiveWhileRunningIsFalse), next: same(x))
                    case .zombie: return Outcome(.bool(false), next: CStates(.stopped))
                    case .stopped, .reaping, .faulted: return Outcome(.bool(false), next: CStates(x))
                    }
                }
            case .waitUntilInactive:
                // true once it finds the sampler inactive (reaping a ZOMBIE itself); false while it stays active.
                return met.members.map { x in
                    switch x {
                    case .starting, .running, .stopping: return Outcome(.bool(false), next: same(x))
                    case .zombie: return Outcome(.bool(true), next: CStates(.stopped))
                    case .stopped, .reaping, .faulted: return Outcome(.bool(true), next: CStates(x))
                    }
                }
            case .pause, .resume:
                let pausing = entry.op == .pause
                return met.members.map { x in
                    guard x == .starting || x == .running else { return Outcome(.bool(false), next: same(x)) }
                    return Outcome(.bool(true), next: same(x)) { m in
                        if pausing && m.pausedFlag != true { m.pausedAtNs = entry.t0 }
                        m.pausedFlag = pausing
                    }
                }
            case .state:
                return met.members.flatMap { x -> [Outcome] in
                    switch x {
                    case .stopped: return [Outcome(.state(.idle), next: same(x))]
                    case .starting: return [Outcome(.state(.starting), next: same(x))]
                    case .running:
                        let flags = pausedFlag.map { [$0] } ?? [false, true]
                        return flags.map { Outcome(.state(.running(paused: $0)), next: same(x)) }
                    case .stopping, .zombie, .reaping: return [Outcome(.state(.stopping), next: same(x))]
                    case .faulted: return [Outcome(.state(.faulted), next: same(x))]
                    }
                }
            case .isCapturing:
                return met.members.flatMap { x -> [Outcome] in
                    guard x == .running else { return [Outcome(.bool(false), next: same(x))] }
                    let flags = pausedFlag.map { [$0] } ?? [false, true]
                    return flags.map { Outcome(.bool(!$0), next: same(x)) }
                }
            case let .retrieve(range):
                return met.members.map { x in retrieveOutcome(x: x, range: range, t0: entry.t0) }
            case .flush:
                let result: Observed = gateHeld ? .flushBusy : (backing?.fileName != nil ? .flushed : .flushNotFileBacked)
                return met.members.map { Outcome(result, next: same($0)) }
            case .finalize:
                return met.members.map { x in finalizeOutcome(x: x) }
            case .list:
                let expected: Observed = gateHeld ? .listBusy : .listed(expectedListing())
                return met.members.map { Outcome(expected, next: same($0)) }
            case .recover:
                guard let name = entry.fileName else { return met.members.map { Outcome(.noHandle, next: same($0)) } }
                return recoverOutcomes(name: name, met: met)
            case .delete:
                guard let name = entry.fileName else { return met.members.map { Outcome(.noHandle, next: same($0)) } }
                if gateHeld { return met.members.map { Outcome(.deleteBusy, next: same($0)) } }
                if backing?.fileName == name { return met.members.map { Outcome(.isActiveSession, next: same($0)) } }
                if files[name] != nil {
                    return met.members.map { Outcome(.deleted, next: same($0)) { m in m.files[name] = nil } }
                }
                return met.members.map { Outcome(.alreadyGone, next: same($0)) }
            case .holdNextWorker, .releaseWorker, .pace:
                return [Outcome(.done, next: met)]
            case let .armStartHook(action):
                return [Outcome(.done, next: met) { m in m.armedStartHook = action }]
            case .holdReader:
                guard let backing, backing.fileName == nil, !readerHeld else { return [Outcome(.skipped, next: met)] }
                return [Outcome(.done, next: met) { m in m.readerHeld = true }]
            case .releaseReader:
                return readerHeld ? [Outcome(.done, next: met) { m in m.readerHeld = false }] : [Outcome(.skipped, next: met)]
            case .setResetting(true):
                guard let backing, backing.fileName == nil else { return [Outcome(.skipped, next: met)] }
                return [
                    Outcome(.done, next: met) { m in
                        m.resettingArmed = true
                        m.resettingFlag = true
                    }
                ]
            case .setResetting(false):
                guard resettingArmed else { return [Outcome(.skipped, next: met)] }
                return [
                    Outcome(.done, next: met) { m in
                        m.resettingArmed = false
                        m.resettingFlag = false
                    }
                ]
            case .holdGate:
                return gateHeld ? [Outcome(.skipped, next: met)] : [Outcome(.done, next: met) { m in m.gateHeld = true }]
            case .releaseGate:
                return gateHeld ? [Outcome(.done, next: met) { m in m.gateHeld = false }] : [Outcome(.skipped, next: met)]
            case .injectFault:
                return [Outcome(.done, next: CStates(.faulted)) { m in m.faultInjected = true }]
            case .releaseAll:
                return [
                    Outcome(.done, next: met) { m in
                        m.readerHeld = false
                        m.resettingArmed = false
                        m.resettingFlag = false
                        m.gateHeld = false
                        m.armedStartHook = nil
                    }
                ]
            case .recoverAll:
                return []  // handled in apply
            case let .start(config, _, paused):
                return startOutcomes(config: config, paused: paused, fileName: entry.fileName, met: met, t0: entry.t0)
            }
        }

        private func retrieveOutcome(x: CState, range: RangeArg, t0: UInt64) -> Outcome {
            let next = CStates(x).closed
            if x == .faulted { return Outcome(.retrieveFaulted, next: next) }  // checked before the gate
            if gateHeld { return Outcome(.retrieveBusy, next: next) }
            guard let backing else { return Outcome(.notStarted, next: next) }
            if resettingFlag { return Outcome(.retrieveBusy, next: next) }
            // Only a writing worker evicts. It may finish the tick it is in after a pause or a stop, so a
            // pause counts only once three intervals have passed.
            let intervalNs = UInt64(backing.config.configuration.samplingIntervalMs) * 1_000_000
            let settledPause = pausedFlag == true && t0 > pausedAtNs + 3 * intervalNs
            let mayEvict = (x == .running || x == .stopping || x == .starting) && !settledPause
            let mustBeEmpty = range == .empty || range == .future
            return Outcome(describe: ".retrieved(\(mustBeEmpty ? "empty" : "any"), isComplete: \(mayEvict ? "any" : "true"))", next: next) { observed in
                guard case let .retrieved(summary, isComplete) = observed else { return false }
                return (isComplete || mayEvict) && (!mustBeEmpty || summary.count == 0)
            }
        }

        private func finalizeOutcome(x: CState) -> Outcome {
            let next = CStates(x).closed
            if gateHeld { return Outcome(.finalizeBusy, next: next) }
            guard let name = backing?.fileName else { return Outcome(.finalizeNotFileBacked, next: next) }
            let finalize: (inout EngineModel) -> Void = { m in m.files[name]?.finalized = true }
            switch x {
            case .starting, .running, .stopping: return Outcome(.stillActive, next: next)
            case .zombie: return Outcome(.finalized, next: CStates(.stopped), effect: finalize)  // its is_active() reaps
            case .stopped, .reaping: return Outcome(.finalized, next: next, effect: finalize)
            case .faulted: return Outcome(.finalizeFaulted, next: next)
            }
        }

        func expectedListing() -> [ListedFile] {
            files.filter { $0.key != backing?.fileName }.map { ListedFile(name: $0.key, finalized: $0.value.finalized) }.sorted()
        }

        func recoverOutcomes(name: String, met: CStates) -> [Outcome] {
            guard let file = files[name] else {
                return [Outcome(.unreadable("\(RecoveryFailure.ioError(errno: ENOENT))"), next: met)]
            }
            if file.finalized { return [Outcome(.recoverFinalized, next: met)] }
            // The live session's file (a stale handle can name it) is read while the worker may still write.
            let live = backing?.fileName == name && !met.intersection(CStates.active).isEmpty
            return [
                Outcome(describe: ".recovered(isComplete: \(live ? "any" : "true"))", next: met) { observed in
                    guard case let .recovered(_, isComplete) = observed else { return false }
                    return isComplete || live
                }
            ]
        }

        // MARK: - start

        /// The C-comparable part of a configuration (`sampler_configs_equal`): intervals, frame limits and
        /// `paused`. Not the storage, not the capacity.
        private static func cConfigsEqual(_ a: FuzzConfig, _ b: FuzzConfig) -> Bool {
            let x = a.configuration
            let y = b.configuration
            return x.samplingIntervalMs == y.samplingIntervalMs && x.minSamplingIntervalMs == y.minSamplingIntervalMs
                && x.maxFramesPerSample == y.maxFramesPerSample && x.minFramesPerSample == y.minFramesPerSample
        }

        /// What the start-entry hook does to the states `emb_sampler_start` may meet.
        private func afterStartHook(_ states: CStates) -> CStates {
            guard let armedStartHook else { return states }
            switch armedStartHook {
            case .stop:
                return CStates(states.members.map { $0 == .running || $0 == .starting ? .stopping : $0 }).closed
            case .pollIsActive:
                return states.has(.zombie) ? states.union(CStates(.stopped)).closed : states
            case .sleepMicros, .waitForZombie:
                return states
            }
        }

        private func startOutcomes(config: FuzzConfig, paused: Bool, fileName: String?, met: CStates, t0: UInt64) -> [Outcome] {
            var outcomes: [Outcome] = []
            for x in met.members {
                if x == .faulted {  // the fault check comes before the gate
                    outcomes.append(Outcome(.startFaulted, next: CStates(.faulted)))
                    continue
                }
                if gateHeld {
                    outcomes.append(Outcome(.startBusy, next: CStates(x).closed))
                    continue
                }
                // emb_sampler_is_active() picks the backing.
                for y in CStates(x).closed.members {
                    switch y {
                    case .starting, .running, .stopping:
                        // Backing in use: kept, and emb_sampler_start reports the state (after the hook).
                        for w in afterStartHook(CStates(y).closed).members {
                            switch w {
                            case .zombie, .stopped:
                                // emb_sampler_start reaps and wins a fresh session on the kept backing; the
                                // engine stops it. It may write a sample under the caller's configuration.
                                outcomes.append(
                                    Outcome(.previousSessionStopping, next: CStates(.stopping).closed) { m in
                                        let bound = max(m.backing?.maxFramesBound ?? 0, config.configuration.maxFramesPerSample)
                                        m.backing?.maxFramesBound = bound
                                        m.syncActiveFile()
                                        m.pausedFlag = nil
                                    })
                            case .stopping:
                                outcomes.append(Outcome(.previousSessionStopping, next: CStates(.stopping).closed))
                            case .reaping:
                                outcomes.append(Outcome(.previousSessionStopping, next: CStates(.reaping, .stopped)))
                            case .starting:
                                outcomes.append(Outcome(backing.map { .alreadyActive($0.session) } ?? .startBusy, next: CStates(.starting).closed))
                            case .running:
                                guard let backing else {
                                    outcomes.append(Outcome(.startBusy, next: CStates(.running)))
                                    continue
                                }
                                let same = Self.cConfigsEqual(backing.config, config) && backing.paused == paused
                                outcomes.append(Outcome(same ? .alreadyActive(backing.session) : .configMismatch(backing.session), next: CStates(.running)))
                            case .faulted:
                                outcomes.append(Outcome(.startFaulted, next: CStates(.faulted)))
                            }
                        }
                    case .zombie, .stopped:
                        // is_active() reaped (or found STOPPED): STOPPED is stable while the gate is held.
                        outcomes += freshStartOutcomes(config: config, paused: paused, fileName: fileName, t0: t0)
                    case .reaping:
                        outcomes.append(Outcome(.previousSessionStopping, next: CStates(.reaping, .stopped)))
                    case .faulted:
                        break
                    }
                }
            }
            return outcomes
        }

        /// A start that found the sampler STOPPED: it sets up the backing, then wins STOPPED -> STARTING.
        private func freshStartOutcomes(config: FuzzConfig, paused: Bool, fileName: String?, t0: UInt64) -> [Outcome] {
            let maxFrames = config.configuration.maxFramesPerSample
            let newBacking = ModelBacking(config: config, paused: paused, fileName: fileName, maxFramesBound: maxFrames)
            let begin: (inout EngineModel) -> Void = { m in
                m.backing = newBacking
                m.pausedFlag = paused
                if paused { m.pausedAtNs = t0 }
            }
            let started: (inout EngineModel) -> Void
            if let fileName {
                // A new file every time, created with O_TRUNC, after the previous backing is torn down.
                started = { m in
                    m.tearDownBacking()
                    m.files[fileName] = ModelFile(finalized: false, maxFrames: maxFrames)
                    begin(&m)
                }
            } else if let backing, backing.fileName == nil, backing.capacity == config.configuration.bufferCapacityBytes {
                // Same-capacity in-memory restart: emb_ring_buffer_reset, three tries. Any try clears the
                // resetting flag; a held reader makes all three fail.
                if readerHeld {
                    return [Outcome(.startBusy, next: CStates(.stopped)) { m in m.resettingFlag = false }]
                }
                started = { m in
                    m.resettingFlag = false
                    begin(&m)
                }
            } else {
                started = { m in
                    m.tearDownBacking()
                    begin(&m)
                }
            }
            // No `.environmentFailure` outcome: S2 injects no file-system or allocation fault, so a start that
            // reports one is an engine bug or a broken test environment, and either would hide coverage.
            return [Outcome(.started, next: CStates(.starting).closed, effect: started)]
        }

        /// The previous backing goes away; its file stays on disk as it is.
        mutating func tearDownBacking() {
            syncActiveFile()
            backing = nil
        }

        /// Copies the backing's frame bound to its file's entry.
        mutating func syncActiveFile() {
            guard let backing, let name = backing.fileName, let file = files[name] else { return }
            files[name]?.maxFrames = max(file.maxFrames, backing.maxFramesBound)
        }
    }

#endif
