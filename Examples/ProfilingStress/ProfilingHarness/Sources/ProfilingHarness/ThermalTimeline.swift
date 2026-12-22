//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfiling
    import Foundation
    import ProfilingHarnessC

    /// The run's thermal states over time, and the runner's session's suspensions by the state they happened in.
    ///
    /// Changes come from `ProcessInfo.thermalStateDidChangeNotification`, handled on a queue of its own, and from the
    /// runner's once-a-second ``poll()``, in case a notification is late or never posted. The engine's suspension
    /// histogram only accumulates, so each change credits what it gained since the change before to the state that
    /// held until then.
    ///
    /// It has a lock of its own, which the main thread never takes: the deadlock path reads the timeline on the
    /// watchdog thread while the main thread may be suspended forever. So ``init(runStartNs:capacity:sources:notificationCenter:)``,
    /// which runs on the main thread, records the initial state before anything else can see the timeline.
    final class ThermalTimeline {
        /// What a test replaces. The defaults are the real thing.
        struct Sources {
            var now: () -> UInt64 = { profharness_now_ns() }
            var state: () -> ThermalStateName = { HarnessEnvironment.thermalState }
        }

        /// The most entries ``ThermalReport/changes`` lists, the start state's among them.
        static let capacity = 256

        /// The state at the run's start.
        let initialState: ThermalStateName
        /// Where the notifications are handled.
        let queue: OperationQueue

        private let runStartNs: UInt64
        private let capacity: Int
        private let sources: Sources
        private let notificationCenter: NotificationCenter
        /// Set in init, removed by ``stop()``.
        private var observer: NSObjectProtocol?

        private let lock = NSLock()
        // Under lock.
        private var changes: [ThermalChangeReport]
        private var changesDropped = 0
        private var firstDroppedSeconds: Double?
        /// The state now, which is the last listed one until a change is dropped.
        private var current: ThermalStateName
        private var currentSinceNs: UInt64
        /// Time in each state before the current one began.
        private var nanosecondsInState: [ThermalStateName: UInt64] = [:]
        /// The session's cumulative suspension histogram, while it is being credited.
        private var readHistogram: (() -> [UInt64])?
        /// The histogram as of the last credit.
        private var creditedHistogram = [UInt64](repeating: 0, count: ProfilingEngine.SuspensionStatistics.bucketCount)
        /// Nil unless ``startSuspensions(_:)`` was called.
        private var suspensions: [ThermalStateName: [UInt64]]?
        private var stoppedAtNs: UInt64?

        init(
            runStartNs: UInt64, capacity: Int = ThermalTimeline.capacity, sources: Sources = Sources(), notificationCenter: NotificationCenter = .default
        ) {
            self.runStartNs = runStartNs
            self.capacity = capacity
            self.sources = sources
            self.notificationCenter = notificationCenter
            // Read before observing: the notification is only posted to a process that has read the state.
            let state = sources.state()
            initialState = state
            current = state
            currentSinceNs = runStartNs
            changes = [ThermalChangeReport(atSeconds: 0, state: state)]
            let queue = OperationQueue()
            queue.name = "com.embrace.profharness.thermal"
            queue.maxConcurrentOperationCount = 1
            queue.qualityOfService = .userInitiated
            self.queue = queue
            // Handed to the queue asynchronously, so whoever posts never waits for the lock.
            observer = notificationCenter.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) {
                [weak self, queue] _ in
                queue.addOperation { self?.poll() }
            }
        }

        deinit {
            if let observer { notificationCenter.removeObserver(observer) }
        }

        /// Records a change if the state differs from the last one seen. Not on the main thread.
        func poll() {
            lock.lock()
            defer { lock.unlock() }
            pollLocked()
        }

        /// Starts crediting suspensions, for a session that has just started: `histogram` reads its cumulative
        /// histogram, which was zero at its start. Not on the main thread.
        func startSuspensions(_ histogram: @escaping () -> [UInt64]) {
            lock.lock()
            defer { lock.unlock() }
            pollLocked()
            readHistogram = histogram
            suspensions = [:]
        }

        /// Ends the timeline once the session, if any, has stopped: credits its last span and stops observing. Later
        /// changes are ignored. Not on the main thread.
        func stop() {
            lock.lock()
            if stoppedAtNs == nil {
                pollLocked()
                creditLocked()
                readHistogram = nil
                stoppedAtNs = sources.now()
            }
            lock.unlock()
            if let observer { notificationCenter.removeObserver(observer) }
            observer = nil
        }

        /// The timeline up to now, or to ``stop()``, with what a session still running has gained since the last
        /// change. Not on the main thread.
        func snapshot() -> Snapshot {
            lock.lock()
            defer { lock.unlock() }
            let end = stoppedAtNs ?? sources.now()
            var nanoseconds = nanosecondsInState
            nanoseconds[current, default: 0] += end - min(end, currentSinceNs)
            var byState = suspensions
            if let readHistogram {
                Self.add(Self.gained(readHistogram(), since: creditedHistogram), to: &byState, state: current)
            }
            return Snapshot(
                report: ThermalReport(
                    changes: changes,
                    changesDropped: changesDropped,
                    secondsInState: Dictionary(uniqueKeysWithValues: nanoseconds.map { ($0.key.rawValue, Double($0.value) / 1e9) }),
                    suspensionsByState: byState.map { byState in
                        Dictionary(uniqueKeysWithValues: byState.map { ($0.key.rawValue, ThermalSuspensionReport(histogram: $0.value)) })
                    }),
                firstDroppedSeconds: firstDroppedSeconds)
        }

        /// One consistent reading of the timeline.
        struct Snapshot {
            var report: ThermalReport
            /// When the first change that is not listed happened.
            var firstDroppedSeconds: Double?

            /// The state `seconds` into the run; nil from the first dropped change on, where the list can't say.
            func state(atSeconds seconds: Double) -> ThermalStateName? {
                if let firstDroppedSeconds, seconds >= firstDroppedSeconds { return nil }
                return report.changes.last { $0.atSeconds <= seconds }?.state
            }
        }

        private func pollLocked() {
            guard stoppedAtNs == nil else { return }
            let state = sources.state()
            guard state != current else { return }
            creditLocked()
            let now = sources.now()
            nanosecondsInState[current, default: 0] += now - min(now, currentSinceNs)
            current = state
            currentSinceNs = now
            let atSeconds = Double(now - min(now, runStartNs)) / 1e9
            if changes.count < capacity {
                changes.append(ThermalChangeReport(atSeconds: atSeconds, state: state))
            } else {
                changesDropped += 1
                if firstDroppedSeconds == nil { firstDroppedSeconds = atSeconds }
            }
        }

        /// Credits the suspensions since the last credit to the current state.
        private func creditLocked() {
            guard let readHistogram else { return }
            let histogram = readHistogram()
            Self.add(Self.gained(histogram, since: creditedHistogram), to: &suspensions, state: current)
            creditedHistogram = histogram
        }

        private static func gained(_ histogram: [UInt64], since earlier: [UInt64]) -> [UInt64] {
            zip(histogram, earlier).map { $0 - min($0, $1) }
        }

        private static func add(_ gained: [UInt64], to suspensions: inout [ThermalStateName: [UInt64]]?, state: ThermalStateName) {
            let before = suspensions?[state]
            suspensions?[state] = before.map { zip($0, gained).map(+) } ?? gained
        }
    }
#endif
