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

        /// Walk the stack of a test thread (suspends, walks, resumes). `context` describes the thread as
        /// the walk saw it, for a failed depth assertion's message.
        private func walkTestThread(
            _ testThread: emb_test_thread_t,
            maxFrames: Int = 512
        ) -> (success: Bool, count: Int, frames: [UInt], context: WalkContext?) {
            let port = emb_test_thread_get_port(testThread)
            let bounds = stackBounds(for: emb_test_thread_get_pthread(testThread))

            let suspendResult = thread_suspend(port)
            guard suspendResult == KERN_SUCCESS else {
                return (false, 0, [], nil)
            }

            var frames = [UInt](repeating: 0, count: maxFrames)
            var count = 0
            let walkResult = stackWalk(port, bounds.bottom, bounds.top,
                                            &frames, maxFrames, &count)
            let context = WalkContext(suspendedPort: port, bounds: bounds)

            thread_resume(port)
            return (walkResult, count, Array(frames.prefix(count)), context)
        }

        /// A suspended thread's registers and run state and the stack bounds a walk used, read while the
        /// thread is still suspended. Formatting, which symbolizes the PC, happens only when a failure
        /// message is built.
        private struct WalkContext: CustomStringConvertible {
            let bounds: (bottom: UnsafeRawPointer, top: UnsafeRawPointer)
            var pc: UInt = 0, fp: UInt = 0, sp: UInt = 0, lr: UInt = 0
            var stateResult: kern_return_t = KERN_FAILURE
            var info = thread_basic_info_data_t()
            var infoResult: kern_return_t = KERN_FAILURE

            init(suspendedPort port: thread_t, bounds: (bottom: UnsafeRawPointer, top: UnsafeRawPointer)) {
                self.bounds = bounds
                #if arch(arm64)
                    var state = arm_thread_state64_t()
                    let flavor = thread_state_flavor_t(ARM_THREAD_STATE64)
                #elseif arch(x86_64)
                    var state = x86_thread_state64_t()
                    let flavor = thread_state_flavor_t(x86_THREAD_STATE64)
                #endif
                #if arch(arm64) || arch(x86_64)
                    var stateCount = mach_msg_type_number_t(
                        MemoryLayout.size(ofValue: state) / MemoryLayout<natural_t>.size)
                    stateResult = withUnsafeMutablePointer(to: &state) {
                        $0.withMemoryRebound(to: natural_t.self, capacity: Int(stateCount)) {
                            thread_get_state(port, flavor, $0, &stateCount)
                        }
                    }
                #endif
                #if arch(arm64)
                    (pc, fp, sp, lr) = (UInt(state.__pc), UInt(state.__fp), UInt(state.__sp), UInt(state.__lr))
                #elseif arch(x86_64)
                    (pc, fp, sp) = (UInt(state.__rip), UInt(state.__rbp), UInt(state.__rsp))  // no link register
                #endif

                var infoCount = mach_msg_type_number_t(
                    MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
                infoResult = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                        thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &infoCount)
                    }
                }
            }

            var description: String {
                func hex(_ v: UInt) -> String { "0x" + String(v, radix: 16) }
                var symbol = "?"
                var dl = Dl_info()
                if pc != 0, dladdr(UnsafeRawPointer(bitPattern: pc), &dl) != 0 {
                    let name = dl.dli_sname.map { String(cString: $0) } ?? "?"
                    let image = dl.dli_fname.map { String(cString: $0).split(separator: "/").last.map(String.init) ?? "?" }
                    symbol = "\(name) in \(image ?? "?")"
                }
                let bottom = UInt(bitPattern: bounds.bottom), top = UInt(bitPattern: bounds.top)
                return "thread_get_state \(stateResult): pc \(hex(pc)) (\(symbol)), fp \(hex(fp)), sp \(hex(sp)), "
                    + "lr \(hex(lr)); stack [\(hex(bottom)), \(hex(top))), sp inside: \(sp >= bottom && sp < top), "
                    + "fp inside: \(fp >= bottom && fp < top); thread_info \(infoResult): "
                    + "run_state \(info.run_state), suspend_count \(info.suspend_count)"
            }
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
            let bounds = stackBounds(for: emb_test_thread_get_pthread(testThread))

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
            let result = stackWalk(0, dummy, dummyTop, &frames, maxFrames, &count)
            XCTAssertFalse(result, "Should fail with invalid thread")
            XCTAssertEqual(count, 0)
        }

        func test_stackWalk_failsWithNullOutputs() {
            var count = 0
            let dummy = UnsafeRawPointer(bitPattern: 1)!
            let dummyTop = UnsafeRawPointer(bitPattern: UInt.max)!
            let result = stackWalk(mach_thread_self(), dummy, dummyTop, nil, 64, &count)
            XCTAssertFalse(result, "Should fail with null frames_out")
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
                "Should capture at least 10 frames for depth-10 stack, got \(result.count); \(result.context.map(String.init(describing:)) ?? "no context")")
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
                "Should capture at least 100 frames for depth-100 stack, got \(result.count); \(result.context.map(String.init(describing:)) ?? "no context")")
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
                "Deeper stack (\(deepResult.count)) should yield more frames than shallow (\(shallowResult.count)); "
                    + "deep: \(deepResult.context.map(String.init(describing:)) ?? "no context"); shallow: \(shallowResult.context.map(String.init(describing:)) ?? "no context")")
        }

        func test_stackWalk_multipleWalks_consistent() {
            guard let t = emb_test_thread_create(20) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(t) }

            let port = emb_test_thread_get_port(t)
            let bounds = stackBounds(for: emb_test_thread_get_pthread(t))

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
                "Should capture exactly max_frames (5) frames, got \(result.count); \(result.context.map(String.init(describing:)) ?? "no context")")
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
            let bounds = stackBounds(for: emb_test_thread_get_pthread(t))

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
            let bounds = stackBounds(for: emb_test_thread_get_pthread(t))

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
            let bounds = stackBounds(for: emb_test_thread_get_pthread(t))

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
            guard heldRight == KERN_SUCCESS else {
                XCTFail("mach_port_mod_refs returned \(heldRight); without our right the name could be reused")
                return
            }

            // pthread_join returns before the kernel has finished terminating the thread, so for a short
            // while the port still names a live, exiting thread: thread_get_state would succeed, and the
            // walk would read a stack that is about to be unmapped. Wait until thread_info, which reads
            // only kernel state and never the stack, reports the thread gone, and only then walk.
            let terminated = waitUntil(timeout: 2) {
                var info = thread_basic_info_data_t()
                var infoCount = mach_msg_type_number_t(
                    MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
                return withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                        thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &infoCount)
                    }
                } != KERN_SUCCESS
            }
            guard terminated else {
                XCTFail("the joined thread's port still named a live thread 2 s after pthread_join; not walking it")
                return
            }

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
            /// `base ..< base + topOffset`. Returns the frames after the PC, and the truncation flag.
            private func walkCrafted(
                _ port: thread_t, base: UnsafeMutableRawPointer, fpOffset: Int, topOffset: Int, maxFrames: Int
            ) throws -> (restored: Bool, frames: [UInt], truncated: Bool) {
                var frames = [UInt](repeating: 0, count: maxFrames)
                var count = 0
                var truncated = false
                var walked = false
                let restored = try withFramePointer(base + fpOffset, on: port) {
                    walked = stackWalk(port, UnsafeRawPointer(base), UnsafeRawPointer(base + topOffset),
                                       &frames, maxFrames, &count, &truncated)
                }
                XCTAssertTrue(walked)
                XCTAssertGreaterThan(count, 0, "frame 0 is the PC")
                return (restored, Array(frames.prefix(count).dropFirst()), truncated)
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

                let crossing = try walkCrafted(port, base: base, fpOffset: 32, topOffset: 40, maxFrames: 16)
                restored = crossing.restored
                XCTAssertEqual(crossing.frames, [], "a record whose return address is past stack_top is not read")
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

                base.storeBytes(of: next | (UInt(1) << 59), toByteOffset: 0, as: UInt.self)
                let other = try walkCrafted(port, base: base, fpOffset: 0, topOffset: 256, maxFrames: 16)
                restored = other.restored
                XCTAssertEqual(other.frames, [0xA0], "only bit 60 is a tag; another high bit is out of bounds")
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

                // PC plus all four return addresses fill 5 slots exactly, and the chain ends there.
                let exact = try walkCrafted(port, base: base, fpOffset: 0, topOffset: 256, maxFrames: 5)
                restored = exact.restored
                XCTAssertEqual(exact.frames, [0x10, 0x20, 0x30, 0x40])
                XCTAssertFalse(exact.truncated)
            }
        #endif

        func test_stackWalk_frameAddresses_areRealistic() {
            guard let t = emb_test_thread_create(10) else {
                XCTFail("Failed to create test thread")
                return
            }
            defer { emb_test_thread_destroy(t) }
            let (success, count, frames, _) = walkTestThread(t)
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
