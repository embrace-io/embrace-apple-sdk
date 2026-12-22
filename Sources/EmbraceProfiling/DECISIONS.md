# EmbraceProfiling — design-decision log

This file records why the iOS profiling engine (`EmbraceProfiling` and the C layer
`EmbraceProfilingSampler`) has the shape it has: the decisions made in the PR stack that built it
(#538 stack walker, #555 ring buffer, #579 sampler, #652 file-backed persistence and recovery, #717
watchOS test guard, #719 CocoaPods removal from the profiling targets, #906 CocoaPods removal from the
whole SDK (merged in from `main`), #909 these docs, all landing on `karl/profiling-engine-api`, which is PR #718, followed by
review fixes to the engine's start, stop, finalize and recovery paths pushed directly to that branch
in December 2026), including the answers to review questions that explain the code. Each entry says what was
decided, why, what was rejected, and whether it still holds, and links the PR body or review comment
it comes from. Where the code reversed or drifted from a decision, the entry says so; the commits that
changed a decision are named by subject. [ARCHITECTURE.md](ARCHITECTURE.md) gives the overview of
how the pieces fit together and [USAGE.md](USAGE.md) shows how to call the engine; both sit beside
this file.

Conventions: entry ids are `SW` (stack walker), `RB` (ring buffer), `SA` (sampler), `EN` (Swift
engine), `PS` (persistence and recovery), `PB` (packaging and build) and `TS` (testing). Status is
*in effect*, *superseded* (the decision was replaced; the entry says by what) or *open* (not settled
or not done; section 8 is the one list of everything open). A link such as `#579 r3179060703` is review comment `r3179060703` on PR #579, on
GitHub at `https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179060703`; the
source lines give the full URLs. Authors: kstenerud wrote the stack; fnewberg, fractalwrench,
ArielDemarco, ferdraghi and Copilot reviewed.

## 1. Stack walker

### SW-1. Frame-pointer walk with a full-record bounds check

**Decision.** `emb_stack_walk` reads PC and FP with `thread_get_state` (arm64 and x86_64), emits the
PC as frame 0, then follows the `[saved_fp, return_address]` chain with `ptrauth_strip`. It stops on
`max_frames`, a NULL return address, a NULL or non-ascending next FP (cycle guard), a misaligned FP,
or any frame record not wholly inside `[stack_bottom, stack_top)`. Frames are `uintptr_t`.

**Why.** The thread is suspended, so a wild read cannot be recovered from. The bound covers the whole
16-byte record, not just `fp`, because a bare `fp < stack_top` lets `record[1]` read one word past
the stack; `stack_top` is therefore documented as exclusive. 16-byte alignment is enforced on both
architectures. `uintptr_t` replaced `uint64_t` for C spec adherence (cosmetic on 64-bit).

**Alternatives.** A bare `fp < stack_top` check was the first version; review showed it reads past the
stack top, and a later reordering (`record[1]` read before the `max_frames` test) needed the full-record
bound again in #652.

**Status.** In effect. Source: [#538 body](https://github.com/embrace-io/embrace-apple-sdk/pull/538),
[#538 r3158878938](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3158878938),
[#538 r3179588869](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3179588869),
[#652 r3457088874](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3457088874).

### SW-2. The caller supplies stack bounds, resolved before the thread is suspended

**Decision.** `emb_stack_walk` takes `stack_bottom` and `stack_top` as parameters. The sampler
resolves them from the cached main `pthread_t` each cycle, before `thread_suspend`.

**Why.** `pthread_from_mach_thread_np` and the stack-address getters are not async-signal-safe; if
the target held a libpthread lock when it was suspended, resolving them inside the suspended window
could deadlock the sampler. The first version re-resolved inside the walker.

**Alternatives.** Having the Swift wrapper pass the bounds in was the review suggestion; the end state
is the same idea with the C worker doing the resolving.

**Status.** In effect. Source:
[#538 r3158825915](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3158825915),
[#538 r3162036100](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3162036100),
[#579 body](https://github.com/embrace-io/embrace-apple-sdk/pull/579).

### SW-3. The capture path is C, allocation-free, with a preallocated frame buffer

**Decision.** The Swift `StackCapture` wrapper was deleted. The sampler's worker thread owns capture;
the frame buffer (`g_stack_frames`, `max_frames` entries) is `malloc`ed once in `emb_sampler_start`
and reused for every sample.

**Why.** Any heap allocation while the target is suspended can deadlock on libmalloc's lock if the
target was inside `malloc`; this also covers the array copies in the Swift return paths. The Swift/C
bridge cost was judged too high, and a preallocated buffer also removes per-sample allocation churn.

**Alternatives.** The original Swift shape allocated, suspended, walked and resumed; a pool or a lazily
allocated fallback buffer in Swift (suggested in review,
[#538 r3159060812](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3159060812))
became moot once the file was deleted.

**Status.** In effect. Source:
[#538 r3045989906](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3045989906),
[#538 r3051374775](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3051374775),
[#538 r3162183138](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3162183138),
[#538 r3162023163](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3162023163),
[#579 body](https://github.com/embrace-io/embrace-apple-sdk/pull/579).

### SW-4. A walk returns `bool`; failures are not classified, logged or faulted

**Decision.** `emb_stack_walk` returns `false` only for bad arguments or a `thread_get_state`
failure. The sampler ignores the result: `frame_count` stays 0, the sample is skipped, and the session
continues.

**Why.** Bad arguments fail every call and are caught by tests. `thread_get_state` otherwise fails
only when the app is shutting down or the runtime is already broken, where logging cannot help and
logging inside the suspended window is forbidden. A transient failure (for example a thread caught
mid-prologue) is not worth ending the session.

**Alternatives.** A status enum (`EMB_STACK_OK`, `..._THREAD_STATE`, ...) with failure counters, or
splitting the Mach calls into Swift so the `kern_return_t` is visible, were proposed and declined.

**Status.** In effect, extended. The walk still returns `bool` and the sampler still neither logs nor
faults on it, but an optional `emb_stack_walk_info_t` out-parameter now says why every walk stopped
(`emb_stack_walk_end_t`: NULL frame pointer, NULL return address, non-increasing frame pointer, out of
bounds, misaligned, buffer full, `thread_get_state` failed, bad arguments) and how many Swift async
frames it followed. The sampler counts them (SA-16), which is the failure counter declined above, kept
outside the suspended window. Source:
[#538 r3158895921](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3158895921),
[#538 r3162364507](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3162364507),
[#579 r3179060703](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179060703).

### SW-5. Truncation: first declined, later recorded as a per-sample flag

**Decision.** When the chain still has frames after `max_frames`, the walker sets `is_truncated`
(nullable out-parameter) and the sampler stores `EMB_RECORD_FLAG_TRUNCATED` in the record header's
`flags` byte. The Swift API surfaces it as `ProfilingSample.Flags.truncated`, beside `.idle` and
`.swapped`, from both `retrieveSamples` and recovery.

**Why.** In #538 kstenerud declined a marker because the main thread will not exceed 100 frames
and the default cap is 500; fnewberg pointed out Android sampling has one, and later work added
it. The out-parameter is nullable so a caller that does not care need not declare a temporary.

**Status.** In effect; supersedes the #538 "no marker" position. The flag was internal (persisted, dropped
by the Swift API) until the December 2026 review fixes exposed the `flags` byte. Source:
[#538 r3158922211](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3158922211),
[#538 r3162378284](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3162378284),
[#652 r3526676265](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526676265),
`PROFILING-THREAD-STATE.md` §4.

### SW-6. x86_64 is supported alongside arm64

**Decision.** The walker keeps an x86_64 (`__rip`/`__rbp`) path.

**Why.** It is needed for macOS, and Intel builds could not be ruled out.

**Status.** In effect. Source:
[#538 r2964617123](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r2964617123).

### SW-7. Swift async frames are walked through, not stopped at

**Decision.** The walker clears bit 60 of each saved frame pointer before the bounds check, so a Swift
async function's frame no longer ends the walk. It does not follow the async context chain.

**Why.** Swift async functions store their caller's frame pointer with bit 60 set to mark an extended
frame (LLVM sets it in the prologue, `ORR x29, #1<<60` on arm64 and `BTS rbp, 60` on x86_64). Read as
an address it lies far above the stack, so the walk stopped there and lost everything below the first
async frame: the executor, the run loop and `main`. libunwind and lldb clear the bit the same way.

**Alternatives.** Following the logical chain of awaiting callers means reading heap-allocated async
contexts (parent pointer and resume function, a stable part of the Swift ABI on Apple platforms) inside
the suspended window. Heap pointers can't be bounds-checked like stack addresses, so each read would need
a fault-safe system call costing microseconds, against the goal of keeping that window short. Deferred
until the product wants async call attribution and the stress tests (A2) show how much main-thread time
real apps spend in async code.

**Status.** In effect. Source: commit "Walk through Swift async frames and flag externally suspended
samples".

## 2. Ring buffer

### RB-1. Lock-free, VM double-mapped, single writer and many readers

**Decision.** Samples live in a byte ring whose virtual region is mapped twice back to back
(`vm_allocate` 2x, then `vm_remap` the first half over the second with `VM_FLAGS_FIXED |
VM_FLAGS_OVERWRITE`). One writer (the sampler worker), any number of readers, no locks and no heap
allocation on the write path.

**Why.** The writer runs while the main thread is suspended, so it must be async-safe. Double mapping
makes a wrapped record contiguous, removing the split `memcpy`. With `FIXED | OVERWRITE` the kernel
must place the alias exactly, so the "placed elsewhere" branch is unreachable and needs no separate
cleanup.

**Status.** In effect. Source: [#555 body](https://github.com/embrace-io/embrace-apple-sdk/pull/555),
[#555 r3159284759](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3159284759).

### RB-2. Torn reads: from a "writes are 1 ms apart" argument to a three-phase read

**Decision.** `emb_ring_buffer_read_range` scans live headers to find the byte range (phase 1), copies
only that range into the caller's buffer (phase 2), then re-checks `oldest_pos` and drops any evicted
prefix (phase 3). Primary safety is the `oldest_pos` protocol plus a `seq_cst` fence in the writer;
the per-record seqlock `seq` is advisory defence in depth (odd means stop scanning).
`read_live_header` loads `seq` with acquire.

**Why.** The first version copied then validated once, justified by the invariant "The writer will
not write often enough to cause more than one torn read for any given reader" (writes at least 1 ms
apart, against a `memcpy` that takes microseconds).
Reviewers noted that preemption under thermal or QoS pressure can exceed that, and that a copy-first
snapshot is not a valid seqlock read. The rewrite needs no timing assumption and no retry, and no heap
allocation on the read path.

**Alternatives.** A bounded retry loop, and a per-record seqlock copy (seq before and after), were
suggested and not adopted.

**Later hardening.** "Load write_pos before oldest_pos and flag partial ring reads": the writer publishes
an eviction (`oldest_pos`) before the matching `write_pos`, so a reader that loaded `oldest_pos` first
could see one write between its two loads and compute `write_pos - oldest_pos > capacity`, which it
reported as `EMPTY`. The reader now loads `write_pos` first, and a span larger than the capacity under
that order is real corruption: the read returns the new status `EMB_RING_READ_CORRUPT` (surfaced as
`RetrieveResult.corrupt`). A read that returns fewer records than the range held (an untrustworthy header,
or an eviction mid-read) sets `stopped_early` instead of looking like a full `OK` (EN-11).

**Status.** In effect; supersedes the 1 ms cadence argument. Source:
[#555 r3008922605](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3008922605),
[#555 r3168666203](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3168666203),
[#555 r3166791018](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3166791018),
[#555 r3189016645](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3189016645),
[#579 body](https://github.com/embrace-io/embrace-apple-sdk/pull/579).

### RB-3. Eviction ordering: relaxed own-state loads, one `seq_cst` fence

**Decision.** The writer loads `oldest_pos` and `write_pos` with `memory_order_relaxed` (it is the
only thread that advances them), publishes each eviction with a release store, and issues a
`seq_cst` fence before writing record data. Readers pair that with an acquire fence before each
`oldest_pos` re-check (see RB-2).

**Why.** An acquire on the writer's own variable only costs fence time on the hot path. The fence is
needed on ARM64: without it the new data can become visible before the `oldest_pos` advance, and a
reader that checks `oldest_pos` would see a stale position over overwritten data.

**Later hardening.** "Fence ring reads before each oldest_pos re-check": the re-check loads were acquire
loads, but on ARM64 that does not stop the earlier plain header reads and the phase-2 `memcpy` from being
satisfied after them. Each re-check is now preceded by `atomic_thread_fence(memory_order_acquire)`, the
seqlock reader pattern (data reads, acquire fence, re-check). The same commit corrected the comment that
credited the writer's release store with ordering the data writes that follow it: a release store orders
earlier stores, and correctness rests on `oldest_pos` plus the writer's `seq_cst` fence, with the per-record
seqlock advisory.

**Status.** In effect. Source:
[#555 r3159162256](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3159162256),
[#555 r3166784688](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3166784688).

### RB-4. Corruption handling: no frame-count heuristic; an oversize old header aborts the write

**Decision.** The `unbelievable_frame_count` check was removed. While evicting, a header whose record
size exceeds the capacity is treated as corruption: `oldest_pos` jumps to `write_pos`, the write is
aborted and `EMB_RING_WRITE_CORRUPTION_DETECTED` is returned. The sampler turns that into a FAULTED
state.

**Why.** There is one writer, so it cannot corrupt its own headers; the heuristic had hedged a read
race that is now closed. Valid records can never exceed capacity (the write path enforces it), so the
size check catches any bad header. Earlier the code silently evicted everything and continued.

**Status.** In effect. Source:
[#555 r3159251728](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3159251728),
[#555 r3166812598](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3166812598),
[#555 r3189018961](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3189018961).

### RB-5. Failures are typed, not boolean

**Decision.** `emb_ring_buffer_create` takes a nullable `kern_return_t *kr_out`. Writes return
`emb_ring_write_status_t` (`OK`, `BAD_ARGS`, `RECORD_TOO_LARGE`, `CORRUPTION_DETECTED`). Reads set
`emb_ring_read_status_t` on the result (`OK`, `BAD_ARGS`, `RESETTING`, `EMPTY`, `TRUNCATED`,
`CORRUPT`), and the result's `stopped_early` says a read returned fewer records than the range held
because it met an untrustworthy header or the writer evicted the range mid-read.

**Why.** A bare `NULL` or `false` hides whether the cause was a Mach failure, a bad argument or a
reset in progress; callers can now log or count them.

**Status.** In effect. Source:
[#555 r3159296108](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3159296108),
[#555 r3189003828](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3189003828),
[#555 r3159314288](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3159314288),
[#555 r3189007708](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3189007708),
[#555 r3179025139](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3179025139),
[#555 r3189012151](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3189012151).

### RB-6. Size limits live above the ring buffer

**Decision.** The C ring buffer enforces only what its layout needs: a record must fit the capacity,
and `frame_count` must fit the header's `uint16_t` (in #652 the count shrank from 32 to 16 bits to
make room for `thread_state` and `flags` inside the same 16-byte header). The sampler clamps
`max_frames` to `EMB_MAX_STACK_FRAMES` (1024), and Swift `ProfilingConfiguration`'s initializer bounds the
capacity and the frame count (the limits and defaults are in [USAGE.md section 3](USAGE.md#3-configuration)).

**Why.** `emb_ring_buffer_create` is a low-level interface whose callers are assumed to have checked
sizes; any C-layer cap would be arbitrary and would change if other time-series data were stored. The
500-frame default is "comfortably paranoid" (the main thread rarely exceeds 100 frames) and the field data
backs it.

**Status.** In effect. Supersedes the #555 era `UINT32_MAX` frame limit. Source:
[#555 r3046082210](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3046082210),
[#555 r3051579602](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3051579602),
[#555 r3160537956](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3160537956),
[#555 r3160588395](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3160588395),
[#538 r3162694789](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3162694789).

### RB-7. Zero-frame writes: rejected in review, accepted by the code

**Decision (as agreed in #555).** `emb_ring_buffer_write` rejects `frames == NULL` even for a
zero-length record, so the buffer cannot fill with empty stack reads.

**Current code.** It rejects `frames == NULL` only when `frame_count > 0`, so zero-frame records are
valid in-memory records. The sampler is the guard (it writes only when `frame_count > 0`), and
recovery treats `frame_count == 0` as an unwritten slot and stops.

**Status.** Superseded: the code contradicts the #555 answer. The comment in `emb_ring_buffer_write`
says the generic ring stays general-purpose and "0-frame records remain valid for in-memory use", while
the sampler, the only writer of a persisted ring, writes only when `frame_count > 0`. Source:
[#555 r3008824407](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3008824407),
[#555 r3008892638](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3008892638).

### RB-8. Buffer reuse via `reset`; the caller guarantees no destroy during a read

**Decision.** `emb_ring_buffer_reset` uses Dekker-style mutual exclusion (`resetting` flag plus
`active_readers` counter) so a reset never overlaps an in-flight reader. The handshake operations are
`seq_cst` (the reader's increment and its load of `resetting`; the reset's store of `resetting`, its load
of `active_readers` and the store that clears the flag); the reader's decrement on exit is
`memory_order_release`. It fails rather than blocks. `emb_ring_buffer_destroy` has no reader protection; callers must know nothing is
using the buffer.

**Why.** Reset lets the engine reuse a same-capacity buffer across sessions. Destroy is used by the
engine only after `emb_sampler_is_active()` is false, so a reader counter would add cost for no
benefit.

**Status.** In effect. Source: [#579 body](https://github.com/embrace-io/embrace-apple-sdk/pull/579),
[#555 r3159333811](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3159333811),
[#555 r3160660817](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3160660817).

### RB-9. Range start is found by a linear header scan

**Decision.** Finding the first record at or after `start_ns` walks headers one by one.

**Why.** Records are variable-sized, so a time-based jump cannot be guaranteed to land on a header.
**Alternatives.** Estimating a jump from `timestamp_ns` versus `start_ns` was proposed and rejected.

**Status.** In effect. Source:
[#555 r3159221687](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3159221687),
[#555 r3160612758](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3160612758).

### RB-10. The ring buffer is opaque and the on-disk layouts are pinned

**Decision.** `emb_ring_buffer_t` is an incomplete type in the public header (`OpaquePointer` in Swift).
Its definition, `emb_ring_control_t`, `emb_ring_buffer_attach` and the file format's descriptor, trailer
and identity structs live in the private `source/emb_profiling_internal.h`; capacity is read through
`emb_ring_buffer_capacity()`. `_Static_assert`s on `sizeof` and `offsetof` pin the control block, the
descriptor, the identity and the v1 trailer to `PROFILING-DISK-FORMAT.md`. Tests reach inside through the
accessors in `emb_ring_buffer_testing.h` (TS-3), and `emb_profile_store_reset`, which the engine never
calls, moved there too. The sampler target excludes its two format documents from SwiftPM.

**Why.** Public struct fields let any caller depend on the layout, and the persisted layout is a frozen
contract: a change that moves a field now breaks the build instead of silently changing the file format.
`emb_profile_store_create` takes the session id as `const uint8_t session_id[static 16]`.

**Status.** In effect. Source: commits "Make the ring buffer opaque and pin the on-disk layouts" and
"Exclude the sampler's format docs from its SwiftPM target".

## 3. Sampler

### SA-1. One worker thread suspends the main thread for microseconds

**Decision.** A dedicated worker wakes at the configured interval, reads thread state, suspends the
main thread, takes a timestamp, walks the stack (and optionally calls the fallback walker), resumes
the thread, and then writes the record. Only the suspend-to-resume section is async-safe (no
allocation, locks, logs or Swift/ObjC). The worker ran at `QOS_CLASS_USER_INITIATED`.

**Why.** The main thread may hold any lock when suspended, so everything inside the window must be
async-safe, and the ring-buffer write happens after the thread is resumed. The QoS was one
tier below the main thread: prompt enough to finish the window quickly without competing with it.

**Status.** In effect, except the QoS: superseded by SA-17, under which the caller chooses realtime (the
default) or `QOS_CLASS_USER_INTERACTIVE`. Source: [#579 body](https://github.com/embrace-io/embrace-apple-sdk/pull/579),
`emb_sampler.c` comments (the QoS rationale has no review thread).

### SA-2. Atomic state machine; `stop()` is fire-and-forget

**Decision.** Lifecycle is a CAS state machine (`STOPPED`, `STARTING`, `RUNNING`, `STOPPING`,
`ZOMBIE`, `REAPING`, `FAULTED`). `emb_sampler_stop` is non-blocking and does not return the CAS
result; callers poll `is_active()` (which also reaps the zombie) to know the worker is gone. Review
added the transitions the header had omitted (setup failure back to `STOPPED`, `RUNNING` to `FAULTED`
on write failure, `STARTING` to `FAULTED` on a state violation).

**Why.** Start and reap need single-owner semantics. If the CAS succeeded the caller still has to
poll, and if it failed (already stopping, faulted) the state is already observable, so a return value
adds nothing. A state violation does not overwrite an existing, more specific fault reason.

**Status.** In effect; the CAS ordering is SA-11. Since the December 2026 review fixes `emb_sampler_stop` retries its CAS while the state it lost to is still
`RUNNING` or `STARTING`: trying `RUNNING` then `STARTING` once each could miss a worker moving
`STARTING -> RUNNING` between the two attempts and lose the stop, and the engine now stops a session
right after starting it (EN-2). Source: [#579 body](https://github.com/embrace-io/embrace-apple-sdk/pull/579),
[#579 r3179091716](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179091716),
[#579 r3189122691](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189122691),
[#579 r3179078687](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179078687),
[#579 r3179075329](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179075329).

### SA-3. FAULTED is terminal and deliberately leaks

**Decision.** On an unrecoverable error the sampler stores `FAULTED` and abandons the worker thread
and `g_stack_frames`: no `pthread_join`, no `free`. `start`, `stop` and further operations treat
`FAULTED` as final for the process.

**Why.** A dead Mach port or state violation means the runtime is broken; joining a worker that may be
holding the target suspended could block forever, and cleanup risks use-after-free. Leaking a few KB
is cheaper.

**Divergence.** In #579 the test-only reset was agreed to free `g_stack_frames` and clear
`g_buffer`/`g_fault_reason` when recovering from `FAULTED`. The merged `emb_sampler_reset_for_testing`
clears only the reason, its `kern_return_t`, the pause flag and the state, and its comment says the leaks are accepted. See
section 8.

**Status.** In effect (production). Source:
[#579 body](https://github.com/embrace-io/embrace-apple-sdk/pull/579),
[#579 r3179098782](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179098782),
[#579 r3189126834](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189126834).

### SA-4. Which failures fault the sampler

**Decision.** `thread_suspend` or `thread_resume` failure, a ring-buffer write failure and detected
ring corruption fault the sampler. A failed stack walk or an empty fallback result does not: the
sample is skipped.

**Why.** The first group means the target or buffer can no longer be trusted; the second is a normal
transient and logging is not allowed in the window. The write-failure path has no direct test, because
forcing a live write to fail needs an injection point that was not added.

**Status.** In effect. Source:
[#579 r3179060703](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179060703),
[#579 r3179187058](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179187058),
[#579 r3189187335](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189187335).

### SA-5. Drift recovery with a minimum-interval floor

**Decision.** After an overrun the next sleep is shortened to catch up to the original cadence, but
never below `min_sampling_interval_ms` and never above 2x the interval. The config must satisfy
`0 < min_sampling_interval_ms < sampling_interval_ms / 2` (about 10% is recommended).

**Why.** Catching up keeps the cadence; the floor stops recovery from becoming back-to-back sampling
that would starve the main thread; the ceiling guards against a deadline miscalculation producing a
huge sleep. The doc recommended about 10% without stating the enforced bound (under 50%); the header comment
states it.

**Status.** In effect; the rules are enforced by one shared validator (SA-13). Source: [#579 body](https://github.com/embrace-io/embrace-apple-sdk/pull/579),
[#579 r3179586750](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179586750).

### SA-6. Pause is a flag, not a state

**Decision.** `pause`/`resume` toggle a relaxed atomic `g_paused` instead of adding a `PAUSED` state; the
worker stays `RUNNING` and skips the suspend-walk-write block. Both calls are accepted in `STARTING` as
well as `RUNNING`, and `start_paused` (the engine's `paused:` argument) initialises the flag right after
the CAS to `STARTING`.

**Why.** The worker keeps its own cadence, so pause and resume cannot raise the suspension rate however
often they are called; drift recovery can still shorten a gap down to `min_sampling_interval_ms` (the
argument is in [ARCHITECTURE.md section 7.2](ARCHITECTURE.md#72-pause-and-resume)). Accepting `STARTING`
makes a synchronous `start(); pause()` work.

**Status.** In effect. Source: `emb_sampler.c` comments (no review thread).

### SA-7. `start` is idempotent; configs are compared field by field after clamping

**Decision.** A second `start` with the same buffer and config returns `ALREADY_RUNNING`; a different one
returns `CONFIG_MISMATCH`. `OK` is returned only by the call that started a fresh session, and a `start`
that finds another call's `STARTING` returns `IN_PROGRESS` without comparing. `max_frames` is clamped to
1024 before the comparison. Equality is a field-by-field function guarded by a `_Static_assert` on the
struct size, not `memcmp`.

**Why.** Clamping after the check made a repeat call with the same original config look different.
`memcmp` is unsafe because the struct has padding the caller may not have zeroed. A distinct
`ALREADY_RUNNING` lets a caller that chose its buffer from an earlier state snapshot (the Swift engine,
see EN-2) tell a fresh session apart from one that was already there. `STARTING` is not compared
because its owner may still be writing `g_config` and `g_buffer`, which are plain stores.

**Status.** In effect (the `memcmp` in the thread was replaced). Until the December 2026 review fixes the idempotent call returned
`OK` and `STARTING` returned `BUSY`. The failure results are split by cause (SA-13). Source:
[#579 r3179068877](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179068877),
[#579 r3189106860](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189106860).

### SA-8. The main thread is resolved at load time or on the first `start` from main

**Decision.** A `__attribute__((constructor))` caches the main thread's Mach port and `pthread_t` when
the library loads on main. If it loaded elsewhere (for example `dlopen` on a background thread), the
first `start` must run on the main thread, otherwise it returns `NO_MAIN_THREAD`.

**Why.** The Mach port of the target is needed in the worker and cannot be looked up from another
thread. The header now documents the second case because the failure otherwise only appears in
`os_log` debug output.

**Status.** In effect. Source:
[#579 r3179568895](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179568895),
[#579 r3189217679](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189217679).

### SA-9. A fallback-walker hook exists; nothing is wired to it

**Decision.** The sampler calls an optional `fallback_walker` (signature matching KSCrash's
`ksbt_captureBacktraceFromSuspendedMachThread`) when the frame-pointer walk returns fewer than
`min_frames` (default 3), with the target still suspended. `min_frames` is a field of the C
config. `ProfilingEngine` always passes `fallback_walker: nil` and fixes `min_frames` at 3 (the
internal `minFramesPerSample`), so the threshold currently has no effect.

**Why.** Three is the largest depth guaranteed useless on any thread: a failed walk yields the PC
plus at most one bogus frame, and a bogus third in-range frame is effectively impossible. A negative
return is a defensive guard (KSCrash's contract is `>= 0`); `<= 0` both mean "skip". KSCrash does not
need updating for the engine to work; DWARF unwinding in a future version is what the fallback could use.
The cost of the slower walk was unmeasured when the hook was added; if too slow it is simply not
hooked in.

**Status.** Hook in effect; wiring is open (KSCrash is already pinned at `exact: "2.6.0"`). Source:
[#538 r3046012970](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3046012970),
[#538 r3051495419](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3051495419),
[#538 r3162012424](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3162012424),
[#538 comment 4346709036](https://github.com/embrace-io/embrace-apple-sdk/pull/538#issuecomment-4346709036),
[#579 r3165875249](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3165875249),
[#579 r3189094123](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189094123),
[#579 r3179177653](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179177653),
[#579 r3189169639](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189169639).

### SA-10. Thread run state is read before the thread is suspended

**Decision.** Each record carries the main thread's `run_state` (from `thread_info`, not
`thread_get_state`) in the header's `thread_state` byte, plus idle and swapped flags, all read before
`thread_suspend`. The values mirror Mach `TH_STATE_*`; an unknown value maps to `ProfilingSample.ThreadState.unknown`
in Swift.

**Why.** It lets a flame graph separate on-CPU work from blocked or idle stacks. The reasons for reading
it before the suspend (the `mach_msg` RPC, XNU's `run_state` on a suspended thread, the small race) are in
`PROFILING-THREAD-STATE.md` §2; see TS-4 for how the Swift and C enums are kept in step with Mach.

**Status.** In effect. Source: [#652 body](https://github.com/embrace-io/embrace-apple-sdk/pull/652),
[#652 r3526663658](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526663658),
`PROFILING-THREAD-STATE.md`.

### SA-11. Successful state CASes are `acq_rel`

**Decision.** Every successful sampler state CAS uses `memory_order_acq_rel` (a failed one stays relaxed).

**Why.** The non-atomic globals (`g_worker`, `g_stack_frames`, `g_buffer`, `g_config`) are handed from
owner to owner by the state transitions. A winning `STOPPED -> STARTING` CAS must synchronize with the
reaper's release CAS to `STOPPED`, or the starter could read `g_stack_frames` and `g_buffer` values the
previous session's reaper had not yet finished writing; likewise the reaper's acquire CAS has to see the
worker's and the starter's writes before it joins `g_worker`.

**Status.** In effect. Source: commit "Make successful sampler state CASes acq_rel".

### SA-12. The worker's handle is stored before the worker can run

**Decision.** `emb_sampler_start` creates the worker with `pthread_create_suspended_np` into a local,
stores it in `g_worker`, and only then resumes it with `thread_resume` on its Mach port. A failed
create reverts to `STOPPED`; a worker that was created but cannot be resumed faults the sampler (it can
never run or be joined, so the thread and frame buffer are leaked as in SA-3), and `err_out` is 0 in
that case.

**Why.** With a plain `pthread_create`, a `stop()` followed by a reap could run before the create
returned and stored the handle, so the reaper joined a stale or zero `g_worker` and leaked the real
worker. A suspended worker cannot reach `ZOMBIE` before the store, and the `thread_resume` call orders
the store before the worker's first instruction. A "handle published" flag the worker waits on was the
alternative; creating the thread suspended needs no wait in the worker.

**Status.** In effect. Source: commit "Store the worker handle before the worker can run".

### SA-13. Each start failure has its own result, and one validator holds the config rules

**Decision.** The retired `EMB_SAMPLER_START_ERROR` (3, never returned now) is split into
`INVALID_ARGS`, `FAULTED`, `NO_MAIN_THREAD`, `NO_MEMORY` and `THREAD_CREATE_FAILED`, appended after the
existing values so none changed number. `emb_sampler_start` takes a nullable `err_out` that carries
the `pthread_create` error. Those failures log with `os_log_error`, since they happen outside the
suspend window. `emb_sampler_config_validate` returns the first rule a config breaks
(`EMB_SAMPLER_CONFIG_*`): interval at least `EMB_SAMPLER_MIN_INTERVAL_MS` (10),
`0 < min_sampling_interval_ms < sampling_interval_ms / 2`, `1 <= max_frames <= EMB_MAX_STACK_FRAMES`,
and `min_frames <= max_frames`; `emb_sampler_start` runs it after clamping `max_frames`.

**Why.** One code for six causes left the Swift layer unable to tell a missing main thread (the caller can
fix it) from an allocation failure or an engine bug. The rules lived only in Swift while the C header
described a looser one (it said the minimum interval had to be at most the interval, the code needed it
under half), so a C caller could start a config Swift would reject. The validator is a pure function with
no state or logging.

**Status.** In effect. The engine maps each result to a `StartResult` case (EN-11). Source: commit "Name
each sampler start failure and share the config validator".

### SA-14. Fault causes are recorded; a zero timebase is guarded

**Decision.** A failed `thread_suspend` or `thread_resume` stores its `kern_return_t` in an atomic int,
read through `emb_sampler_get_fault_kern_return()` (`KERN_SUCCESS` for any other fault), and the fault
reason names the step that failed ("thread_suspend failed") instead of a cause the code never checked.
`emb_sampler_start` falls back to a 1:1 timebase, with an error log, when `mach_timebase_info` fails or
returns a zero numerator or denominator.

**Why.** The Mach error is the only evidence of what broke the main thread's suspension, and a fault is
permanent (SA-3), so it is worth keeping. A zero timebase would divide by zero when converting the
intervals; 1:1 is the real ratio on Intel, and on Apple silicon it makes intervals about 41x longer, so
the sampler suspends the main thread less often, never more.

**Status.** In effect. Source: commits "Record the Mach error behind a suspend or resume fault" and
"Guard the sampler against a zero mach timebase".

### SA-15. A sample flags a thread someone else already held suspended

**Decision.** The pre-suspend `thread_info` read also checks `suspend_count`; above zero sets
`EMB_RECORD_FLAG_EXTERNALLY_SUSPENDED` (bit 3), exposed as `ProfilingSample.Flags.externallySuspended`.

**Why.** Stop-the-world garbage collectors (Unity's Boehm GC), other sampling profilers (Sentry's),
hang detectors (Embrace's own) and debuggers suspend the main thread too. Mach suspend counts nest, so
sampling still works, but such a sample shows where the thread was frozen, not where it spent time, and
reads as a hot spot in app code. The flag lets consumers label those samples and lets the SDK notice
another profiler running in the same app. The value comes from a read the worker already makes, so it
costs nothing.

**Status.** In effect. Approximate: read before the sampler's own suspend, so a suspension that starts
in between is missed. Source: commit "Walk through Swift async frames and flag externally suspended
samples".

### SA-16. The sampler counts its own cost, and names its worker

**Decision.** The worker keeps counters that `emb_sampler_get_stats` (C) and `ProfilingEngine.statistics`
(Swift) report: attempts, written and dropped samples, truncated walks, why each walk stopped,
suspension time (total, max and a 16-bucket log2 histogram in microseconds), interval overruns,
externally suspended samples and Swift async frames walked, and, since SA-17, how the worker was
scheduled. They reset whenever a start launches a worker and keep their values after a stop or fault. The worker names itself `com.embrace.profiling.sampler`
before anything else.

**Why.** The engine recorded nothing about its own cost, and the stress suites, device runs and later
field telemetry all need it: suspension time is what the main thread pays, and the histogram is how a
slow walker (the fallback, if ever wired) would show. The externally suspended count is the input to
detecting another profiler in the same app. The name lets crash reports, Instruments and a watchdog
identify the worker.

**How.** The worker is the only writer, so each counter is an `_Atomic uint64_t` updated with a relaxed
load and store, no read-modify-write; readers use relaxed loads and get fields that may be a sample
apart, which is fine for counters and documented. Suspension is timed with `mach_absolute_time` (a
commpage read, safe in the suspended window) just before `thread_suspend` and just after
`thread_resume`, converted with the timebase `start` caches. Every counter update happens outside
the suspended window: the attempt count just before the pre-suspend `thread_info`, the rest after
`thread_resume`. The reset runs in `start` after the worker is created suspended and before it is
resumed, so no worker writes concurrently. The cost is two clock reads and about a dozen relaxed stores
per sample.

**Status.** In effect. The cost is not yet measured (section 8).

### SA-17. The caller chooses the worker's scheduling; realtime by default

**Decision.** `emb_sampler_config_t.worker_policy` (Swift `ProfilingConfiguration.workerPolicy`) chooses how
a session's worker is scheduled: realtime, `THREAD_TIME_CONSTRAINT_POLICY` with the sampling interval as its
period, a 0.5 ms computation and a 1 ms constraint, preemptible; or `QOS_CLASS_USER_INTERACTIVE`. Zero
(`EMB_SAMPLER_WORKER_POLICY_DEFAULT`, Swift `nil`) is realtime. The SDK is meant to set it from remote config.
The worker sets `USER_INTERACTIVE` first and then asks for realtime, so when the kernel refuses realtime it
runs at `USER_INTERACTIVE`, not at its creator's QoS, and logs it. `emb_sampler_stats_t` and
`ProfilingEngine.Statistics` report the requested and applied policy (`UNCHANGED` / `.unchanged` if the worker
could set neither), the kernel's answer, and demotions, with the counters' lifecycle (SA-16), so one read gives
the server both. Configs compare with `DEFAULT` taken as `REALTIME`, so a remote config that starts naming
realtime explicitly doesn't turn an idempotent start into `CONFIG_MISMATCH`; the stats keep the raw request. SA-1's `USER_INITIATED` is gone, and so is
the test-only switch an earlier commit on this branch had for `USER_INITIATED`, `USER_INTERACTIVE` and realtime.

**Why.** The worker holds the main thread suspended while it walks, so when it is preempted inside that
window, the main thread waits with it. The profiling stress harness (`Examples/ProfilingStress`, #917) measured
each policy on an iPhone 17e (iPhone18,5, iOS 27.3, 6 cores) at a 10 ms interval:

- **cpuContention** (lockStorm on the main thread while 12 threads, twice the core count, burn CPU at
  `USER_INTERACTIVE`), 10 s, 3 runs each. `USER_INITIATED` took 294 to 303 of about 1,000 samples, with
  suspensions of up to 61 to 113 ms. `USER_INTERACTIVE` took about 1,010, max 125 µs; realtime about 1,010,
  max 33 µs.
- **cpuContention, 30 s, 5 runs each.** `USER_INTERACTIVE` failed the suspension budget in 2 of 5 runs: 5
  suspensions over 2 ms in 15,056 samples, up to 19.04 and 18.28 ms, in bursts (one run had four, p99.9
  4.1 ms); an earlier single run had one of 15.06 ms. The phone stayed at thermal state nominal throughout, so
  that tail is scheduling, not heat. Realtime had none over 2 ms in 15,060 samples, worst 54 µs (run maxima
  28.7 to 53.6 µs), at thermal nominal, then fair.
- **A long lockStorm** (1,000 s, off the charger): `USER_INTERACTIVE` max 50 µs, realtime 53 µs, none over
  2 ms for either; `USER_INITIATED` max 6.03 ms.

At `USER_INTERACTIVE` the app's own user-interactive threads share the worker's priority band, so under load
the worker can lose a quantum while the main thread is suspended; nothing at a QoS class preempts a realtime
thread. The cost is small: realtime reserves 0.5 ms of CPU per period and a sample uses about 30 µs, about
0.3% of a core at 10 ms, plus one `THREAD_BASIC_INFO` call per sample for the demotion check. The risk is that
realtime is unusual for an SDK: Apple's guidance aims time-constraint policies at audio and video, it puts the
worker beside an app's own realtime audio threads, whose I/O deadlines are typically looser than its 1 ms
constraint, and its energy cost on an idle app is unmeasured (section 8). That is why the choice is the
caller's rather than a hidden default: remote config can switch the field to `USER_INTERACTIVE` as a kill
switch, and the statistics show which policy ran and whether it was refused or demoted.

**Demotion.** The kernel does not demote a time-constraint thread for overrunning its computation; that costs
it the period's deadline. Its CPU failsafe demotes a realtime thread after about a second of continuous CPU
(1.0 s on macOS, restored about 1.5 s later), which a worker that blocks every tick does not reach. The demotion
the field will show is the throttle on a backgrounded (darwinbg) process: on macOS a backgrounded process's
realtime thread ran timeshare at priority 4, and was realtime again once the state ended. So a demotion most
likely means a sample taken, or a session stopped, while the app was in the background. The server should get
the app's state with it, and should not flip the kill switch on demotion alone. A demoted worker has no QoS
floor: a successful `thread_policy_set` removes the thread's QoS, and on macOS `pthread_set_qos_class_self_np`
then fails with `EPERM` for good, while realtime, while demoted, and even after a switch back to
`THREAD_STANDARD_POLICY`, so there is nothing to re-assert. While backgrounded that costs nothing (the throttle
caps every thread of the app); after the failsafe the worker ran at priority 0 on macOS until it was restored.

**How.** The worker applies its session's policy once, after naming itself and before its first sample,
outside any suspend window. The policy is part of the config's identity (`sampler_configs_equal`), so a running
session keeps its own and a start with another returns `CONFIG_MISMATCH`; `emb_sampler_config_validate`
rejects an unknown value (`EMB_SAMPLER_CONFIG_WORKER_POLICY_UNKNOWN`, so `start` returns `INVALID_ARGS`). The
period is fixed per session; an interval too long for 32-bit ticks (about 179 s on Apple silicon) asks for
period 0, aperiodic. A paused worker still wakes once per period and sleeps again after a few µs. Demotion is
read from `THREAD_BASIC_INFO`'s policy (`POLICY_TIMESHARE`), since `thread_policy_get` reads a demoted thread's
saved parameters back unchanged: after each unpaused sample, counted, and once as the worker exits normally.
Test seams make the worker report a refusal (`emb_sampler_set_worker_realtime_refusal_for_testing`) or a
demotion (`emb_sampler_set_worker_realtime_reading_for_testing`), and expose the tick conversion
(`emb_sampler_ns_to_ticks32_for_testing`).

**Status.** In effect; supersedes SA-1's `USER_INITIATED` and the `USER_INTERACTIVE` default of commit "Run the
sampler worker at USER_INTERACTIVE". Source: that commit, "Run the sampler's worker at realtime by default" and
"Report realtime demotion as backgrounding and harden its tests" (the macOS measurements above were taken for
it).

### SA-18. Each wake-up comes a random delay past its deadline

**Decision.** The worker keeps one deadline per interval, as before, and sleeps until a uniform random delay in
`[0, interval)` past each one, but never less than the min interval from now. The random source is a per-session
xorshift64* the worker seeds from `arc4random_buf` before its first sample.

**Why.** A sampler that wakes at exact multiples of its interval samples anything paced by a timer, the display
or an audio callback at the same phase every time, so it can over- or under-count that work without limit. A
realtime worker (SA-17) wakes on time to within microseconds, which made it real: A2's `asyncStream` scenario,
whose `@MainActor` consumer spends about 150 µs of each 1 ms element on the main thread, had the consumer in 1-5
of 801 samples at realtime and 64-133 at `USER_INTERACTIVE`, whose wake-up latency spread its phase by accident
(iOS 27.3 simulator, same code, only the policy changed). With the delay, realtime had it in 123-138 of 800, the
15% its duty cycle predicts. A delay across the whole interval puts each sample at a uniform point of its own
interval, so a share of samples estimates a share of time whatever the work's period; only the floor, which moves
a wake-up that would land within the min interval of the last one later, skews it, slightly.

**How.** The deadlines advance one interval at a time, so the mean rate is the interval's. An overrun keeps its
meaning: an iteration that ends more than `interval - min interval` after the wake-up it was scheduled for (its
deadline plus its delay) counts, and the schedule is re-anchored so the next deadline, at the same offset, is the
min interval from now, rather than catching up with back-to-back samples. A late wake-up alone no longer counts,
as it would if the check compared the bare deadline with now. The floor on each wake-up keeps them at least the
min interval apart (the promise `pause` makes). Consecutive gaps range over `[min interval, 2 x interval)`, so a
stop or a pause is seen within two intervals, not one. The realtime period stays the interval, the average
arrival rate.

**Status.** In effect. Source: commit "Jitter the sampler's wake-ups so it can't lock to periodic work".

## 4. Swift engine

### EN-1. A CAS gate guards engine state, never `os_unfair_lock`

**Decision.** `ProfilingEngine` protects `ringBuffer`, `readBuffer`, `store` and the active session
name with an atomic-bool CAS flag (`EmbraceAtomicsShim`), acquired with a sleep-spin that gives up
after 10 ms (250 ms for `recoverableSessions` and `delete`, which run off main at launch). `start`,
`retrieveSamples`, `flush`, `finalizeStorage`, `recoverableSessions` and `delete` take it; `stop()`,
`pause()` and `resume()` do not.

**Why.** Waiting on a kernel-tracked lock can stall behind a main thread the sampler has suspended, for
as long as the suspension lasts (forever if main is left suspended after a fault), and a plain CAS flag
lets waiters time out after a bounded wait instead; the full explanation is in
[ARCHITECTURE.md section 8](ARCHITECTURE.md#8-concurrency-model). In #652 the gate became fail-closed for
operations that could touch the live file (see PS-10), and the code calls it the backing gate, named for
the backing storage it guards rather than for sample capture: `acquireBackingGate` and
`releaseBackingGate` in `ProfilingEngine.swift`.

**Status.** In effect. Source: [#579 body](https://github.com/embrace-io/embrace-apple-sdk/pull/579),
[#579 r3165845403](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3165845403).
The naming was raised in [#652 r3525506200](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3525506200),
a question with no reply in the thread; the outcome comes from the code, not from that comment.

### EN-2. Results are fail-fast enums, not thrown errors

**Decision.** `start` returns `StartResult` and `retrieveSamples` returns `RetrieveResult` (both
`Equatable` and `Sendable`); neither throws. Contention returns `.busy` once the gate's 10 ms wait runs
out, instead of blocking.

**Why.** Review recorded only "fail-fast": every outcome (`.faulted`, `.notSupported`,
`.storageSetupFailed`, contention) is an expected condition, so callers switch over a value.

**Alternatives.** Copilot suggested mapping the C `start` result directly when the sampler is active;
the code always calls `emb_sampler_start` and maps its result. An `is_active` snapshot taken under the
gate only chooses whether to keep the current backing. Until the December 2026 review fixes it also chose between `.alreadyActive`
and `.started`, so a worker that exited after the snapshot made a fresh session report `.alreadyActive`
on the old backing, dropping a file-backed caller's directory and session id, and a `start` while
`STOPPING` reported `.alreadyActive`. Now `OK` from C always means a fresh session: after an "active"
snapshot the engine stops that session and returns `.previousSessionStopping`, and `BUSY` maps to it
(the reasoning is in [ARCHITECTURE.md section 7.1](ARCHITECTURE.md#71-start-semantics-in-the-engine)).

**Status.** In effect; the case lists changed (EN-11, EN-12). Source: [#579 body](https://github.com/embrace-io/embrace-apple-sdk/pull/579),
[#579 r3138152961](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3138152961),
[#579 r3179180439](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179180439),
[#652 r3525362562](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3525362562)
(the race).

### EN-3. Retrieval builds one flat frame array

**Decision.** `retrieveSamples` copies the matching ring range, then makes two passes: count frames,
then allocate one `[UInt]` and one `[ProfilingSample]`, each of whose `frames` is a `StackFrames` view
over a range of that flat array.

**Why.** Two allocations per call regardless of sample count, with a stated 40-60% memory reduction
against one array per sample.

**Status.** In effect. Source: [#579 body](https://github.com/embrace-io/embrace-apple-sdk/pull/579).

### EN-4. The public surface is read-only

**Decision.** `ProfilingSample.init` and `ProfilingResult.init` are internal; customers receive
values and never build them. `ProfilingConfiguration`, `ProfilingSample`, `StackFrames` and
`RecoverableSession` are `Hashable` and `Sendable`; `ProfilingResult` is `Equatable` and `Sendable`;
`StartResult`, `RetrieveResult`, `State` and `SessionRecoveryResult` are `Equatable` and `Sendable`; the
smaller outcome enums (`FlushResult`, `FinalizeResult`, `DeleteResult`, `RecoveryFailure`,
`RecoveryListError`) are `Hashable` and `Sendable`. `ProfilingConfiguration` is public, with defaults
for every parameter.

**Why.** Tightening before release is cheap; making a public initializer internal afterwards is a
source break. Tests use `@testable import`.

**Alternatives.** Review also asked `StackUnwindMethod` to be `Equatable`, `Hashable`, `CaseIterable`
and `Sendable`
([#538 r3159024803](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3159024803));
that type was deleted with `StackCapture.swift` (see section 8).

**Status.** In effect. Source:
[#579 r3179241986](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179241986),
[#579 r3179242274](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179242274),
[#579 r3179587473](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179587473).

### EN-5. `isActive` is the safe-to-free signal; `isCapturing` is not

**Decision.** `isCapturing` is true only for `RUNNING` and not paused. `isActive` (wrapping
`emb_sampler_is_active()`) is true through `STARTING`, `RUNNING` and `STOPPING`, and polling it also
reaps the worker. `stop()` points callers at `isActive` for teardown.

**Why.** `isCapturing` flips false when `stop()` moves to `STOPPING`, while the worker may still be
suspended on the main thread or about to write; destroying the buffer then would be a use-after-free.
`isCapturing` keeps its meaning ("samples are flowing right now"). `state` (EN-14) reads the state
without reaping; only `isActive` and `waitUntilInactive` reap.

**Status.** In effect. Source:
[#579 r3179084690](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179084690),
[#579 r3189115955](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189115955).

### EN-6. Configuration is validated up front

**Decision.** `ProfilingConfiguration`'s initializer checks every parameter up front (the rules are in
[USAGE.md section 3](USAGE.md#3-configuration)) and throws `ValidationError` for invalid input.
`minFramesPerSample` is internal and fixed at 3 until a fallback walker is wired.

**Why.** A bad config should fail up front, not as a fault later; below 128 KB the ring churns, above
10 MB it wastes RAM. The doc minimum of 10 ms was not enforced at first.

**Status.** In effect, now checked at construction instead of at `start` (EN-10). Source:
[#579 r3138153095](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3138153095),
[#579 r3165875249](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3165875249),
[#579 r3189094123](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189094123).

### EN-7. Buffer lifecycle across `start`/`stop`

**Decision.** `stop()` keeps samples readable. A `start` that finds the sampler inactive clears them
(the cases are in [ARCHITECTURE.md section 7.1](ARCHITECTURE.md#71-start-semantics-in-the-engine); the
caller-facing rule is in [USAGE.md section 4](USAGE.md#stopping-and-restarting)). A same-capacity in-memory
restart retries `emb_ring_buffer_reset` up to three times if a reader blocks it. If the C start fails, a
buffer created for that call is torn down immediately, and a file-backed one's session file is removed
(only that call's file, never an earlier session's). A `start` while the sampler is still active leaves
the backing alone.

**Why.** Samples after `stop` are needed for retrieval. A failed start used to hold a buffer until the
next call; it is released now so a later refactor cannot trip over it. The `retrieveSamples` doc
comment says the same. Until the December 2026 review fixes the session file of a failed file-backed start stayed on disk with a
committed identity and no samples, so the next launch listed it as recoverable.

**Status.** In effect. Source:
[#579 r3179585048](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179585048),
[#579 r3289239618](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3289239618),
[#579 r3302153886](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3302153886).

### EN-8. A process-wide singleton; watchOS compiles to a no-op

**Decision.** `ProfilingEngine.shared` is the only instance, and on watchOS every call returns a
not-supported value: `.notSupported` from `start`, `.notStarted` from `retrieveSamples`,
`.notFileBacked` from `flush` and `finalizeStorage`, `[]` from `recoverableSessions`, and an
`ENOTSUP` failure from `recover` and `delete` (the body is behind `#if os(watchOS)`).

**Why.** The C sampler holds process-global state (one worker, one main-thread port), so there is
only ever one engine. `thread_suspend` and `thread_resume` are unavailable on watchOS.

**Status.** In effect. Source: [#652 body](https://github.com/embrace-io/embrace-apple-sdk/pull/652),
[#717 body](https://github.com/embrace-io/embrace-apple-sdk/pull/717).

### EN-9. A session id is a typed value, and storage is an enum

**Decision.** `ProfilingSessionID` wraps a `UUID` (`init(_:)`, `init?(hexString:)`, `random()`,
`hexString`). `start` takes `storage: ProfilingStorage`, either `.inMemory` or
`.file(directory:sessionId:)`. `RecoverableSession.sessionId` is a `ProfilingSessionID`, and the listing
skips a file whose name stem does not parse as one. The id must be unique per session: create uses
`O_TRUNC`, so reusing one destroys the earlier file (PS-11), and the type documents that.

**Why.** The `[UInt8]?` id could be the wrong length, a missing one gave a session whose id nobody could
see, and the file-backed arguments were two optional parameters that had to be given together. The enum
makes the invalid combinations unrepresentable, and the same type goes out at `start` and comes back from
recovery. The core SDK owning id generation (the open question in #652) is still the host's call:
`random()` is for a host that has no id of its own.

**Status.** In effect; supersedes PS-7. Source: commit "Give profiling sessions a typed id and storage
choice".

### EN-10. `ProfilingConfiguration` is valid by construction

**Decision.** The initializer throws `ValidationError`, whose cases name the field, the value given and the
accepted range, so a `ProfilingConfiguration` value is always valid and `start` has no invalid-configuration
result. `minSamplingIntervalMs` defaults to `nil`, meaning `max(1, samplingIntervalMs / 10)`, so changing
only the interval stays valid. `ProfilingConfiguration.default` is a static. `minFramesPerSample` is internal
and fixed at 3 (clamped to `maxFramesPerSample`) until a fallback walker exists. The rules are the ones
`emb_sampler_config_validate` enforces (SA-13), in the same order, with the buffer bounds as this layer's
own.

**Why.** Checking at `start` made the invalid state representable everywhere upstream of it. A fixed
floor would make a short interval such as `samplingIntervalMs: 20` invalid on its own, which the
derived default avoids. The fallback threshold has no effect today, so it is not a parameter.

**Status.** In effect; supersedes the up-front check in EN-6. Source: commit "Make ProfilingConfiguration
valid by construction".

### EN-11. Start, read and recovery outcomes are typed, with an `isComplete` flag

**Decision.** `StartResult` has `started`, `alreadyActive(ActiveSession)`, `busy`, `previousSessionStopping`,
`configMismatch(active:)`, `resourceAllocationFailed`, `storageSetupFailed(StorageFailure)`,
`samplerStartFailed(SamplerStartFailure)`, `faulted(reason:)` and `notSupported`; the failure types carry the
`kern_return_t`, errno and store-create stage. `RetrieveResult.success` and `SessionRecoveryResult.recovered`
carry `isComplete: Bool`, which is false when the C read set `stopped_early` or the Swift parse stopped at a
record it could not trust, and when the recovery walk stopped before `write_pos`; `RetrieveResult` also has
`corrupt` (the C `CORRUPT` status; an unknown status maps there too). `RESETTING` maps to `busy`. The
recovery enum drops `notSupported` (no handle can exist on watchOS) and `ProfilingResult` no longer
carries `recoveryStoppedEarly`. An unknown C recovery status maps to `unsupportedVersion`, so the file is
kept.

**Why.** One outcome per cause lets a caller log, retry or give up correctly, and a partial read can no
longer pass for a complete one. `isComplete` is on the success case, not on `ProfilingResult`, because it
describes the read and not the samples. Mapping the C `ALREADY_RUNNING` and `IN_PROGRESS` to
`alreadyActive` keeps the engine's snapshot and the C result consistent (EN-2).

**Status.** In effect; supersedes the case lists in EN-2 and the `recoveryStoppedEarly` field of PS-14.
Source: commit "Report every start, read and recovery outcome as a typed result".

### EN-12. The calls that used to do nothing silently say what happened

**Decision.** `flush()` returns `FlushResult` (`flushed`, `notFileBacked`, `busy`), `finalizeStorage()`
`FinalizeResult` (`finalized`, `notFileBacked`, `stillActive`, `faulted`, `busy`, `writeFailed`), `delete(_:)`
`DeleteResult` (`deleted`, `alreadyGone`, `isActiveSession`, `busy`, `failed(errno:)`; `delete` holds the
gate through the `unlink`, so a `start` reusing the id cannot create the file in between) and
`recoverableSessions(in:)` throws `RecoveryListError` (`busy`, `ioError(errno:)`); a directory that does not
exist lists as empty. All are `@discardableResult` where they return. `recoverableSessions` and `delete`
wait up to 250 ms for the gate, since they run off main at launch.

**Why.** A skipped finalize and a successful one looked the same, and a caller could not tell contention
from "nothing to do". The longer recovery timeout trades a slower failure for fewer spurious `busy`
results when a concurrent `start` holds the gate.

**Status.** In effect; supersedes the skip-silently behaviour in PS-8 to PS-10. Source: commit "Say what
flush, finalize, delete and the listing did".

### EN-13. A sample's frames are a zero-based `StackFrames` view

**Decision.** `ProfilingSample.frames` is a `StackFrames` (a `RandomAccessCollection` of `UInt`, `Hashable`
and `Sendable`) that views a range of the result's shared flat array, so `frames[0]` is the sample's first
frame. The range is internal, and equality compares the addresses, not the ranges.

**Why.** The flat array stays (EN-3) but callers no longer index it with a range they must keep
alongside the sample. The view holds the shared array and copies nothing per sample.

**Status.** In effect; supersedes `frameRange` and `frames(for:)` in EN-3. Source: commit "Give each
sample a zero-based StackFrames view".

### EN-14. The sampler's state is one enum, and callers can wait for it to settle

**Decision.** `ProfilingEngine.State` is `idle`, `starting`, `running(paused:)`, `stopping` or
`faulted(reason:)`, read from one C state read, and replaces `isPaused`, `isFaulted` and `faultReason`.
`isActive` and `isCapturing` stay. `waitUntilInactive(timeout:)` polls `isActive` every millisecond until
the worker is reaped or the timeout passes; it blocks, so it is not for the main thread.

**Why.** Three properties read at different moments could contradict one another; one read cannot.
`stopping` covers `STOPPING`, `ZOMBIE` and `REAPING`, since a caller can do nothing different in them.
The wait gives the finalize recipe (PS-9) a call to sequence on instead of a hand-written poll loop.

**Status.** In effect. Source: commit "Expose the sampler's state as one enum and add waitUntilInactive".

### EN-15. `ThreadState` is nested, and the engine's backing is private

**Decision.** The thread state is `ProfilingSample.ThreadState`, with `.unknown` documented as "not
captured, or a raw value this build does not recognize". The engine's backing variables (ring buffer,
read buffer, store, active file name) are private or `private(set)`; the test target reaches them through
the `+Testing` helpers.

**Why.** The thread state is a field of a sample, so it belongs to that type. A private backing means only
the engine, under its gate, changes the ring buffer, store and read buffer.

**Status.** In effect. Source: commit "Nest ThreadState in ProfilingSample and hide the engine's backing".

## 5. Persistence and recovery

### PS-1. Persistence is a file-backed `MAP_SHARED` ring

**Decision.** In file-backed mode the same lock-free ring buffer is attached over a double-mapped
`MAP_SHARED` file mapping, and its control block moved into the mapping. Samples land in the page
cache and the kernel writes dirty pages even when the process dies (crash, OOM, Jetsam `SIGKILL`).
In-memory mode is the default and unchanged.

**Why.** No explicit I/O on the sampling hot path, and nothing the process has to do while dying. It
was validated on the macOS host and a physical device across all kill modes.

**Status.** In effect. Source: [#652 body](https://github.com/embrace-io/embrace-apple-sdk/pull/652),
`PROFILING-DISK-FORMAT.md` §1.

### PS-2. Metadata at the file tail, behind a frozen 16-byte identity

**Decision.** The data region is at offset 0. After it come a control page and a write-once metadata
page; the last 16 bytes are `magic + format_version`. A trailer just before it records offsets, page
size and record sizes, including its own `trailer_bytes`. The file is pre-sized (`ftruncate`) to
`data_capacity + footer_bytes`, never appended. The descriptor reserves `image_table_offset`/`_bytes`
(both 0 in v1).

**Why.** A reader finds the version by `fstat` and reading the last 16 bytes without knowing the
capacity or layout, and the data region (which needs alignment) stays at offset 0 across versions.
`trailer_bytes` lets a newer build step over an older trailer without keeping a table of struct sizes,
and the image-table fields leave room to embed an image table later without a format break.

**Status.** In effect. Source:
[#652 r3526606951](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526606951),
[#652 r3526617276](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526617276),
[#652 r3526604386](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526604386),
[#652 r3593339994](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3593339994),
`PROFILING-DISK-FORMAT.md`.

### PS-3. `format_version == 0` is both the finalized tombstone and the "mid-mutation" marker

**Decision.** Version 0 means "disregard this file". It is written during create (the real version is
committed last), briefly during an in-place reset, and by `finalizeStorage()`.

**Why.** A crash mid-mutation leaves a file that is ignored rather than half-read, with one frozen
field to check.

**Alternatives.** A dedicated "finalized" version was raised (the readability of "invalid means
finalized" is poor, and the review noted that `RecoverableSession.Status.finalized` would also cover a
crash mid-reset) and left unanswered. Through the engine the mid-reset case cannot occur: it never calls
`emb_profile_store_reset` (only tests do), and a crash during create leaves a zeroed identity that reads as
not ours, so `.finalized` means `finalizeStorage()` ran.

**Status.** In effect; the alternative is open. Source:
[#652 body](https://github.com/embrace-io/embrace-apple-sdk/pull/652),
[#652 r3526751646](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526751646).

### PS-4. Class B file protection and write-once metadata

**Decision.** On data-protection platforms the file gets protection class B
(`NSFileProtectionCompleteUnlessOpen`); not applied on macOS. The metadata page is `mprotect`ed
read-only after create, with a `PROT_NONE` guard page between the data region and the footer.

**Why.** Class B lets the open file keep accepting writes after the screen locks. The guard page and
read-only metadata turn a runaway write into an immediate fault instead of silent footer corruption
(an unrecoverable file). Both `mprotect` calls are best-effort: if the unprotect for a version write
fails the write is skipped, so the worst case is a stale version-1 file re-reported next launch (a
duplicate of samples already ingested), never a fault; if create's re-protect fails the store still
works.

**Alternatives.** Other protection classes (A, C, D) exist and are unused because only B fits this
file's lifetime. A file that stays in class A (for example under a `NSFileProtectionComplete`
default) would fault the sampler's writes once the device locks, so on a device the create checks
the class it set and fails rather than run with it: a failed `F_SETPROTECTIONCLASS` is an error (except
where the platform has no data protection), and the create reads the class back and fails, removing the
file, if it is class A. The failure is reported as the `protection` stage (PS-17).

**Status.** In effect; the class check is from commit "Check the session file's data-protection class".
Source: [#652 body](https://github.com/embrace-io/embrace-apple-sdk/pull/652),
[#652 r3593923414](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3593923414),
[#652 r3594034826](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3594034826),
[#652 r3593929443](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3593929443).

### PS-5. Recovery is read-only and the SDK never deletes

**Decision.** `recoverableSessions(in:)`, `recover(_:)` and `delete(_:)` are the API. Recovery never
writes, tombstones or removes a file; the host app decides when to `delete`. The API is intended for
off-main use at launch, one handle at a time to bound memory.

**Why.** The app owns retention policy, and a recovery pass that mutates files could destroy data on a
transient error.

**Status.** In effect. Source: [#652 body](https://github.com/embrace-io/embrace-apple-sdk/pull/652),
[#652 r3581643987](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3581643987).

### PS-6. One directory, one file per session, keyed by session id

**Decision.** The caller gives a directory; each session is `<32 hex chars>.embprof` (extension in
`sessionFileExtension`). Files are listed without starting the profiler; deleting everything is
deleting the directory.

**Why.** Unique file names make cleanup and enumeration simple and cost less at `start` (the reason
fnewberg gave; kstenerud confirmed it was already the design).

**Status.** In effect. Source:
[#652 r3525493989](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3525493989),
[#652 r3581643987](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3581643987),
[#652 r3525736654](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3525736654).

### PS-7. The session id is a caller-supplied opaque 16 bytes

**Decision.** The session id was a caller-supplied opaque `[UInt8]?` of 16 bytes (a wrong length returned
`.storageSetupFailed`, a nil one was random), and recovery reported it back as a hex string.

**Why.** It names the file, so it cannot change mid-session; supplying it lets the caller tie a file
back to the app session that produced it.

**Alternatives.** A `ProfilingSessionID` value type (fixed 16 bytes, `hexString`) used for both sides was
proposed, together with making the core SDK always pass an id.

**Status.** Superseded by EN-9: the typed id was adopted (a `UUID` wrapper), the host still chooses whether
to pass its own. Source:
[#652 r3525320803](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3525320803),
[#652 r3593153953](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3593153953),
[#652 r3526855254](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526855254).

### PS-8. `flush()` is a best-effort `msync(MS_ASYNC)` for suspension-then-power-loss

**Decision.** `flush()` schedules writeback of the data and footer (two `msync` calls, order
irrelevant) and returns `.busy` if the gate is contended. The host calls it on resign-active,
background and terminate. It is not on the sampling path.

**Why.** The kernel flushes on process death, but it may not have flushed yet when the app is
suspended; if the device then loses power or panics, those pages are lost. The author treats critical
low-battery shutdown as the least-tested path and expects the worst. Order does not matter: if the
footer commits a record whose data page never reached disk, the page is zero-fill before the ring
first wraps, so the walk sees `frame_count == 0` and stops; after a wrap it holds the previous lap's
bytes, and the walk's timestamp check stops there (PS-14).

**Status.** In effect. `PROFILING-DISK-FORMAT.md` §1 keeps power loss and kernel panic out of scope
for guaranteed recovery and names `flush` as the best-effort mitigation. Source:
[#652 r3526625461](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526625461),
[#652 r3594270264](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3594270264),
[#652 r3526737873](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526737873).

### PS-9. `finalizeStorage()` discards the file's samples and is a no-op while active

**Decision.** `finalizeStorage()` writes the version-0 tombstone and is a no-op while the worker is
active (it returns `.stillActive`) or the sampler is `FAULTED` (it returns `.faulted`); the host sequences it after retrieving (the procedure is in
[USAGE.md section 7.3](USAGE.md#73-clean-stop-and-finalizestorage)). If never called, the session is
listed as recoverable next launch.

**Why.** Samples retrieved live must not be re-reported. Tombstoning a live buffer would silently drop
unreported samples, so the safe failure is a harmless false positive that `delete(_:)` removes. A faulted
session is the same case: `is_active()` is false in `FAULTED`, but `retrieveSamples` returns `.faulted`, so
nobody has read the samples the tombstone would discard.

**Status.** In effect. The `FAULTED` check was added in the December 2026 review fixes: before it, a fault left `isActive`
false and finalize tombstoned a session that could not be read. Source:
[#652 body](https://github.com/embrace-io/embrace-apple-sdk/pull/652),
[#652 r3526733791](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526733791).

### PS-10. Gate failure is fail-closed for list and delete

**Decision.** If the gate cannot be acquired, `recoverableSessions` throws `.busy`, and `delete`,
`flush` and `finalizeStorage` return `.busy` without acting.

**Why.** Without the gate the engine cannot say which file is live; a nil active name would list, or
delete, the running session's file (data loss).

**Status.** In effect. Source:
[#652 r3457088838](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3457088838),
[#652 r3593244159](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3593244159),
[#652 r3457088860](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3457088860),
[#652 r3593245891](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3593245891).

### PS-11. Files are opened with `O_NOFOLLOW`

**Decision.** `emb_profile_store_create`, `emb_profile_recover` and `emb_profile_peek` all refuse to
follow a symlink at the final path component. Create also uses `O_TRUNC`, so a session id that is reused truncates the earlier session's file.

**Why.** The directory is caller-provided and recovery treats it as untrusted; create must not
truncate an unexpected target.

**Status.** In effect. Source:
[#652 r3457088890](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3457088890),
[#652 r3593250655](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3593250655).

### PS-12. Cheap peek distinguishes "indeterminate" from "not ours"

**Decision.** `emb_profile_peek` returns `INDETERMINATE` when it cannot open, `fstat` or read a file,
and `NOT_OURS` only for a readable regular file with the wrong magic (or not a regular file or too
small). `recoverableSessions` skips an indeterminate file this pass and leaves it on disk for next
launch.

**Why.** A file locked under data protection at boot, or a transient `EINTR`/`EIO`, may well be a
recoverable session; mapping it to "not ours" would drop it for good and tell retention logic it is
safe to delete.

**Status.** In effect. Source:
[#652 r3526825429](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526825429),
[#652 r3594110353](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3594110353).

### PS-13. Typed recovery failures carry `errno`

**Decision.** `recover(_:)` returns `.unreadable(RecoveryFailure)` with `.notOurs`,
`.unsupportedVersion`, `.corrupt` or `.ioError(errno:)` (`.unsupportedVersion` also covers a file written
under another page or pointer size, PS-18). `emb_profile_recover` takes an `errno_out`,
retries `EINTR`, and treats a short read as an I/O error, not corruption.

**Why.** Callers need a different action per cause (delete a corrupt file, retry a transient one,
keep an unsupported one). The code argues the short-read case is unreachable: offsets are validated
against `fstat`, the file length is fixed at create, and a truncated file loses its tail identity and
is rejected earlier as not ours or corrupt.

**Alternatives.** Splitting short read (corrupt) from `-1` (I/O) in `pread_exact` was suggested; the
rationale is in a code comment, not a thread reply.

**Status.** In effect. Source:
[#652 r3526786559](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526786559),
[#652 r3526805208](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526805208).

### PS-14. Recovery stops at the first untrustworthy record and still reports success

**Decision.** The record walk runs `oldest_pos` to `write_pos` and `break`s (never `continue`s) at an
odd `seq`, `frame_count == 0`, `frame_count > 1024`, a record that overruns the committed span, or a
timestamp lower than the previous record's or the descriptor's `created_uptime_ns` (after a wrap, an
unflushed page holds the previous lap's records rather than zero fill). It
returns `OK` with whatever precedes it, and reports through `emb_profile_recover`'s `stopped_early_out`
whether it stopped short of `write_pos`; Swift surfaces that as `isComplete: false` on `.recovered`,
so a session damaged inside its committed data can be told apart from a complete one. It is not a crash
signal: a record a crash interrupts lies past `write_pos`, because the writer seals a record before
advancing it, so the walk of an ordinary crash covers `oldest_pos..write_pos` of sealed records and
reports `isComplete: true`.

**Why.** A bad `frame_count` or `seq` is the only way to find the next record's start, so there is no
safe resync; skipping by a guess would emit misaligned frame pointers. An early stop therefore means
damage inside the committed span (power loss with the control page written back ahead of the data
pages, or corruption), and everything after it is dropped. The overrun test compares the remaining
span by subtraction to avoid `uint64` overflow on a crafted file.

**Status.** In effect; the timestamp check is from commit "Stop the recovery walk when timestamps run
backwards" and the `isComplete` flag is EN-11. Source:
[#652 r3526772720](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526772720)
(rationale is in the `emb_profile_recover` comment), `PROFILING-DISK-FORMAT.md` §6. Until the December 2026 review fixes no
signal reached the caller, so a partial recovery looked the same as a complete one. The signal is a
field on the existing result rather than a new `SessionRecoveryResult` case or associated value, so
existing `switch` statements and `.recovered(let result)` patterns still compile.

### PS-15. File-backed `start` does synchronous I/O on the caller's thread

**Decision.** A file-backed `start` performs `createDirectory`, `ftruncate` and `mmap` inline and never
dispatches; the doc tells callers to use a background thread.

**Why.** The thread records the behaviour and the doc note; no internal-dispatch alternative was
discussed.

**Status.** In effect. Source:
[#652 r3525407051](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3525407051),
[#652 r3593300564](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3593300564).

### PS-16. `RecoverableSession` metadata is non-optional with sentinels

**Decision.** `lastModified` and `byteSize` stay non-optional (`.distantPast`, `0` if the read
fails); a handle is only built after the keys were pre-fetched by the directory listing.

**Why.** Failure means the file vanished mid-listing, in which case the handle is useless anyway, and
callers should not unwrap for a case that does not meaningfully occur. The sentinel is not neutral
(`.distantPast` sorts first in the oldest-first order).

**Alternatives.** Optional fields, so `0` and "unknown" are distinguishable.

**Status.** In effect. Source:
[#652 r3525751391](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3525751391)
(rationale in the code comment; the thread has no reply).

### PS-17. A failed store create says which step failed

**Decision.** `emb_profile_store_create` takes a nullable `stage_out`, an `emb_profile_store_stage_t`
(`NONE`, then invalid arguments, `OPEN`, `PROTECTION`, `FTRUNCATE`, `RESERVE`, `MAP`, `ALLOC`), beside the
`errno` it already set. The engine reports it as `StorageFailure.createStore(stage:errno:)`, with `errno`
0 for a protection class read back as A.

**Why.** "Create failed" cannot tell a full disk (`ftruncate`, errno 28) from a locked file or a symlink
(`open`). Ignored `unlink` results on the failure paths stay ignored: the file is already unusable.

**Status.** In effect. Source: commit "Report which step of the store create failed".

### PS-18. An environment mismatch is `UNSUPPORTED`, not `CORRUPT`

**Decision.** Recovering a file whose trailer records another page size or pointer size than the running
process returns `EMB_PROFILE_RECOVER_UNSUPPORTED`; an inconsistency inside a matching file stays
`CORRUPT`. The Swift layer reports `.unsupportedVersion`.

**Why.** A file written under 16 KB pages and read under 4 KB (or the reverse) is intact. `CORRUPT` tells
retention logic it is safe to delete, which would destroy a file another build or device could read;
`UNSUPPORTED` is the status callers keep.

**Status.** In effect. Source: commit "Report a page-size or pointer-size mismatch as unsupported".

### PS-19. An interrupted create lists as finalized, so it can be deleted

**Decision.** A regular file that is empty, or whose 16-byte identity is all zero bytes, is a create
killed before it wrote the magic. `emb_profile_peek` reports it as `EMB_PROFILE_PEEK_EMPTY` and
`emb_profile_recover` as `FINALIZED`; `recoverableSessions` lists such a file as `.finalized` when its
name is a session-file name.

**Why.** `emb_profile_store_create` opens the file with `O_CREAT | O_TRUNC` and sizes it with `ftruncate`
before it maps the footer and writes the identity, and no reordering closes that window. Such a file
used to peek as `NOT_OURS`, so `recoverableSessions` skipped it and `delete` could not reach it: it stayed
on disk forever. It is sparse, so the cost was inodes rather than space, but nothing ever reclaimed it.

**Alternatives.** Creating under a temporary name and renaming once the identity is written moves the
orphan to the temporary name, which still needs a sweep. Writing the identity first is impossible without
a size. Treating every `NOT_OURS` file with a session-file name as deletable would offer a foreign or
damaged file for deletion; only the all-zero pattern `ftruncate` leaves is accepted, so a wrong non-zero
magic stays `NOT_OURS`.

**Status.** In effect. Found while planning the stress tests (the kill-and-recover fuzz would have hit
it). Source: commit "List a session file whose create was interrupted as finalized".

## 6. Packaging and build

### PB-1. Two production targets: a C sampler and a Swift engine

**Decision.** `EmbraceProfilingSampler` (C, public headers under `include/`) holds the async-safe
core; `EmbraceProfiling` (Swift) depends on it and on `EmbraceAtomicsShim`. Nothing else in the repo
imports `EmbraceProfiling` yet.

**Why.** SwiftPM cannot mix C and Swift in one target; the split also separates the async-safe hot
path from the type-safe API, as with `EmbraceObjCUtilsInternal`. `EmbraceAtomicsShim` was already in
the repo and covers the one primitive needed, so no `swift-atomics` dependency.

**Status.** In effect. Source: `Package.swift`.

### PB-2. Profiling is SwiftPM-only; the CocoaPods subspecs were dropped

**Decision.** The `EmbraceProfilingSampler` and `EmbraceProfiling` subspecs were removed from
`EmbraceIO.podspec`. kstenerud noted KSCrash will also wind down CocoaPods in its 3.x series.

**Why.** `pod lib lint` merges every subspec into one `EmbraceIO` module, so sibling C modules cannot
be imported as `EmbraceProfilingSampler` or `EmbraceAtomicsShim`. CocoaPods is being deprecated and
releases wound down, and the pod has no profiling consumers.

**Status.** In effect, and now broader: the podspec itself is gone from the tree after "Remove
Cocoapods support from SDK 7" (#906, merged into this branch). This supersedes the #579 request to add
`EmbraceAtomicsShim` to the `EmbraceProfiling` subspec. Source:
[#719 body](https://github.com/embrace-io/embrace-apple-sdk/pull/719),
[#719 review](https://github.com/embrace-io/embrace-apple-sdk/pull/719#pullrequestreview-4851077372),
[#579 r3179041989](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3179041989).

### PB-3. watchOS is excluded in source, not in `Package.swift`

**Decision.** The targets build on every platform. C files wrap their bodies in `#if
!TARGET_OS_WATCH`, and Swift bodies in `#if os(watchOS)` returning not-supported values (EN-8).

**Why.** `thread_suspend`/`thread_resume` are unavailable on watchOS; `Package.swift` has no platform
conditions for the profiling targets, so the guards are in the sources.

**Status.** In effect. Source: [#652 body](https://github.com/embrace-io/embrace-apple-sdk/pull/652),
[#717 body](https://github.com/embrace-io/embrace-apple-sdk/pull/717).

### PB-4. The engine does not depend on KSCrash

**Decision.** Of the profiling targets, only the test target (`FallbackBenchmarks`) depends on KSCrash
(`exact: "2.6.0"` in `Package.swift`, which other SDK targets also use). The engine's C hook merely has
a signature compatible with KSCrash's backtrace function.

**Why.** The frame-pointer walker works on its own: KSCrash's walker also follows frame-pointer chains
today (`FallbackBenchmarks` notes it recovers no more from a frameless stack), so the engine needs no
KSCrash change. A KSCrash that gained DWARF unwinding is what a future fallback could use.

**Status.** In effect. Source:
[#538 comment 4346709036](https://github.com/embrace-io/embrace-apple-sdk/pull/538#issuecomment-4346709036),
[#538 comment 4340974378](https://github.com/embrace-io/embrace-apple-sdk/pull/538#issuecomment-4340974378).

## 7. Testing

### TS-1. Tests run with and without frame pointers, and as `measure` benchmarks

**Decision.** `EmbraceProfilingTestSupportNoFP` compiles the test-thread helper with
`-fomit-frame-pointer`; `StackWalkerBenchmarks` and `FallbackBenchmarks` are `XCTestCase.measure`
based.

**Why.** To compare FP-only against fallback walking. The flag is effective on x86_64 and suppressed
by Apple on arm64, so `FallbackBenchmarks` lists the other ways a frame pointer goes missing (mid
prologue, leaf functions, assembly, signal trampolines, `objc_msgSend`, game engines and VMs). The
KSCrash fallback also relies on FP chains today, so it is not yet better for frameless stacks.

**Status.** In effect. Source: [#538 body](https://github.com/embrace-io/embrace-apple-sdk/pull/538),
[#538 r3158957501](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3158957501),
[#538 r3168494171](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3168494171).

### TS-2. Test threads synchronise with a condition variable, not sleeps

**Decision.** `emb_test_thread_create` blocks on a `pthread_cond_t` until the target has finished its
recursion and entered the spin loop.

**Why.** Sleeps are flaky: too short on a loaded runner, too long elsewhere.

**Status.** In effect for this helper only; many tests still sleep (see section 8). Source:
[#538 r3159009827](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3159009827).

### TS-3. Test-only C hooks and a hermetic Swift extension

**Decision.** `EmbraceProfilingTestSupport` declares `emb_sampler_reset_for_testing`,
`emb_sampler_inject_fault_for_testing`, `emb_sampler_set_main_thread_for_testing`, the worker-scheduling
seams (realtime refusal and demotion readings, the tick conversion and the realtime-parameters reader, SA-17),
and, since the
ring buffer became opaque (RB-10), accessors into it (`emb_ring_buffer_*_for_testing`) and
`emb_profile_store_reset`, which the engine never calls.
`ProfilingEngine+Testing.swift` exposes buffer and reset helpers. The injected fault reason is copied
into a static buffer, so Swift can pass a temporary string. The declarations and the extension are
kept out of the production modules' public headers; the C functions are defined in the sampler
module (`emb_sampler.c`, `emb_ring_buffer.c`, `emb_profile_store.c`).

**Why.** Faults and a controllable main thread are otherwise unreachable.

**Status.** In effect (reset behaviour diverges; see SA-3). Source:
[#579 r3138153052](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3138153052).

### TS-4. The Swift and C thread-state enums are anchored to the Mach constants

**Decision.** `ThreadStateTests` asserts that the Swift `ProfilingSample.ThreadState` raw values equal `TH_STATE_*`,
and a `_Static_assert` does the same for the C enum.

**Why.** Both independently mirror the Mach values, so a drift would be silent otherwise.

**Status.** In effect. Source:
[#652 r3526663658](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526663658),
[#652 r3593307666](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3593307666).

### TS-5. Reading while the writer runs is tested explicitly

**Decision.** `test_retrieveSamples_whileRunning_succeeds` and
`test_concurrentRetrieveWhileRunning_noCorruption` (50 concurrent retrieves against a live writer)
check ordering and in-range frame ranges before stopping.

**Why.** Most `retrieveSamples` tests only ran after `stop`, so the seqlock and eviction protocol
under a live writer was untested at the Swift level.

**Status.** In effect. Source:
[#579 comment 4367887002](https://github.com/embrace-io/embrace-apple-sdk/pull/579#issuecomment-4367887002),
[#579 comment 4380326900](https://github.com/embrace-io/embrace-apple-sdk/pull/579#issuecomment-4380326900).

### TS-6. A test-only extension is guarded as a whole file on watchOS

**Decision.** `ProfilingEngine+Testing.swift` wraps its imports and its extension in one `#if
!os(watchOS)`, matching sibling test files; the per-method watchOS stubs were removed.

**Why.** The imports were guarded but the extension was not, so the type did not exist on watchOS and
the test target failed to build, turning the watchOS job red (including #652's CI).

**Status.** In effect. Source: [#717 body](https://github.com/embrace-io/embrace-apple-sdk/pull/717),
[#717 review](https://github.com/embrace-io/embrace-apple-sdk/pull/717#pullrequestreview-4732921941).

### TS-7. Crash survival is validated by kill tests that live outside the repo

**Decision.** Host and on-device kill tests (SIGKILL, Jetsam, clean finalize) showed samples survive;
the repo carries unit tests of recovery plus AddressSanitizer and ThreadSanitizer runs, where
ThreadSanitizer only flags the by-design seqlock read/write pattern.

**Why.** The kill modes cannot be triggered from an in-process unit test.

**Status.** In effect. The cross-process kill tests are not automated: the C harness used for them is
not in the repo, and `ProfileRecoveryTests.swift` covers only the in-process half.
Source: [#652 body](https://github.com/embrace-io/embrace-apple-sdk/pull/652).

## 8. Open issues and follow-ups

The single list of what is unfinished, unanswered or different from what a thread says. The other
documents link here instead of keeping their own lists: [ARCHITECTURE.md](ARCHITECTURE.md) section 13
summarizes it and [USAGE.md](USAGE.md) section 11 says what a caller should do about the items that affect
them.

Agreed but not done:

- **Unwind-method telemetry.** kstenerud agreed to return which method (frame pointer or KSCrash
  fallback) produced each stack, since trace quality differs. `StackCapture.swift` and its
  `StackUnwindMethod` enum were deleted in #579 and nothing replaced them; header `flags` bits 4-7 are
  reserved (bit 3 is now externally suspended, SA-15), so a method bit would fit there and reach callers
  through `ProfilingSample.Flags`.
  [#538 r2946100039](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r2946100039),
  [#538 r2964627033](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r2964627033),
  [#538 r3046190564](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3046190564)
  (a failure case on the enum).
- **Wire a fallback walker.** `ProfilingEngine` passes `fallback_walker: nil`, so
  the fixed minimum frame count has no effect, although KSCrash 2.6.0 (the awaited release) is pinned. Measure
  the fast/slow cost when doing it; it was never quantified. See SA-9.
  [#579 r3189094123](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189094123),
  [#538 r3158740021](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3158740021),
  [#538 r3162012424](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3162012424).
- **Watch realtime in the field.** SA-17 made realtime the default on stress-harness evidence from one
  phone. Send the worker-policy fields and the app's state with the statistics. If they show refusals, or
  foreground suspension stalls (for example in apps with their own realtime audio threads), switch
  `workerPolicy` to `.interactive` through remote config; a demotion while backgrounded is expected and is not
  a reason to.
- **Measure realtime's energy cost.** Compare idle and paused energy at realtime and at `USER_INTERACTIVE`
  (SA-17). A realtime thread gets tight timer latency and runs on a performance core, so an idle or paused
  app may wake the P cluster at the sampling rate, where a QoS thread's wake-ups can be coalesced.
- **Run realtime in an app with a realtime audio thread** (SA-17). The worker's 1 ms constraint is tighter than
  typical audio I/O deadlines, so the scheduler may favour it over the app's audio thread when both are
  runnable. Check audio glitches and the suspension statistics with both running.
- **Measure the statistics' cost.** The sampler's counters (SA-16) add two clock reads and about a
  dozen relaxed stores per sample, and a realtime worker one `THREAD_BASIC_INFO` call (SA-17). Run the existing benchmarks before and after to confirm that is lost
  in the noise against the walk.
- **Sleep-free tests.** Resolved in the December 2026 review: the profiling tests poll for a condition,
  and the fixed waits left (pause "no growth" windows, the reset's settle) carry a `// timed-wait:`
  marker. See TS-2.
  [#538 r3159009827](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3159009827),
  [#718 Danger summary](https://github.com/embrace-io/embrace-apple-sdk/pull/718#issuecomment-5006005281).
- **A test for a live-write failure fault.** Resolved: `test_ringWriteFailure_faultsWithWriteFailedReason`
  shrinks a ring's recorded capacity through a test-support accessor so a record no longer fits, and
  checks the `RUNNING` to `FAULTED` transition and its reason on any page size.
  [#579 r3189187335](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189187335).
- **An in-repo consumer.** Nothing imports `EmbraceProfiling` outside its own modules, and it is not a
  package product ([ARCHITECTURE.md section 10](ARCHITECTURE.md#10-packaging)). The doc
  comments leave `flush()` on resign-active/terminate and `finalizeStorage()` after the worker exits
  to the host, and no such host is on this branch.
  [#718 body](https://github.com/embrace-io/embrace-apple-sdk/pull/718),
  [#652 r3526625461](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526625461).

Unanswered design questions:

- **Retention and cleanup.** `recoverableSessions` silently skips unknown and indeterminate files, so
  a corrupt or foreign file is never surfaced for deletion, and retention of every session file is
  the caller's. A file-backed `start` that fails removes the file it created, whether the failure
  is inside `emb_profile_store_create` or after it. Also asked: treat the directory as a FIFO
  with a retained-file cap, and whether to put the creation time in the filename.
  [#652 r3525741463](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3525741463),
  [#652 r3525744462](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3525744462),
  [#652 r3525746040](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3525746040).
- **Who generates the session id.** The typed id is settled (EN-9), and `O_TRUNC` on create means
  reusing an id overwrites the earlier file. fnewberg was torn on whether the core SDK should own id
  generation; the engine still accepts any id the host passes.
  [#652 r3526855254](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526855254).
- **Recovery observability.** No logging for which check rejected a file, nor for a failed `msync`.
  (A partial recovery is flagged, PS-14, and a failed `emb_profile_store_create` reports its failing
  step beside its errno, PS-17, through `StorageFailure`; neither is logged.)
  [#652 r3526756391](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526756391),
  [#652 r3526862213](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526862213).
- **A dedicated "finalized" format version.** See PS-3, which also covers why `.finalized` cannot mean a
  crash mid-reset through the engine.
  [#652 r3526751646](https://github.com/embrace-io/embrace-apple-sdk/pull/652#discussion_r3526751646).
- **Fleet-level fault telemetry.** fnewberg asked for a mechanism, such as a file read at next
  startup, to learn how often "should never happen" paths (ring corruption, a main thread that fails
  to resume) fire across millions of devices. The ring now returns `CORRUPTION_DETECTED`, and the
  sampler records an in-process fault reason (and, for a failed `thread_suspend` or `thread_resume`,
  its `kern_return_t` through `emb_sampler_get_fault_kern_return`), but nothing is persisted.
  [#555 r3179138094](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3179138094),
  [#538 r3158796036](https://github.com/embrace-io/embrace-apple-sdk/pull/538#discussion_r3158796036).

Where the code now differs from what a thread or doc says:

- **Zero-frame writes.** #555 rejected them; the code accepts them. See RB-7.
  [#555 r3008892638](https://github.com/embrace-io/embrace-apple-sdk/pull/555#discussion_r3008892638).
- **`emb_sampler_reset_for_testing` and `FAULTED`.** Reported done in #579 but not in the merged code.
  See SA-3.
  [#579 r3189126834](https://github.com/embrace-io/embrace-apple-sdk/pull/579#discussion_r3189126834).
- **Undersized buffers.** `emb_sampler_start` does not check `max_frames` against the buffer
  capacity, so a C caller with an undersized buffer faults on the first write. Unreachable through
  Swift, whose minimum buffer is far larger than a max-size record. The resulting write fault is
  tested (see the live-write item above); the missing check is not.
- **A full disk under a file-backed session.** `ftruncate` sizes the file, but APFS allocates blocks
  lazily, so it is expected to succeed on a full disk and leave the failure for later, when the
  kernel writes back the worker's dirty `MAP_SHARED` pages or, possibly, as a `SIGBUS` when the worker
  first touches an unbacked page. Neither has been tested on a device. If either happens,
  `fcntl(F_PREALLOCATE)` before mapping would move the failure into `start`, as
  `.storageSetupFailed(.ftruncate)`. Raised in the December 2026 review of #718.
