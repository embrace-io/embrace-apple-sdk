//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import EmbraceProfilingSampler
    import Foundation
    import XCTest

    /// Accumulates records delivered by `emb_profile_recover`'s callback.
    final class RecoverSink {
        struct Rec { let ts: UInt64; let state: UInt8; let flags: UInt8; let frames: [UInt] }
        var records: [Rec] = []
    }

    // Non-capturing → convertible to the C function pointer `emb_profile_record_cb`.
    private let recoverCallback: emb_profile_record_cb = { ctx, ts, state, flags, framesPtr, count in
        let sink = Unmanaged<RecoverSink>.fromOpaque(ctx!).takeUnretainedValue()
        let frames = (framesPtr != nil && count > 0)
            ? Array(UnsafeBufferPointer(start: framesPtr, count: Int(count)))
            : []
        sink.records.append(.init(ts: ts, state: state, flags: flags, frames: frames))
    }

    /// Tests for the read-only recovery scanner (Step 5).
    final class ProfileRecoveryTests: XCTestCase {

        private func tempPath() -> String {
            (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("embprof-rec-\(UUID().uuidString).embprof")
        }

        /// The session id every store built directly here records (required: 16 bytes, never NULL).
        private let storeSessionId = [UInt8](repeating: 0, count: 16)

        /// CLOCK_MONOTONIC_RAW now. Recovery stops at a record older than the file's creation time, so a
        /// record written to a store must carry a timestamp taken after the store was created.
        private func nowNs() -> UInt64 {
            clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        }

        private func recoverAll(_ path: String) -> (emb_profile_recover_status_t, [RecoverSink.Rec]) {
            let (status, recs, _) = recoverAllWithErrno(path)
            return (status, recs)
        }

        private func recoverAllWithErrno(_ path: String) -> (emb_profile_recover_status_t, [RecoverSink.Rec], Int32) {
            let sink = RecoverSink()
            var errnoOut: Int32 = 0
            let status = emb_profile_recover(
                path, recoverCallback, Unmanaged.passUnretained(sink).toOpaque(), &errnoOut, nil)
            return (status, sink.records, errnoOut)
        }

        private func recoverAllWithStoppedEarly(_ path: String) -> (emb_profile_recover_status_t, [RecoverSink.Rec], Bool) {
            let sink = RecoverSink()
            var stoppedEarly = false
            let status = emb_profile_recover(
                path, recoverCallback, Unmanaged.passUnretained(sink).toOpaque(), nil, &stoppedEarly)
            return (status, sink.records, stoppedEarly)
        }

        /// A store created + written + destroyed (but NOT finalized) is exactly a "crashed session"
        /// file: valid version + records on disk. Recovery should return them in order.
        func test_recover_crashedSession_emitsRecordsInOrder() {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }

            var err: Int32 = 0
            guard let store = emb_profile_store_create(path, 256 * 1024, storeSessionId, &err, nil) else {
                return XCTFail("create failed, errno=\(err)")
            }
            let buf = emb_profile_store_buffer(store)
            let t0 = nowNs()
            XCTAssertEqual(ringWrite(buf, t0 + 100, [0x11, 0x12], 2, 1 /* running */, 0), EMB_RING_WRITE_OK)
            XCTAssertEqual(ringWrite(buf, t0 + 200, [0x21], 1, 3 /* waiting */, 0), EMB_RING_WRITE_OK)
            XCTAssertEqual(ringWrite(buf, t0 + 300, [0x31, 0x32, 0x33], 3, 1, 0), EMB_RING_WRITE_OK)
            emb_profile_store_destroy(store)  // simulate process death (version stays 1)

            let (status, recs, stoppedEarly) = recoverAllWithStoppedEarly(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_OK)
            XCTAssertFalse(stoppedEarly, "a walk that reaches write_pos did not stop early")
            XCTAssertEqual(recs.count, 3)
            XCTAssertEqual(recs.map { $0.ts }, [t0 + 100, t0 + 200, t0 + 300])
            XCTAssertEqual(recs.map { $0.state }, [1, 3, 1])
            XCTAssertEqual(recs[0].frames, [0x11, 0x12])
            XCTAssertEqual(recs[1].frames, [0x21])
            XCTAssertEqual(recs[2].frames, [0x31, 0x32, 0x33])
        }

        func test_recover_finalizedSession_returnsFinalized() {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }

            var err: Int32 = 0
            guard let store = emb_profile_store_create(path, 256 * 1024, storeSessionId, &err, nil) else { return XCTFail() }
            ringWrite(emb_profile_store_buffer(store), 100, [0x11], 1, 1, 0)
            emb_profile_store_finalize(store)   // clean stop → version 0
            emb_profile_store_destroy(store)

            let (status, recs) = recoverAll(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_FINALIZED)
            XCTAssertEqual(recs.count, 0)
        }

        func test_recover_emptyBuffer_returnsOKWithNoRecords() {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }

            var err: Int32 = 0
            guard let store = emb_profile_store_create(path, 256 * 1024, storeSessionId, &err, nil) else { return XCTFail() }
            emb_profile_store_destroy(store)  // never wrote anything

            let (status, recs, stoppedEarly) = recoverAllWithStoppedEarly(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_OK)
            XCTAssertFalse(stoppedEarly, "an empty file has nothing to drop")
            XCTAssertEqual(recs.count, 0)
        }

        func test_recover_notOurFile_returnsNotOurs() throws {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }
            // A file big enough to pass the size check, but with no valid magic at EOF. Non-zero bytes:
            // an all-zero identity is an interrupted create (below), not a foreign file.
            try Data(repeating: 0xAB, count: 64 * 1024).write(to: URL(fileURLWithPath: path))

            let (status, recs) = recoverAll(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_NOT_OURS)
            XCTAssertEqual(recs.count, 0)
        }

        /// A create killed after ftruncate but before it wrote the magic leaves a zero-filled file. It
        /// holds nothing, so recovery reports it finalized and peek reports it empty, which lets the
        /// engine list it for deletion instead of skipping it forever.
        func test_interruptedCreate_zeroFilledFile_peeksEmptyAndRecoversFinalized() throws {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }
            try Data(count: 64 * 1024).write(to: URL(fileURLWithPath: path))

            XCTAssertEqual(emb_profile_peek(path), EMB_PROFILE_PEEK_EMPTY)
            let (status, recs) = recoverAll(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_FINALIZED)
            XCTAssertEqual(recs.count, 0)
        }

        /// A create killed between open and ftruncate leaves an empty file: also empty and finalized.
        func test_interruptedCreate_emptyFile_peeksEmptyAndRecoversFinalized() throws {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }
            XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data()))

            XCTAssertEqual(emb_profile_peek(path), EMB_PROFILE_PEEK_EMPTY)
            let (status, recs) = recoverAll(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_FINALIZED)
            XCTAssertEqual(recs.count, 0)
        }

        /// Only the whole identity being zero counts: a zero magic with a non-zero version is foreign.
        func test_peek_zeroMagicNonZeroVersion_isNotOurs() throws {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }
            var bytes = Data(count: 64 * 1024)
            bytes.replaceSubrange((bytes.count - 8)..<bytes.count, with: leBytes(UInt64(1)))
            try bytes.write(to: URL(fileURLWithPath: path))

            XCTAssertEqual(emb_profile_peek(path), EMB_PROFILE_PEEK_NOT_OURS)
        }

        func test_recover_missingFile_returnsIOError() {
            let (status, _) = recoverAll(tempPath() + "-nope")
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_IO_ERROR)
        }

        /// The IO_ERROR path must thread the real `errno` back out — that's what lets a caller (or a
        /// human debugging a bug report) tell ENOENT from EACCES from EIO instead of a flat "I/O error".
        func test_recover_missingFile_threadsErrnoOut() {
            let (status, _, errnoOut) = recoverAllWithErrno(tempPath() + "-nope")
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_IO_ERROR)
            XCTAssertEqual(errnoOut, ENOENT)
        }

        // MARK: - Peek (cheap identity-only classification)

        func test_peek_crashedSession_returnsRecoverable() {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }

            var err: Int32 = 0
            guard let store = emb_profile_store_create(path, 256 * 1024, storeSessionId, &err, nil) else { return XCTFail() }
            ringWrite(emb_profile_store_buffer(store), 100, [0x11], 1, 1, 0)
            emb_profile_store_destroy(store)  // crash-like: version stays 1

            XCTAssertEqual(emb_profile_peek(path), EMB_PROFILE_PEEK_RECOVERABLE)
        }

        func test_peek_finalizedSession_returnsFinalized() {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }

            var err: Int32 = 0
            guard let store = emb_profile_store_create(path, 256 * 1024, storeSessionId, &err, nil) else { return XCTFail() }
            emb_profile_store_finalize(store)  // clean stop → version 0
            emb_profile_store_destroy(store)

            XCTAssertEqual(emb_profile_peek(path), EMB_PROFILE_PEEK_FINALIZED)
        }

        /// A readable regular file whose magic doesn't match is *definitively* not ours.
        func test_peek_notOurFile_returnsNotOurs() throws {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }
            try Data(repeating: 0xAB, count: 64 * 1024).write(to: URL(fileURLWithPath: path))

            XCTAssertEqual(emb_profile_peek(path), EMB_PROFILE_PEEK_NOT_OURS)
        }

        /// A file we can't even open is INDETERMINATE, not NOT_OURS: it may be one of ours that is
        /// temporarily unreadable (e.g. locked under data protection at launch), so the caller must be
        /// able to tell "couldn't determine" apart from "confirmed not ours" and retry later.
        func test_peek_unreadableFile_returnsIndeterminate() {
            XCTAssertEqual(emb_profile_peek(tempPath() + "-nope"), EMB_PROFILE_PEEK_INDETERMINATE)
        }

        // MARK: - Step 7: adversarial hardening

        /// Recovery must read writer dirty pages that were NEVER explicitly flushed (no msync, no
        /// munmap) — exactly the state a SIGKILL leaves behind. Proven in-process: write into the
        /// MAP_SHARED mapping, then recover from a FRESH fd + mapping of the same file WITHOUT
        /// destroying the store first. MAP_SHARED pages are coherent through the unified buffer cache,
        /// so the fresh mapping observes the un-flushed writes. The other half, that the kernel
        /// flushes these same pages to the file on a real cross-process SIGKILL, needs `fork()`,
        /// which Swift does not offer. PR #652 reports host and on-device kill tests for it; there
        /// is no automated test for it in this repository.
        func test_recover_readsUnflushedSharedWrites() {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }

            var err: Int32 = 0
            guard let store = emb_profile_store_create(path, 256 * 1024, storeSessionId, &err, nil) else {
                return XCTFail("create failed, errno=\(err)")
            }
            defer { emb_profile_store_destroy(store) }
            let buf = emb_profile_store_buffer(store)
            let t0 = nowNs()
            _ = ringWrite(buf, t0 + 100, [0xAB], 1, 1, 0)
            _ = ringWrite(buf, t0 + 200, [0xCD], 1, 3, 0)
            _ = ringWrite(buf, t0 + 300, [0xEF], 1, 1, 0)
            // NO destroy / flush / finalize here — recover the still-live file from a fresh mapping.

            let (status, recs) = recoverAll(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_OK)
            XCTAssertEqual(recs.count, 3)
            XCTAssertEqual(recs.map { $0.ts }, [t0 + 100, t0 + 200, t0 + 300])
            XCTAssertEqual(recs.map { $0.state }, [1, 3, 1])
        }

        // --- deterministic on-disk corruption (two 1-frame records: rec0 @0, rec1 @24) ---

        /// Writes two 1-frame records and tears down (flush), leaving a valid "crashed" file on disk.
        /// Returns the base time: the records carry `base + 100` and `base + 200`.
        @discardableResult
        private func makeTwoRecordFile(_ path: String) -> UInt64 {
            var err: Int32 = 0
            guard let store = emb_profile_store_create(path, 256 * 1024, storeSessionId, &err, nil) else {
                XCTFail("create failed, errno=\(err)")
                return 0
            }
            let buf = emb_profile_store_buffer(store)
            let f: [UInt] = [0xAB]
            let base = nowNs()
            _ = ringWrite(buf, base + 100, f, 1, 1, 0)   // rec0 @ byte 0  (seq 0, timestamp @ 8)
            _ = ringWrite(buf, base + 200, f, 1, 3, 0)   // rec1 @ byte 24 (seq 2, timestamp @ 32)
            emb_profile_store_destroy(store)              // flush; format_version stays 1
            return base
        }

        private func patch(_ path: String, _ offset: Int, _ bytes: [UInt8]) {
            guard let fh = FileHandle(forUpdatingAtPath: path) else { return XCTFail("open for update") }
            try? fh.seek(toOffset: UInt64(offset))
            fh.write(Data(bytes))
            try? fh.close()
        }

        private func leBytes<T: FixedWidthInteger>(_ v: T) -> [UInt8] {
            withUnsafeBytes(of: v.littleEndian) { Array($0) }
        }

        func test_recover_tornTail_stopsAtOddSeq() {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            let base = makeTwoRecordFile(path)
            patch(path, 24, leBytes(UInt32(3)))  // rec1 seq → odd → torn
            let (status, recs, stoppedEarly) = recoverAllWithStoppedEarly(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_OK)
            XCTAssertTrue(stoppedEarly, "the torn record sits before write_pos")
            XCTAssertEqual(recs.count, 1, "walk stops at the torn second record")
            XCTAssertEqual(recs.first?.ts, base + 100)
        }

        func test_recover_zeroedPage_stopsAtZeroFrameCount() {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            let base = makeTwoRecordFile(path)
            patch(path, 28, leBytes(UInt16(0)))  // rec1 frame_count (offset 24+4) → 0 (zeroed-page sentinel)
            let (status, recs, stoppedEarly) = recoverAllWithStoppedEarly(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_OK)
            XCTAssertTrue(stoppedEarly, "the zeroed record sits before write_pos")
            XCTAssertEqual(recs.count, 1, "walk stops at the zeroed second record")
            XCTAssertEqual(recs.first?.ts, base + 100)
        }

        func test_recover_garbageFrameCount_stopsAndReportsStoppedEarly() {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            let base = makeTwoRecordFile(path)
            patch(path, 28, leBytes(UInt16(0xFFFF)))  // rec1 frame_count → above EMB_MAX_STACK_FRAMES (garbage)
            let (status, recs, stoppedEarly) = recoverAllWithStoppedEarly(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_OK)
            XCTAssertTrue(stoppedEarly, "the garbage record sits before write_pos")
            XCTAssertEqual(recs.count, 1, "walk stops at the garbage second record")
            XCTAssertEqual(recs.first?.ts, base + 100)
        }

        /// A record older than the one before it is a stale page from the previous lap (or garbage): the
        /// walk stops there and reports it.
        func test_recover_timestampRunsBackwards_stopsAndReportsStoppedEarly() {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            let base = makeTwoRecordFile(path)
            patch(path, 32, leBytes(base + 50))  // rec1 timestamp → older than rec0's (base + 100)
            let (status, recs, stoppedEarly) = recoverAllWithStoppedEarly(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_OK)
            XCTAssertTrue(stoppedEarly, "the out-of-order record sits before write_pos")
            XCTAssertEqual(recs.count, 1, "walk stops at the record whose timestamp runs backwards")
            XCTAssertEqual(recs.first?.ts, base + 100)
        }

        /// No record the sampler writes is older than the file: a first record from before the store's
        /// creation time is not trusted.
        func test_recover_timestampBeforeCreation_stopsAndReportsStoppedEarly() {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            makeTwoRecordFile(path)
            patch(path, 8, leBytes(UInt64(1)))  // rec0 timestamp → long before the store was created
            let (status, recs, stoppedEarly) = recoverAllWithStoppedEarly(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_OK)
            XCTAssertTrue(stoppedEarly)
            XCTAssertEqual(recs.count, 0)
        }

        func test_recover_corruptControlBlock_returnsCorrupt() {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            makeTwoRecordFile(path)
            let dataCapacity = 256 * 1024  // page-aligned for 4K/16K
            patch(path, dataCapacity, leBytes(UInt64(dataCapacity * 4)))  // write_pos − oldest_pos > capacity
            let (status, recs) = recoverAll(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_CORRUPT)
            XCTAssertEqual(recs.count, 0)
        }

        /// A file from another page size is not damaged, only unreadable here: UNSUPPORTED (keep it),
        /// not CORRUPT (which a caller may delete).
        func test_recover_wrongPageSize_returnsUnsupported() {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            makeTwoRecordFile(path)
            let page = Int(getpagesize())
            let fileSize = 256 * 1024 + 2 * page
            // v1 trailer (32 bytes) then identity (16 bytes) end the file (PROFILING-DISK-FORMAT.md
            // section 3; _Static_asserts in the sampler pin both sizes).
            let trailerSize = 32
            let identSize = 16
            // page_size field sits after footer_offset(8) + data_capacity(8) in the trailer.
            let pageSizeOffset = fileSize - identSize - trailerSize + 16
            patch(path, pageSizeOffset, leBytes(UInt32(0xDEAD)))
            let (status, _) = recoverAll(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_UNSUPPORTED)
        }

        // MARK: - Failure classification (C level)

        /// A directory is not a session file: NOT_OURS, which a caller may skip.
        func test_recover_directory_returnsNotOurs() throws {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
            let (status, recs) = recoverAll(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_NOT_OURS)
            XCTAssertEqual(recs.count, 0)
        }

        /// Recovery opens with O_NOFOLLOW: a symlink, even to a valid session file, is an I/O error
        /// carrying ELOOP, and its target is never read.
        func test_recover_symlink_returnsIOErrorWithELOOP() throws {
            let target = tempPath(); defer { try? FileManager.default.removeItem(atPath: target) }
            let link = tempPath(); defer { try? FileManager.default.removeItem(atPath: link) }
            makeTwoRecordFile(target)
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

            let (status, recs, errnoOut) = recoverAllWithErrno(link)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_IO_ERROR)
            XCTAssertEqual(errnoOut, ELOOP)
            XCTAssertEqual(recs.count, 0)
        }

        /// A file too small to hold the trailer and identity (48 bytes) is CORRUPT, even when its last
        /// 16 bytes are a valid identity.
        func test_recover_fileSmallerThanTrailerAndIdentity_returnsCorrupt() throws {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            let identity = leBytes(EMB_PROFILE_FILE_MAGIC) + leBytes(UInt64(1))
            try Data(identity).write(to: URL(fileURLWithPath: path))

            let (status, recs) = recoverAll(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_CORRUPT)
            XCTAssertEqual(recs.count, 0)
        }

        /// oldest_pos past write_pos cannot come from the writer: CORRUPT.
        func test_recover_oldestPosAfterWritePos_returnsCorrupt() {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            makeTwoRecordFile(path)  // write_pos 48, oldest_pos 0
            let dataCapacity = 256 * 1024
            patch(path, dataCapacity + 8, leBytes(UInt64(72)))  // control block: oldest_pos@8
            let (status, recs) = recoverAll(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_CORRUPT)
            XCTAssertEqual(recs.count, 0)
        }

        /// A file written with another pointer size is unreadable here, not damaged: UNSUPPORTED.
        func test_recover_wrongPointerSize_returnsUnsupported() {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            makeTwoRecordFile(path)
            let fileSize = 256 * 1024 + 2 * Int(getpagesize())
            // pointer_bytes sits after footer_offset(8) + data_capacity(8) + page_size(4) +
            // record_header_bytes(2) in the 32-byte v1 trailer, which the 16-byte identity follows.
            let pointerBytesOffset = fileSize - 16 - 32 + 22
            patch(path, pointerBytesOffset, leBytes(UInt16(4)))
            let (status, recs) = recoverAll(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_UNSUPPORTED)
            XCTAssertEqual(recs.count, 0)
        }

        // MARK: - Wrapped ring

        /// A session that wrapped its ring: recovery returns the records that survived eviction, oldest
        /// first and complete, including the one whose bytes run past the end of the data region and
        /// continue at its start. The live read through the store's buffer returns the same records.
        func test_recover_wrappedRing_returnsSurvivorsInOrderIncludingStraddlingRecord() throws {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            let dataCapacity = 256 * 1024  // a multiple of both 4 KB and 16 KB pages
            let framesPerRecord = 1000
            let recordBytes = 16 + 8 * framesPerRecord
            let recordCount = 60

            func frames(_ i: Int) -> [UInt] { (0..<framesPerRecord).map { UInt(i << 16 | $0) + 1 } }

            // The writer's eviction rule: before writing at `write`, drop the oldest record while
            // oldest + capacity < write + recordBytes.
            var oldest = 0
            for i in 0..<recordCount {
                while oldest + dataCapacity < i * recordBytes + recordBytes { oldest += recordBytes }
            }
            let firstSurvivor = oldest / recordBytes
            let survivors = Array(firstSurvivor..<recordCount)
            let straddling = survivors.filter { ($0 * recordBytes) % dataCapacity + recordBytes > dataCapacity }
            XCTAssertGreaterThan(firstSurvivor, 0, "the ring must have wrapped")
            XCTAssertFalse(straddling.isEmpty, "some survivor must straddle the end of the data region")

            var err: Int32 = 0
            let created = emb_profile_store_create(path, dataCapacity, storeSessionId, &err, nil)
            let store = try XCTUnwrap(created, "create failed, errno=\(err)")
            let buf = try XCTUnwrap(emb_profile_store_buffer(store))
            XCTAssertEqual(emb_ring_buffer_capacity(buf), dataCapacity)
            let base = nowNs()
            for i in 0..<recordCount {
                XCTAssertEqual(ringWrite(buf, base + UInt64(i + 1) * 1_000, frames(i), framesPerRecord, 1, 0),
                               EMB_RING_WRITE_OK)
            }

            // Live read before the "crash".
            let output = UnsafeMutablePointer<UInt8>.allocate(capacity: dataCapacity)
            defer { output.deallocate() }
            let live = emb_ring_buffer_read_range(buf, 0, UINT64_MAX, output, dataCapacity)
            XCTAssertEqual(live.status, EMB_RING_READ_OK)
            XCTAssertFalse(live.stopped_early)
            let liveRecords = parseRecords(output, live)
            XCTAssertEqual(liveRecords.map { $0.timestamp_ns }, survivors.map { base + UInt64($0 + 1) * 1_000 })
            for (record, i) in zip(liveRecords, survivors) {
                XCTAssertEqual(record.frames, frames(i), "live record \(i)")
            }

            emb_profile_store_destroy(store)  // crash-like: version stays 1

            // oldest_pos (control block @ data_capacity + 8) moved off 0 as the ring evicted.
            let fh = try XCTUnwrap(FileHandle(forReadingAtPath: path))
            try fh.seek(toOffset: UInt64(dataCapacity + 8))
            let oldestBytes = fh.readData(ofLength: 8)
            try fh.close()
            let oldestOnDisk = oldestBytes.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
            XCTAssertEqual(UInt64(littleEndian: oldestOnDisk), UInt64(oldest))

            let (status, recs, stoppedEarly) = recoverAllWithStoppedEarly(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_OK)
            XCTAssertFalse(stoppedEarly, "every surviving record was read")
            XCTAssertEqual(recs.map { $0.ts }, survivors.map { base + UInt64($0 + 1) * 1_000 })
            for (rec, i) in zip(recs, survivors) {
                XCTAssertEqual(rec.frames, frames(i), "recovered record \(i)")
            }
        }

        /// Regression for the record-walk overflow: write_pos/oldest_pos are absolute monotonic byte
        /// counters, and a crafted file can place write_pos within one record of UInt64.max. The OLD
        /// overrun guard `pos + rsize > write_pos` overflowed and wrongly ACCEPTED an over-long record
        /// (OOB read past the mapping on 4K-page builds; a garbage record on 16K). The fixed guard
        /// (`rsize > write_pos - pos`) must REJECT it. We assert via emitted-record count, which
        /// distinguishes old (≥1 garbage record) from new (0) even on this 16K-page host where the OOB
        /// itself doesn't reproduce.
        func test_recover_overflowGuard_rejectsRecordOverrunningNearUInt64Max() {
            let path = tempPath(); defer { try? FileManager.default.removeItem(atPath: path) }
            makeTwoRecordFile(path)  // gives a valid magic/trailer; we override the control block below

            let dataCapacity = 256 * 1024
            let writePos = UInt64.max - 84       // near the top of the u64 range
            let oldestPos = writePos - 16        // diff == one header → passes (write-oldest) <= capacity
            patch(path, dataCapacity, leBytes(writePos))           // control block: write_pos@0
            patch(path, dataCapacity + 8, leBytes(oldestPos))      //                oldest_pos@8

            // Plant a committed-looking header at oldest_pos's data offset, claiming the max frame count
            // so its record would overrun the 16-byte window.
            let recOffset = Int(oldestPos % UInt64(dataCapacity))
            patch(path, recOffset, leBytes(UInt32(0)))             // seq = 0 (even → committed)
            patch(path, recOffset + 4, leBytes(UInt16(1024)))      // frame_count = EMB_MAX_STACK_FRAMES
            // timestamp_ns @ +8: the walk's time-order check (timestamp < the descriptor's created time, or
            // < the previous record's) comes after the overrun guard. Left at 0 it would stop the walk
            // even with the guard broken, so give it the largest timestamp, which no check can reject.
            patch(path, recOffset + 8, leBytes(UInt64.max))

            let (status, recs, stoppedEarly) = recoverAllWithStoppedEarly(path)
            XCTAssertEqual(status, EMB_PROFILE_RECOVER_OK)
            XCTAssertTrue(stoppedEarly, "the rejected record leaves the walk short of write_pos")
            XCTAssertEqual(recs.count, 0, "an overrunning record near UInt64.max must be rejected, not accepted")
        }
    }

#endif
