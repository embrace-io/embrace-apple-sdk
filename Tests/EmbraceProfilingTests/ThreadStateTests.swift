//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    import EmbraceProfilingSampler
    import XCTest

    @testable import EmbraceProfiling

    /// The Swift `ProfilingSample.ThreadState` enum and the C `emb_thread_run_state_t` both independently mirror the
    /// Mach `TH_STATE_*` constants (the C side is locked by a `_Static_assert` in emb_ring_buffer.h).
    /// This anchors the Swift side to the same source of truth so the two can't silently drift.
    final class ThreadStateTests: XCTestCase {
        func test_threadState_rawValuesMatchMachConstants() {
            XCTAssertEqual(ProfilingSample.ThreadState.running.rawValue, UInt8(TH_STATE_RUNNING))
            XCTAssertEqual(ProfilingSample.ThreadState.stopped.rawValue, UInt8(TH_STATE_STOPPED))
            XCTAssertEqual(ProfilingSample.ThreadState.waiting.rawValue, UInt8(TH_STATE_WAITING))
            XCTAssertEqual(ProfilingSample.ThreadState.uninterruptible.rawValue, UInt8(TH_STATE_UNINTERRUPTIBLE))
            XCTAssertEqual(ProfilingSample.ThreadState.halted.rawValue, UInt8(TH_STATE_HALTED))
        }

        /// 255 is the "couldn't capture" sentinel — a value Mach never returns for `run_state`.
        func test_threadState_unknownIsSentinel() {
            XCTAssertEqual(ProfilingSample.ThreadState.unknown.rawValue, 255)
            XCTAssertNil(ProfilingSample.ThreadState(rawValue: 254))  // unmapped values decode to nil (→ .unknown at call sites)
        }

        /// `ProfilingSample.Flags` restates the C `EMB_RECORD_FLAG_*` bits as literals (the Swift file also
        /// builds on watchOS, where the C header is empty). This keeps the two layouts from drifting.
        func test_sampleFlags_rawValuesMatchCRecordFlags() {
            XCTAssertEqual(ProfilingSample.Flags.idle.rawValue, UInt8(EMB_RECORD_FLAG_IDLE))
            XCTAssertEqual(ProfilingSample.Flags.swapped.rawValue, UInt8(EMB_RECORD_FLAG_SWAPPED))
            XCTAssertEqual(ProfilingSample.Flags.truncated.rawValue, UInt8(EMB_RECORD_FLAG_TRUNCATED))
            XCTAssertEqual(ProfilingSample.Flags.externallySuspended.rawValue, UInt8(EMB_RECORD_FLAG_EXTERNALLY_SUSPENDED))
        }
    }

#endif
