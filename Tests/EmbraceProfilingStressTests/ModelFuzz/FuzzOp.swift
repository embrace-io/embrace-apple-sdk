//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    @testable import EmbraceProfiling
    import Foundation

    /// How a sequence's ops reach the engine.
    enum FuzzMode: String, Codable {
        /// One op thread; the main thread pumps its run loop so the sampler has a live thread to suspend.
        case serial
        /// 2 to 4 op threads passing one token, so one op runs at a time in a seeded order.
        case token
        /// 2 to 4 op threads, unsynchronised. Checked against the overlapping ops' transitions only.
        case free
    }

    /// The configurations a `start` draws from. A, C and D share the 10 ms interval; C caps frames at 3; D is
    /// A with a larger buffer, the same C-comparable configuration on a different capacity.
    enum FuzzConfig: String, Codable, CaseIterable {
        case a, b, c, d

        var configuration: ProfilingConfiguration {
            switch self {
            case .a: return try! ProfilingConfiguration(samplingIntervalMs: 10, maxFramesPerSample: 500, bufferCapacityBytes: 131_073)
            case .b: return try! ProfilingConfiguration(samplingIntervalMs: 20, maxFramesPerSample: 500, bufferCapacityBytes: 131_073)
            case .c: return try! ProfilingConfiguration(samplingIntervalMs: 10, maxFramesPerSample: 3, bufferCapacityBytes: 131_073)
            case .d: return try! ProfilingConfiguration(samplingIntervalMs: 10, maxFramesPerSample: 500, bufferCapacityBytes: 262_144)
            }
        }

        static func matching(_ configuration: ProfilingConfiguration) -> FuzzConfig? {
            allCases.first { $0.configuration == configuration }
        }
    }

    enum StorageArg: Codable, Hashable {
        case memory
        /// A file with a session id this sequence has not used.
        case newFile
        /// A file with the (k mod count)-th id this sequence has used, or a new one if none yet.
        case reusedFile(UInt8)
    }

    enum WaitArg: String, Codable {
        case zero, oneMs, fiftyMs
        /// Only the quiescence check uses it.
        case fiveSeconds

        var seconds: TimeInterval {
            switch self {
            case .zero: return 0
            case .oneMs: return 0.001
            case .fiftyMs: return 0.05
            case .fiveSeconds: return 5
            }
        }
    }

    enum RangeArg: String, Codable {
        /// `0 ... .max`.
        case all
        /// `now ... now - 1`: start after end.
        case empty
        /// `now + 1 h ... .max`.
        case future
        /// The last 30 ms.
        case narrow
    }

    /// What the start-entry hook does when the next `emb_sampler_start` reaches it, with the gate held.
    enum StartHookAction: Codable, Hashable {
        case sleepMicros(UInt32)
        /// Releases a held worker, then waits (at most 50 ms) for the sampler to reach ZOMBIE.
        case waitForZombie
        /// Calls `emb_sampler_is_active()`, which reaps an exited worker.
        case pollIsActive
        case stop
    }

    /// One call the fuzz makes. Arguments are symbolic (an id or handle index, not a path), so a
    /// sequence replays the same way on any run.
    enum FuzzOp: Codable, Hashable {
        case start(FuzzConfig, StorageArg, paused: Bool)
        case stop
        case waitUntilInactive(WaitArg)
        case isActive
        case pause
        case resume
        case state
        case isCapturing
        case retrieve(RangeArg)
        case flush
        case finalize
        case list
        case recover(UInt8)
        case delete(UInt8)
        case holdNextWorker
        case releaseWorker
        case armStartHook(StartHookAction)
        case holdReader
        case releaseReader
        case setResetting(Bool)
        case holdGate
        case releaseGate
        case injectFault
        /// Not an engine call: the op thread sleeps this many milliseconds, so the worker samples, exits
        /// and gets reaped between calls instead of every call landing within microseconds of the last.
        case pace(UInt8)
        /// Quiescence only: releases every hold the sequence left (worker, reader, resetting, gate, hooks).
        case releaseAll
        /// Quiescence only: recovers every handle of the last listing.
        case recoverAll

        /// The op's name, for failure classes and the observer.
        var kind: String {
            switch self {
            case .start: return "start"
            case .stop: return "stop"
            case .waitUntilInactive: return "waitUntilInactive"
            case .isActive: return "isActive"
            case .pause: return "pause"
            case .resume: return "resume"
            case .state: return "state"
            case .isCapturing: return "isCapturing"
            case .retrieve: return "retrieve"
            case .flush: return "flush"
            case .finalize: return "finalize"
            case .list: return "list"
            case .recover: return "recover"
            case .delete: return "delete"
            case .holdNextWorker: return "holdNextWorker"
            case .releaseWorker: return "releaseWorker"
            case .armStartHook: return "armStartHook"
            case .holdReader: return "holdReader"
            case .releaseReader: return "releaseReader"
            case .setResetting: return "setResetting"
            case .holdGate: return "holdGate"
            case .releaseGate: return "releaseGate"
            case .injectFault: return "injectFault"
            case .pace: return "pace"
            case .releaseAll: return "releaseAll"
            case .recoverAll: return "recoverAll"
            }
        }

        /// Whether the op takes the engine's gate, so that it can make an overlapping gated op `.busy`.
        var isGated: Bool {
            switch self {
            case .start, .retrieve, .flush, .finalize, .list, .delete, .holdGate, .recoverAll: return true
            default: return false
            }
        }

        /// The op as Swift source, for pasting a shrunk sequence into a regression test.
        var swiftLiteral: String {
            switch self {
            case let .start(config, storage, paused):
                let storageText: String
                switch storage {
                case .memory: storageText = ".memory"
                case .newFile: storageText = ".newFile"
                case let .reusedFile(k): storageText = ".reusedFile(\(k))"
                }
                return ".start(.\(config.rawValue), \(storageText), paused: \(paused))"
            case let .waitUntilInactive(arg): return ".waitUntilInactive(.\(arg.rawValue))"
            case let .retrieve(arg): return ".retrieve(.\(arg.rawValue))"
            case let .recover(k): return ".recover(\(k))"
            case let .delete(k): return ".delete(\(k))"
            case let .setResetting(value): return ".setResetting(\(value))"
            case let .pace(ms): return ".pace(\(ms))"
            case let .armStartHook(action):
                switch action {
                case let .sleepMicros(us): return ".armStartHook(.sleepMicros(\(us)))"
                case .waitForZombie: return ".armStartHook(.waitForZombie)"
                case .pollIsActive: return ".armStartHook(.pollIsActive)"
                case .stop: return ".armStartHook(.stop)"
                }
            default: return "." + kind
            }
        }
    }

    extension Array where Element == FuzzOp {
        var swiftLiteral: String {
            "[\n" + map { "    " + $0.swiftLiteral }.joined(separator: ",\n") + "\n]"
        }
    }

    /// Which ops a test case draws, and how often.
    struct FuzzProfile {
        var name: String
        var hooks: Bool
        /// The share, out of 100, of starts that are file-backed (split 3 to 2 between new and reused ids).
        var filePercent: UInt64
        /// Configurations a start draws from.
        var configs: [FuzzConfig] = FuzzConfig.allCases
        /// Whether reader holds, resetting and gate holds are in the mix (never in free mode: a hold on a
        /// buffer another thread can tear down would be a use after free).
        var bufferHolds: Bool

        static let serialNoHooks = FuzzProfile(name: "serialNoHooks", hooks: false, filePercent: 40, bufferHolds: false)
        static let serialHooks = FuzzProfile(name: "serialHooks", hooks: true, filePercent: 40, bufferHolds: true)
        static let tokenHooks = FuzzProfile(name: "tokenHooks", hooks: true, filePercent: 40, bufferHolds: true)
        static let free = FuzzProfile(name: "free", hooks: false, filePercent: 40, configs: [.a, .c, .d], bufferHolds: false)
        static let fileHeavy = FuzzProfile(name: "fileHeavy", hooks: true, filePercent: 70, bufferHolds: true)

        static let freeSafeSuffix = "-freeSafe"

        /// The profile without what is unsafe on free threads: hooks (global, one-shot, and the fault tail's
        /// `emb_sampler_inject_fault_for_testing` is not thread-safe either) and buffer holds (a hold on a
        /// buffer another thread can tear down is a use after free). For `EMBRACE_S2_MODE=free`.
        var freeSafe: FuzzProfile {
            guard hooks || bufferHolds else { return self }
            var profile = self
            profile.name += Self.freeSafeSuffix
            profile.hooks = false
            profile.bufferHolds = false
            return profile
        }

        private struct Weighted {
            let weight: UInt64
            let make: (inout SplitMix64) -> FuzzOp
        }

        private var table: [Weighted] {
            var rows: [Weighted] = [
                Weighted(weight: 20) { rng in self.drawStart(&rng) },
                Weighted(weight: 10) { _ in .stop },
                Weighted(weight: 8) { rng in .waitUntilInactive([WaitArg.zero, .oneMs, .fiftyMs][Int(rng.next(below: 3))]) },
                Weighted(weight: 8) { _ in .isActive },
                Weighted(weight: 8) { _ in .pause },
                Weighted(weight: 8) { _ in .resume },
                Weighted(weight: 3) { _ in .state },
                Weighted(weight: 3) { _ in .isCapturing },
                Weighted(weight: 10) { rng in .retrieve([RangeArg.all, .empty, .future, .narrow][Int(rng.next(below: 4))]) },
                Weighted(weight: 4) { _ in .flush },
                Weighted(weight: 6) { _ in .finalize },
                Weighted(weight: 4) { _ in .list },
                Weighted(weight: 4) { rng in .recover(UInt8(truncatingIfNeeded: rng.next())) },
                Weighted(weight: 3) { rng in .delete(UInt8(truncatingIfNeeded: rng.next())) },
                Weighted(weight: 10) { rng in .pace(UInt8(1 + rng.next(below: 25))) }
            ]
            if hooks {
                rows += [
                    Weighted(weight: 3) { _ in .holdNextWorker },
                    Weighted(weight: 3) { _ in .releaseWorker },
                    Weighted(weight: 4) { rng in .armStartHook(Self.drawHookAction(&rng)) }
                ]
            }
            if bufferHolds {
                rows += [
                    Weighted(weight: 2) { _ in .holdReader },
                    Weighted(weight: 2) { _ in .releaseReader },
                    Weighted(weight: 2) { rng in .setResetting(rng.next(below: 2) == 0) },
                    Weighted(weight: 1) { _ in .holdGate }
                ]
            }
            return rows
        }

        private func drawStart(_ rng: inout SplitMix64) -> FuzzOp {
            let config = configs[Int(rng.next(below: UInt64(configs.count)))]
            let storage: StorageArg
            let roll = rng.next(below: 100)
            if roll >= filePercent {
                storage = .memory
            } else if roll < filePercent * 3 / 5 {
                storage = .newFile
            } else {
                storage = .reusedFile(UInt8(truncatingIfNeeded: rng.next()))
            }
            return .start(config, storage, paused: rng.next(below: 2) == 0)
        }

        private static func drawHookAction(_ rng: inout SplitMix64) -> StartHookAction {
            switch rng.next(below: 4) {
            case 0: return .sleepMicros([50, 500, 5_000, 15_000][Int(rng.next(below: 4))])
            case 1: return .waitForZombie
            case 2: return .pollIsActive
            default: return .stop
            }
        }

        /// `count` ops for one thread. A gate hold is followed by its release within two ops, so a held gate
        /// makes a few calls `.busy` rather than the rest of the sequence.
        func draw(count: Int, rng: inout SplitMix64) -> [FuzzOp] {
            let rows = table
            let total = rows.reduce(0) { $0 + $1.weight }
            var ops: [FuzzOp] = []
            var releaseGateIn: Int?
            while ops.count < count {
                if let remaining = releaseGateIn {
                    if remaining == 0 {
                        ops.append(.releaseGate)
                        releaseGateIn = nil
                        continue
                    }
                    releaseGateIn = remaining - 1
                }
                var roll = rng.next(below: total)
                for row in rows {
                    if roll < row.weight {
                        let op = row.make(&rng)
                        ops.append(op)
                        if op == .holdGate, releaseGateIn == nil { releaseGateIn = Int(rng.next(below: 2)) + 1 }
                        break
                    }
                    roll -= row.weight
                }
            }
            if releaseGateIn != nil { ops.append(.releaseGate) }
            return ops
        }

        /// The fault tail: `injectFault`, then a few ops that all meet the FAULTED column.
        func drawFaultTail(rng: inout SplitMix64) -> [FuzzOp] {
            [.injectFault] + draw(count: 10 + Int(rng.next(below: 20)), rng: &rng)
        }
    }

#endif
