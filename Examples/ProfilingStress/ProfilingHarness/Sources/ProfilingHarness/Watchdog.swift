//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfilingSampler
    import Foundation
    import ProfilingHarnessC
    import os.log

    /// The watchdog's timings.
    public struct WatchdogPolicy: Equatable, Sendable {
        /// How often the watchdog pings the main thread (and reads the suspend count during a stall).
        public var pingIntervalNs: UInt64 = 10_000_000
        /// No reply for this long is a stall.
        public var stallNs: UInt64 = 250_000_000
        /// No reply for this long, with the main thread suspended on `suspendedReadsThreshold` consecutive
        /// reads, is a deadlock.
        public var deadlockNs: UInt64 = 2_000_000_000
        /// Consecutive suspended reads (one per ping interval) that make a stall F1, and, past `deadlockNs`, a
        /// deadlock. One read isn't enough: the sampler suspends the main thread for microseconds every
        /// interval, and a single read can land inside that. At least 2.
        public var suspendedReadsThreshold = 5

        public init() {}
    }

    /// The watchdog's decisions, apart from its thread, clock and main thread, so tests can drive it.
    ///
    /// Call ``observe(now:pendingSince:readSuspendCount:)`` once per ping interval with the time the oldest
    /// unanswered ping was sent (nil when every ping was answered). While a ping is unanswered for the stall
    /// threshold or longer, every call reads the main thread's suspend count once, so consecutive reads are
    /// one ping interval apart.
    public struct WatchdogDecider: Sendable {
        public enum Action: Equatable, Sendable {
            case none
            /// A ping went unanswered for the stall threshold. `suspendCount` is the first read (-1: unreadable).
            case stallBegan(pingAt: UInt64, suspendCount: Int32)
            /// The main thread was seen suspended on `suspendedReadsThreshold` consecutive reads during the stall:
            /// F1 (README criterion 3). Reported once per stall, whenever in the stall it happens, so a stall that
            /// began with the main thread busy and became suspended later counts too.
            case suspendedStall(pingAt: UInt64)
            /// The stalled ping was answered, about `durationNs` after it was sent.
            case stallEnded(pingAt: UInt64, durationNs: UInt64)
            /// No reply for the deadlock threshold, and the last `suspendedReadsThreshold` reads all found the main
            /// thread suspended. Reported once per stall; it implies ``suspendedStall(pingAt:)``.
            case deadlock(pingAt: UInt64, suspendCount: Int32)
        }

        public let policy: WatchdogPolicy
        /// The ping the current stall is waiting on.
        public private(set) var stallPingAt: UInt64?
        public private(set) var reads = 0
        public private(set) var suspendedReads = 0
        public private(set) var consecutiveSuspendedReads = 0
        public private(set) var maxConsecutiveSuspendedReads = 0
        public private(set) var lastSuspendCount: Int32 = 0
        /// The current (or last) stall reached F1.
        public private(set) var suspendedReported = false
        private var deadlockReported = false
        private var lastSeen: UInt64 = 0

        public init(policy: WatchdogPolicy = WatchdogPolicy()) {
            precondition(policy.suspendedReadsThreshold >= 2, "one suspended read can be the sampler's own suspension")
            self.policy = policy
        }

        public mutating func observe(now: UInt64, pendingSince: UInt64?, readSuspendCount: () -> Int32) -> Action {
            if let stallPingAt, pendingSince != stallPingAt {
                // The stalled ping was answered (and possibly a new one sent since).
                self.stallPingAt = nil
                return .stallEnded(pingAt: stallPingAt, durationNs: lastSeen &- stallPingAt &+ policy.pingIntervalNs / 2)
            }
            guard let pendingSince, now >= pendingSince, now - pendingSince >= policy.stallNs else {
                return .none
            }
            lastSeen = now
            let suspendCount = readSuspendCount()
            lastSuspendCount = suspendCount
            let began = stallPingAt == nil
            if began {
                stallPingAt = pendingSince
                reads = 0
                suspendedReads = 0
                consecutiveSuspendedReads = 0
                maxConsecutiveSuspendedReads = 0
                suspendedReported = false
                deadlockReported = false
            }
            reads += 1
            if suspendCount > 0 {
                suspendedReads += 1
                consecutiveSuspendedReads += 1
                maxConsecutiveSuspendedReads = max(maxConsecutiveSuspendedReads, consecutiveSuspendedReads)
            } else {
                consecutiveSuspendedReads = 0
            }
            if began {
                // The threshold is at least 2, so the first read alone is never F1.
                return .stallBegan(pingAt: pendingSince, suspendCount: suspendCount)
            }
            let suspended = consecutiveSuspendedReads >= policy.suspendedReadsThreshold
            if suspended && !deadlockReported && now - pendingSince >= policy.deadlockNs {
                deadlockReported = true
                suspendedReported = true
                return .deadlock(pingAt: pendingSince, suspendCount: suspendCount)
            }
            if suspended && !suspendedReported {
                suspendedReported = true
                return .suspendedStall(pingAt: pendingSince)
            }
            return .none
        }
    }

    /// A ping thread at `USER_INTERACTIVE` that measures how long the main thread takes to answer, and calls
    /// a stall F1 or a deadlock from the main thread's suspend count.
    ///
    /// The watchdog exists to catch a main thread suspended while it holds a lock (F2), so its loop must never
    /// wait on a lock that thread could hold:
    /// - It pings by writing a byte to a non-blocking pipe (`profharness_ping_send`, a system call) that a
    ///   dispatch source on the main queue reads; the handler, on the main thread, records the reply in atomics.
    ///   `CFRunLoopSourceSignal` and `CFRunLoopWakeUp` would take the source's and the run loop's locks.
    /// - It keeps its counters in C atomics, records events into a buffer allocated at start, and reads the
    ///   suspend count with `thread_info` (a system call). Nothing in the loop allocates or logs; the stalls are
    ///   logged after the run, from the thread that stops it.
    /// - Nothing would notice the watchdog itself getting stuck, so the abort guard (`profharness_abort_guard_*`)
    ///   watches its heartbeat for the length of the run, and aborts the process with a marker written by
    ///   `write(2)` if the heartbeat stops for 3 s. On a detected deadlock the watchdog also triggers the guard
    ///   before it writes the report, since writing allocates and can block.
    final class Watchdog {
        struct Event {
            var kind: WatchdogEventKind
            var pingAt: UInt64
            var endedAt: UInt64
            var ongoing: Bool
            var suspendCount: Int32
            var reads: Int
            var suspendedReads: Int
            var maxConsecutiveSuspendedReads: Int
            var suspended: Bool
            var engineState: UInt32
        }

        /// What the abort guard writes before it aborts.
        struct GuardMarker {
            /// The marker file (`profiling-reports/<timestamp>-<scenario>.deadlock`).
            var path: String
            var scenario: String
        }

        static let eventCapacity = 512
        static let histogramBuckets = Int(PROFHARNESS_LATENCY_BUCKETS)
        /// How long ``stop()`` waits for the thread.
        static let stopTimeout: TimeInterval = 2

        let policy: WatchdogPolicy
        let runStart: UInt64
        private let onDeadlock: () -> Void

        private var ping: OpaquePointer?
        private let stopFlag = profharness_atomic_create(0)!
        private let events = UnsafeMutablePointer<Event>.allocate(capacity: Watchdog.eventCapacity)
        // Written only by the watchdog thread while it runs; read after it has ended (or by itself).
        private var eventCount = 0
        private var eventsDropped = 0
        private var stallCount = 0
        private var suspendedStallCount = 0
        private var decider: WatchdogDecider
        private var thread: Thread?
        private let finished = DispatchSemaphore(value: 0)
        private var started = false
        /// False when ``stop()`` timed out waiting for the thread: its events can't be read safely then.
        private(set) var stoppedCleanly = true
        private(set) var guardArmed = false
        private static let log = OSLog(subsystem: "io.embrace.profharness", category: "watchdog")

        init(policy: WatchdogPolicy = WatchdogPolicy(), runStart: UInt64, onDeadlock: @escaping () -> Void) {
            self.policy = policy
            self.runStart = runStart
            self.onDeadlock = onDeadlock
            self.decider = WatchdogDecider(policy: policy)
        }

        deinit {
            // The thread holds `self` until it ends, so the ping channel is no longer in use here.
            profharness_ping_destroy(ping)
            profharness_atomic_destroy(stopFlag)
            events.deallocate()
        }

        /// Arms the abort guard, creates the ping channel and starts the thread. Main thread only (it records
        /// the main thread's port). Returns the problems that keep the watchdog from doing its job; any one of them fails the run.
        func start(marker: GuardMarker?) -> [String] {
            precondition(Thread.isMainThread, "the watchdog starts on the main thread")
            var problems: [String] = []
            if !profharness_capture_main_thread() { problems.append("the watchdog could not find the main thread's port") }
            guardArmed = profharness_abort_guard_arm()
            if !guardArmed { problems.append("the abort guard thread could not be started") }
            if let marker {
                let heartbeat = Self.markerLine(scenario: marker.scenario, reason: "watchdogHeartbeatStopped")
                let trigger = Self.markerLine(scenario: marker.scenario, reason: "deadlockReportTimedOut")
                profharness_abort_guard_configure(marker.path, heartbeat, trigger)
            }
            ping = profharness_ping_create()
            if let ping {
                // The first ping goes out now, so even a run that ends before the thread's first loop (recoverCheck)
                // was watched, and criterion 3 can tell that apart from a watchdog that never ran.
                _ = profharness_ping_send(ping, profharness_now_ns())
            } else {
                problems.append("the watchdog's ping port could not be created")
            }

            profharness_abort_guard_watch(true)
            let thread = Thread { [self] in self.loop() }
            thread.name = "com.embrace.profharness.watchdog"
            thread.qualityOfService = .userInteractive
            thread.stackSize = 1 << 20
            self.thread = thread
            started = true
            thread.start()
            return problems
        }

        static func markerLine(scenario: String, reason: String) -> String {
            let object: [String: Any] = ["scenario": scenario, "reason": reason, "outcome": RunOutcomeKind.deadlock.rawValue]
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
            return "PROFHARNESS_DEADLOCK " + String(decoding: data, as: UTF8.self) + "\n"
        }

        /// Stops watching, stops the thread, waits for it, and returns the summary. Not on the main thread.
        func stop() -> WatchdogReport {
            profharness_abort_guard_watch(false)
            profharness_atomic_store(stopFlag, 1)
            if started {
                stoppedCleanly = finished.wait(timeout: .now() + Self.stopTimeout) == .success
            }
            let report = report(now: profharness_now_ns(), includeEvents: stoppedCleanly)
            if stoppedCleanly {
                // After the report has read its counters. A thread that did not stop may still send; deinit frees the
                // channel once it has ended.
                profharness_ping_destroy(ping)
                ping = nil
            }
            for event in report.events where event.kind == .stall && !event.mainThreadSuspended {
                // The app's own work, not the sampler's: only logged.
                os_log("main thread stalled %{public}.0f ms, not suspended", log: Self.log, type: .info, event.durationMs)
            }
            return report
        }

        /// The `PROFHARNESS_LATENCY_BUCKETS` bucket of a reply latency.
        static func latencyBucket(_ nanoseconds: UInt64) -> Int {
            Int(profharness_latency_bucket(nanoseconds))
        }

        private func loop() {
            var nextTick = profharness_now_ns()
            while profharness_atomic_load(stopFlag) == 0 {
                profharness_abort_guard_beat()
                let now = profharness_now_ns()
                let sent = profharness_ping_pending(ping)
                let action = decider.observe(now: now, pendingSince: sent == 0 ? nil : sent, readSuspendCount: { profharness_main_thread_suspend_count() })
                handle(action, now: now)

                if let ping, profharness_ping_pending(ping) == 0 {
                    _ = profharness_ping_send(ping, profharness_now_ns())
                }

                nextTick &+= policy.pingIntervalNs
                let after = profharness_now_ns()
                if nextTick > after {
                    profharness_sleep_ns(nextTick - after)
                } else {
                    nextTick = after
                }
            }
            finished.signal()
        }

        private func handle(_ action: WatchdogDecider.Action, now: UInt64) {
            switch action {
            case .none:
                if eventCount > 0, events[eventCount - 1].ongoing {
                    updateCounts(eventCount - 1)
                    events[eventCount - 1].endedAt = now
                }
            case let .stallBegan(pingAt, suspendCount):
                stallCount += 1
                append(
                    Event(
                        kind: .stall, pingAt: pingAt, endedAt: now, ongoing: true, suspendCount: suspendCount, reads: decider.reads,
                        suspendedReads: decider.suspendedReads, maxConsecutiveSuspendedReads: decider.maxConsecutiveSuspendedReads, suspended: false,
                        engineState: UInt32(emb_sampler_get_state().rawValue)))
            case let .suspendedStall(pingAt):
                markSuspended(pingAt: pingAt, now: now)
            case let .stallEnded(pingAt, durationNs):
                if let index = lastEvent(kind: .stall, pingAt: pingAt) {
                    events[index].ongoing = false
                    events[index].endedAt = pingAt &+ durationNs
                    updateCounts(index)
                }
            case let .deadlock(pingAt, suspendCount):
                // Trigger the guard first: writing the report allocates, and can block on a lock the suspended main
                // thread holds; the guard aborts 5 s from now whatever happens here.
                profharness_abort_guard_trigger(5000)
                markSuspended(pingAt: pingAt, now: now)
                append(
                    Event(
                        kind: .deadlock, pingAt: pingAt, endedAt: now, ongoing: true, suspendCount: suspendCount, reads: decider.reads,
                        suspendedReads: decider.suspendedReads, maxConsecutiveSuspendedReads: decider.maxConsecutiveSuspendedReads, suspended: true,
                        engineState: UInt32(emb_sampler_get_state().rawValue)))
                onDeadlock()
                abort()
            }
        }

        /// F1: counted once per stall, even if the event itself was dropped past the cap.
        private func markSuspended(pingAt: UInt64, now: UInt64) {
            guard let index = lastEvent(kind: .stall, pingAt: pingAt) else {
                suspendedStallCount += 1
                return
            }
            if !events[index].suspended {
                events[index].suspended = true
                suspendedStallCount += 1
            }
            updateCounts(index)
            events[index].endedAt = now
        }

        private func updateCounts(_ index: Int) {
            events[index].reads = decider.reads
            events[index].suspendedReads = decider.suspendedReads
            events[index].maxConsecutiveSuspendedReads = decider.maxConsecutiveSuspendedReads
        }

        private func append(_ event: Event) {
            guard eventCount < Self.eventCapacity else {
                eventsDropped += 1
                return
            }
            events[eventCount] = event
            eventCount += 1
        }

        private func lastEvent(kind: WatchdogEventKind, pingAt: UInt64) -> Int? {
            var index = eventCount - 1
            while index >= 0 {
                if events[index].kind == kind && events[index].pingAt == pingAt { return index }
                index -= 1
            }
            return nil
        }

        /// The summary so far. `includeEvents` only once the thread has ended, or from the thread itself (the
        /// deadlock path): the events and their counts are the thread's own, unsynchronized, while it runs.
        func report(now: UInt64, includeEvents: Bool = true) -> WatchdogReport {
            var reports: [WatchdogEventReport] = []
            if includeEvents {
                for index in 0..<eventCount {
                    let event = events[index]
                    let end = event.ongoing ? max(now, event.endedAt) : event.endedAt
                    reports.append(
                        WatchdogEventReport(
                            kind: event.kind,
                            startSeconds: Double(event.pingAt &- min(event.pingAt, runStart)) / 1e9,
                            durationMs: Double(end &- min(end, event.pingAt)) / 1e6,
                            ongoing: event.ongoing,
                            suspendCountAtDetection: Int(event.suspendCount),
                            mainThreadSuspended: event.suspended,
                            suspendCountReads: event.reads,
                            suspendedReads: event.suspendedReads,
                            maxConsecutiveSuspendedReads: event.maxConsecutiveSuspendedReads,
                            engineState: Self.engineStateName(event.engineState)))
                }
            }
            var stats = profharness_ping_stats_t()
            profharness_ping_stats(ping, &stats)
            let histogram = withUnsafeBytes(of: stats.histogram) { Array($0.bindMemory(to: UInt64.self)) }
            return WatchdogReport(
                pingIntervalMs: Double(policy.pingIntervalNs) / 1e6,
                stallThresholdMs: Double(policy.stallNs) / 1e6,
                deadlockThresholdMs: Double(policy.deadlockNs) / 1e6,
                suspendedReadsThreshold: policy.suspendedReadsThreshold,
                pingsSent: stats.sent,
                pingsAnswered: stats.answered,
                pingSendFailures: stats.send_failures,
                maxReplyLatencyMs: Double(stats.max_latency_ns) / 1e6,
                replyLatencyHistogram: histogram,
                stallCount: includeEvents ? stallCount : 0,
                suspendedStallCount: includeEvents ? suspendedStallCount : 0,
                eventsDropped: includeEvents ? eventsDropped : 0,
                stoppedCleanly: includeEvents,
                abortGuardArmed: guardArmed,
                events: reports)
        }

        /// A report for a run whose watchdog never started: nothing was watched, which criterion 3 fails.
        static func notStarted(policy: WatchdogPolicy) -> WatchdogReport {
            WatchdogReport(
                pingIntervalMs: Double(policy.pingIntervalNs) / 1e6, stallThresholdMs: Double(policy.stallNs) / 1e6,
                deadlockThresholdMs: Double(policy.deadlockNs) / 1e6, suspendedReadsThreshold: policy.suspendedReadsThreshold, pingsSent: 0,
                pingsAnswered: 0, pingSendFailures: 0, maxReplyLatencyMs: 0, replyLatencyHistogram: Array(repeating: 0, count: histogramBuckets),
                stallCount: 0, suspendedStallCount: 0, eventsDropped: 0, stoppedCleanly: true, abortGuardArmed: false, events: [])
        }

        static func engineStateName(_ raw: UInt32) -> String {
            switch emb_sampler_state_t(rawValue: raw) {
            case EMB_SAMPLER_STOPPED: return "idle"
            case EMB_SAMPLER_STARTING: return "starting"
            case EMB_SAMPLER_RUNNING: return "running"
            case EMB_SAMPLER_STOPPING: return "stopping"
            case EMB_SAMPLER_ZOMBIE: return "zombie"
            case EMB_SAMPLER_REAPING: return "reaping"
            case EMB_SAMPLER_FAULTED: return "faulted"
            default: return "unknown(\(raw))"
            }
        }
    }
#endif
