//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Foundation

    /// One op's own C transitions, in the order the op can make them: a few phases, each with the steps
    /// the op can take from it. An op takes each step at most once and only moves forward, so an op
    /// cannot go round the state machine by itself, and free mode's paths stay narrow.
    struct OpProgram: Hashable, CustomStringConvertible {
        struct Step: Hashable {
            var from: CStates
            var to: CState
            /// The phase after the step, or nil once the op can make no more transitions.
            var next: Int?
        }

        var name: String
        var phases: [[Step]]

        var description: String { name }

        /// `emb_sampler_is_active()` or `cleanup_previous_session()` finding a ZOMBIE: it moves it to
        /// REAPING, joins the worker, and moves it to STOPPED itself.
        static let reap = OpProgram(
            name: "reap",
            phases: [
                [Step(from: CStates(.zombie), to: .reaping, next: 1)],
                [Step(from: CStates(.reaping), to: .stopped, next: nil)]
            ])

        /// `emb_sampler_stop()`: one successful CAS from RUNNING or STARTING.
        static let stop = OpProgram(name: "stop", phases: [[Step(from: CStates(.running, .starting), to: .stopping, next: nil)]])

        /// A fault from any state.
        static let fault = OpProgram(
            name: "fault", phases: [[Step(from: CStates(CState.allCases.filter { $0 != .faulted }), to: .faulted, next: nil)]])

        /// What a start can do once it has won STOPPED -> STARTING.
        enum Won: String, CaseIterable {
            /// The engine stops the fresh session it won on a kept backing (`.previousSessionStopping`).
            case stopOwn
            /// A start-up failure reverts to STOPPED, from STOPPING if a stop came first.
            case fail
            /// A new worker that cannot be resumed faults the sampler.
            case fault

            var step: Step {
                switch self {
                case .stopOwn: return Step(from: CStates(.starting, .running), to: .stopping, next: nil)
                case .fail: return Step(from: CStates(.starting, .stopping), to: .stopped, next: nil)
                case .fault: return Step(from: CStates(.starting, .stopping), to: .faulted, next: nil)
                }
            }
        }

        /// A start: `is_active()` and `cleanup_previous_session()` may reap, then it may win STOPPED ->
        /// STARTING, then do what `won` allows.
        static func start(won: [Won]) -> OpProgram {
            OpProgram(
                name: "start(" + won.map(\.rawValue).joined(separator: ",") + ")",
                phases: [
                    [
                        Step(from: CStates(.zombie), to: .reaping, next: 1),
                        Step(from: CStates(.stopped), to: .starting, next: won.isEmpty ? nil : 2)
                    ],
                    [Step(from: CStates(.reaping), to: .stopped, next: 0)],
                    won.map(\.step)
                ])
        }

        /// The programs an op can run, given its result (nil while it is still in flight). The result
        /// narrows them: only a start that returned `.started`, `.previousSessionStopping`, a fault or a
        /// start-up failure can have won STOPPED -> STARTING (code in `ProfilingEngine.start` and
        /// `emb_sampler_start`), and `isActive` reaps only when it returns false.
        ///
        /// `hooks` adds what an armed start-entry hook can do inside a start: stop, or poll `is_active()`.
        static func programs(for op: FuzzOp, observed: Observed?, hooks: Bool) -> [OpProgram] {
            switch op {
            case .start:
                var programs: [OpProgram]
                switch observed {
                case .none: programs = [.start(won: Won.allCases)]
                case .started?: programs = [.start(won: [])]
                case .previousSessionStopping?: programs = [.start(won: [.stopOwn])]
                case .startFaulted?: programs = [.start(won: [.fault])]
                case .environmentFailure?, .engineBug?: programs = [.start(won: [.fail])]
                // The in-memory reset failing comes after is_active(), which may have reaped.
                case .startBusy?: programs = [.reap]
                default: programs = []
                }
                if hooks { programs += [.stop, .reap] }
                return programs
            case .stop:
                return [.stop]
            case .isActive, .waitUntilInactive:
                // Only a call that found the sampler inactive can have reaped.
                if case .bool(let value)? = observed {
                    return value == (op == .isActive) ? [] : [.reap]
                }
                return [.reap]
            case .finalize:
                switch observed {
                case .none, .finalized?, .finalizeFaulted?, .writeFailed?: return [.reap]
                default: return []
                }
            case .injectFault:
                return [.fault]
            default:
                return []
            }
        }
    }

    /// One op instance on a path: its program, and whether it is known to start at its first phase
    /// (it began after the path's first state was read) or may be anywhere in it.
    struct ProgramInstance: Hashable {
        var program: OpProgram
        var fresh: Bool
    }

    /// The C state machine's paths: which states a sequence of transitions can pass through, when only
    /// the worker and a given set of op instances move it.
    enum Transitions {
        /// The worker's own steps.
        static let autonomous: [(from: CState, to: CState)] = [(.starting, .running), (.stopping, .zombie)]

        /// A count at this value stands for "this many or more" and never goes down, which keeps the search
        /// small with many overlapping ops. It can only make a path legal, never illegal; two of one
        /// program in one phase is already enough to go round the state machine with the others' help.
        private static let saturation: UInt8 = 2

        private struct Node: Hashable {
            var state: CState
            /// Instances waiting in each (program, phase) slot.
            var counts: [UInt8]
        }

        private struct Search {
            var programs: [OpProgram] = []
            var offsets: [Int] = []
            var slots = 0

            init(_ instances: [ProgramInstance]) {
                programs = Array(Set(instances.map(\.program))).sorted { $0.name < $1.name }
                for program in programs {
                    offsets.append(slots)
                    slots += program.phases.count
                }
            }

            func slot(_ program: Int, _ phase: Int) -> Int { offsets[program] + phase }

            func add(_ counts: inout [UInt8], _ index: Int) {
                if counts[index] < Transitions.saturation { counts[index] += 1 }
            }

            /// Each instance that may be anywhere in its program starts at any of its phases, or done.
            func startCounts(_ instances: [ProgramInstance]) -> Set<[UInt8]> {
                var starts: Set<[UInt8]> = [Array(repeating: 0, count: slots)]
                for instance in instances {
                    let program = programs.firstIndex(of: instance.program)!
                    let phases = instance.fresh ? [0] : Array(0..<instance.program.phases.count) + [-1]
                    var next: Set<[UInt8]> = []
                    for counts in starts {
                        for phase in phases {
                            var copy = counts
                            if phase >= 0 { add(&copy, slot(program, phase)) }
                            next.insert(copy)
                        }
                    }
                    starts = next
                }
                return starts
            }

            func successors(_ node: Node) -> [Node] {
                var out: [Node] = []
                for edge in Transitions.autonomous where edge.from == node.state {
                    out.append(Node(state: edge.to, counts: node.counts))
                }
                for (p, program) in programs.enumerated() {
                    for (phase, steps) in program.phases.enumerated() {
                        let index = slot(p, phase)
                        guard node.counts[index] > 0 else { continue }
                        for step in steps where step.from.has(node.state) {
                            var counts = node.counts
                            if counts[index] < Transitions.saturation { counts[index] -= 1 }
                            if let next = step.next { add(&counts, slot(p, next)) }
                            out.append(Node(state: step.to, counts: counts))
                        }
                    }
                }
                return out
            }
        }

        /// The states on some path from `from` to `to` that the worker and `instances` can make: those
        /// reachable from `from` that can still reach `to`. Empty if `to` cannot be reached.
        static func between(_ from: CState, _ to: CState, instances: [ProgramInstance]) -> CStates {
            let search = Search(instances)
            var successors: [Node: [Node]] = [:]
            var seen = Set(search.startCounts(instances).map { Node(state: from, counts: $0) })
            var queue = Array(seen)
            while let node = queue.popLast() {
                let out = search.successors(node)
                successors[node] = out
                for successor in out where seen.insert(successor).inserted {
                    queue.append(successor)
                }
            }

            // Walk back from every node at `to`.
            var predecessors: [Node: [Node]] = [:]
            for (node, out) in successors {
                for successor in out { predecessors[successor, default: []].append(node) }
            }
            var onPath = Set(seen.filter { $0.state == to })
            var back = Array(onPath)
            while let node = back.popLast() {
                for predecessor in predecessors[node] ?? [] where onPath.insert(predecessor).inserted {
                    back.append(predecessor)
                }
            }
            return CStates(Array(Set(onPath.map(\.state))))
        }

        /// Whether the worker and `instances` can move the state from `from` to `to`. Stops at the first
        /// path found.
        static func reachable(_ from: CState, _ to: CState, instances: [ProgramInstance]) -> Bool {
            if from == to { return true }
            let search = Search(instances)
            var seen = Set(search.startCounts(instances).map { Node(state: from, counts: $0) })
            var queue = Array(seen)
            while let node = queue.popLast() {
                for successor in search.successors(node) {
                    if successor.state == to { return true }
                    if seen.insert(successor).inserted { queue.append(successor) }
                }
            }
            return false
        }
    }

#endif
