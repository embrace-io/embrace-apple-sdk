//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

import Darwin
import EmbraceProfilingSampler
import EmbraceProfilingTestSupport
import EmbraceProfilingTestSupportNoFP
import XCTest

#if canImport(KSCrash)
    import KSCrash
#else
    import KSCrashRecording
#endif

/// Benchmarks comparing FP-based stack walking vs KSCrash fallback on stacks
/// compiled with and without frame pointers.
///
/// `-fomit-frame-pointer` takes effect on x86_64, and Apple suppresses it on
/// arm64, but there are other ways for the FP to be unavailable:
/// - mid-prologue or mid-epilogue
/// - in a leaf function before the frame is set up
/// - hand written assembly
/// - signal trampolines
/// - objc_msgSend shenanigans
/// - game engines, embedded VMs, Unity, Unreal, etc
/// When frame pointers are omitted the FP walker loses most frames. The
/// KSCrash fallback currently also relies on FP chains, so it is not
/// meaningfully better for fully frameless stacks right now. it is structured
/// as a fallback in anticipation of KSCrash gaining DWARF-based unwinding (see
/// TODO below), which will recover full stacks regardless of FP presence.
///
/// The `test_benchmark_*` tests are skipped unless the environment variable `EMBRACE_RUN_BENCHMARKS`
/// is `1`, so the unit test runs stay fast. To run them, set it in the scheme's test environment or on
/// the command line (`EMBRACE_RUN_BENCHMARKS=1 swift test --filter FallbackBenchmarks`). The one
/// plain test, that the KSCrash walker handles a stack without frame pointers, always runs.
final class FallbackBenchmarks: XCTestCase {

    private static let walksPerIteration = 10_000
    /// KSCrash's walker is two to three orders of magnitude slower per walk than the FP walker (on CI,
    /// several milliseconds per walk on the normal stack), so its benchmarks run far fewer walks to keep
    /// each test, ten `measure` iterations, well inside CI's 2-minute per-test time allowance.
    /// Divide a measured time by the walk count to compare per-walk cost across benchmarks.
    private static let kscrashWalksPerIteration = 100
    private static let stackDepth: size_t = 30
    private static let maxFrames = 512

    // MARK: - Helpers

    /// Skips the calling benchmark unless `EMBRACE_RUN_BENCHMARKS` is `1`.
    private func skipUnlessBenchmarksEnabled() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["EMBRACE_RUN_BENCHMARKS"] == "1",
                          "benchmarks run only with EMBRACE_RUN_BENCHMARKS=1")
    }

    private func resolveStackBounds(_ pth: pthread_t?) -> (bottom: UnsafeRawPointer, top: UnsafeRawPointer)? {
        guard let pth else { return nil }
        let top = pthread_get_stackaddr_np(pth)
        let size = pthread_get_stacksize_np(pth)
        return (UnsafeRawPointer(top - size), UnsafeRawPointer(top))
    }

    private func walkWithFP(port: thread_t, stackBottom: UnsafeRawPointer, stackTop: UnsafeRawPointer) -> Int {
        var frames = [UInt](repeating: 0, count: Self.maxFrames)
        var count = 0
        emb_stack_walk(port, stackBottom, stackTop, &frames, Self.maxFrames, &count, nil)
        return count
    }

    private func walkWithKSCrash(_ pthread: pthread_t?) -> Int {
        guard let pthread else { return 0 }
        var frames = [UInt](repeating: 0, count: Self.maxFrames)
        let count = captureBacktrace(thread: pthread, addresses: &frames, count: Int32(Self.maxFrames))
        return Int(count)
    }

    // MARK: - Normal stack (with frame pointers)

    func test_benchmark_fpWalk_normalStack() throws {
        try skipUnlessBenchmarksEnabled()
        guard let thread = emb_test_thread_create(Self.stackDepth) else {
            XCTFail("Failed to create test thread")
            return
        }
        defer { emb_test_thread_destroy(thread) }
        let port = emb_test_thread_get_port(thread)

        guard let bounds = resolveStackBounds(emb_test_thread_get_pthread(thread)) else {
            XCTFail("Failed to resolve stack bounds")
            return
        }

        let kr = thread_suspend(port)
        XCTAssertEqual(kr, KERN_SUCCESS)
        defer { thread_resume(port) }

        let frameCount = walkWithFP(port: port, stackBottom: bounds.bottom, stackTop: bounds.top)
        print("FP walk (normal stack): \(frameCount) frames")
        XCTAssertGreaterThanOrEqual(frameCount, Int(Self.stackDepth),
            "FP walker should capture at least \(Self.stackDepth) frames on a normal stack")

        measure {
            for _ in 0..<Self.walksPerIteration {
                _ = self.walkWithFP(port: port, stackBottom: bounds.bottom, stackTop: bounds.top)
            }
        }
    }

    func test_benchmark_kscrash_normalStack() throws {
        try skipUnlessBenchmarksEnabled()
        guard let thread = emb_test_thread_create(Self.stackDepth) else {
            XCTFail("Failed to create test thread")
            return
        }
        defer { emb_test_thread_destroy(thread) }
        let port = emb_test_thread_get_port(thread)

        let kr = thread_suspend(port)
        XCTAssertEqual(kr, KERN_SUCCESS)
        defer { thread_resume(port) }

        let frameCount = walkWithKSCrash(emb_test_thread_get_pthread(thread))
        print("KSCrash walk (normal stack): \(frameCount) frames")
        XCTAssertGreaterThan(frameCount, 0,
            "KSCrash walker should capture at least 1 frame on a normal stack")

        measure {
            for _ in 0..<Self.kscrashWalksPerIteration {
                _ = self.walkWithKSCrash(emb_test_thread_get_pthread(thread))
            }
        }
    }

    // MARK: - No-FP stack (compiled with -fomit-frame-pointer)

    /// Not a benchmark: the KSCrash walker, the intended fallback, returns frames for a suspended
    /// thread whose code was built without frame pointers, and stays within the buffer it is given.
    func test_kscrashWalker_noFPStack_returnsFramesWithinBuffer() throws {
        guard let thread = emb_test_thread_nofp_create(Self.stackDepth) else {
            XCTFail("Failed to create no-FP test thread")
            return
        }
        defer { emb_test_thread_nofp_destroy(thread) }
        let port = emb_test_thread_nofp_get_port(thread)

        XCTAssertEqual(thread_suspend(port), KERN_SUCCESS)
        let frameCount = walkWithKSCrash(emb_test_thread_nofp_get_pthread(thread))
        XCTAssertEqual(thread_resume(port), KERN_SUCCESS)

        XCTAssertGreaterThan(frameCount, 0, "the walker should return at least the thread's PC")
        XCTAssertLessThanOrEqual(frameCount, Self.maxFrames)
    }

    func test_benchmark_fpWalk_noFPStack() throws {
        try skipUnlessBenchmarksEnabled()
        guard let thread = emb_test_thread_nofp_create(Self.stackDepth) else {
            XCTFail("Failed to create no-FP test thread")
            return
        }
        defer { emb_test_thread_nofp_destroy(thread) }
        let port = emb_test_thread_nofp_get_port(thread)

        guard let bounds = resolveStackBounds(emb_test_thread_nofp_get_pthread(thread)) else {
            XCTFail("Failed to resolve stack bounds")
            return
        }

        let kr = thread_suspend(port)
        XCTAssertEqual(kr, KERN_SUCCESS)
        defer { thread_resume(port) }

        let frameCount = walkWithFP(port: port, stackBottom: bounds.bottom, stackTop: bounds.top)
        print("FP walk (no-FP stack): \(frameCount) frames")
        // Modern Clang honors -fomit-frame-pointer on all architectures
        // (including arm64). Without frame pointers, the FP walker can only
        // recover a few frames at the top of the stack. It should not crash
        // and should return at least 1 frame.
        XCTAssertGreaterThan(frameCount, 0,
            "FP walker should capture at least the top frame even without FP chain")

        measure {
            for _ in 0..<Self.walksPerIteration {
                _ = self.walkWithFP(port: port, stackBottom: bounds.bottom, stackTop: bounds.top)
            }
        }
    }

    /// TODO: When KSCrash gains DWARF unwinding, add an assertion here:
    ///   XCTAssertGreaterThanOrEqual(frameCount, Int(Self.stackDepth),
    ///       "KSCrash with DWARF unwinding should recover full stack from frameless code")
    func test_benchmark_kscrash_noFPStack() throws {
        try skipUnlessBenchmarksEnabled()
        guard let thread = emb_test_thread_nofp_create(Self.stackDepth) else {
            XCTFail("Failed to create no-FP test thread")
            return
        }
        defer { emb_test_thread_nofp_destroy(thread) }
        let port = emb_test_thread_nofp_get_port(thread)

        let kr = thread_suspend(port)
        XCTAssertEqual(kr, KERN_SUCCESS)
        defer { thread_resume(port) }

        let frameCount = walkWithKSCrash(emb_test_thread_nofp_get_pthread(thread))
        print("KSCrash walk (no-FP stack): \(frameCount) frames")

        measure {
            for _ in 0..<Self.kscrashWalksPerIteration {
                _ = self.walkWithKSCrash(emb_test_thread_nofp_get_pthread(thread))
            }
        }
    }

}

#endif
