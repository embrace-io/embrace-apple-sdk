//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Darwin
    import EmbraceProfilingSampler
    import EmbraceProfilingTestSupport
    import XCTest

    final class StackWalkerTests: XCTestCase {

        // MARK: - Helpers

        /// Resolve stack bounds for a pthread (safe to call before suspend).
        private func stackBounds(for pth: pthread_t) -> (bottom: UnsafeRawPointer, top: UnsafeRawPointer) {
            let top = pthread_get_stackaddr_np(pth)
            let size = pthread_get_stacksize_np(pth)
            return (UnsafeRawPointer(top - size), UnsafeRawPointer(top))
        }

        /// Walk the stack of a test thread (suspends, walks, resumes).
        private func walkTestThread(
            _ testThread: emb_test_thread_t,
            maxFrames: Int = 512
        ) -> (success: Bool, count: Int, frames: [UInt]) {
            let port = emb_test_thread_get_port(testThread)
            guard let pth = pthread_from_mach_thread_np(port) else {
                return (false, 0, [])
            }
            let bounds = stackBounds(for: pth)

            let suspendResult = thread_suspend(port)
            guard suspendResult == KERN_SUCCESS else {
                return (false, 0, [])
            }

            var frames = [UInt](repeating: 0, count: maxFrames)
            var count = 0
            let walkResult = stackWalk(port, bounds.bottom, bounds.top,
                                            &frames, maxFrames, &count)

            thread_resume(port)
            return (walkResult, count, Array(frames.prefix(count)))
        }

        // MARK: - Existing tests

        func test_stackWalk_capturesFramesFromSuspendedThread() throws {
            // A thread parked in a spin loop under a few frames gives a non-trivial stack to walk, and is
            // ready as soon as emb_test_thread_create returns.
            guard let testThread = emb_test_thread_create(5) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(testThread) }

            let machThread = emb_test_thread_get_port(testThread)
            let targetPthread = try XCTUnwrap(pthread_from_mach_thread_np(machThread))
            let bounds = stackBounds(for: targetPthread)

            // Suspend the target thread so we can safely walk its stack.
            let suspendResult = thread_suspend(machThread)
            XCTAssertEqual(suspendResult, KERN_SUCCESS, "thread_suspend should succeed")

            // Walk the stack.
            let maxFrames = 512
            var frames = [UInt](repeating: 0, count: maxFrames)
            var count = 0
            let walkResult = stackWalk(machThread, bounds.bottom, bounds.top,
                                            &frames, maxFrames, &count)

            // Resume immediately after walking.
            let resumeResult = thread_resume(machThread)
            XCTAssertEqual(resumeResult, KERN_SUCCESS, "thread_resume should succeed")

            // Verify the walk succeeded and produced frames.
            XCTAssertTrue(walkResult, "emb_stack_walk should succeed")
            XCTAssertGreaterThan(count, 0, "Should capture at least one frame")

            // Every reported frame address should be non-zero.
            for i in 0..<count {
                XCTAssertNotEqual(frames[i], 0, "Frame \(i) should be a non-zero address")
            }
        }

        func test_stackWalk_failsWithInvalidThread() {
            let maxFrames = 64
            var frames = [UInt](repeating: 0, count: maxFrames)
            var count = 0

            // Mach thread port 0 is invalid; the walk should fail gracefully.
            // Provide dummy stack bounds. The call should fail on thread_get_state.
            let dummy = UnsafeRawPointer(bitPattern: 1)!
            let dummyTop = UnsafeRawPointer(bitPattern: UInt.max)!
            var info = emb_stack_walk_info_t(end_reason: EMB_WALK_END_NULL_FP, async_frames: 7)
            let result = stackWalk(0, dummy, dummyTop, &frames, maxFrames, &count, nil, &info)
            XCTAssertFalse(result, "Should fail with invalid thread")
            XCTAssertEqual(count, 0)
            XCTAssertEqual(info.end_reason, EMB_WALK_END_GET_STATE_FAILED)
            XCTAssertEqual(info.async_frames, 0, "info is written on failure too")
        }

        func test_stackWalk_failsWithNullOutputs() {
            var count = 0
            let dummy = UnsafeRawPointer(bitPattern: 1)!
            let dummyTop = UnsafeRawPointer(bitPattern: UInt.max)!
            var info = emb_stack_walk_info_t(end_reason: EMB_WALK_END_NULL_FP, async_frames: 7)
            let result = stackWalk(mach_thread_self(), dummy, dummyTop, nil, 64, &count, nil, &info)
            XCTAssertFalse(result, "Should fail with null frames_out")
            XCTAssertEqual(info.end_reason, EMB_WALK_END_INVALID_ARGS)
            XCTAssertEqual(info.async_frames, 0)
        }

        func test_stackWalk_failsWithZeroMaxFrames() {
            var frames = [UInt](repeating: 0, count: 1)
            var count = 0
            let dummy = UnsafeRawPointer(bitPattern: 1)!
            let dummyTop = UnsafeRawPointer(bitPattern: UInt.max)!
            let result = stackWalk(mach_thread_self(), dummy, dummyTop, &frames, 0, &count)
            XCTAssertFalse(result, "Should fail with max_frames == 0")
        }

        // MARK: - Depth validation tests (using emb_test_thread)

        func test_stackWalk_shallowStack_capturesAtLeastDepth() {
            guard let t = emb_test_thread_create(10) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(t) }

            let result = walkTestThread(t)
            XCTAssertTrue(result.success, "Walk should succeed")
            XCTAssertGreaterThanOrEqual(result.count, 10,
                "Should capture at least 10 frames for depth-10 stack, got \(result.count)")
        }

        func test_stackWalk_deepStack_capturesAtLeastDepth() {
            guard let t = emb_test_thread_create(100) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(t) }

            let result = walkTestThread(t)
            XCTAssertTrue(result.success, "Walk should succeed")
            XCTAssertGreaterThanOrEqual(result.count, 100,
                "Should capture at least 100 frames for depth-100 stack, got \(result.count)")
        }

        func test_stackWalk_depthIncreases_withStackDepth() {
            guard let shallow = emb_test_thread_create(10) else {
                XCTFail("Failed to create shallow test thread")
                return
            }
            defer { emb_test_thread_destroy(shallow) }

            guard let deep = emb_test_thread_create(50) else {
                XCTFail("Failed to create deep test thread")
                return
            }
            defer { emb_test_thread_destroy(deep) }

            let shallowResult = walkTestThread(shallow)
            let deepResult = walkTestThread(deep)

            XCTAssertTrue(shallowResult.success && deepResult.success)
            XCTAssertGreaterThan(deepResult.count, shallowResult.count,
                "Deeper stack (\(deepResult.count)) should yield more frames than shallow (\(shallowResult.count))")
        }

        func test_stackWalk_multipleWalks_consistent() {
            guard let t = emb_test_thread_create(20) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(t) }

            let port = emb_test_thread_get_port(t)
            guard let pth = pthread_from_mach_thread_np(port) else {
                XCTFail("Failed to get pthread from mach thread")
                return
            }
            let bounds = stackBounds(for: pth)

            // Suspend once, walk multiple times.
            let suspendResult = thread_suspend(port)
            XCTAssertEqual(suspendResult, KERN_SUCCESS)

            var firstFrames: [UInt]?
            var firstCount = 0

            for i in 0..<5 {
                let maxFrames = 512
                var frames = [UInt](repeating: 0, count: maxFrames)
                var count = 0
                let ok = stackWalk(port, bounds.bottom, bounds.top,
                                        &frames, maxFrames, &count)
                XCTAssertTrue(ok, "Walk \(i) should succeed")

                if let first = firstFrames {
                    XCTAssertEqual(count, firstCount,
                        "Walk \(i) count (\(count)) should match first walk (\(firstCount))")
                    for j in 0..<min(count, firstCount) {
                        XCTAssertEqual(frames[j], first[j],
                            "Frame \(j) on walk \(i) should match first walk")
                    }
                } else {
                    firstFrames = Array(frames.prefix(count))
                    firstCount = count
                }
            }

            thread_resume(port)
        }

        func test_stackWalk_respectsMaxFramesLimit() {
            guard let t = emb_test_thread_create(100) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(t) }

            let result = walkTestThread(t, maxFrames: 5)
            XCTAssertTrue(result.success, "Walk should succeed")
            XCTAssertEqual(result.count, 5,
                "Should capture exactly max_frames (5) frames, got \(result.count)")
        }

        // MARK: - Boundary / null parameter tests

        func test_stackWalk_nullStackBounds_returnsFalse() {
            guard let t = emb_test_thread_create(10) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(t) }

            let port = emb_test_thread_get_port(t)
            let suspendResult = thread_suspend(port)
            XCTAssertEqual(suspendResult, KERN_SUCCESS)

            var frames = [UInt](repeating: 0, count: 64)
            var count = 0
            // Null stack_bottom.
            let result = stackWalk(port, nil, UnsafeRawPointer(bitPattern: UInt.max)!,
                                        &frames, 64, &count)
            XCTAssertFalse(result, "Should fail with null stack_bottom")

            thread_resume(port)
        }

        func test_stackWalk_invertedStackBounds_returnsFalse() {
            guard let t = emb_test_thread_create(10) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(t) }

            let port = emb_test_thread_get_port(t)
            guard let pth = pthread_from_mach_thread_np(port) else {
                XCTFail("Failed to get pthread")
                return
            }
            let bounds = stackBounds(for: pth)

            let suspendResult = thread_suspend(port)
            XCTAssertEqual(suspendResult, KERN_SUCCESS)

            var frames = [UInt](repeating: 0, count: 64)
            var count = 0
            // Inverted: bottom > top.
            let result = stackWalk(port, bounds.top, bounds.bottom,
                                        &frames, 64, &count)
            XCTAssertFalse(result, "Should fail with inverted stack bounds")

            thread_resume(port)
        }

        func test_stackWalk_nullCountOut_returnsFalse() {
            guard let t = emb_test_thread_create(10) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(t) }

            let port = emb_test_thread_get_port(t)
            guard let pth = pthread_from_mach_thread_np(port) else {
                XCTFail("Failed to get pthread")
                return
            }
            let bounds = stackBounds(for: pth)

            let suspendResult = thread_suspend(port)
            XCTAssertEqual(suspendResult, KERN_SUCCESS)

            var frames = [UInt](repeating: 0, count: 64)
            let result = stackWalk(port, bounds.bottom, bounds.top,
                                        &frames, 64, nil)
            XCTAssertFalse(result, "Should fail with null count_out")

            thread_resume(port)
        }

        // MARK: - Additional coverage

        func test_stackWalk_terminatedThread_returnsFalse() {
            guard let t = emb_test_thread_create(10) else {
                XCTFail("Failed to create test thread")
                return
            }
            let port = emb_test_thread_get_port(t)
            guard let pth = pthread_from_mach_thread_np(port) else {
                XCTFail("Failed to get pthread")
                emb_test_thread_destroy(t)
                return
            }
            let bounds = stackBounds(for: pth)

            // Hold a send right of our own on the port across the join. The name the thread's port had
            // would otherwise be free for the kernel to hand to a new port once the thread is gone, and
            // the walk below would then act on an unrelated port. With our right held, the name turns
            // into a dead name that stays ours until we deallocate it.
            let heldRight = mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, 1)
            defer {
                if heldRight == KERN_SUCCESS {
                    mach_port_deallocate(mach_task_self_, port)
                }
            }
            emb_test_thread_destroy(t)

            var frames = [UInt](repeating: 0, count: 64)
            var count = 0
            let result = stackWalk(port, bounds.bottom, bounds.top, &frames, 64, &count)
            XCTAssertFalse(result, "Walk on a dead thread port should fail")
            XCTAssertEqual(count, 0)
        }

        // MARK: - Crafted frame chains

        #if arch(arm64) || arch(x86_64)
            /// Runs `body` with `port`'s thread suspended and its frame pointer set to `fp`, then puts the
            /// saved register state back and resumes it. Returns false only when the state could not be put
            /// back: the thread is then left suspended, and the caller must not destroy it (destroy joins it,
            /// which would never return), so it leaks. Throws XCTSkip when the system refuses
            /// thread_set_state, having resumed the thread untouched.
            private func withFramePointer(
                _ fp: UnsafeMutableRawPointer, on port: thread_t, _ body: () -> Void
            ) throws -> Bool {
                #if arch(arm64)
                    var saved = arm_thread_state64_t()
                    let flavor = thread_state_flavor_t(ARM_THREAD_STATE64)
                #else
                    var saved = x86_thread_state64_t()
                    let flavor = thread_state_flavor_t(x86_THREAD_STATE64)
                #endif
                let count = mach_msg_type_number_t(MemoryLayout.size(ofValue: saved) / MemoryLayout<natural_t>.size)

                XCTAssertEqual(thread_suspend(port), KERN_SUCCESS)
                var gotCount = count
                let getResult = withUnsafeMutablePointer(to: &saved) {
                    $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                        thread_get_state(port, flavor, $0, &gotCount)
                    }
                }
                guard getResult == KERN_SUCCESS else {
                    thread_resume(port)
                    XCTFail("thread_get_state returned \(getResult)")
                    return true
                }

                var crafted = saved
                #if arch(arm64)
                    crafted.__fp = UInt64(UInt(bitPattern: fp))
                #else
                    crafted.__rbp = UInt64(UInt(bitPattern: fp))
                #endif
                let setResult = withUnsafeMutablePointer(to: &crafted) {
                    $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                        thread_set_state(port, flavor, $0, count)
                    }
                }
                guard setResult == KERN_SUCCESS else {
                    thread_resume(port)
                    throw XCTSkip("thread_set_state returned \(setResult)")
                }

                body()

                let restoreResult = withUnsafeMutablePointer(to: &saved) {
                    $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                        thread_set_state(port, flavor, $0, count)
                    }
                }
                guard restoreResult == KERN_SUCCESS else {
                    XCTFail("could not restore the thread's registers (\(restoreResult)); leaving it suspended")
                    return false
                }
                XCTAssertEqual(thread_resume(port), KERN_SUCCESS)
                return true
            }

            /// A 256-byte, 16-byte-aligned scratch stack of zeroed words, with `records` written as
            /// (byte offset, saved fp offset or nil, return address) frame records.
            private func craftedStack(_ records: [(at: Int, next: Int?, ret: UInt)]) -> UnsafeMutableRawPointer {
                let base = UnsafeMutableRawPointer.allocate(byteCount: 256, alignment: 16)
                base.initializeMemory(as: UInt.self, repeating: 0, count: 256 / MemoryLayout<UInt>.size)
                for r in records {
                    let next = r.next.map { UInt(bitPattern: base + $0) } ?? 0
                    base.storeBytes(of: next, toByteOffset: r.at, as: UInt.self)
                    base.storeBytes(of: r.ret, toByteOffset: r.at + 8, as: UInt.self)
                }
                return base
            }

            /// Walks `port`'s thread with its frame pointer at `base + fpOffset` and the stack bounds
            /// `base ..< base + topOffset`. Returns the frames after the PC, the truncation flag, and the
            /// walk's info (why it stopped, async frames followed).
            private func walkCrafted(
                _ port: thread_t, base: UnsafeMutableRawPointer, fpOffset: Int, topOffset: Int, maxFrames: Int
            ) throws -> (restored: Bool, frames: [UInt], truncated: Bool, info: emb_stack_walk_info_t) {
                var frames = [UInt](repeating: 0, count: maxFrames)
                var count = 0
                var truncated = false
                var info = emb_stack_walk_info_t()
                var walked = false
                let restored = try withFramePointer(base + fpOffset, on: port) {
                    walked = stackWalk(port, UnsafeRawPointer(base), UnsafeRawPointer(base + topOffset),
                                       &frames, maxFrames, &count, &truncated, &info)
                }
                XCTAssertTrue(walked)
                XCTAssertGreaterThan(count, 0, "frame 0 is the PC")
                return (restored, Array(frames.prefix(count).dropFirst()), truncated, info)
            }

            /// A chain that points back to an earlier record stops at the first backwards link instead of
            /// looping: A -> B -> A yields A's and B's return addresses once each.
            func test_stackWalk_cyclicChain_stopsAtBackwardsLink() throws {
                let thread = try XCTUnwrap(emb_test_thread_create(5))
                var restored = true
                defer { if restored { emb_test_thread_destroy(thread) } }
                let base = craftedStack([(at: 0, next: 32, ret: 0xA0), (at: 32, next: 0, ret: 0xB0)])
                defer { base.deallocate() }

                let walk = try walkCrafted(emb_test_thread_get_port(thread), base: base, fpOffset: 0, topOffset: 256,
                                           maxFrames: 16)
                restored = walk.restored
                XCTAssertEqual(walk.frames, [0xA0, 0xB0])
                XCTAssertFalse(walk.truncated)
                XCTAssertEqual(walk.info.end_reason, EMB_WALK_END_NON_INCREASING_FP)
            }

            /// The walker reads both words of a record, so the whole record must lie below stack_top. A
            /// record whose second word sits past the top is not read; with the top one word higher, it is.
            func test_stackWalk_recordCrossingStackTop_isNotRead() throws {
                let thread = try XCTUnwrap(emb_test_thread_create(5))
                var restored = true
                defer { if restored { emb_test_thread_destroy(thread) } }
                let base = craftedStack([(at: 32, next: nil, ret: 0xC0)])
                defer { base.deallocate() }
                let port = emb_test_thread_get_port(thread)

                let inside = try walkCrafted(port, base: base, fpOffset: 32, topOffset: 48, maxFrames: 16)
                restored = inside.restored
                guard restored else { return }
                XCTAssertEqual(inside.frames, [0xC0], "a record ending exactly at stack_top is read")
                XCTAssertEqual(inside.info.end_reason, EMB_WALK_END_NULL_FP)

                let crossing = try walkCrafted(port, base: base, fpOffset: 32, topOffset: 40, maxFrames: 16)
                restored = crossing.restored
                XCTAssertEqual(crossing.frames, [], "a record whose return address is past stack_top is not read")
                XCTAssertEqual(crossing.info.end_reason, EMB_WALK_END_OUT_OF_BOUNDS)
            }

            /// A Swift async function saves its caller's frame pointer with bit 60 set. The walker clears
            /// that tag and keeps walking instead of stopping at the first async frame; any other high
            /// bit still puts the pointer out of bounds and ends the walk.
            func test_stackWalk_swiftAsyncTaggedFramePointer_isFollowed() throws {
                let thread = try XCTUnwrap(emb_test_thread_create(5))
                var restored = true
                defer { if restored { emb_test_thread_destroy(thread) } }
                let base = craftedStack([
                    (at: 0, next: 32, ret: 0xA0), (at: 32, next: 64, ret: 0xB0), (at: 64, next: nil, ret: 0xC0)
                ])
                defer { base.deallocate() }
                let port = emb_test_thread_get_port(thread)
                let next = UInt(bitPattern: base + 32)

                base.storeBytes(of: next | (UInt(1) << 60), toByteOffset: 0, as: UInt.self)
                let tagged = try walkCrafted(port, base: base, fpOffset: 0, topOffset: 256, maxFrames: 16)
                restored = tagged.restored
                guard restored else { return }
                XCTAssertEqual(tagged.frames, [0xA0, 0xB0, 0xC0], "the async tag is cleared and the walk goes on")
                XCTAssertEqual(tagged.info.async_frames, 1, "one record saved a tagged frame pointer")
                XCTAssertEqual(tagged.info.end_reason, EMB_WALK_END_NULL_FP)

                base.storeBytes(of: next | (UInt(1) << 59), toByteOffset: 0, as: UInt.self)
                let other = try walkCrafted(port, base: base, fpOffset: 0, topOffset: 256, maxFrames: 16)
                restored = other.restored
                XCTAssertEqual(other.frames, [0xA0], "only bit 60 is a tag; another high bit is out of bounds")
                XCTAssertEqual(other.info.async_frames, 0)
                XCTAssertEqual(other.info.end_reason, EMB_WALK_END_OUT_OF_BOUNDS)
            }

            /// is_truncated says the buffer filled while the chain still had a frame; a chain that ends
            /// exactly as the buffer fills is not truncated.
            func test_stackWalk_isTruncated_onlyWhenChainOutlastsBuffer() throws {
                let thread = try XCTUnwrap(emb_test_thread_create(5))
                var restored = true
                defer { if restored { emb_test_thread_destroy(thread) } }
                let base = craftedStack([
                    (at: 0, next: 16, ret: 0x10), (at: 16, next: 32, ret: 0x20),
                    (at: 32, next: 48, ret: 0x30), (at: 48, next: nil, ret: 0x40)
                ])
                defer { base.deallocate() }
                let port = emb_test_thread_get_port(thread)

                // PC plus two return addresses fill 3 slots; the chain still has two records.
                let short = try walkCrafted(port, base: base, fpOffset: 0, topOffset: 256, maxFrames: 3)
                restored = short.restored
                guard restored else { return }
                XCTAssertEqual(short.frames, [0x10, 0x20])
                XCTAssertTrue(short.truncated)
                XCTAssertEqual(short.info.end_reason, EMB_WALK_END_MAX_FRAMES)

                // PC plus all four return addresses fill 5 slots exactly, and the chain ends there.
                let exact = try walkCrafted(port, base: base, fpOffset: 0, topOffset: 256, maxFrames: 5)
                restored = exact.restored
                XCTAssertEqual(exact.frames, [0x10, 0x20, 0x30, 0x40])
                XCTAssertFalse(exact.truncated)
                XCTAssertEqual(exact.info.end_reason, EMB_WALK_END_NULL_FP, "the chain ended, it was not cut off")
            }

            /// The end reasons the other crafted tests do not reach: a NULL return address (also when the
            /// buffer is full, which is not a truncation), and a misaligned saved frame pointer.
            func test_stackWalk_reportsNullReturnAndMisalignedEnds() throws {
                let thread = try XCTUnwrap(emb_test_thread_create(5))
                var restored = true
                defer { if restored { emb_test_thread_destroy(thread) } }
                let port = emb_test_thread_get_port(thread)

                let nullReturn = craftedStack([(at: 0, next: 32, ret: 0xA0), (at: 32, next: 64, ret: 0)])
                defer { nullReturn.deallocate() }
                let walk = try walkCrafted(port, base: nullReturn, fpOffset: 0, topOffset: 256, maxFrames: 16)
                restored = walk.restored
                guard restored else { return }
                XCTAssertEqual(walk.frames, [0xA0])
                XCTAssertEqual(walk.info.end_reason, EMB_WALK_END_NULL_RETURN)

                // PC plus 0xA0 fill both slots; the next record's NULL return address means nothing was cut.
                let full = try walkCrafted(port, base: nullReturn, fpOffset: 0, topOffset: 256, maxFrames: 2)
                restored = full.restored
                guard restored else { return }
                XCTAssertFalse(full.truncated)
                XCTAssertEqual(full.info.end_reason, EMB_WALK_END_NULL_RETURN)

                let misaligned = craftedStack([(at: 0, next: 40, ret: 0xA0)])
                defer { misaligned.deallocate() }
                let skewed = try walkCrafted(port, base: misaligned, fpOffset: 0, topOffset: 256, maxFrames: 16)
                restored = skewed.restored
                XCTAssertEqual(skewed.frames, [0xA0])
                XCTAssertEqual(skewed.info.end_reason, EMB_WALK_END_MISALIGNED)
            }
        #endif

        func test_stackWalk_frameAddresses_areRealistic() {
            guard let t = emb_test_thread_create(10) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(t) }
            let (success, count, frames) = walkTestThread(t)
            XCTAssertTrue(success)
            XCTAssertGreaterThan(count, 0)
            let minPlausibleAddress: UInt = 0x1_0000
            for (i, frame) in frames.enumerated() {
                XCTAssertGreaterThan(
                    frame, minPlausibleAddress,
                    "Frame \(i) address 0x\(String(frame, radix: 16)) is implausibly low"
                )
            }
        }
    }

#endif
