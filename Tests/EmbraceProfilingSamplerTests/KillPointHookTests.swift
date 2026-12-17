//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import Foundation
    import XCTest

    /// What the recording hook saw. Only the test thread's hits are kept, so a sampler worker left over
    /// from another test cannot add any. The hook is a C function pointer and cannot capture, hence globals.
    private struct KillPointHit: Equatable {
        let point: Int32
        /// Records readable from `hookRing` when the hook ran, or -1 with no ring set.
        let committedRecords: Int
        /// `format_version` in `hookStorePath`'s identity when the hook ran, or nil with no path set.
        let fileVersion: UInt64?
    }

    private var hookHits: [KillPointHit] = []
    private var hookThread: pthread_t?
    private var hookRing: OpaquePointer?
    private var hookStorePath: String?

    /// `format_version`: the last 8 bytes of the file (PROFILING-DISK-FORMAT.md section 3), read through the
    /// page cache, so it shows what a process killed now would leave.
    private func fileVersion(atPath path: String) -> UInt64? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(), end >= 8 else { return nil }
        try? handle.seek(toOffset: end - 8)
        guard let data = try? handle.read(upToCount: 8), data.count == 8 else { return nil }
        var version: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &version) { data.copyBytes(to: $0) }
        return UInt64(littleEndian: version)
    }

    private let recordingHook: @convention(c) (Int32) -> Void = { point in
        guard let thread = hookThread, pthread_equal(thread, pthread_self()) != 0 else { return }
        let committed = hookRing.map { testReadRange($0, 0, UINT64_MAX).count } ?? -1
        hookHits.append(KillPointHit(point: point, committedRecords: committed, fileVersion: hookStorePath.flatMap(fileVersion(atPath:))))
    }

    /// The test-only kill points (DECISIONS TS-8): each fires once per call, at its boundary, on the calling
    /// thread, and nothing changes when no hook is installed.
    final class KillPointHookTests: XCTestCase {

        private let afterEviction = Int32(EMB_TEST_POINT_RING_AFTER_EVICTION.rawValue)
        private let beforePublish = Int32(EMB_TEST_POINT_RING_BEFORE_PUBLISH.rawValue)
        private let versionUnprotected = Int32(EMB_TEST_POINT_STORE_VERSION_UNPROTECTED.rawValue)

        override func setUp() {
            super.setUp()
            hookHits = []
            hookThread = pthread_self()
            hookRing = nil
            hookStorePath = nil
        }

        override func tearDown() {
            emb_profiling_set_test_point_hook_for_testing(nil)
            hookThread = nil
            hookRing = nil
            hookStorePath = nil
            super.tearDown()
        }

        private func tempPath() -> String {
            (NSTemporaryDirectory() as NSString).appendingPathComponent("embprof-hook-\(UUID().uuidString).embprof")
        }

        func test_ringWrite_firesEachWritePointOnce_beforeTheRecordIsCommitted() throws {
            let buf = try XCTUnwrap(emb_ring_buffer_create(256 * 1024, nil))
            defer { emb_ring_buffer_destroy(buf) }
            hookRing = buf
            let frames: [UInt] = [0x1000, 0x2000, 0x3000]
            XCTAssertEqual(ringWrite(buf, 1_000, frames, frames.count), EMB_RING_WRITE_OK)

            emb_profiling_set_test_point_hook_for_testing(recordingHook)
            XCTAssertEqual(ringWrite(buf, 2_000, frames, frames.count), EMB_RING_WRITE_OK)
            emb_profiling_set_test_point_hook_for_testing(nil)

            // Both points see only the record written before: the new one is not committed until after them.
            XCTAssertEqual(
                hookHits,
                [
                    KillPointHit(point: afterEviction, committedRecords: 1, fileVersion: nil),
                    KillPointHit(point: beforePublish, committedRecords: 1, fileVersion: nil)
                ])
            XCTAssertEqual(testReadRange(buf, 0, UINT64_MAX).map(\.timestamp_ns), [1_000, 2_000])
        }

        func test_ringWrite_afterEvictionPoint_seesTheEvictionPublished() throws {
            let buf = try XCTUnwrap(emb_ring_buffer_create(256 * 1024, nil))
            defer { emb_ring_buffer_destroy(buf) }
            hookRing = buf
            let capacity = emb_ring_buffer_capacity(buf)
            let frames = [UInt](repeating: 0xABCD, count: 100)
            let recordBytes = 16 + 8 * frames.count
            let fitting = capacity / recordBytes
            for index in 0..<fitting {
                XCTAssertEqual(ringWrite(buf, UInt64(index + 1), frames, frames.count), EMB_RING_WRITE_OK)
            }
            XCTAssertEqual(testReadRange(buf, 0, UINT64_MAX).count, fitting)

            // The next record does not fit, so the write evicts the oldest one before either point.
            emb_profiling_set_test_point_hook_for_testing(recordingHook)
            XCTAssertEqual(ringWrite(buf, UInt64(fitting + 1), frames, frames.count), EMB_RING_WRITE_OK)
            emb_profiling_set_test_point_hook_for_testing(nil)

            XCTAssertEqual(
                hookHits,
                [
                    KillPointHit(point: afterEviction, committedRecords: fitting - 1, fileVersion: nil),
                    KillPointHit(point: beforePublish, committedRecords: fitting - 1, fileVersion: nil)
                ])
            let timestamps = testReadRange(buf, 0, UINT64_MAX).map(\.timestamp_ns)
            XCTAssertEqual(timestamps.count, fitting)
            XCTAssertEqual(timestamps.first, 2)
            XCTAssertEqual(timestamps.last, UInt64(fitting + 1))
        }

        func test_finalize_firesTheStorePointOnce_withTheFileStillAtVersion1() throws {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }
            var err: Int32 = 0
            let store = try XCTUnwrap(emb_profile_store_create(path, 256 * 1024, [UInt8](repeating: 7, count: 16), &err, nil))
            defer { emb_profile_store_destroy(store) }
            let buf = try XCTUnwrap(emb_profile_store_buffer(store))
            let frames: [UInt] = [0x1000]
            XCTAssertEqual(ringWrite(buf, 1_000, frames, frames.count), EMB_RING_WRITE_OK)
            hookStorePath = path

            emb_profiling_set_test_point_hook_for_testing(recordingHook)
            XCTAssertTrue(emb_profile_store_finalize(store))
            emb_profiling_set_test_point_hook_for_testing(nil)

            // At the point the page is writable but the file is untouched: a kill there leaves it recoverable.
            XCTAssertEqual(hookHits, [KillPointHit(point: versionUnprotected, committedRecords: -1, fileVersion: 1)])
            XCTAssertEqual(fileVersion(atPath: path), 0)
            XCTAssertEqual(emb_profile_recover(path, nil, nil, nil, nil), EMB_PROFILE_RECOVER_FINALIZED)
        }

        func test_noHook_writeAndFinalizeAreUnchanged_andARemovedHookIsNotCalled() throws {
            let path = tempPath()
            defer { try? FileManager.default.removeItem(atPath: path) }
            var err: Int32 = 0
            let store = try XCTUnwrap(emb_profile_store_create(path, 256 * 1024, [UInt8](repeating: 9, count: 16), &err, nil))
            defer { emb_profile_store_destroy(store) }
            let buf = try XCTUnwrap(emb_profile_store_buffer(store))

            emb_profiling_set_test_point_hook_for_testing(recordingHook)
            emb_profiling_set_test_point_hook_for_testing(nil)

            let frames: [UInt] = [0x1000, 0x2000]
            XCTAssertEqual(ringWrite(buf, 1_000, frames, frames.count), EMB_RING_WRITE_OK)
            XCTAssertEqual(ringWrite(buf, 2_000, frames, frames.count), EMB_RING_WRITE_OK)
            let records = testReadRange(buf, 0, UINT64_MAX)
            XCTAssertEqual(records.map(\.timestamp_ns), [1_000, 2_000])
            XCTAssertEqual(records.first?.frames, frames)
            XCTAssertEqual(fileVersion(atPath: path), 1)
            XCTAssertTrue(emb_profile_store_finalize(store))
            XCTAssertEqual(fileVersion(atPath: path), 0)
            XCTAssertEqual(hookHits, [])
        }
    }

#endif
