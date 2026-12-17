//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfiling
    import XCTest

    @testable import ProfilingHarness

    /// The results lifecycle accepts from each engine call, by what it knows of the engine's state (USAGE.md).
    final class LifecycleRulesTests: XCTestCase {
        typealias Rules = LifecycleScenario

        func test_pauseAndResume_trueExactlyWhileUp() {
            XCTAssertTrue(Rules.isAllowed(pauseOrResume: true, phase: .up))
            XCTAssertFalse(Rules.isAllowed(pauseOrResume: false, phase: .up))
            XCTAssertTrue(Rules.isAllowed(pauseOrResume: false, phase: .down))
            XCTAssertFalse(Rules.isAllowed(pauseOrResume: true, phase: .down))
            XCTAssertTrue(Rules.isAllowed(pauseOrResume: true, phase: .changing))
            XCTAssertTrue(Rules.isAllowed(pauseOrResume: false, phase: .changing))
        }

        func test_flush_byStorage() {
            XCTAssertTrue(Rules.isAllowed(flush: .notFileBacked, storage: .memory, afterAStart: true))
            XCTAssertFalse(Rules.isAllowed(flush: .flushed, storage: .memory, afterAStart: true))
            XCTAssertTrue(Rules.isAllowed(flush: .flushed, storage: .file, afterAStart: true))
            XCTAssertFalse(Rules.isAllowed(flush: .notFileBacked, storage: .file, afterAStart: true))
            XCTAssertTrue(Rules.isAllowed(flush: .busy, storage: .file, afterAStart: true))
            XCTAssertTrue(Rules.isAllowed(flush: .flushed, storage: .memory, afterAStart: false), "an earlier run's store")
        }

        func test_finalize_inACycle() {
            XCTAssertTrue(Rules.isAllowed(finalize: .finalized, started: true, inactive: true))
            XCTAssertTrue(Rules.isAllowed(finalize: .busy, started: true, inactive: true))
            XCTAssertFalse(Rules.isAllowed(finalize: .stillActive, started: true, inactive: true), "the wait saw it inactive")
            XCTAssertTrue(Rules.isAllowed(finalize: .stillActive, started: true, inactive: false))
            XCTAssertFalse(Rules.isAllowed(finalize: .notFileBacked, started: true, inactive: true))
            XCTAssertTrue(Rules.isAllowed(finalize: .notFileBacked, started: false, inactive: true))
            for started in [true, false] {
                XCTAssertFalse(Rules.isAllowed(finalize: .faulted, started: started, inactive: true))
                XCTAssertFalse(Rules.isAllowed(finalize: .writeFailed, started: started, inactive: true))
            }
        }

        func test_finalize_atTeardown() {
            XCTAssertTrue(Rules.isAllowed(finalizeAtTeardown: .finalized, inactive: true))
            XCTAssertTrue(Rules.isAllowed(finalizeAtTeardown: .notFileBacked, inactive: true))
            XCTAssertFalse(Rules.isAllowed(finalizeAtTeardown: .stillActive, inactive: true))
            XCTAssertTrue(Rules.isAllowed(finalizeAtTeardown: .stillActive, inactive: false))
            XCTAssertFalse(Rules.isAllowed(finalizeAtTeardown: .faulted, inactive: true))
        }
    }
#endif
