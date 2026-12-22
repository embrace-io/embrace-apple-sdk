# EmbraceProfiling — architecture overview

A map of the iOS profiling engine: what is where, how the pieces fit together, and how a session
moves from `start` to recovery after a crash. The engine samples the main thread's stack on a fixed
cadence, keeps the samples in a bounded ring buffer (in memory or in a memory-mapped file), and
hands them back by time range, either live or on the next launch.

Related documents:

- [USAGE.md](USAGE.md) — how to call the API.
- [DECISIONS.md](DECISIONS.md) — the rationale and history behind the design choices summarized here.
- [PROFILING-DISK-FORMAT.md](../EmbraceProfilingSampler/PROFILING-DISK-FORMAT.md) — the `.embprof`
  on-disk format, byte for byte.
- [PROFILING-THREAD-STATE.md](../EmbraceProfilingSampler/PROFILING-THREAD-STATE.md) — the per-sample
  thread run state and the `flags` byte.

This file describes the code as it is. Where a source comment and the code disagree, the code is the
reference.

---

## 1. Scope

- A standalone `EmbraceProfiling` Swift module plus a C module, `EmbraceProfilingSampler`, that does
  the async-safe work: Mach suspend/resume, frame-pointer stack walking, and the lock-free ring
  buffer.
- Main-thread sampling at a configurable interval.
- A bounded ring buffer that evicts its oldest records when full.
- Pull-based retrieval by `CLOCK_MONOTONIC_RAW` time range.
- Pause/resume for event-driven use (for example, sampling only while a span is open).
- Optional file-backed persistence, so samples survive a crash, an `abort()`, a watchdog kill or a
  Jetsam `SIGKILL`, and a launch-time recovery API to read them back.
- A per-sample thread run state (running, waiting, ...).
- A fallback stack-walker hook in the C layer (not wired up; see
  [DECISIONS.md section 8](DECISIONS.md#8-open-issues-and-follow-ups)).
- iOS, tvOS and macOS. On watchOS `thread_suspend` is unavailable, so the C code is compiled out and
  `start` returns `.notSupported` and every other Swift entry point returns `false`, `.notStarted`,
  `.notFileBacked`, `.idle` or an empty value ([USAGE.md section 10](USAGE.md#10-watchos)).

The module is not yet consumed by the rest of the SDK, and it is not exported as a library product
(section 10).

---

## 2. Module layout

SwiftPM cannot mix C and Swift in one target, so the engine is two production targets plus two test
support targets. This mirrors the existing `EmbraceObjCUtilsInternal` pattern.

```
Sources/
├── EmbraceProfilingSampler/            # C — async-safe core
│   ├── include/
│   │   ├── module.modulemap
│   │   ├── EmbraceProfilingSampler.h   (umbrella)
│   │   ├── emb_ring_buffer.h
│   │   ├── emb_stack_walker.h
│   │   ├── emb_sampler.h
│   │   └── emb_profile_store.h
│   ├── source/
│   │   ├── emb_profiling_internal.h   (private: ring layout, attach, on-disk structs)
│   │   ├── emb_ring_buffer.c
│   │   ├── emb_stack_walker.c
│   │   ├── emb_sampler.c
│   │   └── emb_profile_store.c
│   ├── PROFILING-DISK-FORMAT.md
│   └── PROFILING-THREAD-STATE.md
└── EmbraceProfiling/                   # Swift — public API
    ├── ProfilingEngine.swift           (start / stop / pause / retrieve / flush / finalize)
    ├── ProfilingRecovery.swift         (recoverableSessions / recover / delete + their types)
    ├── ProfilingConfiguration.swift
    ├── ProfilingStorage.swift          (ProfilingSessionID, ProfilingStorage)
    ├── ProfilingSample.swift           (ProfilingSample, StackFrames, ProfilingResult)
    ├── ARCHITECTURE.md
    ├── DECISIONS.md
    └── USAGE.md

Tests/
├── EmbraceProfilingSamplerTests/       # C-layer unit, concurrency, recovery and benchmark tests
├── EmbraceProfilingTests/              # Swift integration tests and benchmarks
├── EmbraceProfilingTestSupport/        # test-only C API declarations + a thread helper for the walker
└── EmbraceProfilingTestSupportNoFP/    # same helper, compiled with -fomit-frame-pointer
```

`EmbraceProfiling` depends on `EmbraceProfilingSampler` and the in-repo `EmbraceAtomicsShim`. The
whole C public surface is re-exported through `EmbraceProfilingSampler.h`. `emb_ring_buffer_t` is
opaque there: its layout, the control block, `emb_ring_buffer_attach` and the on-disk structures live in
the private `source/emb_profiling_internal.h`.

---

## 3. Data flow

```
                    ┌─────────────────────────────┐
                    │  Caller (any thread)        │
                    └──────────────┬──────────────┘
                                   │ start / stop / pause / resume / retrieve
                                   │ flush / finalizeStorage / recover
                                   ▼
                    ┌─────────────────────────────┐
                    │       ProfilingEngine       │  Swift, public API
                    │  (singleton, CAS gate)      │
                    └───────┬─────────────┬───────┘
          in-memory start   │             │  start(storage: .file(...))
                            │             ▼
                            │   ┌─────────────────────┐
                            │   │  emb_profile_store  │  C: owns the file, the mappings,
                            │   │  (file-backed mode) │  footer pages, tombstone, recovery
                            │   └─────────┬───────────┘
                            │             │ emb_ring_buffer_attach
                            ▼             ▼
                    ┌─────────────────────────────┐
                    │        emb_ring_buffer      │  single writer, many readers,
                    │  (anonymous VM or file map) │  double-mapped, evicts on full
                    └──────▲───────────────▲──────┘
                           │ write         │ read_range(start_ns, end_ns)
                           │               │
        ┌──────────────────┴───┐        ┌──┴──────────────────────┐
        │      emb_sampler     │        │ ProfilingEngine         │
        │  C worker thread,    │        │   .retrieveSamples      │
        │  atomic state machine│        │ → ProfilingResult       │
        └──────────┬───────────┘        └─────────────────────────┘
                   │ each tick
                   ▼
        ┌──────────────────────────────────────────────┐
        │ before suspend (not async-safe, allowed):    │
        │    pthread stack bounds, thread_info         │
        │        (run state + idle/swapped flags)      │
        │ thread_suspend(main)                         │
        │ ── async-safe section ──                     │
        │    timestamp                                 │
        │    emb_stack_walk (FP chain, ptrauth strip)  │
        │    [optional fallback walker]                │
        │ thread_resume(main)                          │
        │ after resume: emb_ring_buffer_write          │
        └──────────────────────────────────────────────┘

        Next launch, from a file written by a session that did not finalize:

        recoverableSessions(in:) ──▶ emb_profile_peek      (16-byte identity read)
        recover(_:)              ──▶ emb_profile_recover   (read-only map + record walk)
```

Timestamps are `CLOCK_MONOTONIC_RAW` nanoseconds throughout, matching `EmbraceBacktrace` and
the hang capture's `MainThreadStackSampler` in `EmbraceCore`. The ring-buffer write happens after `thread_resume`, so
the suspended window contains only the timestamp, the stack walk and the optional fallback walker.

**Ownership.** `ProfilingEngine` creates and destroys whatever backs the sampler: an in-memory ring
buffer, or an `emb_profile_store` that owns a file, its mappings and an attached ring buffer.
`emb_sampler` keeps a non-owning pointer to the ring buffer for the length of a session and never
frees it. The engine must not free the backing while `emb_sampler_is_active()` is `true`, which is
why `isActive` is the signal to poll after `stop()`.

---

## 4. Components

### 4.1 `emb_ring_buffer` — sample storage

- One virtual region of 2x capacity with the second half aliasing the first, so a record that
  crosses the logical end is still contiguous and needs no wrap branch or split copy. In-memory
  buffers build the alias with `vm_remap`; file-backed buffers map the same file range twice
  (section 5).
- Single writer (the sampler worker), multiple readers.
- A record is a 16-byte header `{seq: u32, frame_count: u16, thread_state: u8, flags: u8,
  timestamp_ns: u64}` followed by `frame_count` 8-byte frame addresses. The header size is
  statically asserted, and the on-disk data region uses exactly the same layout
  ([PROFILING-DISK-FORMAT.md](../EmbraceProfilingSampler/PROFILING-DISK-FORMAT.md) section 4).
  64-bit only, also statically asserted.
- `emb_ring_buffer_t` is opaque in the public headers: callers use the functions in `emb_ring_buffer.h`
  (`create`, `destroy`, `reset`, `capacity`, `write`, `read_range`). The layout, `emb_ring_control_t` and
  `emb_ring_buffer_attach` are private to the module (`source/emb_profiling_internal.h`), and Swift holds
  the buffer as an `OpaquePointer`.
- Positions live in a separate control block, `emb_ring_control_t` (`write_pos`, `oldest_pos`,
  `next_seq`, and a reserved `status_flags`; 32 bytes, with every offset pinned by `_Static_assert`).
  The ring buffer holds a pointer to it, so the block can be a small heap allocation (in-memory) or a
  page of the mapped file (file-backed).
- `owns_resources` says who frees what. `emb_ring_buffer_create` produces a buffer that owns its VM
  region and control block. `emb_ring_buffer_attach` wraps memory someone else owns (the store) with
  `owns_resources = false`, so `emb_ring_buffer_destroy` frees only the wrapper. A store's buffer is
  therefore destroyed by `emb_profile_store_destroy`, never directly.
- Eviction is writer-driven: before a write, the writer advances `oldest_pos` past whole records
  until the new record fits. If a record header it is about to skip over claims a size larger than
  the capacity, it treats that as corruption, evicts everything, and returns
  `EMB_RING_WRITE_CORRUPTION_DETECTED` without writing.
- `emb_ring_buffer_reset` and `read_range` use a Dekker-style handshake (a `resetting` flag and an
  `active_readers` counter) so a reset never overlaps an in-flight reader. The handshake operations are
  `seq_cst`: the reader's increment of `active_readers` and its load of `resetting`, and the reset's store
  of `resetting`, its load of `active_readers` and the store that clears the flag. The reader's decrement
  on exit is `memory_order_release`. Reset returns `false` if a reader is active.
- `read_range` snapshots `write_pos` first and `oldest_pos` second (both acquire), because the writer
  publishes an eviction before the `write_pos` that follows it. In that order a healthy buffer never
  shows more than `capacity` bytes between the two, so a larger span is real corruption of the control
  block and the read returns `EMB_RING_READ_CORRUPT` with nothing. The other statuses are `OK`, `EMPTY`,
  `RESETTING` (a reset is in progress), `TRUNCATED` (the output buffer was too small) and `BAD_ARGS`.
  The result also carries `stopped_early`: the read returned fewer records than the range held because
  it met a header it could not trust (odd `seq`, or a size that overruns the committed data) or the
  writer evicted the whole range mid-read. What it returns is valid either way.
- `frame_count` is stored in 16 bits. The generic buffer accepts a 0-frame record; the sampler never
  writes one (it skips the write when the walk found nothing), and recovery treats `frame_count == 0`
  as the end of valid data.

### 4.2 `emb_stack_walker` — frame-pointer chain walker

- Reads PC and FP with `thread_get_state` (a Mach trap that never blocks). The PC is the first
  frame.
- Walks `[saved_FP, return_address]` records, stripping ARM64 pointer authentication from return
  addresses with `ptrauth_strip`. arm64 and x86_64.
- Clears bit 60 of each saved FP before using it. A Swift async function stores its caller's FP with
  that bit set (an extended frame), and without clearing it the walk would end at the first async
  frame. The walk continues down the machine stack (executor, run loop, `main`); the logical chain of
  awaiting callers is in heap-allocated async contexts and is not followed.
- Stops when the buffer is full, the record would fall outside the caller-supplied stack bounds, FP
  is not 16-byte aligned, the return address is NULL, or the next FP is NULL or not strictly higher
  than the current one (cycle guard).
- Reports `is_truncated` when it stopped because `max_frames` was reached while the chain still had
  another frame. The sampler stores that as the `TRUNCATED` flag.
- Reports, through an optional `emb_stack_walk_info_t`, why it stopped (`emb_stack_walk_end_t`, one
  value per condition above plus `thread_get_state` failure and bad arguments) and how many Swift async
  frames it followed. The sampler counts both (section 4.3).
- Stack bounds are resolved by the caller before the suspend, since the pthread APIs that give
  them are not async-safe.

### 4.3 `emb_sampler` — orchestration

There is at most one sampler per process, so its state is process-global: one worker thread, one
cached Mach port for the main thread, one non-owning pointer to the ring buffer, one pre-allocated
frame buffer.

The main thread's Mach port is cached by a `__attribute__((constructor))` when the library loads on
the main thread (the common case for statically linked SwiftPM targets). If it loaded elsewhere
(for example `dlopen` on a background thread), `emb_sampler_start` resolves it on the first call
made from the main thread and returns `NO_MAIN_THREAD` until then, which the engine reports as
`.samplerStartFailed(.noMainThread)`.

The worker names itself `com.embrace.profiling.sampler` (`pthread_setname_np`) as its first act, then
applies the scheduling its config's `worker_policy` asks for, once, before its first sample. The default
(0, `EMB_SAMPLER_WORKER_POLICY_DEFAULT`) and `REALTIME` are a realtime time-constraint policy: the sampling
interval as its period, a 0.5 ms computation and a 1 ms constraint, over `QOS_CLASS_USER_INTERACTIVE`;
`INTERACTIVE` is that QoS alone. The worker holds the main thread suspended while it walks, so a worker
preempted inside that window stalls the main thread with it: on a loaded iPhone, `USER_INTERACTIVE` let
suspensions reach 19 ms, where realtime stayed under 60 µs. Realtime is unusual for an SDK, so the caller
chooses, from remote config, and `INTERACTIVE` is the kill switch. When the kernel refuses realtime the
worker stays at `USER_INTERACTIVE` (a failed `thread_policy_set` puts the QoS back) and logs it; a granted one
removes the QoS for good, so while the kernel has the worker demoted (most likely the app is backgrounded) it
runs timeshare with no QoS floor. It records the policy it applied (`UNCHANGED` if it could set none), the
kernel's answer, and demotions to timeshare (a `THREAD_BASIC_INFO` check after each sample and at exit), in the
stats below. Configs compare with `DEFAULT` taken as `REALTIME` ([DECISIONS.md](DECISIONS.md) SA-17).

Per tick, while the state is `RUNNING`:

1. If paused, skip to the sleep at the end of the tick.
2. Resolve the main thread's stack bounds.
3. Call `thread_info(THREAD_BASIC_INFO)` for the run state and the idle/swapped flags. This is a
   `mach_msg` RPC, so it runs before the suspend ([PROFILING-THREAD-STATE.md](../EmbraceProfilingSampler/PROFILING-THREAD-STATE.md)
   section 2).
4. Read `mach_absolute_time`, then `thread_suspend(main)`.
5. Take the timestamp, run `emb_stack_walk`, and if the walk yielded fewer than `min_frames` and a
   fallback walker is configured, run it. A fallback result of 0 or less drops the sample: it replaces
   even the frames the primary walk had captured.
6. `thread_resume(main)`, then read `mach_absolute_time` again: the suspension's length.
7. Update the counters (below), then, if at least one frame was captured, `emb_ring_buffer_write` with
   the thread state and flags (`IDLE`, `SWAPPED`, `TRUNCATED`, `EXTERNALLY_SUSPENDED`).
8. A realtime worker checks whether the kernel has demoted it.
9. Sleep until the next deadline plus a random delay in `[0, interval)`, so the wake-ups never
   fall in step with periodic work, and never less than the min interval from now (DECISIONS.md
   SA-18). An iteration that overran re-anchors the schedule instead of catching up with
   back-to-back samples; a deadline more than 2 x interval ahead is pulled back.

If `thread_suspend` or `thread_resume` fails, or the ring write returns anything but OK, the sampler
faults (section 7). `max_frames` above 1024 (`EMB_MAX_STACK_FRAMES`) is clamped in
`emb_sampler_start`, which then checks the whole config with `emb_sampler_config_validate` (interval of
at least 10 ms, `0 < min_sampling_interval_ms < sampling_interval_ms / 2`, `1 <= max_frames <= 1024`,
`min_frames <= max_frames`, a known `worker_policy`). `ProfilingConfiguration` enforces the same rules, so through the Swift API
a start never fails them. `start` does not check that `max_frames` fits the buffer; through the Swift
API this cannot occur, because the smallest accepted buffer (just over 128 KB) dwarfs the largest
record (16 bytes of header plus 1024 frames).

The worker counts what it does in process-global counters that `emb_sampler_get_stats` copies out
(`emb_sampler_stats_t`): attempts, written and dropped samples, truncated walks, walk end reasons,
suspension time (total, max, log2 histogram), interval overruns (ticks the drift floor pushed back),
externally suspended samples and async frames walked, and the worker's scheduling (requested and applied
policy, the realtime `kern_return_t`, demoted samples, realtime at exit). The worker is the only writer, every update is a
relaxed load and store made after `thread_resume`, and `emb_sampler_start` zeroes them before it
resumes a new worker. A reader on another thread may see fields a sample apart
([DECISIONS.md](DECISIONS.md) SA-16).

### 4.4 `emb_profile_store` — file-backed persistence and recovery

Described in sections 5 and 6.

### 4.5 `ProfilingEngine` — the Swift façade

A singleton (`ProfilingEngine.shared`). It owns the backing (ring buffer or store), a read-side
scratch buffer the same size as the ring, the active session (`ActiveSession`: the configuration, the
storage and the `paused` argument the running session was started with), and in file-backed mode the
active session's file name. All of that mutable state is protected by an atomic-bool CAS gate, not a
kernel-aware lock (section 8).

State queries are deliberately overlapping:

- `state`: one read of the C state machine as a `ProfilingEngine.State`: `.idle`, `.starting`,
  `.running(paused:)`, `.stopping` (`STOPPING`, `ZOMBIE` and `REAPING`) or `.faulted(reason:)`. The pause
  flag is carried only by `.running`, so a stale flag is never visible. It never reaps.
- `isCapturing`: `RUNNING` and not paused. Samples are flowing right now.
- `isActive`: `STARTING`, `RUNNING` or `STOPPING`. The worker may still touch the buffer, so it must
  not be freed. Polling it also reaps a finished worker: in `ZOMBIE` it joins the thread on the polling
  thread and moves the sampler to `STOPPED` before it answers. It is `false` in `REAPING` (another
  thread is mid-join) and in `FAULTED`.
- `waitUntilInactive(timeout:)`: polls `isActive` every millisecond until it is `false` or the timeout
  passes. It blocks, so not on the main thread.

`retrieveSamples` copies the matching records out of the ring into the scratch buffer with
`emb_ring_buffer_read_range`, then parses them in two passes: the first sums frame counts, the
second fills one flat `[UInt]` and a `[ProfilingSample]` whose `frames` are `StackFrames` views into it.
No sample allocates its own frames; the cost is those two arrays plus a short-lived array of pending
records, whatever the sample count. Because the scratch buffer is as large as the ring, a read never
truncates.

### 4.6 Value types

- `ProfilingConfiguration`: an immutable, validated value. Its defaults, valid ranges and the validation
  rules are in [USAGE.md section 3](USAGE.md#3-configuration).
- `ProfilingSample`: `timestamp`, `frames` (a `StackFrames`), `threadState`, and `flags`
  (`ProfilingSample.Flags`, an `OptionSet` of `.idle`, `.swapped`, `.truncated` and `.externallySuspended`). Equality compares
  the addresses, not where they sit in a result's array.
- `StackFrames`: a zero-based `RandomAccessCollection` of `UInt` over the result's shared frame array,
  so `frames[0]` is that sample's first frame and building one copies nothing.
- `ProfilingSample.ThreadState`: the Swift mirror of Mach's `TH_STATE_*`, nested in `ProfilingSample`;
  `.unknown` stands for "not captured" and for any stored byte this build does not recognize
  (cases and raw values: [PROFILING-THREAD-STATE.md](../EmbraceProfilingSampler/PROFILING-THREAD-STATE.md)
  section 3).
- `ProfilingResult`: `[ProfilingSample]` plus the shared `[UInt]` frames the samples view.
- `ProfilingSessionID` and `ProfilingStorage`: a session's identity (a wrapper over a `UUID`, whose
  32-digit hex string names the file) and where it keeps its samples (`.inMemory` or
  `.file(directory:sessionId:)`).

### 4.7 Per-sample thread state and flags

Each record carries a `thread_state` byte and a `flags` byte; the layout, the source of the values and why
they are read before the suspend are all in
[PROFILING-THREAD-STATE.md](../EmbraceProfilingSampler/PROFILING-THREAD-STATE.md). Both reach the public
Swift API, from `retrieveSamples` and from recovery alike, as `ProfilingSample.threadState` and
`ProfilingSample.flags`.

---

## 5. File-backed persistence

Passing `storage: .file(directory:sessionId:)` to `start` makes the session file-backed. The sampler writes into mapped file
memory exactly as it writes into anonymous memory, with no I/O on the hot path, and the kernel owns the
dirty `MAP_SHARED` pages, so when the process dies for any reason they still reach the file. The format
is specified in [PROFILING-DISK-FORMAT.md](../EmbraceProfilingSampler/PROFILING-DISK-FORMAT.md): layout,
footer and trailer (sections 2 and 3), the record layout (4), the version-0 tombstone (5), the
recovery rules (6), the guard page and read-only metadata page (7) and data protection (8). This
section covers only how the engine and the store drive it.

### 5.1 What `emb_profile_store_create` builds

- The file is `<directory>/<sessionId.hexString>.embprof` (32 lowercase hex digits), opened `O_CREAT | O_TRUNC |
  O_NOFOLLOW`, mode 0600, and pre-sized once with `ftruncate` to `data_capacity + footer_bytes`. It is
  never appended to.
- On data-protection platforms (everything but macOS) the file is put in protection class B
  (`F_SETPROTECTIONCLASS`), so an open file keeps accepting writes while the device is locked. On a
  device the create fails with stage `protection` if the class cannot be set (other than `ENOTSUP` or
  `EINVAL`, which mean the volume has no data protection), or if the file then reads back as class A,
  since a write into a class A mapping would fault the sampler once the device locks. On the simulator
  the set stays best-effort.
- One anonymous `PROT_NONE` reservation of `2 x data_capacity + guard + footer` bytes is carved up with
  `MAP_FIXED` file mappings, in this order: the data region (file offset 0), a second mapping of the same
  file range (the alias that gives the ring its double-mapped layout over a single region of the file), a
  one-page guard that is never mapped (address space only, no RAM and no file bytes), and the footer (file
  offset `data_capacity`: a read-write control page, then a metadata page dropped to read-only after
  create).
- The control page holds an `emb_ring_control_t` (positions, in place and live). The metadata page holds
  the descriptor, the v1 trailer and the frozen 16-byte identity; the identity's `format_version` is
  written last, and the page is then made read-only (best-effort).
- `emb_profile_store_create` reports the step that failed beside `errno`, as an
  `emb_profile_store_stage_t`: invalid arguments, open, protection, ftruncate, reserve, map or alloc.
  Every failure after the open removes the file it created. The session id is required: 16 bytes,
  never NULL.
- `emb_ring_buffer_attach` wraps the data region and control page in an `emb_ring_buffer_t` with
  `owns_resources = false`. The store owns the file descriptor, the reservation and the footer
  pointers; `emb_profile_store_destroy` frees the wrapper, unmaps the reservation and closes the
  file. It never deletes the file and never writes the tombstone.

### 5.2 How the engine drives it

- A file-backed `start` always creates a new file. It first tears down any previous backing (the
  earlier store is unmapped, not finalized and not deleted), then builds the store. `O_TRUNC` means
  reusing a `sessionId` truncates the earlier session's file, whose samples are gone.
- A same-capacity in-memory restart reuses the existing buffer and resets it. A file-backed restart
  does not reset or reuse a file, and the engine never calls `emb_profile_store_reset` (it exists
  only for tests, declared in the test-support target).
- A directory that cannot be created returns `.storageSetupFailed(.createDirectory)`. A failure inside
  `emb_profile_store_create` returns `.storageSetupFailed(.createStore(stage:errno:))`, where `stage` is
  the C `emb_profile_store_stage_t` (open, protection, ftruncate, reserve, map or alloc), and the store
  has unlinked the file it opened. A read buffer that cannot be allocated returns
  `.resourceAllocationFailed(.readBuffer)`, and a store without a ring buffer
  `.storageSetupFailed(.storeBufferUnavailable)`. Each leaves the engine with no backing. If the store
  was built but the sampler then refuses to start, the engine tears the new backing down and removes
  the file this call created, which holds no samples but would otherwise be listed as recoverable. Only
  that file: the previous session's file, torn down earlier in the same call, stays on disk.
- After `stop()` the store stays mapped, so `retrieveSamples`, `flush` and `finalizeStorage` keep
  working on the stopped session. It is released by the next `start`.
- A file-backed `start` does synchronous filesystem work (`createDirectory`, `open`, `ftruncate`,
  `mmap`) on the calling thread and holds the engine gate while it does. Call it off the main
  thread.

### 5.3 `flush` and `finalizeStorage`

Both take the engine gate (section 8). In in-memory mode both return `.notFileBacked`, and if the gate is
contended both return `.busy` and do nothing. `flush()` returns `.flushed` after it issues `msync(MS_ASYNC)` over the data region and the footer. It runs concurrently
with the live writer by design: a page flushed mid-write is flushed again later, and recovery discards a
partial record. `finalizeStorage()` writes the version-0 tombstone into the identity, which marks the
whole file "disregard", and refuses while `emb_sampler_is_active()` is true (`.stillActive`) or the
sampler is `FAULTED` (`.faulted`: `retrieveSamples` cannot read a faulted session, so its file is left
for recovery). It returns `.finalized` only when it wrote the tombstone, and `.writeFailed` when
`mprotect` would not make the metadata page writable, leaving the file recoverable. When to call them,
and the ordering that makes them safe (wait for `!isActive`, retrieve first), is in
[USAGE.md sections 7.2 and 7.3](USAGE.md#72-flushing). Why `flush` is only a best-effort narrowing of the
power-loss window is in PROFILING-DISK-FORMAT.md section 1 and DECISIONS PS-8.

---

## 6. Recovery

Recovery reads files written by earlier processes. It is read-only, runs synchronously, and is meant
to run off the main thread at launch, possibly after an SDK update. How to run it, the result cases and
retention are in [USAGE.md section 7.4](USAGE.md#74-recovering-at-the-next-launch); the validation steps,
tombstone rules and torn-tail rules are specified in
[PROFILING-DISK-FORMAT.md](../EmbraceProfilingSampler/PROFILING-DISK-FORMAT.md) sections 5 and 6.

```
 launch
   │
   ▼
 recoverableSessions(in: dir)           cheap: directory listing + 16-byte identity peek per file
   │   skips the active session's file, files without the .embprof extension or whose stem is not a
   │   session id, and anything NOT_OURS or INDETERMINATE (EMPTY lists as .finalized); sorted oldest-first;
   │   throws RecoveryListError (.busy, .ioError) instead of listing when it cannot be sure
   ▼
 [RecoverableSession]   status: .recoverable | .finalized
   │
   ├─ recover(session) ───▶ SessionRecoveryResult    .recovered(ProfilingResult, isComplete:) | .finalized
   │                                                 | .unreadable(RecoveryFailure)
   └─ delete(session) ────▶ DeleteResult   removes the file; refuses the active session's file
```

### 6.1 Peek, then recover

- **Peek** (`emb_profile_peek`) reads only the frozen identity at end-of-file and answers `RECOVERABLE`
  (ours, non-zero version), `FINALIZED` (ours, version 0), `EMPTY` (empty, or an all-zero identity: a
  create killed before it wrote the magic), `NOT_OURS` (a regular file with the wrong magic, or too
  small) or `INDETERMINATE` (could not open, stat or read, for example because the file is still locked
  under data protection early after boot). `recoverableSessions` lists `RECOVERABLE` as `.recoverable`
  and both `FINALIZED` and `EMPTY` as `.finalized`; the session-file name is what makes an empty file
  ours. It skips an indeterminate file rather than classify it, so the file is re-examined on the next
  launch. Peek says
  `RECOVERABLE` for any non-zero version, including one this build cannot parse.
- **Recover** (`emb_profile_recover`) validates the file, then maps the data region twice (read-only) and
  walks records from `oldest_pos` to `write_pos`, calling back once per record. The Swift side collects
  those into a flat frames array exactly like `retrieveSamples`. A file with equal positions returns OK
  with no records. Recover returns `FINALIZED` for an empty file or an all-zero identity, as peek's `EMPTY`.
  The C statuses map to Swift as: `OK` to `.recovered`, `FINALIZED` to `.finalized`,
  and `NOT_OURS`, `CORRUPT` (trailer or control-block validation failed), `IO_ERROR` and `UNSUPPORTED`
  (a newer format version, or a file written under another page size or pointer size, which is not
  damaged) to `.unreadable` as `.notOurs`, `.corrupt`, `.ioError(errno:)` and `.unsupportedVersion`. A
  status this build does not know also maps to `.unsupportedVersion`, so the file is kept.
- `recover(_:)` never writes, tombstones or deletes. Retention is the caller's.

### 6.2 The finalize tombstone

A clean stop calls `finalizeStorage()`, which writes `format_version = 0` into the identity. Version 0 is
reserved forever to mean "disregard this file" (PROFILING-DISK-FORMAT.md section 5); peek reports
`FINALIZED` and recover returns `.finalized`. Through the engine, `.finalized` means `finalizeStorage()`
ran, or that a file-backed start was killed before it wrote the identity. The store sizes the file before
it writes the magic, so that leaves an empty or zero-filled file; peek reports it `EMPTY` and
`recoverableSessions` lists it as `.finalized`, so the host deletes it like any other finalized file.
Before, it was reported `NOT_OURS`, skipped, and never deleted. The C store also writes version 0 transiently during an in-place
`emb_profile_store_reset`, but the engine never calls that function (only tests do), so a crash mid-reset
cannot reach the Swift API.

### 6.3 Early stops and partial recovery

The record walk stops at the first untrustworthy record and returns OK with what came before it; the
rules are in PROFILING-DISK-FORMAT.md section 6 and the reasoning (it never skips ahead, because a bad
header means the stride to the next record is unknown) is DECISIONS PS-14. The walk reports whether it
reached `write_pos` (`stopped_early_out`), and `recover(_:)` passes that on as
`isComplete: false` in `.recovered`, so a partial recovery is distinguishable from a complete one.

After an ordinary process death, the span between `oldest_pos` and `write_pos` contains only sealed
records, because `write_pos` advances after the record is sealed: a record a crash interrupts lies past
`write_pos`, so an ordinary crash reports `isComplete: true`. An early stop means damage inside the
committed span. The usual cause is the footer reaching disk ahead of the data pages (for example after
the device lost power with a partial writeback): before the ring first wraps, an un-flushed data page is still the zero fill from
`ftruncate`, so the walk sees `frame_count == 0` and stops cleanly. After a wrap such a page holds the
previous lap's records, and the walk stops at the first record whose timestamp is older than the one
before it (or than the file's creation time).

---

## 7. Lifecycle and state machine

The C sampler is governed by an atomic seven-state machine. Transitions are CAS-gated, so exactly one
caller wins a `start` and exactly one wins the reap.

```
                 start() wins the CAS
   ┌─────────┐ ─────────────────────────▶ ┌──────────┐  worker wins CAS  ┌─────────┐
   │ STOPPED │                            │ STARTING │ ────────────────▶ │ RUNNING │
   └─────────┘ ◀───────────────────────── └────┬─────┘                   └────┬────┘
        ▲        setup failure reverts          │ stop()                       │ stop()
        │        (bad config, no main thread,   │                              │
        │         malloc or pthread_create      ▼                              ▼
        │         failure)                 ┌───────────────────────────────────────┐
        │                                  │               STOPPING                │
        │                                  └───────────────────┬───────────────────┘
        │                                                      │ worker exits
        │  join + free                                         ▼
   ┌────┴─────┐ ◀───────────── CAS ─────────────────────  ┌────────┐
   │ REAPING  │                                            │ ZOMBIE │
   └──────────┘                                            └────────┘

   FAULTED (terminal): entered from RUNNING or STOPPING when the worker hits thread_suspend or
   thread_resume failure or a ring-buffer write failure, from STARTING or STOPPING when start cannot
   resume the worker it created suspended, and from any state on a state-machine violation. The
   worker thread and the frame buffer are leaked on purpose.
```

- **Start.** `start` first reaps a finished previous session, then CASes `STOPPED -> STARTING`. Only
  the call that wins that CAS (and creates the worker) returns `OK`. In `RUNNING` it returns
  `ALREADY_RUNNING` if the buffer and config are identical (idempotent) and `CONFIG_MISMATCH`
  otherwise; in `STARTING` it returns `IN_PROGRESS` without comparing (the owner may still be writing
  the config); in `STOPPING`, `ZOMBIE` or `REAPING` it returns `BUSY`; in `FAULTED` it returns
  `FAULTED`.
- **Setup-failure reverts.** After winning the CAS, `start` validates the buffer pointer and the
  config (`emb_sampler_config_validate`, after clamping `max_frames`), resolves the main thread port,
  allocates the frame buffer and creates the thread. Any failure reverts to `STOPPED` (from
  `STARTING`, or from `STOPPING` if a `stop()` slipped in) and returns its cause: `INVALID_ARGS`,
  `NO_MAIN_THREAD`, `NO_MEMORY` or `THREAD_CREATE_FAILED` (with the error number in `err_out`). The
  worker is created suspended and resumed only after its handle is stored, so a `stop()` and a reap
  that both run before `pthread_create` returns still join the right thread; if that resume fails,
  the sampler faults instead, since the thread can then never be joined. The Swift engine maps every
  such failure to `.samplerStartFailed` (or `.faulted`), tears down a backing it created for
  this call (removing the session file of a file-backed one), and returns.
- **Stop.** `stop()` CASes `RUNNING` or `STARTING` to `STOPPING` and returns at once (it retries if the
  worker's own `STARTING -> RUNNING` step lands between its two attempts). The worker sees
  the new state at the top of its loop (within two intervals), and moves `STOPPING -> ZOMBIE`.
  `STARTING` exists so that a `stop` racing a `start` is visible: the worker finds `STOPPING`
  instead of `STARTING`, skips straight to `ZOMBIE` and never samples.
- **Reap.** The `ZOMBIE -> REAPING -> STOPPED` step joins the worker and frees the frame buffer. It
  is driven by whoever notices first: `emb_sampler_is_active()` (so polling `isActive` is enough) or
  the next `start`.
- **FAULTED.** A failed suspend or resume means the main thread's port is dead or the thread is gone,
  a failed ring write or detected corruption means the buffer is untrustworthy, and a state-machine
  violation means a bug. In each case the sampler stores `FAULTED` and abandons the worker rather
  than joining a thread that may be stuck. Production treats it as permanent for the process: `state`
  reports `.faulted(reason:)` (with the Mach error when a suspend or resume failed), `start` and
  `retrieveSamples` return `.faulted(reason:)`, `finalizeStorage()` returns `.faulted` and does nothing,
  and the samples in a file-backed buffer are still on disk for recovery next launch. Only the
  test-support API can reset it.

### 7.1 Start semantics in the engine

`ProfilingEngine.start` decides the backing before it calls the sampler:

| Situation | What happens |
|---|---|
| Sampler already active | Backing left untouched (the worker may be writing), and a `storage` passed now is ignored. Running: `.alreadyActive(ActiveSession)` for the same configuration and `paused`, `.configMismatch(active:)` otherwise. Starting (an earlier `start`'s worker has not reached `RUNNING`): `.alreadyActive`, whatever the arguments. Stopping, not yet reaped, or being reaped by another thread: `.previousSessionStopping`, checked before the backing is touched. |
| Sampler faulted | `.faulted(reason:)`, returned before the gate is taken. |
| Gate held by another call past 10 ms | `.busy`; nothing changed. |
| Not active, `.file` storage given | Tear down any prior backing, create a **new file**, attach it. |
| Not active, in-memory, same capacity as before | Reuse the buffer and **reset it**: earlier samples are gone. |
| Not active, in-memory, first start or different capacity | Allocate a new buffer. |
| Not active, in-memory, previous backing was file-backed | Unmap the store, then allocate a new buffer. |

"Already active" is an `emb_sampler_is_active()` snapshot taken under the gate, and it only chooses the
backing; the result is mapped from `emb_sampler_start`'s return. The snapshot is one-sided. "Inactive"
holds until the engine itself starts the sampler, because every engine call to `emb_sampler_start` holds
the gate. "Active" can end at any moment, because the worker moves `STOPPING -> ZOMBIE` on its own and any
`is_active()` call reaps it. So after an "active" snapshot `emb_sampler_start` can still return `OK`: the
old worker exited and a fresh session now runs on the kept backing, which is the previous session's
buffer or file rather than the `storage` passed now. The engine stops that session at
once and returns `.previousSessionStopping`, as it would have had the worker not finished yet; before stopping, a
worker that already reached `RUNNING` can add about one sample to the kept backing. A retry once
`isActive` is `false` sets up the backing the caller asked for.

Samples never persist across a `start`, and a restart whose sampler start then fails has already reset or
replaced the old buffer. What that means for callers is in
[USAGE.md section 4](USAGE.md#stopping-and-restarting). Each result case `start` can return is described
there too.

### 7.2 Pause and resume

Event-driven use (sampling while a span is open) must not tear the worker down and recreate it for
each span: thread teardown is asynchronous, so the next `start` can return `BUSY`. The engine instead
pauses collection without disturbing the worker or the buffer. How to call it, and the toggle-not-counter
rule, is in [USAGE.md section 5](USAGE.md#5-pause-and-resume-event-driven-capture).

The worker stays in `RUNNING`. A separate `_Atomic bool g_paused`, independent of the state machine,
is read at the top of each loop. When set, the worker skips the suspend, walk and write, and keeps its
cadence.

**Why a flag and not a state.** With a `PAUSED` state, `resume` would wake the worker mid-wait and
sample immediately, so rapid pause/resume could suspend the main thread much faster than the
configured interval. With a flag, toggling cannot raise the suspension rate however fast callers do it:
the worker wakes only on its own schedule. That schedule is the configured interval, except that
drift recovery after a slow tick can shorten a gap, down to `minSamplingIntervalMs`.

- Pause and resume bypass the engine gate: one relaxed atomic store, safe to call at high frequency.
- Both accept `RUNNING` and `STARTING`, so `start(); pause()` works synchronously, and return `false` in
  any other state. `state` carries the flag only in `.running(paused:)`, so a stale flag is never visible.

---

## 8. Concurrency model

Four independent layers protect four different things:

| Layer | Protects | Mechanism |
|---|---|---|
| Swift gate | `ringBuffer`, `readBuffer`, `readBufferSize`, `store`, `activeSessionFileName`, `activeSession` | Atomic-bool CAS with a sleep-spin, giving up after 10 ms (250 ms for the recovery calls) |
| C state machine | Sampler lifecycle; one worker at a time | CAS over `_Atomic int g_state` |
| Pause flag | Whether the worker captures this tick | `_Atomic bool g_paused`, relaxed (section 7.2) |
| Ring-buffer protocol | Sample data | `oldest_pos` eviction check, advisory seqlock, `seq_cst` fence |

What goes through the gate and what happens when it cannot be taken:

| Call | Gate | If the gate times out |
|---|---|---|
| `start` | yes (after a check for a fault) | `.busy` |
| `retrieveSamples` | yes | `.busy` |
| `flush` | yes | `.busy` |
| `finalizeStorage` | yes | `.busy` |
| `recoverableSessions` | briefly, to read the active file name | throws `RecoveryListError.busy` |
| `delete` | briefly, same reason | `.busy` (never risks deleting the live file) |
| `recover`, `stop`, `pause`, `resume`, `state`, `isCapturing`, `isActive`, `waitUntilInactive` | no | n/a |

`recoverableSessions` and `delete` wait up to 250 ms instead of 10 ms: they run off the main thread at
launch, where waiting out a concurrent `start` beats failing.

**Why a CAS gate and not `os_unfair_lock`.** This is the most load-bearing choice in the Swift layer.
`os_unfair_lock` is kernel-tracked: a waiter blocks until the owner releases it. The sampler suspends
the main thread, which may be holding any lock, including one of ours, so a waiter on a tracked lock
can sit behind an owner the sampler has suspended. That is not a deadlock in the ordinary case: the
suspension lasts microseconds and the waiter then proceeds. But the waiter has no bound, so it waits
out the whole suspension, and for as long as it takes if the main thread is left suspended, which is
what a failed `thread_resume` does before the sampler faults. With a plain atomic bool, a waiter spins
briefly, gives up after 10 ms and returns `.busy`. The gate protects only Swift-side bookkeeping;
sample data is protected by the ring-buffer protocol, so the writer and the readers never block each
other. Do not replace the gate with a kernel-ownership-tracking lock.

**Async-safe invariants.** Inside the suspend/resume window the sampler must not allocate, take locks,
log, call libc that can block, or call into Swift or Objective-C. Stack bounds and `thread_info` are
resolved beforehand, the frame buffer is pre-allocated, and the ring write runs after the resume (and
is itself async-safe).

**State-machine ordering.** Every successful state CAS is `acq_rel`, and a failed one is `acquire`. Each
transition hands the sampler's plain globals (the worker handle, the frame buffer, the buffer pointer
and config) from one owner to the next, so a start that wins `STOPPED -> STARTING` must see the reaper's
writes, and the reaper must see the worker's and starter's. The worker is created suspended and resumed
only after its handle is stored, so no thread can reap it before the handle is visible.

**ARM64 ordering.** In `emb_ring_buffer_write`, a `seq_cst` fence sits between the `oldest_pos`
release-store (eviction) and the data copy. Without it, ARM64's weak ordering could make the new data
visible before the advanced `oldest_pos`, and a reader checking `oldest_pos` could see a stale
position over overwritten data. On the read side, an acquire fence precedes each re-check of
`oldest_pos`, so the plain header reads and the copy before it cannot be performed after the
re-check. The reader also loads `write_pos` before `oldest_pos` (section 4.1), the reverse of the order
the writer publishes them. The seqlock (`seq` odd means "being written") is advisory defense-in-depth; primary read
correctness comes from the `oldest_pos` protocol and the fences.

---

## 9. Public API surface

Everything is on `ProfilingEngine.shared` unless noted. [USAGE.md](USAGE.md) owns the signatures, the
per-case result tables and the examples; this is only the map.

- **Start and stop:** `start(configuration:storage:paused:)` (`storage: .file(directory:sessionId:)` makes it
  file-backed) and `stop()` (non-blocking; poll `isActive` or call `waitUntilInactive(timeout:)`). Result
  cases: [USAGE.md section 4](USAGE.md#4-in-memory-lifecycle).
- **Capture gate:** `pause()` and `resume()` (section 7.2; [USAGE.md section 5](USAGE.md#5-pause-and-resume-event-driven-capture)).
- **Read:** `retrieveSamples(from:through:)`, a `CLOCK_MONOTONIC_RAW` nanosecond range, valid while running
  or stopped ([USAGE.md section 6](USAGE.md#6-reading-samples)).
- **Persistence:** `flush()` and `finalizeStorage()` (section 5.3), returning `FlushResult` and
  `FinalizeResult`.
- **Recovery:** `recoverableSessions(in:)` (throws `RecoveryListError`), `recover(_:)` and `delete(_:)`
  (returns `DeleteResult`) (section 6;
  [USAGE.md section 7.4](USAGE.md#74-recovering-at-the-next-launch), which has the `RecoverableSession`,
  `SessionRecoveryResult`, `RecoveryFailure`, `RecoveryListError` and `DeleteResult` cases and the
  intended reaction to each).
- **State queries:** `state`, `isCapturing`, `isActive` and `waitUntilInactive(timeout:)` (section 4.5).
- **Statistics:** `statistics`, a `Statistics` value (with `WalkEndReason` and `SuspensionStatistics`)
  read from the sampler's counters without the gate (section 4.3;
  [USAGE.md section 6](USAGE.md#statistics)).
- **Value types:** `ProfilingConfiguration`, `ProfilingSessionID`, `ProfilingStorage`, `ProfilingSample`
  (with its nested `ThreadState` and `Flags`), `StackFrames` and `ProfilingResult` (section 4.6).

---

## 10. Packaging

SwiftPM only. CocoaPods support was removed from the whole SDK on `main` (#906), so there is no
podspec and no pod subspec for either profiling module (DECISIONS PB-2 has why subspecs could not work
anyway).

- `Package.swift` declares `EmbraceProfilingSampler` (public headers under `include`) and
  `EmbraceProfiling` (depends on the sampler and `EmbraceAtomicsShim`), plus the test targets and the
  two test-support C targets. The `NoFP` support target adds `-fomit-frame-pointer`. Both Markdown format
  docs are listed in the sampler target's `exclude`, so SwiftPM does not treat them as resources.
- The package platforms are iOS 15, tvOS 15, macOS 13 and watchOS 9, with the profiling code compiled
  out on watchOS. No iOS 15 specific API is relied on.
- `EmbraceProfiling` is not listed under `products`, and `EmbraceIO` and `EmbraceCore` do not depend on
  it. Only the profiling test targets import it today, so only targets in this package can depend on it.

---

## 11. Key decisions

A short list. [DECISIONS.md](DECISIONS.md) has the reasoning, the alternatives and the history.

- **Two targets, C and Swift.** SwiftPM requires it, and it matches the seam between the async-safe
  hot path and the typed API.
- **Caller-owned ring buffer.** The buffer's lifetime is decoupled from the sampler's, which matters
  on the FAULTED leak path, and tests can supply their own.
- **Double-mapped storage**, anonymous or file-backed, to remove the wrap-around branch from the hot
  path.
- **File-backed `MAP_SHARED` persistence** with the metadata at the tail of the file, a version-0
  tombstone as both the finalize marker and the mid-mutation guard, and recovery that is read-only.
- **A CAS gate instead of `os_unfair_lock`** in the Swift layer (section 8).
- **Pause as a flag, not a state** (section 7.2).
- **Terminal `FAULTED` with deliberate leaks.** `pthread_join` on a worker that may be stuck is worse
  than leaking a few KB.
- **Thread state captured before the suspend**, to keep the suspended window short.
- **A realtime worker by default, chosen by the caller**, so nothing at a QoS class can preempt it while it
  holds the main thread suspended, with `USER_INTERACTIVE` as the remote-config kill switch and the fallback.
- **Flat-frame `ProfilingResult`**: samples view one shared frame array, with no per-sample allocation.
- **`CLOCK_MONOTONIC_RAW` timestamps**, consistent with the rest of the SDK.
- **A fallback-walker hook in C** with a signature matching KSCrash's
  `ksbt_captureBacktraceFromSuspendedMachThread`, left unwired.
- **`EmbraceAtomicsShim`** rather than a new atomics dependency.

---

## 12. Testing

- `EmbraceProfilingSamplerTests` covers the C layer: ring-buffer lifecycle, write path, eviction,
  wrap-around, edge cases and concurrency; the sampler state machine, validation, fault injection,
  the fallback hook, concurrent start/stop and the worker's scheduling policy; the stack walker (cycle
  detection, arch-specific PC/FP capture); and the store (create, reset, the persisted layout, peek, recovery, torn tails, a zeroed
  page, a corrupt control block, a wrong page size (unsupported, not corrupt), and the near-`UINT64_MAX`
  overflow guard).
- `EmbraceProfilingTests` covers the engine: lifecycle and fault paths, deterministic synthetic writes,
  real-sampler integration, retrieve while running, pause/resume, the singleton, thread state, and
  file-backed start, finalize, list, recover and delete.
- `EmbraceProfilingTestSupport` declares test-only C functions defined in the sampler module:
  `emb_sampler_reset_for_testing`, `emb_sampler_inject_fault_for_testing`,
  `emb_sampler_set_main_thread_for_testing`, `emb_sampler_set_worker_realtime_refusal_for_testing`,
  `emb_sampler_set_worker_realtime_reading_for_testing`, `emb_sampler_ns_to_ticks32_for_testing` and
  `emb_sampler_get_worker_realtime_parameters_for_testing` (in `emb_sampler.c`), accessors into the opaque ring buffer
  (`emb_ring_buffer_data_for_testing`, `emb_ring_buffer_next_seq_for_testing`,
  `emb_ring_buffer_set_write_pos_for_testing`, in `emb_ring_buffer.c`) and `emb_profile_store_reset`
  (in `emb_profile_store.c`). It also provides a helper thread the walker tests sample in place of the real main
  thread. The `NoFP` variant builds the helper with `-fomit-frame-pointer`, which is effective on
  x86_64 and suppressed by the ABI on arm64; it is for comparing frame-pointer and fallback walks.
  `ProfilingEngine+Testing.swift` adds hermetic helpers (`allocateBufferForTesting`,
  `writeSampleForTesting`, `resetForTesting`).
- Benchmarks (`StackWalkerBenchmarks`, `FallbackBenchmarks`) are `XCTestCase.measure` based and run
  under the normal test commands. The fallback benchmarks use KSCrash's `Recording` product, which
  no production profiling target links, only `EmbraceProfilingTests`.

---

## 13. Known limitations and open items

[DECISIONS.md section 8](DECISIONS.md#8-open-issues-and-follow-ups) is the single list of open issues,
follow-ups and unanswered review questions. The ones that most shape today's behavior: the fallback walker
is not wired (the threshold that would trigger it is internal and has no effect). What a caller should do about it is in
[USAGE.md section 11](USAGE.md#11-pitfalls).
