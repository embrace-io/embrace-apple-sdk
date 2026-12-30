//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import EmbraceProfilingSampler
    import Foundation

    /// Decoded ring buffer record for use in tests.
    struct TestRecord {
        let timestamp_ns: UInt64
        let frame_count: Int
        let frames: [UInt]
        var thread_state: UInt8 = 0
        var flags: UInt8 = 0
    }

    /// Read matching records from a ring buffer into Swift-friendly structs.
    ///
    /// Allocates a temporary output buffer of `capacity` bytes, reads into it,
    /// parses the results, and deallocates.
    func testReadRange(
        _ buf: OpaquePointer,
        _ startNs: UInt64,
        _ endNs: UInt64
    ) -> [TestRecord] {
        let capacity = emb_ring_buffer_capacity(buf)
        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { output.deallocate() }

        let result = emb_ring_buffer_read_range(buf, startNs, endNs, output, capacity)
        return parseRecords(output, result)
    }

    /// Parse records from a raw output buffer filled by `emb_ring_buffer_read_range`.
    func parseRecords(
        _ output: UnsafeMutablePointer<UInt8>,
        _ result: emb_ring_read_result_t
    ) -> [TestRecord] {
        let headerSize = MemoryLayout<emb_ring_record_header_t>.size
        let validEnd = Int(result.records_offset) + Int(result.total_bytes)

        var records: [TestRecord] = []
        var offset = Int(result.records_offset)
        for _ in 0..<result.record_count {
            guard offset + headerSize <= validEnd else { break }

            let hdr = (output + offset).withMemoryRebound(
                to: emb_ring_record_header_t.self, capacity: 1
            ) { $0.pointee }

            let fc = Int(hdr.frame_count)
            let recordSize = Int(emb_ring_record_size(UInt32(hdr.frame_count)))
            guard offset + recordSize <= validEnd else { break }

            var frames: [UInt] = []
            if fc > 0 {
                let framesStart = output + offset + headerSize
                framesStart.withMemoryRebound(to: UInt.self, capacity: fc) { ptr in
                    for j in 0..<fc {
                        frames.append(ptr[j])
                    }
                }
            }

            records.append(TestRecord(
                timestamp_ns: hdr.timestamp_ns,
                frame_count: fc,
                frames: frames,
                thread_state: hdr.thread_state,
                flags: hdr.flags
            ))

            offset += recordSize
        }
        return records
    }

    /// Polls `condition` every millisecond until it holds or `timeout` seconds pass, and returns whether
    /// it held. For conditions only the sampler's worker thread can make true, which has no queue a test
    /// could drain. A positive wait returns as soon as the condition holds, so the timeout is generous.
    func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return condition() }
            // timed-wait: the poll interval; the loop ends as soon as the condition holds.
            usleep(1_000)
        }
        return true
    }

    /// Wait for the C sampler to stop, polling at 1ms intervals. Polling is_active reaps the worker.
    func waitForSamplerToStop(timeout: TimeInterval = 5) -> Bool {
        waitUntil(timeout: timeout) { !emb_sampler_is_active() }
    }

    /// Wait for the C sampler to reach RUNNING state, polling at 1ms intervals.
    func waitForSamplerRunning(timeout: TimeInterval = 5) -> Bool {
        waitUntil(timeout: timeout) { emb_sampler_get_state() == EMB_SAMPLER_RUNNING }
    }

    /// Wait until `buf` holds at least `count` records, reading it while the sampler may write to it.
    func waitForRecords(_ buf: OpaquePointer, atLeast count: Int, timeout: TimeInterval = 5) -> Bool {
        waitUntil(timeout: timeout) { testReadRange(buf, 0, UInt64.max).count >= count }
    }

    /// After `emb_sampler_pause()`, the record count once it has stopped moving: two reads `gap` seconds
    /// apart (default two 50 ms sampling intervals) agree. The worker checks the pause flag once per tick,
    /// so a record that raced the pause lands within one interval; waiting until the count is provably
    /// still replaces a fixed settle sleep that assumed the worker was scheduled in time. Returns nil if
    /// the count never settled within `timeout`.
    func settledRecordCount(
        _ buf: OpaquePointer, gap: TimeInterval = 0.1, timeout: TimeInterval = 5
    ) -> Int? {
        var previous = testReadRange(buf, 0, UInt64.max).count
        var settled: Int?
        _ = waitUntil(timeout: timeout) {
            // timed-wait: the gap between two reads; the loop ends once two reads agree.
            Thread.sleep(forTimeInterval: gap)
            let now = testReadRange(buf, 0, UInt64.max).count
            defer { previous = now }
            if now == previous {
                settled = now
                return true
            }
            return false
        }
        return settled
    }

#endif
