//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    import Foundation

    /// An op that has begun and not yet returned.
    struct InFlightOp {
        var id: Int
        var thread: Int
        var index: Int
        var op: FuzzOp
        var t0: UInt64

        var line: String { "#\(index) t\(thread) \(op.swiftLiteral), in flight for \((FuzzExecutor.now() - t0) / 1_000_000) ms" }
    }

    /// Which ops are in flight on which thread, for the observer and for naming the op a hang is stuck in.
    /// An op counts for the observer's window if it was in flight at any moment since the observer last
    /// looked.
    final class InFlightTracker {
        private let lock = NSLock()
        private var nextId = 0
        private var inFlight: [Int: InFlightOp] = [:]
        /// Ops in flight at some moment since the last look, by id.
        private var window: [Int: FuzzOp] = [:]

        func begin(thread: Int, index: Int, op: FuzzOp, t0: UInt64) {
            lock.lock()
            nextId += 1
            inFlight[thread] = InFlightOp(id: nextId, thread: thread, index: index, op: op, t0: t0)
            window[nextId] = op
            lock.unlock()
        }

        func end(thread: Int) {
            lock.lock()
            inFlight[thread] = nil
            lock.unlock()
        }

        /// The ops in flight since the last call, by id; starts a new window with what is in flight now.
        func takeWindow() -> [Int: FuzzOp] {
            lock.lock()
            defer { lock.unlock() }
            let taken = window
            window = Dictionary(uniqueKeysWithValues: inFlight.values.map { ($0.id, $0.op) })
            return taken
        }

        /// What is in flight now, by thread.
        var current: [InFlightOp] {
            lock.lock()
            defer { lock.unlock() }
            return inFlight.values.sorted { $0.thread < $1.thread }
        }
    }

    /// Polls the C state every 50 us on its own thread and checks that each change can be made by the
    /// worker and the ops in flight between the two observations, each op at most once along its own
    /// program (``OpProgram``).
    ///
    /// It watches the C state, not `ProfilingEngine.state`, which the spec names: `state` is computed from
    /// the C state and the pause flag alone (`ProfilingEngine.swift`, `public var state`), so every change
    /// it can show is a change of the C state, or of the pause flag, which no transition rule covers. The
    /// `state` op checks the mapping itself against the model.
    final class StateObserver {
        private let tracker: InFlightTracker
        private let hooks: Bool
        private let lock = NSLock()
        private var running = true
        private var violations: [Violation] = []
        private var changes = 0
        private let finished = DispatchSemaphore(value: 0)

        init(tracker: InFlightTracker, hooks: Bool) {
            self.tracker = tracker
            self.hooks = hooks
        }

        /// The observer's rule, without the engine: a change from `from` to `to` while `window` was in
        /// flight. Every op may be anywhere in its program, since it may have begun before `from` was read.
        static func check(from: CState, to: CState, window: [FuzzOp], hooks: Bool) -> Violation? {
            let instances = window.flatMap { op in
                OpProgram.programs(for: op, observed: nil, hooks: hooks).map { ProgramInstance(program: $0, fresh: false) }
            }
            guard !Transitions.reachable(from, to, instances: instances) else { return nil }
            let kinds = window.map(\.kind).sorted()
            return Violation(kind: "observer \(from) -> \(to)", detail: "observed \(from) -> \(to) with only \(kinds) in flight")
        }

        func start() {
            let thread = Thread { [self] in
                var previous = CState.read()
                var previousWindow = tracker.takeWindow()
                while isRunning {
                    // timed-wait: the observer's poll interval, 50 us as the spec sets it.
                    usleep(50)
                    let current = CState.read()
                    let currentWindow = tracker.takeWindow()
                    // An op that changed the state between the two reads began either after the previous
                    // window was taken (so it is in this one) or before (so it is in that one).
                    let window = previousWindow.merging(currentWindow) { first, _ in first }
                    previousWindow = currentWindow
                    guard current != previous else { continue }
                    guard let from = previous, let to = current else {
                        record(Violation(kind: "observer unknown state", detail: "read \(String(describing: previous)) -> \(String(describing: current))"))
                        previous = current
                        continue
                    }
                    lock.lock()
                    changes += 1
                    lock.unlock()
                    if let violation = Self.check(from: from, to: to, window: Array(window.values), hooks: hooks) {
                        record(violation)
                    }
                    previous = current
                }
                finished.signal()
            }
            thread.name = "S2 state observer"
            thread.start()
        }

        private var isRunning: Bool {
            lock.lock()
            defer { lock.unlock() }
            return running
        }

        private func record(_ violation: Violation) {
            lock.lock()
            if violations.count < 20 { violations.append(violation) }
            lock.unlock()
        }

        /// Stops the thread and returns what it found, and how many state changes it saw.
        func stop() -> (violations: [Violation], changes: Int) {
            lock.lock()
            running = false
            lock.unlock()
            let stopped = finished.wait(timeout: .now() + 5) == .success
            lock.lock()
            defer { lock.unlock() }
            if !stopped {
                // A check that takes this long has stopped watching: whatever changed meanwhile went unchecked.
                return (violations + [Violation(kind: "observer stuck", detail: "the observer did not stop within 5 s")], changes)
            }
            return (violations, changes)
        }
    }

#endif
