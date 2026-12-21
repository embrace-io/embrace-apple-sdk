//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import EmbraceProfilingTestSupportSwift
    import Foundation
    import XCTest

    @testable import EmbraceProfiling

    /// Integration tests for the file-backed engine path + recovery (Step 6).
    final class ProfilingEngineFileBackedTests: XCTestCase {
        private var dir: URL!

        override func setUp() {
            super.setUp()
            ProfilingEngine.shared.resetForTesting()
            dir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("embprof-engine-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        override func tearDown() {
            ProfilingEngine.shared.resetForTesting()
            if let dir { try? FileManager.default.removeItem(at: dir) }
            super.tearDown()
        }

        /// The session id every store built directly here records (required: 16 bytes, never NULL).
        private let storeSessionId = [UInt8](repeating: 0, count: 16)

        /// A session id whose 16 bytes are all `byte`, so its file name is that byte's two hex digits 16 times.
        private func sessionID(_ byte: UInt8) -> ProfilingSessionID {
            ProfilingSessionID(hexString: String(repeating: String(format: "%02x", byte), count: 16))!
        }

        /// The session file a file-backed start with `id` creates in `dir`.
        private func path(of id: ProfilingSessionID) -> String {
            dir.appendingPathComponent(ProfilingEngine.sessionFileName(for: id)).path
        }

        /// CLOCK_MONOTONIC_RAW now. Recovery stops at a record older than the file's creation time, so a
        /// record written to a store must carry a timestamp taken after the store was created.
        private func nowNs() -> UInt64 {
            clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        }

        /// Build a "crashed previous session" file directly via the C store API: records written, then
        /// destroyed WITHOUT finalize, so format_version stays 1 (exactly what a crash leaves behind).
        /// `ts` is an offset from the moment the store was created.
        private func makeCrashedSessionFile(id: ProfilingSessionID, frames: [UInt], ts: UInt64, flags: UInt8 = 0) {
            let path = self.path(of: id)
            var err: Int32 = 0
            guard let store = emb_profile_store_create(path, 256 * 1024, storeSessionId, &err, nil) else {
                return XCTFail("store create failed, errno=\(err)")
            }
            let buf = emb_profile_store_buffer(store)
            let base = nowNs()
            frames.withUnsafeBufferPointer { fb in
                _ = emb_ring_buffer_write(buf, base + ts, fb.baseAddress, fb.count, 1 /* running */, flags)
            }
            emb_profile_store_destroy(store)
        }

        func test_recoverableSessions_listsCrashedSession_thenRecover() throws {
            let id = sessionID(0xAB)
            makeCrashedSessionFile(id: id, frames: [0x11, 0x22], ts: 100)

            let sessions = try ProfilingEngine.shared.recoverableSessions(in: dir)
            XCTAssertEqual(sessions.count, 1)
            let handle = try! XCTUnwrap(sessions.first)
            XCTAssertEqual(handle.sessionId, id)
            XCTAssertEqual(handle.status, .recoverable)
            XCTAssertGreaterThan(handle.byteSize, 0)

            let recovery = ProfilingEngine.shared.recover(handle)
            guard case let .recovered(result, _) = recovery else {
                return XCTFail("expected .recovered, got \(recovery)")
            }
            XCTAssertEqual(result.samples.count, 1)
            XCTAssertEqual(result.samples[0].threadState, .running)
            XCTAssertEqual(Array(result.frames), [0x11, 0x22])
        }

        /// Two 1-frame records written through the C store API, then destroyed without finalize: rec0 at
        /// data byte 0 and rec1 at byte 24 (a 16-byte header plus one 8-byte frame), seq at offset 0 of each.
        /// Their timestamps are `base + 100` and `base + 200`, with `base` taken after the store's creation.
        private func makeTwoRecordCrashedSessionFile(id: ProfilingSessionID) -> (path: String, base: UInt64) {
            let path = self.path(of: id)
            var err: Int32 = 0
            guard let store = emb_profile_store_create(path, 256 * 1024, storeSessionId, &err, nil) else {
                XCTFail("store create failed, errno=\(err)")
                return (path, 0)
            }
            let buf = emb_profile_store_buffer(store)
            let base = nowNs()
            for (ts, frame) in [(base + 100, UInt(0xAB)), (base + 200, UInt(0xCD))] {
                [frame].withUnsafeBufferPointer { fb in
                    _ = emb_ring_buffer_write(buf, ts, fb.baseAddress, fb.count, 1 /* running */, 0)
                }
            }
            emb_profile_store_destroy(store)
            return (path, base)
        }

        func test_recover_cleanFile_isComplete() {
            _ = makeTwoRecordCrashedSessionFile(id: sessionID(0xC1))
            let handle = try! XCTUnwrap(ProfilingEngine.shared.recoverableSessions(in: dir).first)

            guard case let .recovered(result, isComplete) = ProfilingEngine.shared.recover(handle) else {
                return XCTFail("expected .recovered")
            }
            XCTAssertEqual(result.samples.count, 2)
            XCTAssertTrue(isComplete, "every committed record was read")
        }

        /// A torn final record (odd seq: the writer died mid-record) stops the walk before write_pos. The
        /// records before it come back as `.recovered`, flagged as incomplete.
        func test_recover_tornTail_isNotComplete() throws {
            let (path, base) = makeTwoRecordCrashedSessionFile(id: sessionID(0x70))
            let fh = try XCTUnwrap(FileHandle(forUpdatingAtPath: path))
            try fh.seek(toOffset: 24)  // rec1's seq
            fh.write(withUnsafeBytes(of: UInt32(3).littleEndian) { Data($0) })
            try fh.close()

            let handle = try XCTUnwrap(ProfilingEngine.shared.recoverableSessions(in: dir).first)
            guard case let .recovered(result, isComplete) = ProfilingEngine.shared.recover(handle) else {
                return XCTFail("expected .recovered")
            }
            XCTAssertEqual(result.samples.count, 1, "the walk stops at the torn second record")
            XCTAssertEqual(result.samples[0].timestamp, base + 100)
            XCTAssertFalse(isComplete, "the torn record was before write_pos")
        }

        func test_recover_exposesRecordFlags() {
            makeCrashedSessionFile(id: sessionID(0xF1), frames: [0x11], ts: 100,
                                   flags: UInt8(EMB_RECORD_FLAG_TRUNCATED | EMB_RECORD_FLAG_IDLE))
            let handle = try! XCTUnwrap(ProfilingEngine.shared.recoverableSessions(in: dir).first)

            guard case let .recovered(result, _) = ProfilingEngine.shared.recover(handle) else {
                return XCTFail("expected .recovered")
            }
            XCTAssertEqual(result.samples.count, 1)
            XCTAssertEqual(result.samples[0].flags, [.truncated, .idle])
        }

        /// End-to-end: a real I/O failure (permission denied) at recovery time must surface as a typed
        /// `.ioError` carrying the causing `errno`, not collapse to an opaque failure.
        func test_recover_permissionDenied_surfacesTypedIOError() throws {
            try XCTSkipIf(getuid() == 0, "root bypasses file permission checks")
            makeCrashedSessionFile(id: sessionID(0x0E), frames: [0x11], ts: 100)
            let handle = try XCTUnwrap(ProfilingEngine.shared.recoverableSessions(in: dir).first)

            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: handle.url.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: handle.url.path) }

            guard case let .unreadable(failure) = ProfilingEngine.shared.recover(handle) else {
                return XCTFail("expected .unreadable for a permission-denied file")
            }
            guard case let .ioError(errno) = failure else {
                return XCTFail("expected .ioError, got \(failure)")
            }
            XCTAssertNotNil(errno, "ioError should carry the causing errno")
            XCTAssertNotEqual(errno, 0)
        }

        func test_recoverableSessions_listsFinalizedFileAsFinalized() {
            // A finalized (cleanly-stopped) file: listed with .finalized status, recover → .finalized.
            let path = self.path(of: sessionID(0xCD))
            var err: Int32 = 0
            let store = try! XCTUnwrap(emb_profile_store_create(path, 256 * 1024, storeSessionId, &err, nil))
            [0x11 as UInt].withUnsafeBufferPointer {
                _ = emb_ring_buffer_write(emb_profile_store_buffer(store), 100, $0.baseAddress, 1, 1, 0)
            }
            emb_profile_store_finalize(store)  // version-0 tombstone
            emb_profile_store_destroy(store)

            let handle = try! XCTUnwrap(ProfilingEngine.shared.recoverableSessions(in: dir).first)
            XCTAssertEqual(handle.status, .finalized)
            guard case .finalized = ProfilingEngine.shared.recover(handle) else {
                return XCTFail("finalized file should recover as .finalized")
            }
        }

        func test_recoverableSessions_missingDirectory_returnsEmpty() {
            let missing = dir.appendingPathComponent("does-not-exist", isDirectory: true)
            XCTAssertTrue(try ProfilingEngine.shared.recoverableSessions(in: missing).isEmpty)
        }

        func test_recoverableSessions_emptyDirectory_returnsEmpty() {
            XCTAssertTrue(try ProfilingEngine.shared.recoverableSessions(in: dir).isEmpty)
        }

        /// A path that exists but is not a directory is an error, unlike a missing directory.
        func test_recoverableSessions_pathIsAFile_throwsNotADirectory() throws {
            let file = dir.appendingPathComponent("plain-file")
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data([1])))

            XCTAssertThrowsError(try ProfilingEngine.shared.recoverableSessions(in: file)) { error in
                XCTAssertEqual(error as? RecoveryListError, .ioError(errno: ENOTDIR))
            }
        }

        /// A file-backed start killed between creating its file and writing the identity leaves an empty or
        /// zero-filled session file. The listing returns both as finalized, so the host deletes them, and
        /// delete removes them; before, they were skipped as not ours and stayed on disk forever.
        func test_recoverableSessions_listsInterruptedCreatesAsFinalizedAndDeletesThem() throws {
            let empty = sessionID(0x71), zeroed = sessionID(0x72), foreign = sessionID(0x73)
            XCTAssertTrue(FileManager.default.createFile(atPath: path(of: empty), contents: Data()))
            XCTAssertTrue(FileManager.default.createFile(atPath: path(of: zeroed), contents: Data(count: 64 * 1024)))
            XCTAssertTrue(FileManager.default.createFile(atPath: path(of: foreign),
                                                         contents: Data(repeating: 0xAB, count: 64 * 1024)))

            let listed = try ProfilingEngine.shared.recoverableSessions(in: dir)
            XCTAssertEqual(Set(listed.map(\.sessionId)), [empty, zeroed], "a file with a foreign identity stays unlisted")
            XCTAssertTrue(listed.allSatisfy { $0.status == .finalized })
            for session in listed {
                XCTAssertEqual(ProfilingEngine.shared.recover(session), .finalized)
                XCTAssertEqual(ProfilingEngine.shared.delete(session), .deleted)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: path(of: empty)))
            XCTAssertFalse(FileManager.default.fileExists(atPath: path(of: zeroed)))
        }

        /// The listing hands back only files the engine could have written: a stem that is not a session
        /// id's 32 hex digits is skipped even when the file itself is a valid crashed session.
        func test_recoverableSessions_skipsFileWhoseStemIsNotASessionID() throws {
            makeCrashedSessionFile(id: sessionID(0x5E), frames: [0x1], ts: 1)
            try FileManager.default.moveItem(atPath: path(of: sessionID(0x5E)),
                                             toPath: dir.appendingPathComponent("not-an-id.embprof").path)

            XCTAssertTrue(try ProfilingEngine.shared.recoverableSessions(in: dir).isEmpty)
        }

        func test_delete_removesSessionFile() {
            makeCrashedSessionFile(id: sessionID(0xDE), frames: [0x1], ts: 1)
            let handle = try! XCTUnwrap(ProfilingEngine.shared.recoverableSessions(in: dir).first)

            XCTAssertEqual(ProfilingEngine.shared.delete(handle), .deleted)
            XCTAssertFalse(FileManager.default.fileExists(atPath: handle.url.path))
            XCTAssertTrue(try ProfilingEngine.shared.recoverableSessions(in: dir).isEmpty)

            // A second delete of the same handle finds nothing to remove.
            XCTAssertEqual(ProfilingEngine.shared.delete(handle), .alreadyGone)
        }

        func test_fileBackedStart_writeRetrieve_andFinalize() {
            let engine = ProfilingEngine.shared
            let sid = sessionID(0xCD)

            let r = engine.start(storage: .file(directory: dir, sessionId: sid), paused: true)
            XCTAssertEqual(r, .started)

            // paused → the worker isn't writing, so a direct test write is race-free.
            XCTAssertTrue(engine.writeSampleForTesting(timestamp: 100, frames: [0xAA], threadState: 3 /* waiting */))

            guard case let .success(pr, _) = engine.retrieveSamples(from: 0, through: .max) else {
                return XCTFail("retrieve failed")
            }
            XCTAssertEqual(pr.samples.count, 1)
            XCTAssertEqual(pr.samples[0].threadState, .waiting)
            XCTAssertEqual(Array(pr.frames), [0xAA])

            // The session's file exists under the injected directory, named after the session id.
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(sid.hexString + ".embprof").path))

            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))
            XCTAssertEqual(engine.finalizeStorage(), .finalized)  // clean stop → version-0 tombstone
        }

        /// finalizeStorage() must refuse to tombstone while the worker is still active — otherwise the
        /// version-0 marker would make recovery discard the whole (not-yet-drained) file. We start a
        /// file-backed (paused, so still active) session with a sample, call finalizeStorage() while
        /// active, then tear down without finalizing and confirm the session is STILL recoverable —
        /// proving the call was a no-op. (Without the guard, recovery would return FINALIZED instead.)
        func test_finalizeStorage_whileActive_isNoOp_sessionStaysRecoverable() {
            let engine = ProfilingEngine.shared
            let sid = sessionID(0x5A)

            XCTAssertEqual(engine.start(storage: .file(directory: dir, sessionId: sid), paused: true), .started)
            XCTAssertTrue(engine.writeSampleForTesting(timestamp: nowNs(), frames: [0xAA], threadState: 1))
            XCTAssertTrue(engine.isActive)

            XCTAssertEqual(engine.finalizeStorage(), .stillActive)  // active → must leave the session recoverable

            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))
            engine.resetForTesting()  // tears down the store (file persists, NOT finalized), clears active name

            // Still recoverable (version 1) → finalize while active was a no-op. Were it not, the file
            // would be tombstoned (.finalized) and recover would return nothing.
            let handle = try! XCTUnwrap(engine.recoverableSessions(in: dir).first)
            XCTAssertEqual(handle.status, .recoverable)
            guard case let .recovered(result, _) = engine.recover(handle) else {
                return XCTFail("session should still be recoverable; finalize while active must be a no-op")
            }
            XCTAssertEqual(result.samples.count, 1)
        }

        /// After a fault, `retrieveSamples` returns `.faulted`, so nobody has read the session's samples.
        /// finalizeStorage() must therefore leave the file alone (version 1) for recovery next launch,
        /// even though isActive is false in FAULTED.
        ///
        /// The session is stopped and its worker reaped before the fault is injected. Injecting it into a
        /// live worker would leak that worker past resetForTesting(), where it would wake into the next
        /// test's state machine; what finalizeStorage() sees (FAULTED, no worker, store mapped) is the same.
        func test_finalizeStorage_afterFault_isNoOp_sessionStaysRecoverable() {
            let engine = ProfilingEngine.shared
            let sid = sessionID(0xFA)

            XCTAssertEqual(engine.start(storage: .file(directory: dir, sessionId: sid), paused: true), .started)
            XCTAssertTrue(engine.writeSampleForTesting(timestamp: nowNs(), frames: [0xAA], threadState: 1))

            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))

            emb_sampler_inject_fault_for_testing("finalize after fault")
            XCTAssertEqual(engine.state, .faulted(reason: "finalize after fault"))
            guard case .faulted = engine.retrieveSamples(from: 0, through: .max) else {
                return XCTFail("a faulted engine should refuse to retrieve")
            }

            XCTAssertEqual(engine.finalizeStorage(), .faulted)  // faulted → must leave the session recoverable
            engine.resetForTesting()  // tears down the store (file persists), clears the fault and active name

            let handle = try! XCTUnwrap(engine.recoverableSessions(in: dir).first)
            XCTAssertEqual(handle.status, .recoverable)
            guard case let .recovered(result, _) = engine.recover(handle) else {
                return XCTFail("session should still be recoverable; finalize after a fault must be a no-op")
            }
            XCTAssertEqual(result.samples.count, 1)
            XCTAssertEqual(Array(result.frames), [0xAA])
        }

        /// `start` while the previous session is still stopping reports `.previousSessionStopping`, never
        /// `.alreadyActive`, and does not create the caller's file; a retry once the worker is gone
        /// starts the caller's session in the caller's file.
        ///
        /// A paused worker with a 1 s interval sleeps after its first tick and only sees the stop when it
        /// wakes, which holds STOPPING open for about a second. A stop that lands in the microseconds
        /// before that sleep ends STOPPING at once instead, and the start then returns `.started`; such a
        /// cycle is stopped and retried with a new session id. `.previousSessionStopping` also covers the case where
        /// the worker exits mid-call: start then stops the fresh session it got on the kept backing.
        func test_start_whileStopping_returnsPreviousSessionStopping_thenRetryUsesCallersSession() throws {
            let engine = ProfilingEngine.shared
            let config = try ProfilingConfiguration(samplingIntervalMs: 1_000, minSamplingIntervalMs: 10)
            let first = sessionID(0xB0)

            var busySessionId: ProfilingSessionID?
            for attempt in 0..<5 where busySessionId == nil {
                let second = sessionID(0xC0 | UInt8(attempt))
                XCTAssertEqual(engine.start(configuration: config, storage: .file(directory: dir, sessionId: first), paused: true), .started)
                XCTAssertTrue(waitUntil { emb_sampler_get_state() == EMB_SAMPLER_RUNNING })

                engine.stop()
                let result = engine.start(configuration: config, storage: .file(directory: dir, sessionId: second), paused: true)
                switch result {
                case .previousSessionStopping:
                    busySessionId = second
                    XCTAssertFalse(FileManager.default.fileExists(atPath: path(of: second)),
                                   "a busy start must not set up the caller's file")
                case .started:
                    engine.stop()  // the worker had already exited, so this was a fresh start
                default:
                    XCTFail("expected .previousSessionStopping (or .started if the worker had already exited), got \(result)")
                }

                XCTAssertTrue(engine.waitUntilInactive(timeout: 5))
            }
            let second = try XCTUnwrap(busySessionId, "start never caught the sampler stopping")

            XCTAssertEqual(engine.start(configuration: config, storage: .file(directory: dir, sessionId: second), paused: true), .started)
            XCTAssertTrue(FileManager.default.fileExists(atPath: path(of: second)))
        }

        /// A worker that finds a corrupt record while evicting faults the sampler. The engine then refuses to
        /// read or finalize the session, and the file stays on disk as a recoverable session: the ring
        /// dropped every record when it saw the corruption, so recovery returns none, completely.
        func test_ringCorruption_faultsEngine_andSessionStaysRecoverable() throws {
            let engine = ProfilingEngine.shared
            let sid = sessionID(0xC4)
            let config = try ProfilingConfiguration(samplingIntervalMs: 10, minSamplingIntervalMs: 1,
                                                    bufferCapacityBytes: 131_073)
            XCTAssertEqual(engine.start(configuration: config, storage: .file(directory: dir, sessionId: sid), paused: true),
                           .started)

            // Paused, so these writes do not race the worker. 64-byte records (6 frames) divide every page
            // size, so they fill the ring exactly with the oldest record at data offset 0.
            let ring = try XCTUnwrap(engine.ringBuffer)
            let capacity = emb_ring_buffer_capacity(ring)
            XCTAssertEqual(capacity % 64, 0)
            let six = [UInt](repeating: 0xAB, count: 6)
            let base = nowNs()
            let allWritten = (0..<(capacity / 64)).allSatisfy {
                engine.writeSampleForTesting(timestamp: base + UInt64($0), frames: six, threadState: 1)
            }
            XCTAssertTrue(allWritten)
            let data = try XCTUnwrap(emb_ring_buffer_data_for_testing(ring))
            (data + 4).withMemoryRebound(to: UInt16.self, capacity: 1) { $0.pointee = 0xFFFF }  // frame_count

            XCTAssertTrue(engine.resume())
            XCTAssertTrue(waitUntil { emb_sampler_get_state() == EMB_SAMPLER_FAULTED })

            let reason = "ring buffer corruption detected"
            XCTAssertEqual(engine.state, .faulted(reason: reason))
            XCTAssertEqual(engine.retrieveSamples(from: 0, through: .max), .faulted(reason: reason))
            XCTAssertEqual(engine.finalizeStorage(), .faulted)

            engine.resetForTesting()  // the worker exited at the fault; this unmaps the store, file kept

            let handle = try XCTUnwrap(engine.recoverableSessions(in: dir).first)
            XCTAssertEqual(handle.sessionId, sid)
            XCTAssertEqual(handle.status, .recoverable)
            guard case let .recovered(result, isComplete) = engine.recover(handle) else {
                return XCTFail("the faulted session's file should still be recoverable")
            }
            XCTAssertEqual(result.samples.count, 0)
            XCTAssertTrue(isComplete)
        }

        // MARK: Real sampler, file-backed

        /// The real worker writing to a file-backed store at 20 Hz: what recovery reads back from the file
        /// after the store is gone is what retrieveSamples returned from the live session.
        func test_fileBackedSession_realSampler_recoversWhatRetrieveReturned() throws {
            let engine = ProfilingEngine.shared
            let sid = sessionID(0x88)
            let config = try ProfilingConfiguration(samplingIntervalMs: 50, minSamplingIntervalMs: 10)
            XCTAssertEqual(engine.start(configuration: config, storage: .file(directory: dir, sessionId: sid)), .started)

            func sampleCount() -> Int {
                guard case let .success(result, _) = engine.retrieveSamples(from: 0, through: .max) else { return 0 }
                return result.samples.count
            }
            XCTAssertTrue(waitUntil { sampleCount() >= 3 })

            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))
            let retrieved = engine.retrieveSamples(from: 0, through: .max)
            guard case let .success(live, liveComplete) = retrieved else {
                return XCTFail("expected .success, got \(retrieved)")
            }
            XCTAssertTrue(liveComplete)
            XCTAssertGreaterThanOrEqual(live.samples.count, 3)

            engine.resetForTesting()  // unmaps the store without finalizing, as a crash would leave it

            let handle = try XCTUnwrap(engine.recoverableSessions(in: dir).first)
            XCTAssertEqual(handle.sessionId, sid)
            guard case let .recovered(recovered, isComplete) = engine.recover(handle) else {
                return XCTFail("expected .recovered")
            }
            XCTAssertTrue(isComplete)
            XCTAssertEqual(recovered.samples.map(\.timestamp), live.samples.map(\.timestamp))
            XCTAssertEqual(recovered.samples.map { Array($0.frames) }, live.samples.map { Array($0.frames) })
            XCTAssertEqual(recovered.samples.map(\.threadState), live.samples.map(\.threadState))
            XCTAssertEqual(recovered.samples.map(\.flags), live.samples.map(\.flags))
        }

        // MARK: Storage setup failures

        /// A storage directory that exists as a regular file cannot be created.
        func test_fileBackedStart_directoryIsAFile_returnsCreateDirectoryFailure() throws {
            let file = dir.appendingPathComponent("not-a-directory")
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data([1])))

            let result = ProfilingEngine.shared.start(storage: .file(directory: file, sessionId: sessionID(0x61)), paused: true)
            guard case .storageSetupFailed(.createDirectory) = result else {
                return XCTFail("expected .storageSetupFailed(.createDirectory), got \(result)")
            }
            XCTAssertEqual(ProfilingEngine.shared.state, .idle)
        }

        /// The store opens its file with O_NOFOLLOW: a symlink at the session's file name fails the open
        /// with ELOOP, and the file it points to is neither truncated nor written.
        func test_fileBackedStart_symlinkAtSessionFile_failsOpenWithELOOP_andLeavesTargetAlone() throws {
            let sid = sessionID(0x62)
            let target = dir.appendingPathComponent("target")
            let contents = Data([1, 2, 3, 4])
            try contents.write(to: target)
            try FileManager.default.createSymbolicLink(atPath: path(of: sid), withDestinationPath: target.path)

            let result = ProfilingEngine.shared.start(storage: .file(directory: dir, sessionId: sid), paused: true)
            XCTAssertEqual(result, .storageSetupFailed(.createStore(stage: .open, errno: ELOOP)))
            XCTAssertEqual(try Data(contentsOf: target), contents)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: path(of: sid)), target.path)
        }

        // MARK: Recovery failure mapping

        /// A listed crashed session's file, changed on disk after the listing, recovers as the failure its
        /// change makes it: each C status maps to its RecoveryFailure.
        private func recoverAfterMutating(_ mutate: (_ path: String, _ fileSize: Int) throws -> Void) throws
            -> SessionRecoveryResult {
            let id = sessionID(0x90)
            makeCrashedSessionFile(id: id, frames: [0x11], ts: 100)
            let handle = try XCTUnwrap(ProfilingEngine.shared.recoverableSessions(in: dir).first)
            XCTAssertEqual(handle.status, .recoverable)
            try mutate(handle.url.path, handle.byteSize)
            return ProfilingEngine.shared.recover(handle)
        }

        private func overwrite(_ path: String, at offset: Int, with bytes: Data) throws {
            let fh = try XCTUnwrap(FileHandle(forUpdatingAtPath: path))
            try fh.seek(toOffset: UInt64(offset))
            fh.write(bytes)
            try fh.close()
        }

        func test_recover_formatVersionFromANewerBuild_isUnsupportedVersion() throws {
            let result = try recoverAfterMutating { path, size in
                // format_version is the identity's second u64, the file's last 8 bytes.
                try self.overwrite(path, at: size - 8, with: withUnsafeBytes(of: UInt64(2).littleEndian) { Data($0) })
            }
            XCTAssertEqual(result, .unreadable(.unsupportedVersion))
        }

        /// A zero-filled file is what a start killed before it wrote the identity leaves: nothing to recover.
        func test_recover_zeroedFile_isFinalized() throws {
            let result = try recoverAfterMutating { path, size in
                try self.overwrite(path, at: 0, with: Data(count: size))
            }
            XCTAssertEqual(result, .finalized)
        }

        func test_recover_foreignBytes_isNotOurs() throws {
            let result = try recoverAfterMutating { path, size in
                try self.overwrite(path, at: 0, with: Data(repeating: 0xAB, count: size))
            }
            XCTAssertEqual(result, .unreadable(.notOurs))
        }

        func test_recover_corruptControlBlock_isCorrupt() throws {
            let result = try recoverAfterMutating { path, _ in
                // write_pos, the control page's first u64 at data_capacity (256 KB), far past oldest_pos.
                let dataCapacity = 256 * 1024
                try self.overwrite(path, at: dataCapacity,
                                   with: withUnsafeBytes(of: UInt64(dataCapacity * 4).littleEndian) { Data($0) })
            }
            XCTAssertEqual(result, .unreadable(.corrupt))
        }

        // MARK: Live session guards

        /// The live session's file is never handed out: the listing leaves it out, and a delete of a handle
        /// for it (built here, since the listing will not produce one) is refused and leaves the file.
        func test_liveSession_isNotListed_andDeleteRefusesIt() throws {
            let engine = ProfilingEngine.shared
            let sid = sessionID(0x2A)
            XCTAssertEqual(engine.start(storage: .file(directory: dir, sessionId: sid), paused: true), .started)
            XCTAssertTrue(engine.writeSampleForTesting(timestamp: nowNs(), frames: [0xAA], threadState: 1))

            XCTAssertTrue(try engine.recoverableSessions(in: dir).isEmpty, "the live session's file is not listed")

            let live = RecoverableSession(sessionId: sid, lastModified: Date(), byteSize: 0, status: .recoverable,
                                          url: URL(fileURLWithPath: path(of: sid)))
            XCTAssertEqual(engine.delete(live), .isActiveSession)
            XCTAssertTrue(FileManager.default.fileExists(atPath: path(of: sid)))

            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))
        }

        /// While another caller holds the engine's gate, every call that needs it gives up with `.busy`
        /// and changes nothing: no listing, no delete, no new session file, no read, and no tombstone.
        func test_gateHeld_everyGatedCallReturnsBusy_andChangesNothing() throws {
            let engine = ProfilingEngine.shared
            let live = sessionID(0x2B)
            let crashed = sessionID(0x2C)
            let refused = sessionID(0x2D)

            XCTAssertEqual(engine.start(storage: .file(directory: dir, sessionId: live), paused: true), .started)
            XCTAssertTrue(engine.writeSampleForTesting(timestamp: nowNs(), frames: [0xAA], threadState: 1))
            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))
            makeCrashedSessionFile(id: crashed, frames: [0x1], ts: 1)
            let handle = try XCTUnwrap(engine.recoverableSessions(in: dir).first)
            XCTAssertEqual(handle.sessionId, crashed)

            XCTAssertTrue(engine.acquireBackingGate())
            var gateHeld = true
            defer { if gateHeld { engine.releaseBackingGate() } }

            XCTAssertThrowsError(try engine.recoverableSessions(in: dir)) { error in
                XCTAssertEqual(error as? RecoveryListError, .busy)
            }
            XCTAssertEqual(engine.delete(handle), .busy)
            XCTAssertEqual(engine.start(storage: .file(directory: dir, sessionId: refused), paused: true), .busy)
            XCTAssertEqual(engine.retrieveSamples(from: 0, through: .max), .busy)
            XCTAssertEqual(engine.finalizeStorage(), .busy)
            XCTAssertEqual(engine.flush(), .busy)

            engine.releaseBackingGate()
            gateHeld = false

            XCTAssertTrue(FileManager.default.fileExists(atPath: handle.url.path), "the refused delete kept the file")
            XCTAssertFalse(FileManager.default.fileExists(atPath: path(of: refused)), "the refused start made no file")
            XCTAssertEqual(path(of: live).withCString { emb_profile_peek($0) }, EMB_PROFILE_PEEK_RECOVERABLE,
                           "the refused finalize left the live session recoverable")
            guard case let .success(result, _) = engine.retrieveSamples(from: 0, through: .max) else {
                return XCTFail("the session should be readable once the gate is free")
            }
            XCTAssertEqual(result.samples.count, 1)
        }

        // MARK: Finalize and flush

        /// A clean stop then finalize tombstones the file: the identity reads FINALIZED, and after the
        /// store is gone the listing shows the session as finalized and recovery returns nothing.
        func test_finalizeStorage_afterCleanStop_tombstonesTheFile() throws {
            let engine = ProfilingEngine.shared
            let sid = sessionID(0xF0)
            XCTAssertEqual(engine.start(storage: .file(directory: dir, sessionId: sid), paused: true), .started)
            XCTAssertTrue(engine.writeSampleForTesting(timestamp: nowNs(), frames: [0xAA], threadState: 1))
            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))

            XCTAssertEqual(engine.finalizeStorage(), .finalized)
            XCTAssertEqual(path(of: sid).withCString { emb_profile_peek($0) }, EMB_PROFILE_PEEK_FINALIZED)

            engine.resetForTesting()  // unmaps the store; the file stays

            let handle = try XCTUnwrap(engine.recoverableSessions(in: dir).first)
            XCTAssertEqual(handle.sessionId, sid)
            XCTAssertEqual(handle.status, .finalized)
            XCTAssertEqual(engine.recover(handle), .finalized)
        }

        /// flush returns `.flushed` for a file-backed session whether the worker is writing or has exited.
        func test_flush_fileBacked_whileSamplingAndAfterStop_returnsFlushed() throws {
            let engine = ProfilingEngine.shared
            let config = try ProfilingConfiguration(samplingIntervalMs: 10, minSamplingIntervalMs: 1)
            XCTAssertEqual(engine.start(configuration: config, storage: .file(directory: dir, sessionId: sessionID(0xF5))),
                           .started)
            XCTAssertTrue(waitUntil { emb_sampler_get_state() == EMB_SAMPLER_RUNNING })

            for _ in 0..<20 {
                XCTAssertEqual(engine.flush(), .flushed)
            }

            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))
            XCTAssertEqual(engine.flush(), .flushed)
        }

        /// Forces `emb_sampler_start` to fail after the engine has created the session file: with the
        /// cached main-thread port cleared, a start from a background thread cannot resolve the main
        /// thread, so the C layer reverts to STOPPED and returns NO_MAIN_THREAD (`.samplerStartFailed(.noMainThread)`).
        private func startFileBackedWithoutMainThread(sessionId: ProfilingSessionID) -> ProfilingEngine.StartResult? {
            emb_sampler_set_main_thread_for_testing(0, nil)
            // Restore the cached main thread so later tests can start from any thread.
            defer { ProfilingEngine.recacheMainThreadForTesting() }

            let directory: URL = dir
            let done = expectation(description: "file-backed start from a background thread")
            var result: ProfilingEngine.StartResult?
            DispatchQueue.global().async {
                result = ProfilingEngine.shared.start(storage: .file(directory: directory, sessionId: sessionId))
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
            return result
        }

        private func sessionFileNames() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: dir.path)
                .filter { $0.hasSuffix(".embprof") }
                .sorted()
        }

        /// A file-backed start whose sampler then fails to start must not leave its (empty) session file
        /// behind, or the next launch would list it as recoverable.
        func test_fileBackedStart_samplerStartFails_leavesNoSessionFile() throws {
            let sid = sessionID(0xE1)

            XCTAssertEqual(startFileBackedWithoutMainThread(sessionId: sid), .samplerStartFailed(.noMainThread))

            XCTAssertEqual(try sessionFileNames(), [])
            XCTAssertTrue(try ProfilingEngine.shared.recoverableSessions(in: dir).isEmpty)
        }

        /// The failed start removes only the file it created. The earlier session's file, which the failed
        /// start tore down before creating its own, stays on disk and recoverable.
        func test_fileBackedStart_samplerStartFails_keepsEarlierSessionFile() throws {
            let engine = ProfilingEngine.shared
            let earlier = sessionID(0xE2)
            let failing = sessionID(0xE3)
            let earlierName = earlier.hexString + ".embprof"

            XCTAssertEqual(engine.start(storage: .file(directory: dir, sessionId: earlier), paused: true), .started)
            XCTAssertTrue(engine.writeSampleForTesting(timestamp: nowNs(), frames: [0xAA], threadState: 1))
            engine.stop()
            XCTAssertTrue(engine.waitUntilInactive(timeout: 5))

            XCTAssertEqual(startFileBackedWithoutMainThread(sessionId: failing), .samplerStartFailed(.noMainThread))

            XCTAssertEqual(try sessionFileNames(), [earlierName])
            let handle = try XCTUnwrap(engine.recoverableSessions(in: dir).first)
            XCTAssertEqual(handle.status, .recoverable)
            guard case let .recovered(result, _) = engine.recover(handle) else {
                return XCTFail("the earlier session should still be recoverable")
            }
            XCTAssertEqual(result.samples.count, 1)
        }
    }

#endif
