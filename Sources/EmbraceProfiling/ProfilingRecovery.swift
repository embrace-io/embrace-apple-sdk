//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation

#if !os(watchOS)
    import EmbraceProfilingSampler
#endif

/// An opaque handle to one previous session's persisted profiling file, discovered via
/// ``ProfilingEngine/recoverableSessions(in:)``. Carries identifying metadata so the caller can decide
/// what to recover or delete without touching the underlying file directly. Recover it with
/// ``ProfilingEngine/recover(_:)`` and remove it with ``ProfilingEngine/delete(_:)``.
public struct RecoverableSession: Sendable, Equatable {
    /// What a cheap identity peek says about the file.
    public enum Status: Sendable {
        /// Has (or may have) un-reported samples — worth recovering.
        case recoverable
        /// Nothing to recover, safe to delete. Reached by a clean stop (`finalize`), and — because
        /// both write a 0 version marker — also by a crash mid-`reset`. Not a proof of normal shutdown.
        case finalized
    }

    /// The id the session was started with (its file name's stem).
    public let sessionId: ProfilingSessionID
    /// When the file was last written (its most recent sample or the finalize tombstone).
    public let lastModified: Date
    /// On-disk size in bytes.
    public let byteSize: Int
    /// Whether this session has data to recover or was cleanly finalized.
    public let status: Status

    /// The backing file. Internal so callers act through `recover(_:)`/`delete(_:)`, never the raw path.
    let url: URL
}

/// Why a ``RecoverableSession`` couldn't be parsed. Typed (rather than a flat string) so the caller can
/// choose an action per case: `corrupt` → safe to ``ProfilingEngine/delete(_:)``; `ioError` is often
/// transient (file still locked under data protection at boot, `EINTR`, `EIO`) → leave it and retry next
/// launch; `unsupportedVersion` → keep it for a future build that understands the format. Its
/// `description` is a human-readable one-liner for logs.
public enum RecoveryFailure: Hashable, Sendable, CustomStringConvertible {
    /// The file exists but isn't one of ours (magic mismatch).
    case notOurs
    /// Ours, but written by a newer format version this build doesn't understand, or under another
    /// page size or pointer size than this process has, or the C layer reported a status this build does
    /// not know. Not known to be damaged: keep it.
    case unsupportedVersion
    /// Ours and the right version, but failed structural validation.
    case corrupt
    /// A syscall (open/fstat/pread/mmap) failed; carries the causing `errno`, or `nil` if none was set.
    case ioError(errno: Int32?)

    public var description: String {
        switch self {
        case .notOurs: return "not an Embrace profiling file"
        case .unsupportedVersion: return "unsupported format version"
        case .corrupt: return "corrupt (failed validation)"
        case .ioError(let errno):
            return errno.map { "I/O error (errno \($0))" } ?? "I/O error"
        }
    }
}

/// Outcome of recovering a single ``RecoverableSession``.
public enum SessionRecoveryResult: Equatable, Sendable {
    /// Parsed successfully; the (possibly empty) samples for this session, oldest first. `isComplete` is
    /// `false` when the walk stopped at an untrustworthy record (torn, zeroed or garbage) before the end
    /// of the session's committed data, so the records after it were dropped; the samples here are still
    /// valid.
    ///
    /// `false` is not a crash signal. The writer seals each record before it advances the committed end,
    /// so a record a crash interrupted lies past that end and an ordinary crash reports `true`. `false`
    /// means damage inside the committed data, such as power loss with the control page written back
    /// ahead of the data pages, or corruption.
    case recovered(ProfilingResult, isComplete: Bool)
    /// The file was cleanly finalized — nothing to recover.
    case finalized
    /// The file could not be parsed. Carries a typed ``RecoveryFailure`` so callers can act on the cause.
    case unreadable(RecoveryFailure)
}

#if !os(watchOS)

    /// Per-file accumulator the C recovery callback writes into (a class so it can be mutated via the
    /// opaque `ctx` pointer from a non-capturing C function pointer).
    private final class FileSink {
        var samples: [ProfilingSample] = []
        var frames: [UInt] = []
    }

    private let recoverEmit: emb_profile_record_cb = { ctx, ts, state, flags, framesPtr, count in
        let sink = Unmanaged<FileSink>.fromOpaque(ctx!).takeUnretainedValue()
        let start = sink.frames.count
        if let framesPtr, count > 0 {
            sink.frames.append(contentsOf: UnsafeBufferPointer(start: framesPtr, count: Int(count)))
        }
        sink.samples.append(ProfilingSample(
            timestamp: ts,
            frameRange: start..<sink.frames.count,
            threadState: ThreadState(rawValue: state) ?? .unknown,
            flags: ProfilingSample.Flags(rawValue: flags)))
    }

    /// Map a C recovery status (+ threaded `errno`) to a typed ``RecoveryFailure``. Only called for the
    /// non-success, non-finalized statuses. A status this build does not know maps to `unsupportedVersion`,
    /// so the file is kept for a build that does rather than treated as safe to delete.
    private func recoveryFailure(_ status: emb_profile_recover_status_t, errno errnoValue: Int32)
        -> RecoveryFailure {
        switch status {
        case EMB_PROFILE_RECOVER_NOT_OURS: return .notOurs
        case EMB_PROFILE_RECOVER_CORRUPT: return .corrupt
        case EMB_PROFILE_RECOVER_IO_ERROR: return .ioError(errno: errnoValue == 0 ? nil : errnoValue)
        default: return .unsupportedVersion
        }
    }

#endif

extension ProfilingEngine {
    /// List previous sessions persisted in `directory` (the same directory passed to a file-backed
    /// `start`). **Cheap and read-only** — reads only file metadata + a 16-byte identity peek per file,
    /// never loading samples — so it's safe to call at launch. Skips the currently-active session's file,
    /// files whose name stem is not a ``ProfilingSessionID`` hex string, and anything that isn't one of
    /// ours. Returns handles sorted oldest-first by `lastModified`.
    ///
    /// Recover each with ``recover(_:)`` and remove it with ``delete(_:)`` (Embrace owns retention).
    public func recoverableSessions(in directory: URL) -> [RecoverableSession] {
        #if os(watchOS)
            return []
        #else
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
                return []
            }
            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
            guard let entries = try? fm.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: keys) else {
                return []
            }

            // Snapshot the active file name under the gate so we don't race start()/teardown.
            // If we can't acquire the gate we can't prove which file is live, so we must not risk
            // handing the caller the active session's file — bail conservatively (contention is
            // extremely rare and the caller can retry). A successful acquire with a nil name simply
            // means nothing is active, which is safe.
            guard acquireBackingGate() else { return [] }
            let activeName = activeSessionFileName
            releaseBackingGate()

            var sessions: [RecoverableSession] = []
            for url in entries
                where url.pathExtension == Self.sessionFileExtension && url.lastPathComponent != activeName {
                // Not a name the engine writes, so not a session file it can hand back.
                guard let sessionId = ProfilingSessionID(hexString: url.deletingPathExtension().lastPathComponent) else {
                    continue
                }
                let peek = url.path.withCString { emb_profile_peek($0) }
                let status: RecoverableSession.Status
                switch peek {
                case EMB_PROFILE_PEEK_RECOVERABLE: status = .recoverable
                case EMB_PROFILE_PEEK_FINALIZED: status = .finalized
                case EMB_PROFILE_PEEK_INDETERMINATE:
                    // Couldn't read the file this launch (e.g. still locked under data protection at
                    // boot, or a transient I/O error). It may be one of ours and recoverable — we just
                    // can't tell yet — so skip it this pass rather than misclassify it. It stays on disk
                    // (we never delete here) and is re-examined on the next launch. Kept distinct from
                    // NOT_OURS so retention/cleanup logic won't treat it as safe to delete.
                    continue
                default: continue  // not ours → skip
                }
                // `keys` were pre-fetched by contentsOfDirectory above, so this read hits the cache and
                // effectively only fails if the file vanished mid-enumeration — in which case the handle
                // is about to be useless anyway. The sentinels aren't neutral (`.distantPast` sorts to the
                // front of the oldest-first list below), so the values stay non-optional deliberately:
                // callers shouldn't have to unwrap for a case that doesn't meaningfully occur.
                let values = try? url.resourceValues(forKeys: Set(keys))
                sessions.append(RecoverableSession(
                    sessionId: sessionId,
                    lastModified: values?.contentModificationDate ?? .distantPast,
                    byteSize: values?.fileSize ?? 0,
                    status: status,
                    url: url))
            }
            return sessions.sorted { $0.lastModified < $1.lastModified }
        #endif
    }

    /// Recover one session's samples. **Read-only** — never writes, tombstones, or deletes the file.
    /// Runs synchronously; call it off the main thread. Recovering a `.finalized` handle returns
    /// ``SessionRecoveryResult/finalized``. A recovery that stopped at a damaged record before the end of
    /// the session's committed data still returns `.recovered`, with `isComplete` false. An ordinary
    /// crash does not cause that: see ``SessionRecoveryResult/recovered(_:isComplete:)``.
    ///
    /// On watchOS no handle can exist (``recoverableSessions(in:)`` lists none); this returns
    /// `.unreadable(.ioError(errno: ENOTSUP))` there.
    public func recover(_ session: RecoverableSession) -> SessionRecoveryResult {
        #if os(watchOS)
            return .unreadable(.ioError(errno: ENOTSUP))
        #else
            let sink = FileSink()
            var errnoOut: Int32 = 0
            var stoppedEarly = false
            let status = session.url.path.withCString { path in
                emb_profile_recover(path, recoverEmit, Unmanaged.passUnretained(sink).toOpaque(), &errnoOut, &stoppedEarly)
            }
            switch status {
            case EMB_PROFILE_RECOVER_OK:
                return .recovered(ProfilingResult(samples: sink.samples, frames: sink.frames), isComplete: !stoppedEarly)
            case EMB_PROFILE_RECOVER_FINALIZED:
                return .finalized
            default:
                return .unreadable(recoveryFailure(status, errno: errnoOut))
            }
        #endif
    }

    /// Delete a previous session's file (Embrace owns retention — call when you're done with it,
    /// whether recovered or finalized). Refuses to delete the currently-active session's file. Returns
    /// `true` if the file was removed.
    @discardableResult
    public func delete(_ session: RecoverableSession) -> Bool {
        #if os(watchOS)
            return false
        #else
            // Gate acquisition failure means we can't confirm the file isn't the live session, so
            // treat it as a hard "don't delete" rather than falling through to a nil active name
            // (which would let us delete the currently-active file — a data-loss bug).
            guard acquireBackingGate() else { return false }
            let activeName = activeSessionFileName
            releaseBackingGate()
            guard session.url.lastPathComponent != activeName else { return false }
            return (try? FileManager.default.removeItem(at: session.url)) != nil
        #endif
    }
}
