//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import Foundation

    /// The sampler's two C race hooks, driven by ops. A hook is a C function pointer and cannot capture,
    /// so its script lives here, filled by the op that arms it (as `RaceHookState` does in
    /// `ProfilingEngineRaceTests`). The start-entry hook is one-shot: it clears itself when it runs. The
    /// worker hook stays installed for the whole sequence, to record every worker's thread id; holding a
    /// worker is one-shot.
    enum RaceHooks {
        private static let lock = NSLock()
        /// Signalled to let the held worker go on; nil when no hold is armed.
        private static var holdSemaphore: DispatchSemaphore?
        /// Whether the next worker to start should wait on `holdSemaphore`.
        private static var holdArmed = false
        private static var startAction: StartHookAction?
        /// The thread id of every worker that started since `installWorkerTracker`.
        private static var workerThreadIds: [UInt64] = []

        /// Installs the worker hook and forgets earlier workers. `resetForTesting` clears the hook, so the
        /// runner installs it again after each reset.
        static func installWorkerTracker() {
            lock.lock()
            workerThreadIds = []
            lock.unlock()
            emb_sampler_set_worker_starting_hook_for_testing(workerHook)
        }

        /// Arms a hold: the next worker waits in STARTING until `releaseHeldWorker` or 50 ms.
        static func armHeldWorker() {
            lock.lock()
            holdSemaphore = DispatchSemaphore(value: 0)
            holdArmed = true
            lock.unlock()
            emb_sampler_set_worker_starting_hook_for_testing(workerHook)
        }

        /// Lets a held worker go on, and disarms the hold if no worker has reached it yet.
        static func releaseHeldWorker() {
            lock.lock()
            let semaphore = holdSemaphore
            holdSemaphore = nil
            holdArmed = false
            lock.unlock()
            semaphore?.signal()
        }

        /// Arms the start-entry hook with `action`, for the next `emb_sampler_start`.
        static func armStartHook(_ action: StartHookAction) {
            lock.lock()
            startAction = action
            lock.unlock()
            emb_sampler_set_start_hook_for_testing(startEntryHook)
        }

        /// Disarms the start-entry hook. The driver calls it after every start op, so an armed action
        /// applies to the next start only, whether or not that start reached `emb_sampler_start`.
        static func disarmStartHook() {
            emb_sampler_set_start_hook_for_testing(nil)
            lock.lock()
            startAction = nil
            lock.unlock()
        }

        /// Disarms the start-entry hook and the hold, and releases a held worker. The worker tracker stays.
        static func clearAll() {
            disarmStartHook()
            releaseHeldWorker()
        }

        /// Waits until no worker recorded since `installWorkerTracker` is still a thread of this process,
        /// polling the task's threads. A joined worker has exited; a worker leaked by a fault exits the
        /// next time it checks the state, at most two sampling intervals later. Returns the ids still alive
        /// at the deadline (empty on success), or nil if the threads could not be listed.
        static func waitForWorkersToExit(timeoutNs: UInt64) -> [UInt64]? {
            lock.lock()
            let workers = Set(workerThreadIds)
            lock.unlock()
            let deadline = FuzzExecutor.now() + timeoutNs
            while true {
                guard let live = liveThreadIds() else { return nil }
                let alive = workers.intersection(live)
                if alive.isEmpty || FuzzExecutor.now() >= deadline { return alive.sorted() }
                // timed-wait: the poll interval; the loop ends as soon as the workers have exited.
                usleep(1_000)
            }
        }

        /// The kernel thread id of every thread in this task.
        private static func liveThreadIds() -> Set<UInt64>? {
            var list: thread_act_array_t?
            var count: mach_msg_type_number_t = 0
            guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return nil }
            defer {
                vm_deallocate(
                    mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                    vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
            }
            var ids = Set<UInt64>()
            for i in 0..<Int(count) {
                var info = thread_identifier_info_data_t()
                var infoCount = mach_msg_type_number_t(MemoryLayout<thread_identifier_info_data_t>.size / MemoryLayout<natural_t>.size)
                let kr = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                        thread_info(list[i], thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &infoCount)
                    }
                }
                if kr == KERN_SUCCESS { ids.insert(info.thread_id) }
                mach_port_deallocate(mach_task_self_, list[i])
            }
            return ids
        }

        fileprivate static func workerStarted() -> DispatchSemaphore? {
            var id: UInt64 = 0
            pthread_threadid_np(nil, &id)
            lock.lock()
            defer { lock.unlock() }
            workerThreadIds.append(id)
            guard holdArmed else { return nil }
            holdArmed = false
            return holdSemaphore
        }

        fileprivate static func takeStartAction() -> StartHookAction? {
            lock.lock()
            defer { lock.unlock() }
            let action = startAction
            startAction = nil
            return action
        }
    }

    /// Worker hook: records the new worker, and holds it in STARTING if a hold is armed. The wait is
    /// bounded, so a hold nobody releases costs a sequence 50 ms rather than a stall.
    private let workerHook: @convention(c) () -> Void = {
        guard let semaphore = RaceHooks.workerStarted() else { return }
        _ = semaphore.wait(timeout: .now() + .nanoseconds(Int(S2Settings.heldWorkerCapNs)))
    }

    /// Start-entry hook: runs at the top of `emb_sampler_start`, inside the engine's `start` with its gate
    /// held, after the engine has chosen the backing.
    private let startEntryHook: @convention(c) () -> Void = {
        emb_sampler_set_start_hook_for_testing(nil)
        guard let action = RaceHooks.takeStartAction() else { return }
        switch action {
        case let .sleepMicros(micros):
            // timed-wait: the hook's purpose is to let the worker move on while the start is paused here.
            usleep(micros)
        case .waitForZombie:
            RaceHooks.releaseHeldWorker()
            // Only STOPPING becomes ZOMBIE by itself, so stop waiting as soon as the state is anything else.
            let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + S2Settings.hookWaitCapNs
            while emb_sampler_get_state() == EMB_SAMPLER_STOPPING && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline {
                // timed-wait: the poll interval; the loop ends as soon as the worker has exited.
                usleep(100)
            }
        case .pollIsActive:
            _ = emb_sampler_is_active()
        case .stop:
            emb_sampler_stop()
        }
    }

#endif
