//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    @testable import EmbraceProfiling
    import EmbraceProfilingSampler
    import Foundation

    /// The sampler's C state, as `emb_sampler_get_state()` reads it.
    enum CState: Int, Codable, CaseIterable, CustomStringConvertible {
        case stopped = 1
        case running = 2
        case starting = 4
        case stopping = 8
        case zombie = 16
        case reaping = 32
        case faulted = 64

        /// The current state. A value the enum does not have is reported as nil, and fails the op.
        static func read() -> CState? {
            CState(rawValue: Int(emb_sampler_get_state().rawValue))
        }

        var description: String {
            switch self {
            case .stopped: return "STOPPED"
            case .running: return "RUNNING"
            case .starting: return "STARTING"
            case .stopping: return "STOPPING"
            case .zombie: return "ZOMBIE"
            case .reaping: return "REAPING"
            case .faulted: return "FAULTED"
            }
        }
    }

    /// A set of possible C states.
    struct CStates: Hashable, Codable, CustomStringConvertible {
        var rawValue: Int

        init(_ states: CState...) { rawValue = states.reduce(0) { $0 | $1.rawValue } }
        init(_ states: [CState]) { rawValue = states.reduce(0) { $0 | $1.rawValue } }

        static let all = CStates(CState.allCases)
        static let active = CStates(.starting, .running, .stopping)

        func has(_ state: CState) -> Bool { rawValue & state.rawValue != 0 }
        var isEmpty: Bool { rawValue == 0 }
        var members: [CState] { CState.allCases.filter { has($0) } }
        func union(_ other: CStates) -> CStates {
            var copy = self
            copy.rawValue |= other.rawValue
            return copy
        }
        func intersection(_ other: CStates) -> CStates {
            var copy = self
            copy.rawValue &= other.rawValue
            return copy
        }

        /// The states the worker can move these to by itself: STARTING -> RUNNING and STOPPING -> ZOMBIE.
        var closed: CStates {
            var result = self
            if has(.starting) { result = result.union(CStates(.running)) }
            if has(.stopping) { result = result.union(CStates(.zombie)) }
            return result
        }

        var description: String { "{" + members.map(\.description).joined(separator: ",") + "}" }
    }

    /// `ProfilingEngine.State`, as logged.
    enum StateObs: Codable, Hashable {
        case idle, starting, stopping, faulted
        case running(paused: Bool)

        init(_ state: ProfilingEngine.State) {
            switch state {
            case .idle: self = .idle
            case .starting: self = .starting
            case let .running(paused): self = .running(paused: paused)
            case .stopping: self = .stopping
            case .faulted: self = .faulted
            }
        }
    }

    /// An `ActiveSession`, as logged and compared: its configuration's tag, its storage (`memory` or the
    /// file name) and its `paused` argument.
    struct SessionDesc: Codable, Hashable, CustomStringConvertible {
        var config: String
        var storage: String
        var paused: Bool

        init(config: FuzzConfig, fileName: String?, paused: Bool) {
            self.config = config.rawValue
            self.storage = fileName ?? "memory"
            self.paused = paused
        }

        init(_ session: ProfilingEngine.ActiveSession) {
            config = FuzzConfig.matching(session.configuration)?.rawValue ?? "unknown(\(session.configuration))"
            switch session.storage {
            case .inMemory: storage = "memory"
            case let .file(_, sessionId): storage = ProfilingEngine.sessionFileName(for: sessionId)
            }
            paused = session.paused
        }

        var description: String { "\(config)/\(storage)/\(paused ? "paused" : "live")" }
    }

    /// What a retrieve or recover returned, reduced to what the checks need.
    struct SampleSummary: Codable, Hashable, CustomStringConvertible {
        var count: Int
        var minFrames: Int
        var maxFrames: Int
        /// Timestamps never go backwards.
        var ordered: Bool
        /// Every timestamp is inside the requested range (always true for a recover).
        var inRange: Bool

        init(count: Int, minFrames: Int, maxFrames: Int, ordered: Bool = true, inRange: Bool = true) {
            self.count = count
            self.minFrames = minFrames
            self.maxFrames = maxFrames
            self.ordered = ordered
            self.inRange = inRange
        }

        init(_ result: ProfilingResult, range: ClosedRange<UInt64>? = nil) {
            count = result.samples.count
            minFrames = result.samples.map(\.frames.count).min() ?? 0
            maxFrames = result.samples.map(\.frames.count).max() ?? 0
            var ordered = true
            var previous: UInt64 = 0
            for sample in result.samples {
                if sample.timestamp < previous { ordered = false }
                previous = sample.timestamp
            }
            self.ordered = ordered
            if let range {
                inRange = result.samples.allSatisfy { range.contains($0.timestamp) }
            } else {
                inRange = true
            }
        }

        var description: String {
            "\(count) samples, frames \(minFrames)...\(maxFrames)\(ordered ? "" : ", OUT OF ORDER")\(inRange ? "" : ", OUT OF RANGE")"
        }
    }

    struct ListedFile: Codable, Hashable, Comparable, CustomStringConvertible {
        var name: String
        var finalized: Bool

        static func < (lhs: ListedFile, rhs: ListedFile) -> Bool { lhs.name < rhs.name }
        var description: String { "\(name.prefix(8))…:\(finalized ? "finalized" : "recoverable")" }
    }

    /// What an op returned.
    indirect enum Observed: Codable, Hashable, CustomStringConvertible {
        // start
        case started
        case alreadyActive(SessionDesc)
        case startBusy
        case previousSessionStopping
        case configMismatch(SessionDesc)
        /// `.resourceAllocationFailed`, `.storageSetupFailed`, or `.samplerStartFailed(.noMemory /
        /// .threadCreateFailed)`: what a broken environment returns. S2 injects none, so the checkers treat it
        /// as a violation.
        case environmentFailure(String)
        /// `.samplerStartFailed(.invalidArguments)` or `(.noMainThread)`: never legal.
        case engineBug(String)
        case startFaulted
        case notSupported
        // pause, resume, isActive, isCapturing, waitUntilInactive
        case bool(Bool)
        case state(StateObs)
        // retrieve
        case retrieved(SampleSummary, isComplete: Bool)
        case retrieveBusy
        case notStarted
        case retrieveFaulted
        case corrupt
        // flush
        case flushed
        case flushNotFileBacked
        case flushBusy
        // finalize
        case finalized
        case finalizeNotFileBacked
        case stillActive
        case finalizeFaulted
        case finalizeBusy
        case writeFailed
        // recoverableSessions
        case listed([ListedFile])
        case listBusy
        case listIOError(Int32?)
        // recover
        case recovered(SampleSummary, isComplete: Bool)
        case recoverFinalized
        case unreadable(String)
        // delete
        case deleted
        case alreadyGone
        case isActiveSession
        case deleteBusy
        case deleteFailed(Int32)
        // recoverAll: each listed file's name and what recovering it returned
        case recoveredAll([String: Observed])
        /// A void op (stop, hooks, holds) that did what it says.
        case done
        /// A hold that did not apply (no in-memory buffer, already held, contended gate).
        case skipped
        /// recover or delete with no listing to pick a handle from.
        case noHandle

        init(_ result: ProfilingEngine.StartResult) {
            switch result {
            case .started: self = .started
            case let .alreadyActive(session): self = .alreadyActive(SessionDesc(session))
            case .busy: self = .startBusy
            case .previousSessionStopping: self = .previousSessionStopping
            case let .configMismatch(session): self = .configMismatch(SessionDesc(session))
            case let .resourceAllocationFailed(failure): self = .environmentFailure("resourceAllocationFailed(\(failure))")
            case let .storageSetupFailed(failure): self = .environmentFailure("storageSetupFailed(\(failure))")
            case let .samplerStartFailed(failure):
                switch failure {
                case .noMemory, .threadCreateFailed: self = .environmentFailure("samplerStartFailed(\(failure))")
                case .invalidArguments, .noMainThread: self = .engineBug("samplerStartFailed(\(failure))")
                }
            case .faulted: self = .startFaulted
            case .notSupported: self = .notSupported
            }
        }

        init(_ result: ProfilingEngine.RetrieveResult, range: ClosedRange<UInt64>) {
            switch result {
            case let .success(samples, isComplete): self = .retrieved(SampleSummary(samples, range: range), isComplete: isComplete)
            case .busy: self = .retrieveBusy
            case .notStarted: self = .notStarted
            case .faulted: self = .retrieveFaulted
            case .corrupt: self = .corrupt
            }
        }

        init(_ result: ProfilingEngine.FlushResult) {
            switch result {
            case .flushed: self = .flushed
            case .notFileBacked: self = .flushNotFileBacked
            case .busy: self = .flushBusy
            }
        }

        init(_ result: ProfilingEngine.FinalizeResult) {
            switch result {
            case .finalized: self = .finalized
            case .notFileBacked: self = .finalizeNotFileBacked
            case .stillActive: self = .stillActive
            case .faulted: self = .finalizeFaulted
            case .busy: self = .finalizeBusy
            case .writeFailed: self = .writeFailed
            }
        }

        init(_ result: SessionRecoveryResult) {
            switch result {
            case let .recovered(samples, isComplete): self = .recovered(SampleSummary(samples), isComplete: isComplete)
            case .finalized: self = .recoverFinalized
            case let .unreadable(failure): self = .unreadable("\(failure)")
            }
        }

        init(_ result: DeleteResult) {
            switch result {
            case .deleted: self = .deleted
            case .alreadyGone: self = .alreadyGone
            case .isActiveSession: self = .isActiveSession
            case .busy: self = .deleteBusy
            case let .failed(code): self = .deleteFailed(code)
            }
        }

        var isBusy: Bool {
            switch self {
            case .startBusy, .retrieveBusy, .flushBusy, .finalizeBusy, .listBusy, .deleteBusy: return true
            default: return false
            }
        }

        var description: String {
            switch self {
            case let .alreadyActive(session): return ".alreadyActive(\(session))"
            case let .configMismatch(session): return ".configMismatch(\(session))"
            case let .environmentFailure(text): return ".environmentFailure(\(text))"
            case let .engineBug(text): return ".engineBug(\(text))"
            case let .bool(value): return "\(value)"
            case let .state(state): return ".state(\(state))"
            case let .retrieved(summary, isComplete): return ".retrieved(\(summary), isComplete: \(isComplete))"
            case let .listed(files): return ".listed(\(files))"
            case let .listIOError(code): return ".listIOError(\(code.map(String.init) ?? "nil"))"
            case let .recovered(summary, isComplete): return ".recovered(\(summary), isComplete: \(isComplete))"
            case let .unreadable(text): return ".unreadable(\(text))"
            case let .deleteFailed(code): return ".deleteFailed(\(code))"
            case let .recoveredAll(map):
                return ".recoveredAll(" + map.keys.sorted().map { "\($0.prefix(8))…: \(map[$0]!)" }.joined(separator: ", ") + ")"
            case .started: return ".started"
            case .startBusy: return ".startBusy"
            case .previousSessionStopping: return ".previousSessionStopping"
            case .startFaulted: return ".startFaulted"
            case .notSupported: return ".notSupported"
            case .retrieveBusy: return ".retrieveBusy"
            case .notStarted: return ".notStarted"
            case .retrieveFaulted: return ".retrieveFaulted"
            case .corrupt: return ".corrupt"
            case .flushed: return ".flushed"
            case .flushNotFileBacked: return ".flushNotFileBacked"
            case .flushBusy: return ".flushBusy"
            case .finalized: return ".finalized"
            case .finalizeNotFileBacked: return ".finalizeNotFileBacked"
            case .stillActive: return ".stillActive"
            case .finalizeFaulted: return ".finalizeFaulted"
            case .finalizeBusy: return ".finalizeBusy"
            case .writeFailed: return ".writeFailed"
            case .listBusy: return ".listBusy"
            case .recoverFinalized: return ".recoverFinalized"
            case .deleted: return ".deleted"
            case .alreadyGone: return ".alreadyGone"
            case .isActiveSession: return ".isActiveSession"
            case .deleteBusy: return ".deleteBusy"
            case .done: return ".done"
            case .skipped: return ".skipped"
            case .noHandle: return ".noHandle"
            }
        }
    }

#endif
