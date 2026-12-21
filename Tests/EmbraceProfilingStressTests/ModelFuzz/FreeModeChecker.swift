//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    import EmbraceProfiling
    import Foundation

    /// The legality rule for free mode, where ops overlap and no single model state exists.
    ///
    /// An op's result is legal if some state `x` on a path from the state read just before it to the
    /// state read just after it allows that result. A path may use the worker's own steps and, at most
    /// once each and in order, the steps of the op itself and of every op that overlapped it on another
    /// thread (``OpProgram``), narrowed by what each of those ops returned. An overlapping op that began
    /// after the first state was read starts at its first step; one that began before may be anywhere.
    /// `.busy` is legal only when another gated op overlapped. It works on a log alone, so a saved log can be
    /// re-checked offline (`EMBRACE_S2_CHECK_LOG`). Free mode runs no hooks, holds or injected faults.
    enum FreeModeChecker {
        static func check(_ entries: [LogEntry]) -> [Violation] {
            let sorted = entries.sorted { $0.t0 < $1.t0 }
            // Once a start has set up a backing, it stays: S2 injects no environment failure, the only
            // other way a start tears it down without setting up another.
            let firstStartedEnd = sorted.filter { $0.observed == .started }.map(\.t1).min()
            var violations: [Violation] = []
            for entry in sorted {
                let overlapping = sorted.filter { $0.thread != entry.thread && $0.t0 <= entry.t1 && $0.t1 >= entry.t0 }
                violations += check(entry, overlapping: overlapping, backingSure: firstStartedEnd.map { $0 < entry.t0 } ?? false)
            }
            return violations
        }

        /// The ops a path from `entry.before` to `entry.after` may use.
        static func instances(for entry: LogEntry, overlapping: [LogEntry]) -> [ProgramInstance] {
            var instances = OpProgram.programs(for: entry.op, observed: entry.observed, hooks: false).map {
                ProgramInstance(program: $0, fresh: true)
            }
            for other in overlapping {
                let fresh = other.t0 > entry.tb
                instances += OpProgram.programs(for: other.op, observed: other.observed, hooks: false).map {
                    ProgramInstance(program: $0, fresh: fresh)
                }
            }
            return instances
        }

        private static func check(_ entry: LogEntry, overlapping: [LogEntry], backingSure: Bool) -> [Violation] {
            var violations: [Violation] = []
            func violation(_ kind: String, _ detail: String) {
                violations.append(Violation(index: entry.index, op: entry.op, kind: kind, detail: "t\(entry.thread) " + detail))
            }
            guard let before = CState(rawValue: entry.before), let after = CState(rawValue: entry.after) else {
                violation("unknown C state", "read \(entry.before) -> \(entry.after)")
                return violations
            }
            let instances = instances(for: entry, overlapping: overlapping)
            let path = Transitions.between(before, after, instances: instances)
            let programs = instances.map(\.program.name).sorted()
            if path.isEmpty {
                violation("state path", "no path \(before) -> \(after) with \(programs)")
                return violations
            }
            let busyPossible = overlapping.contains { $0.op.isGated }
            if entry.observed.isBusy {
                if !busyPossible { violation("illegal \(entry.observed.caseName)", "\(entry.observed) with no gated op overlapping") }
                return violations
            }
            let context = Context(backingSure: backingSure, recreatedFiles: Set(overlapping.compactMap { recreatedFile($0) }))
            if !path.members.contains(where: { legal(entry, in: $0, context) }) {
                violation("illegal \(entry.observed.caseName)", "\(entry.observed) in none of \(path) (\(before) -> \(after), with \(programs))")
            }
            violations += dataViolations(entry)
            return violations
        }

        /// The file a start re-creates in place when it reuses a session id (`O_TRUNC`, then `ftruncate`),
        /// so a recover that overlaps it can find it empty or half written.
        private static func recreatedFile(_ entry: LogEntry) -> String? {
            guard case .start(_, .reusedFile, _) = entry.op else { return nil }
            return entry.fileName
        }

        struct Context {
            /// Whether a backing has surely been set up before the op began.
            var backingSure: Bool
            /// Files an overlapping start may have been re-creating.
            var recreatedFiles: Set<String>
        }

        /// The spec's table, one state at a time.
        static func legal(_ entry: LogEntry, in x: CState, _ context: Context) -> Bool {
            let active = x == .starting || x == .running || x == .stopping
            let enoent = "\(RecoveryFailure.ioError(errno: ENOENT))"
            switch (entry.op, entry.observed) {
            case (.start, .startFaulted): return x == .faulted
            case (.start, .started): return x == .stopped || x == .zombie
            case (.start, .alreadyActive): return x == .starting || x == .running
            case (.start, .configMismatch): return x == .running
            case (.start, .previousSessionStopping): return x == .stopping || x == .zombie || x == .reaping
            case (.pause, .bool(let applied)), (.resume, .bool(let applied)): return applied == (x == .starting || x == .running)
            case (.isActive, .bool(let value)): return value == active
            case (.waitUntilInactive, .bool(let value)): return value == !active
            case (.isCapturing, .bool(let value)): return !value || x == .running
            case (.state, .state(let state)):
                switch state {
                case .idle: return x == .stopped
                case .starting: return x == .starting
                case .running: return x == .running
                case .stopping: return x == .stopping || x == .zombie || x == .reaping
                case .faulted: return x == .faulted
                }
            case (.retrieve, .retrieveFaulted): return x == .faulted
            case (.retrieve, .notStarted): return x != .faulted && !context.backingSure
            case (.retrieve, .retrieved(_, let isComplete)): return x != .faulted && (isComplete || active)
            case (.flush, .flushed), (.flush, .flushNotFileBacked): return true
            case (.finalize, .finalizeNotFileBacked): return true
            case (.finalize, .finalized): return x == .stopped || x == .zombie || x == .reaping
            case (.finalize, .stillActive): return active
            case (.finalize, .finalizeFaulted): return x == .faulted
            case (.list, .listed): return true
            case (.recover, .noHandle), (.delete, .noHandle): return true
            case (.recover, .recovered), (.recover, .recoverFinalized): return true
            case (.recover, .unreadable(let text)):
                // A file a delete removed is gone; one a start is re-creating can read as anything.
                return text == enoent || entry.fileName.map { context.recreatedFiles.contains($0) } ?? false
            case (.recoverAll, .recoveredAll(let map)):
                return map.allSatisfy { name, result in
                    if case let .unreadable(text) = result { return text == enoent || context.recreatedFiles.contains(name) }
                    return true
                }
            case (.delete, .deleted), (.delete, .alreadyGone), (.delete, .isActiveSession): return true
            case (.stop, .done), (.pace, .done), (.releaseAll, .done):
                return true
            default:
                // Includes every `.environmentFailure`: S2 injects no file-system fault, so a start that
                // reports one is an engine bug or a broken test environment, and either hides coverage.
                return false
            }
        }

        static func dataViolations(_ entry: LogEntry) -> [Violation] {
            let bound = FuzzConfig.allCases.map { Int($0.configuration.maxFramesPerSample) }.max()!
            var summaries: [SampleSummary] = []
            switch entry.observed {
            case let .retrieved(summary, _), let .recovered(summary, _): summaries = [summary]
            case let .recoveredAll(map):
                summaries = map.values.compactMap {
                    if case let .recovered(summary, _) = $0 { return summary }
                    return nil
                }
            default: break
            }
            return summaries.compactMap { summary in
                guard summary.count > 0 else { return nil }
                if summary.minFrames < 1 || summary.maxFrames > bound || !summary.ordered || !summary.inRange {
                    return Violation(index: entry.index, op: entry.op, kind: "\(entry.op.kind) data", detail: "t\(entry.thread) \(summary)")
                }
                if case let .retrieve(range) = entry.op, range == .empty || range == .future {
                    return Violation(index: entry.index, op: entry.op, kind: "retrieve data", detail: "t\(entry.thread) \(summary) for a range with no samples")
                }
                return nil
            }
        }
    }

#endif
