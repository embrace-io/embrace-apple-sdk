//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    @testable import EmbraceProfiling
    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import Foundation

    /// Runs ops against `ProfilingEngine.shared` and logs each. It resolves the symbolic arguments (session
    /// ids, handles) and keeps the holds it takes (reader, resetting flag, gate) so it can release them.
    /// Its bookkeeping is locked, so free mode can share it; the engine calls are made outside the lock.
    final class FuzzExecutor {
        let engine = ProfilingEngine.shared
        let directory: URL
        let tracker: InFlightTracker?

        private let lock = NSLock()
        private let idTag: UInt32
        private var nextIdNumber: UInt32 = 0
        private var usedIds: [ProfilingSessionID] = []
        private var lastListing: [RecoverableSession] = []
        private var heldReader: OpaquePointer?
        private var resettingBuffer: OpaquePointer?
        private var gateHeld = false
        private(set) var faultInjected = false

        init(directory: URL, idTag: UInt32, tracker: InFlightTracker?) {
            self.directory = directory
            self.idTag = idTag
            self.tracker = tracker
        }

        static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

        private static func rawState() -> Int { Int(emb_sampler_get_state().rawValue) }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        private func makeId() -> ProfilingSessionID {
            locked {
                nextIdNumber += 1
                let id = ProfilingSessionID(hexString: String(format: "5e%06x%08x0000000000000000", idTag & 0xff_ffff, nextIdNumber))!
                usedIds.append(id)
                return id
            }
        }

        private func reusedId(_ k: UInt8) -> ProfilingSessionID {
            let existing: ProfilingSessionID? = locked { usedIds.isEmpty ? nil : usedIds[Int(k) % usedIds.count] }
            return existing ?? makeId()
        }

        private func handle(_ k: UInt8) -> RecoverableSession? {
            locked { lastListing.isEmpty ? nil : lastListing[Int(k) % lastListing.count] }
        }

        /// The engine's ring, if the backing is in memory: the only kind a hold may sit on, since an in-memory
        /// same-capacity start resets it in place rather than destroying it.
        private func inMemoryRing() -> OpaquePointer? {
            guard engine.activeSession?.storage == .inMemory else { return nil }
            return engine.ringBuffer
        }

        private func releaseBufferHolds() {
            locked {
                if let reader = heldReader {
                    _ = emb_ring_buffer_release_reader_for_testing(reader)
                    heldReader = nil
                }
                if let buffer = resettingBuffer {
                    _ = emb_ring_buffer_set_resetting_for_testing(buffer, false)
                    resettingBuffer = nil
                }
            }
        }

        var holdsBuffer: Bool { locked { heldReader != nil || resettingBuffer != nil } }

        // MARK: - Running an op

        func execute(_ op: FuzzOp, thread: Int, index: Int) -> LogEntry {
            var fileName: String?
            var autoReleased = false
            let t0 = Self.now()
            tracker?.begin(thread: thread, index: index, op: op, t0: t0)
            defer { tracker?.end(thread: thread) }
            let before = Self.rawState()
            let tb = Self.now()
            let observed: Observed

            switch op {
            case let .start(config, storageArg, paused):
                let configuration = config.configuration
                let storage: ProfilingStorage
                switch storageArg {
                case .memory: storage = .inMemory
                case .newFile: storage = .file(directory: directory, sessionId: makeId())
                case let .reusedFile(k): storage = .file(directory: directory, sessionId: reusedId(k))
                }
                if case let .file(_, sessionId) = storage { fileName = ProfilingEngine.sessionFileName(for: sessionId) }
                // A hold must not outlive its buffer: release it before a start that could replace the buffer.
                if holdsBuffer {
                    let keepsBuffer =
                        storage == .inMemory && engine.activeSession?.storage == .inMemory
                        && engine.activeSession?.configuration.bufferCapacityBytes == configuration.bufferCapacityBytes
                    if !keepsBuffer {
                        releaseBufferHolds()
                        autoReleased = true
                    }
                }
                observed = Observed(engine.start(configuration: configuration, storage: storage, paused: paused))
                RaceHooks.disarmStartHook()
            case .stop:
                engine.stop()
                observed = .done
            case let .waitUntilInactive(arg):
                observed = .bool(engine.waitUntilInactive(timeout: arg.seconds))
            case .isActive:
                observed = .bool(engine.isActive)
            case .pause:
                observed = .bool(engine.pause())
            case .resume:
                observed = .bool(engine.resume())
            case .state:
                observed = .state(StateObs(engine.state))
            case .isCapturing:
                observed = .bool(engine.isCapturing)
            case let .retrieve(rangeArg):
                let now = Self.now()
                let low: UInt64
                let high: UInt64
                switch rangeArg {
                case .all: (low, high) = (0, .max)
                case .empty: (low, high) = (now, now - 1)
                case .future: (low, high) = (now + 3_600_000_000_000, .max)
                case .narrow: (low, high) = (now - min(now, 30_000_000), now)
                }
                let result = engine.retrieveSamples(from: low, through: high)
                if case let .success(samples, isComplete) = result {
                    observed = .retrieved(SampleSummary(samples, range: low <= high ? low...high : nil), isComplete: isComplete)
                } else {
                    observed = Observed(result, range: 0...0)
                }
            case .flush:
                observed = Observed(engine.flush())
            case .finalize:
                observed = Observed(engine.finalizeStorage())
            case .list:
                do {
                    let sessions = try engine.recoverableSessions(in: directory)
                    locked { lastListing = sessions }
                    observed = .listed(sessions.map { ListedFile(name: ProfilingEngine.sessionFileName(for: $0.sessionId), finalized: $0.status == .finalized) }.sorted())
                } catch RecoveryListError.busy {
                    observed = .listBusy
                } catch let RecoveryListError.ioError(code) {
                    observed = .listIOError(code)
                } catch {
                    observed = .listIOError(nil)
                }
            case let .recover(k):
                if let handle = handle(k) {
                    fileName = ProfilingEngine.sessionFileName(for: handle.sessionId)
                    observed = Observed(engine.recover(handle))
                } else {
                    observed = .noHandle
                }
            case let .delete(k):
                if let handle = handle(k) {
                    fileName = ProfilingEngine.sessionFileName(for: handle.sessionId)
                    observed = Observed(engine.delete(handle))
                } else {
                    observed = .noHandle
                }
            case .recoverAll:
                let handles = locked { lastListing }
                var results: [String: Observed] = [:]
                for handle in handles {
                    results[ProfilingEngine.sessionFileName(for: handle.sessionId)] = Observed(engine.recover(handle))
                }
                observed = .recoveredAll(results)
            case .holdNextWorker:
                RaceHooks.armHeldWorker()
                observed = .done
            case .releaseWorker:
                RaceHooks.releaseHeldWorker()
                observed = .done
            case let .armStartHook(action):
                RaceHooks.armStartHook(action)
                observed = .done
            case .holdReader:
                observed = locked {
                    guard heldReader == nil, let ring = inMemoryRing(), emb_ring_buffer_hold_reader_for_testing(ring) else { return .skipped }
                    heldReader = ring
                    return .done
                }
            case .releaseReader:
                observed = locked {
                    guard let reader = heldReader else { return .skipped }
                    _ = emb_ring_buffer_release_reader_for_testing(reader)
                    heldReader = nil
                    return .done
                }
            case .setResetting(true):
                observed = locked {
                    guard let ring = inMemoryRing(), emb_ring_buffer_set_resetting_for_testing(ring, true) else { return .skipped }
                    resettingBuffer = ring
                    return .done
                }
            case .setResetting(false):
                observed = locked {
                    guard let buffer = resettingBuffer else { return .skipped }
                    _ = emb_ring_buffer_set_resetting_for_testing(buffer, false)
                    resettingBuffer = nil
                    return .done
                }
            case .holdGate:
                if locked({ gateHeld }) {
                    observed = .skipped
                } else if engine.acquireBackingGate() {
                    locked { gateHeld = true }
                    observed = .done
                } else {
                    observed = .skipped
                }
            case .releaseGate:
                observed = locked {
                    guard gateHeld else { return .skipped }
                    engine.releaseBackingGate()
                    gateHeld = false
                    return .done
                }
            case .injectFault:
                emb_sampler_inject_fault_for_testing("s2 injected fault")
                locked { faultInjected = true }
                observed = .done
            case .releaseAll:
                releaseAll()
                observed = .done
            case let .pace(ms):
                // timed-wait: pacing is the op's purpose: it gives the worker time to sample, exit and be reaped.
                usleep(useconds_t(ms) * 1_000)
                observed = .done
            }

            let after = Self.rawState()
            let t1 = Self.now()
            return LogEntry(
                index: index, thread: thread, op: op, t0: t0, t1: t1, tb: tb, before: before, after: after,
                observed: observed, fileName: fileName, autoReleased: autoReleased)
        }

        /// Releases every hold: the hooks (and a held worker), the reader, the resetting flag and the gate.
        func releaseAll() {
            RaceHooks.clearAll()
            releaseBufferHolds()
            locked {
                if gateHeld {
                    engine.releaseBackingGate()
                    gateHeld = false
                }
            }
        }
    }

#endif
