//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import XCTest

    /// emb_sampler_get_stats and the worker thread's name. Every run samples a test thread (redirected with
    /// emb_sampler_set_main_thread_for_testing) so the stack it walks is known, and reads the counters only
    /// after the worker has been joined, when they are exact.
    final class SamplerStatsTests: XCTestCase {

        private let defaultConfig = emb_sampler_config_t(
            sampling_interval_ms: 50, min_sampling_interval_ms: 10,
            max_frames: 128, min_frames: 0, fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)

        override func setUp() {
            super.setUp()
            emb_sampler_reset_for_testing()
        }

        override func tearDown() {
            emb_sampler_stop()
            _ = waitForSamplerToStop()
            emb_sampler_set_main_thread_for_testing(0, nil)
            emb_sampler_reset_for_testing()
            super.tearDown()
        }

        // MARK: - Helpers

        private func makeBuffer() throws -> OpaquePointer {
            try XCTUnwrap(emb_ring_buffer_create(1024 * 1024, nil))
        }

        private func stats() -> emb_sampler_stats_t {
            var out = emb_sampler_stats_t()
            emb_sampler_get_stats(&out)
            return out
        }

        private func walkEndCounts(_ s: emb_sampler_stats_t) -> [UInt64] {
            withUnsafeBytes(of: s.walk_end_reason) { Array($0.bindMemory(to: UInt64.self)) }
        }

        private func histogram(_ s: emb_sampler_stats_t) -> [UInt64] {
            withUnsafeBytes(of: s.suspend_ns_histogram) { Array($0.bindMemory(to: UInt64.self)) }
        }

        private func endCount(_ s: emb_sampler_stats_t, _ reason: emb_stack_walk_end_t) -> UInt64 {
            walkEndCounts(s)[Int(reason.rawValue)]
        }

        /// Redirects the sampler to `thread`, runs a session into `buf` until it holds `records` records,
        /// stops it and waits for the worker to be joined. Returns whether the records arrived.
        private func sample(
            _ thread: emb_test_thread_t, into buf: OpaquePointer, records: Int,
            config: emb_sampler_config_t? = nil
        ) -> Bool {
            // Never throws: two tests call it with the thread held suspended, and a throw there would leave
            // it suspended for the deferred destroy, which joins it and would never return.
            let port = emb_test_thread_get_port(thread)
            guard let pth = pthread_from_mach_thread_np(port) else {
                XCTFail("no pthread for the test thread's port")
                return false
            }
            emb_sampler_set_main_thread_for_testing(port, pth)
            XCTAssertEqual(emb_sampler_start(buf, config ?? defaultConfig, nil), EMB_SAMPLER_START_OK)
            let got = waitForRecords(buf, atLeast: records)
            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())
            return got
        }

        /// The identities every finished session's counters satisfy.
        private func assertConsistent(
            _ s: emb_sampler_stats_t, recordsInBuffer: Int,
            file: StaticString = #filePath, line: UInt = #line
        ) {
            XCTAssertEqual(
                s.samples_written, UInt64(recordsInBuffer),
                "the 1 MiB buffer evicts nothing, so it holds every written record", file: file, line: line)
            XCTAssertEqual(s.samples_attempted, s.samples_written + s.samples_dropped_empty, file: file, line: line)
            XCTAssertEqual(
                walkEndCounts(s).reduce(0, +), s.samples_attempted,
                "one end reason per attempt", file: file, line: line)
            XCTAssertEqual(
                histogram(s).reduce(0, +), s.samples_attempted,
                "one suspension per attempt", file: file, line: line)
            XCTAssertGreaterThan(s.suspend_ns_max, 0, file: file, line: line)
            XCTAssertGreaterThanOrEqual(s.suspend_ns_total, s.suspend_ns_max, file: file, line: line)
            XCTAssertLessThanOrEqual(s.suspend_ns_total, s.suspend_ns_max * s.samples_attempted, file: file, line: line)
            XCTAssertEqual(endCount(s, EMB_WALK_END_GET_STATE_FAILED), 0, file: file, line: line)
            XCTAssertEqual(endCount(s, EMB_WALK_END_INVALID_ARGS), 0, file: file, line: line)
        }

        // MARK: - Counters

        func test_stats_areZeroAfterReset() {
            let s = stats()
            XCTAssertEqual(s.samples_attempted, 0)
            XCTAssertEqual(s.samples_written, 0)
            XCTAssertEqual(s.suspend_ns_total, 0)
            XCTAssertEqual(walkEndCounts(s), [UInt64](repeating: 0, count: Int(EMB_WALK_END_COUNT.rawValue)))
            XCTAssertEqual(histogram(s), [UInt64](repeating: 0, count: Int(EMB_SAMPLER_SUSPEND_HISTOGRAM_BUCKETS)))
        }

        func test_getStats_withNullOut_doesNothing() {
            emb_sampler_get_stats(nil)
        }

        /// A plain run: every attempt is counted once, as a written sample, an end reason and a suspension.
        func test_stats_countEveryAttemptOfARun() throws {
            let buf = try makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }
            let thread = try XCTUnwrap(emb_test_thread_create(20))
            defer { emb_test_thread_destroy(thread) }

            XCTAssertTrue(sample(thread, into: buf, records: 3))

            let s = stats()
            assertConsistent(s, recordsInBuffer: testReadRange(buf, 0, UInt64.max).count)
            XCTAssertGreaterThanOrEqual(s.samples_written, 3)
            XCTAssertEqual(s.samples_dropped_empty, 0, "a 20-deep C stack always yields frames")
            XCTAssertEqual(s.walks_truncated, 0, "20 frames fit in 128")
            XCTAssertEqual(endCount(s, EMB_WALK_END_MAX_FRAMES), 0)
            XCTAssertEqual(s.samples_externally_suspended, 0, "nothing else suspends the test thread")
            XCTAssertEqual(s.async_frames_walked, 0, "the test thread runs no Swift async code")
        }

        /// The counters keep their values after a session stops, and restart from zero with the next one.
        func test_stats_persistAfterStop_andResetOnStart() throws {
            let thread = try XCTUnwrap(emb_test_thread_create(20))
            defer { emb_test_thread_destroy(thread) }

            let first = try makeBuffer()
            defer { emb_ring_buffer_destroy(first) }
            XCTAssertTrue(sample(thread, into: first, records: 3))
            let afterFirst = stats()
            XCTAssertGreaterThanOrEqual(afterFirst.samples_written, 3)
            XCTAssertEqual(stats().samples_written, afterFirst.samples_written, "a stopped session's counters stay put")
            XCTAssertEqual(stats().samples_attempted, afterFirst.samples_attempted)

            // A fresh buffer, so its record count is the second session's alone: the counters match it only
            // if the start zeroed them.
            let second = try makeBuffer()
            defer { emb_ring_buffer_destroy(second) }
            XCTAssertTrue(sample(thread, into: second, records: 1))
            assertConsistent(stats(), recordsInBuffer: testReadRange(second, 0, UInt64.max).count)
        }

        /// walks_truncated counts exactly the written records carrying the truncated flag, and each of
        /// those walks ends with MAX_FRAMES.
        func test_stats_truncatedWalks_matchTheRecordFlag() throws {
            let buf = try makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }
            let thread = try XCTUnwrap(emb_test_thread_create(20))
            defer { emb_test_thread_destroy(thread) }
            var config = defaultConfig
            config.max_frames = 4

            XCTAssertTrue(sample(thread, into: buf, records: 3, config: config))

            let s = stats()
            let records = testReadRange(buf, 0, UInt64.max)
            assertConsistent(s, recordsInBuffer: records.count)
            let flagged = records.filter { $0.flags & UInt8(EMB_RECORD_FLAG_TRUNCATED) != 0 }.count
            XCTAssertEqual(flagged, records.count, "a 20-deep stack overflows 4 frames every time")
            XCTAssertEqual(s.walks_truncated, UInt64(flagged))
            XCTAssertEqual(endCount(s, EMB_WALK_END_MAX_FRAMES), s.samples_attempted)
        }

        /// samples_externally_suspended counts exactly the written records carrying the flag.
        func test_stats_externallySuspendedSamples_matchTheRecordFlag() throws {
            let buf = try makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }
            let thread = try XCTUnwrap(emb_test_thread_create(20))
            defer { emb_test_thread_destroy(thread) }
            let port = emb_test_thread_get_port(thread)

            XCTAssertEqual(thread_suspend(port), KERN_SUCCESS)
            let got = sample(thread, into: buf, records: 3)
            XCTAssertEqual(thread_resume(port), KERN_SUCCESS)
            XCTAssertTrue(got)

            let s = stats()
            let records = testReadRange(buf, 0, UInt64.max)
            assertConsistent(s, recordsInBuffer: records.count)
            let flagged = records.filter { $0.flags & UInt8(EMB_RECORD_FLAG_EXTERNALLY_SUSPENDED) != 0 }.count
            XCTAssertEqual(flagged, records.count)
            XCTAssertEqual(s.samples_externally_suspended, UInt64(flagged))
        }

        #if arch(arm64) || arch(x86_64)
            /// The sampler adds up the Swift async frames each walk follows. The test thread is held suspended
            /// with its frame pointer moved to a crafted chain of three records written into the unused part
            /// of its own stack (the sampler only walks inside the thread's stack bounds), the first two
            /// saving their caller's frame pointer with the async tag (bit 60) set. Every walk then follows
            /// two async frames and ends at the third record's NULL frame pointer.
            func test_stats_countAsyncFramesWalked_onCraftedChain() throws {
                let buf = try makeBuffer()
                defer { emb_ring_buffer_destroy(buf) }
                let thread = try XCTUnwrap(emb_test_thread_create(5))
                var threadUsable = true
                defer { if threadUsable { emb_test_thread_destroy(thread) } }
                let port = emb_test_thread_get_port(thread)
                let pth = try XCTUnwrap(pthread_from_mach_thread_np(port))
                let stackTop = UInt(bitPattern: pthread_get_stackaddr_np(pth))
                let stackBottom = stackTop - UInt(pthread_get_stacksize_np(pth))

                #if arch(arm64)
                    var saved = arm_thread_state64_t()
                    let flavor = thread_state_flavor_t(ARM_THREAD_STATE64)
                #else
                    var saved = x86_thread_state64_t()
                    let flavor = thread_state_flavor_t(x86_THREAD_STATE64)
                #endif
                let count = mach_msg_type_number_t(MemoryLayout.size(ofValue: saved) / MemoryLayout<natural_t>.size)
                func setState(_ state: inout some Any) -> kern_return_t {
                    withUnsafeMutableBytes(of: &state) {
                        thread_set_state(port, flavor, $0.baseAddress!.assumingMemoryBound(to: natural_t.self), count)
                    }
                }

                XCTAssertEqual(thread_suspend(port), KERN_SUCCESS)
                var gotCount = count
                let getResult = withUnsafeMutableBytes(of: &saved) {
                    thread_get_state(port, flavor, $0.baseAddress!.assumingMemoryBound(to: natural_t.self), &gotCount)
                }
                guard getResult == KERN_SUCCESS else {
                    thread_resume(port)
                    return XCTFail("thread_get_state returned \(getResult)")
                }
                #if arch(arm64)
                    let sp = UInt(saved.__sp)
                #else
                    let sp = UInt(saved.__rsp)
                #endif

                // 8 KiB below the stack pointer: unused while the thread is suspended, and far inside a
                // thread stack of hundreds of KiB.
                let base = (sp - 8192) & ~UInt(15)
                guard base >= stackBottom, base + 96 <= sp else {
                    thread_resume(port)
                    throw XCTSkip("the test thread's stack has no room below its stack pointer")
                }
                let tag = UInt(1) << 60
                let chain = try XCTUnwrap(UnsafeMutablePointer<UInt>(bitPattern: base))
                chain[0] = (base + 32) | tag
                chain[1] = 0xA0  // record 0 -> record 1, async-tagged
                chain[4] = (base + 64) | tag
                chain[5] = 0xB0  // record 1 -> record 2, async-tagged
                chain[8] = 0
                chain[9] = 0xC0  // record 2 ends the chain

                var crafted = saved
                #if arch(arm64)
                    crafted.__fp = UInt64(base)
                #else
                    crafted.__rbp = UInt64(base)
                #endif
                guard setState(&crafted) == KERN_SUCCESS else {
                    thread_resume(port)
                    throw XCTSkip("thread_set_state refused the crafted frame pointer")
                }

                let got = sample(thread, into: buf, records: 3)

                guard setState(&saved) == KERN_SUCCESS else {
                    threadUsable = false  // left suspended; destroying it would join forever
                    return XCTFail("could not restore the test thread's registers; leaving it suspended")
                }
                XCTAssertEqual(thread_resume(port), KERN_SUCCESS)
                XCTAssertTrue(got)

                let s = stats()
                let records = testReadRange(buf, 0, UInt64.max)
                assertConsistent(s, recordsInBuffer: records.count)
                for record in records {
                    XCTAssertEqual(Array(record.frames.dropFirst()), [0xA0, 0xB0, 0xC0], "PC, then the crafted chain")
                }
                XCTAssertEqual(s.async_frames_walked, 2 * s.samples_attempted)
                XCTAssertEqual(endCount(s, EMB_WALK_END_NULL_FP), s.samples_attempted)
            }
        #endif

        // MARK: - Worker thread name

        /// The kernel's name for each of this process's threads (THREAD_EXTENDED_INFO), which is what
        /// pthread_setname_np sets and what crash reports and Instruments show.
        private func threadNames() -> [String] {
            var threads: thread_act_array_t?
            var threadCount: mach_msg_type_number_t = 0
            guard task_threads(mach_task_self_, &threads, &threadCount) == KERN_SUCCESS, let threads else { return [] }
            defer {
                for i in 0..<Int(threadCount) { mach_port_deallocate(mach_task_self_, threads[i]) }
                vm_deallocate(
                    mach_task_self_, vm_address_t(UInt(bitPattern: threads)),
                    vm_size_t(Int(threadCount) * MemoryLayout<thread_act_t>.stride))
            }
            var names: [String] = []
            for i in 0..<Int(threadCount) {
                var info = thread_extended_info_data_t()
                var infoCount = mach_msg_type_number_t(
                    MemoryLayout<thread_extended_info_data_t>.size / MemoryLayout<natural_t>.size)
                let kr = withUnsafeMutableBytes(of: &info) {
                    thread_info(
                        threads[i], thread_flavor_t(THREAD_EXTENDED_INFO),
                        $0.baseAddress!.assumingMemoryBound(to: integer_t.self), &infoCount)
                }
                guard kr == KERN_SUCCESS else { continue }
                names.append(withUnsafeBytes(of: info.pth_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) })
            }
            return names
        }

        func test_worker_isNamed() throws {
            let buf = try makeBuffer()
            defer { emb_ring_buffer_destroy(buf) }
            let thread = try XCTUnwrap(emb_test_thread_create(5))
            defer { emb_test_thread_destroy(thread) }
            let port = emb_test_thread_get_port(thread)
            emb_sampler_set_main_thread_for_testing(port, try XCTUnwrap(pthread_from_mach_thread_np(port)))

            XCTAssertEqual(emb_sampler_start(buf, defaultConfig, nil), EMB_SAMPLER_START_OK)
            XCTAssertTrue(waitForRecords(buf, atLeast: 1), "the worker has run, so it has named itself")
            let names = threadNames()
            emb_sampler_stop()
            XCTAssertTrue(waitForSamplerToStop())

            XCTAssertEqual(EMB_SAMPLER_WORKER_THREAD_NAME, "com.embrace.profiling.sampler")
            XCTAssertEqual(names.filter { $0 == EMB_SAMPLER_WORKER_THREAD_NAME }.count, 1)
        }
    }

#endif
