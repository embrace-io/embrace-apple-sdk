# EmbraceProfiling — usage

`EmbraceProfiling` is a sampling profiler for the **main thread**. A worker thread wakes on a fixed
cadence, suspends the main thread for a few microseconds, walks its frame-pointer chain, resumes it, and
appends the raw return addresses (plus the thread's run state) to a ring buffer. You start it, optionally
pause it around the work you care about, and read the samples back by time range. In file-backed mode the
ring buffer lives in a memory-mapped file, so the samples of a session that dies abruptly can be recovered
on the next launch.

This document is for an engineer calling the module's API. For how the pieces work and why they are built
that way, see [ARCHITECTURE.md](ARCHITECTURE.md) and [DECISIONS.md](DECISIONS.md). The file format and the
thread-state byte are specified in
[PROFILING-DISK-FORMAT.md](../EmbraceProfilingSampler/PROFILING-DISK-FORMAT.md) and
[PROFILING-THREAD-STATE.md](../EmbraceProfilingSampler/PROFILING-THREAD-STATE.md).

The API is one singleton, `ProfilingEngine.shared`, plus value types for configuration and results. The
engine produces **raw addresses only**: it does no symbolication and records no image list.

## 1. Adding the dependency

The module is two SPM targets in this package: `EmbraceProfiling` (Swift, the public API) and
`EmbraceProfilingSampler` (C, the sampler, ring buffer and file store). `EmbraceProfiling` depends on the
sampler and on `EmbraceAtomicsShim`; you only name `EmbraceProfiling`.

```swift
// Package.swift: a target inside this package
.target(
    name: "EmbraceCore",
    dependencies: [
        // …existing dependencies…
        "EmbraceProfiling"
    ]
)
```

```swift
import EmbraceProfiling
```

- Packaging (not a package product yet, so only targets in this package can depend on it; SPM-only;
  nothing in `EmbraceCore` imports it yet): [ARCHITECTURE.md section 10](ARCHITECTURE.md#10-packaging).
- On watchOS the module compiles and every call is a no-op (see [section 10](#10-watchos)). Samples are
  64-bit only.

## 2. Quick start (in-memory)

```swift
import EmbraceProfiling
import Foundation

func profileOnce() {
    let engine = ProfilingEngine.shared

    switch engine.start() {                      // ProfilingConfiguration.default, in-memory buffer
    case .started, .alreadyActive:
        break
    case let other:
        print("profiling not started: \(other)")
        return
    }

    // … the work you want to profile …

    let end = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    engine.stop()                                // non-blocking
    // engine.waitUntilInactive(timeout:) off the main thread before restarting (section 4).

    if case let .success(result, _) = engine.retrieveSamples(from: 0, through: end) {
        for sample in result.samples {
            let addresses = sample.frames                // StackFrames, top of stack first
            print(sample.timestamp, sample.threadState, addresses.count)
        }
    }
}
```

## 3. Configuration

`ProfilingConfiguration` is an immutable value (`Hashable`, `Sendable`) that is always valid: its
initializer checks every rule below and throws `ProfilingConfiguration.ValidationError` for the first one
the arguments break. `ProfilingConfiguration.default` is every parameter's default, and is what `start`
uses when you pass none.

```swift
let config = try ProfilingConfiguration(samplingIntervalMs: 50)   // minSamplingIntervalMs becomes 5
```

| Parameter | Default | Valid range | Notes |
|---|---|---|---|
| `samplingIntervalMs` | 100 | `>= 10` | Target gap between samples. |
| `minSamplingIntervalMs` | `nil`: `max(1, samplingIntervalMs / 10)` | `> 0` and `< samplingIntervalMs / 2` (integer division) | Floor for the sleep when the worker is catching up after a slow tick. At a 10 ms interval the only valid values are 1 to 4. The derived default is valid for every valid interval, so changing only the interval never throws. |
| `maxFramesPerSample` | 500 | `1 ... 1024` | A deeper stack is cut at this depth and the sample's `flags` contain `.truncated`. |
| `bufferCapacityBytes` | 1 MiB | `> 131_072` and `<= 10_485_760` | Rounded up to a page. `131_072` itself is rejected. Also the size of the session file in file-backed mode. |
| `workerPolicy` | `nil`: the engine's default, `.realtime` | `.realtime`, `.interactive` | How the worker thread is scheduled; see below. |

| `ValidationError` | Rule broken |
|---|---|
| `.samplingIntervalTooShort(samplingIntervalMs:minimum:)` | `samplingIntervalMs >= 10` |
| `.minSamplingIntervalOutOfRange(minSamplingIntervalMs:validRange:)` | `validRange` is `1 ..< samplingIntervalMs / 2` |
| `.maxFramesOutOfRange(maxFramesPerSample:validRange:)` | `1 ... 1024` |
| `.bufferCapacityOutOfRange(bufferCapacityBytes:validRange:)` | `131_073 ... 10_485_760` |

The rules are checked in that order and are the ones the C sampler enforces (`emb_sampler_config_validate`),
plus the buffer bounds. The sampler's threshold for a fallback stack walker is not a parameter: it is fixed
at 3 frames (or `maxFramesPerSample` if smaller) and has no effect until a fallback walker is wired in.

**Worker policy.** The worker holds the main thread suspended while it walks, so a worker preempted inside
that window stalls the main thread with it. `.realtime` (the default) runs it under a realtime time-constraint
policy: the sampling interval as its period, 0.5 ms of CPU per period, to be done within 1 ms of each wake-up.
No thread at a QoS class can preempt it, and on a loaded iPhone it kept every suspension under 60 µs.
`.interactive` runs it at `QOS_CLASS_USER_INTERACTIVE`, the main thread's own class, where the app's other
user-interactive threads can preempt it; under heavy load that cost suspensions of up to 19 ms. Realtime is
unusual for an SDK, so the choice is the caller's: set it from remote config, and pick `.interactive` to turn
realtime off in the field. If the kernel refuses realtime, the worker runs at `.interactive` and `statistics`
says so. While the app is in the background the kernel demotes a realtime worker to timeshare, as it throttles
every thread of a backgrounded app, and restores realtime when the app returns; a demoted worker has no QoS
floor, since a thread that takes a realtime policy can't take a QoS class again. The policy is applied when a
session starts; a running session keeps its own, and a `start` with a different policy while one runs returns
`.configMismatch`. `nil` and an explicit `.realtime` are different `ProfilingConfiguration` values, but the
engine runs them as the same session: one started with either finds a running session of the other
`.alreadyActive` ([DECISIONS.md](DECISIONS.md) SA-17).

**Sizing the buffer.** Each record is a 16-byte header plus 8 bytes per frame, and the ring overwrites its
oldest records when full. At the default 100 ms cadence and 1 MiB, a typical 40-frame stack (336 bytes)
holds about 3,100 samples, around five minutes. A worst-case 500-frame stack (4,016 bytes) holds about 260
samples, around 26 seconds. The engine also keeps a read buffer the same size as the ring, in both modes. Only
`retrieveSamples` writes to it, so resident memory is about `bufferCapacityBytes` until the first retrieve
and up to twice that afterwards.

**Cost.** Each tick suspends the main thread for the duration of one stack walk (microseconds). A smaller
interval raises that cost and the sample rate proportionally; 10 ms is the floor. While paused the worker
still wakes on the same cadence, it just skips the suspend, walk and write. Under the realtime worker policy
the worker reserves 0.5 ms of CPU per period from the scheduler and uses about 30 µs of it, about 0.3% of a
core at 10 ms; a paused worker uses a few µs per wake-up.

## 4. In-memory lifecycle

```swift
@discardableResult
func start(configuration: ProfilingConfiguration = .default,
           storage: ProfilingStorage = .inMemory,      // or .file(directory:sessionId:), section 7
           paused: Bool = false) -> ProfilingEngine.StartResult

func stop()                    // non-blocking, idempotent
var state: ProfilingEngine.State
var isActive: Bool             // STARTING, RUNNING or STOPPING; polling it reaps an exited worker (joins it)
var isCapturing: Bool          // RUNNING and not paused
func waitUntilInactive(timeout: TimeInterval) -> Bool   // blocks; not on the main thread
```

`state` reads the C state machine once:

| `State` | Meaning |
|---|---|
| `.idle` | No session: never started, or stopped and reaped. |
| `.starting` | A `start` won and its worker has not reached `RUNNING` yet. `pause()` and `resume()` already apply. |
| `.running(paused:)` | The worker is running; `paused` is the pause flag. |
| `.stopping` | A stop was requested, or the worker exited and has not been reaped yet (or is being reaped). `start` returns `.previousSessionStopping`. Reading `state` does not reap: it stays `.stopping` until something polls `isActive` or calls `waitUntilInactive`. |
| `.faulted(reason:)` | Permanently faulted (section 9). |

`start` checks the fault state, then takes an internal gate (a CAS flag it spins
on for at most 10 ms). With `.inMemory` storage it does no filesystem I/O.

### `StartResult`

| Result | Meaning | What to do |
|---|---|---|
| `.started` | This call began a fresh session. The worker reaches `RUNNING` asynchronously, so `isCapturing` can be `false` for a moment; `pause()` and `resume()` already work. | Nothing. |
| `.alreadyActive(ActiveSession)` | A session is already running with the same configuration and `paused` argument, or a previous `start`'s session is still coming up (neither is compared then). Nothing changed: `storage` and `bufferCapacityBytes` were **ignored**. The associated `ActiveSession` is the running session's `configuration`, `storage` and `paused`. Never returned while the previous session is stopping. | Treat as success, checking `storage` if you need your own file. |
| `.busy` | Another thread held the internal gate (a concurrent `start`, `retrieveSamples`, `flush`, `finalizeStorage` or `recoverableSessions`/`delete`) for more than 10 ms, or an in-memory restart with the same capacity could not reset the buffer because a reader was inside it. Nothing changed. | Retry shortly. |
| `.previousSessionStopping` | The previous session is still being stopped and reaped (`STOPPING` or later, including another thread mid-reap). Nothing was started, no backing was set up for this call, and the previous session's samples are untouched. Also returned when the previous worker exited during the call itself: a fresh session then came up on the old backing, and the engine stopped it at once rather than report it as yours (it can have written about one sample). | `waitUntilInactive`, then retry once. |
| `.configMismatch(active:)` | The sampler is running with a different configuration or `paused` argument; `active` is the running session. | `stop()`, `waitUntilInactive`, start again. |
| `.resourceAllocationFailed(_)` | `.ringBuffer(kernReturn:)`: the in-memory ring could not be mapped. `.readBuffer(byteCount:errno:)`: the read buffer (the ring's size, either mode) could not be allocated. The engine is left with **no backing**. | Treat as memory pressure; try a smaller `bufferCapacityBytes` later, not in a loop. |
| `.storageSetupFailed(_)` | File-backed only. `.createDirectory(description:code:)`: the directory could not be created. `.createStore(stage:errno:)`: the session file could not be created, opened, protected, sized or mapped, `stage` (`.invalidArguments`, `.open`, `.protection`, `.ftruncate`, `.reserve`, `.map`, `.alloc` or `.unknown(rawValue:)`) says which, and `errno` is the failing call's (0 when the file read back as protection class A). `.storeBufferUnavailable`: an internal inconsistency. The engine is left with **no backing** and no file. | Fix the cause (disk full, bad path) before retrying. Do not loop. |
| `.samplerStartFailed(_)` | The C sampler refused. `.noMainThread`: the main thread's Mach port is not known (section 8). `.noMemory`: its frame buffer could not be allocated. `.threadCreateFailed(errno:)`: the worker thread could not be created. `.invalidArguments`: an engine bug. A file this call created is removed. | Log it. Do not loop. |
| `.faulted(reason:)` | The sampler is permanently faulted (section 9), or this call faulted it: a new worker that could not be resumed leaves it faulted for good. | Stop trying for this process. |
| `.notSupported` | watchOS. | Nothing to do. |

### Stopping and restarting

`stop()` only asks the worker to exit. The worker exits within two sampling intervals, and the sampler is
reaped when something polls `isActive` (or calls `start`). `isCapturing` goes `false` as soon as stopping
begins, which is **not** the same as the worker being gone: it may still write to the buffer until
`isActive` returns `false`.

`isActive` does the reaping itself, synchronously on the polling thread: when it finds the worker exited, it
joins it before it answers `false`. It is also `false` while another thread is in the middle of that join,
so `false` means the worker has exited, and a `start` in that instant can still return
`.previousSessionStopping` until the join finishes.

`waitUntilInactive(timeout:)` polls `isActive` every millisecond until it is `false` (returning `true`) or
the timeout passes (returning `false`). It blocks, so call it off the main thread:

```swift
ProfilingEngine.shared.stop()
DispatchQueue.global(qos: .utility).async {
    guard ProfilingEngine.shared.waitUntilInactive(timeout: 2) else { return }   // still stopping
    // the worker is gone: retrieve, finalize or start again
}
```

Samples stay readable after `stop()`. The next `start` that finds the sampler inactive discards them as it
sets up its backing: a same-capacity in-memory restart resets the existing buffer, a different capacity
allocates a new one, and a file-backed start always creates a new file. That happens before the sampler is
started, so a `start` that then fails (`.resourceAllocationFailed`, `.storageSetupFailed`,
`.samplerStartFailed`) has already discarded the earlier in-memory samples. So has a `start` that returns
`.faulted` because its new worker could not be resumed; a `.faulted` from a sampler that had already faulted
touches nothing. A `start` that returns `.busy`, `.alreadyActive`, `.configMismatch` or
`.previousSessionStopping` touches nothing. Retrieve what you need before you start again.

## 5. Pause and resume (event-driven capture)

```swift
@discardableResult func pause() -> Bool
@discardableResult func resume() -> Bool
var state: ProfilingEngine.State   // .running(paused:) carries the flag
```

Use these when sampling is driven by events, such as the lifetime of a span, instead of running for the
whole session. Start the engine once with `paused: true`, then bracket the work:

```swift
ProfilingEngine.shared.start(paused: true)

ProfilingEngine.shared.resume()    // work begins
// …
ProfilingEngine.shared.pause()     // work ends
```

- `pause()` and `resume()` are a single relaxed atomic store each. They take no gate, so they are safe on
  any thread, including main, at high frequency.
- They return `true` if the engine is `STARTING` or `RUNNING` (the flag was set, and setting it again is
  idempotent) and `false` otherwise (never started, stopping, faulted). A `false` means the call did
  nothing.
- The worker reads the flag at the top of each tick, so a change takes effect within one sampling
  interval. A span shorter than the interval can see zero samples, whether the engine is paused or not.
- The flag resets to `start`'s `paused` argument on every `start`. Prefer `start(paused: true)` to
  `start(); pause()`: with the latter the worker can take its first sample before the pause lands, and a
  `pause()` from another thread that races `start` can be overwritten by `start`'s own initialization of
  the flag. The `paused` argument is also compared with a running session's, like the configuration.
- `state` reports the flag only as `.running(paused:)`, so a stale flag on a stopped engine is never
  visible. While `.starting` the flag is already set but `state` does not carry it.
- Pausing does not discard anything. Samples already captured stay readable; there is simply a time gap.
- The worker keeps its cadence while paused, and a toggle is not a wake-up, so however fast you toggle,
  the main thread is suspended no more often than the session's own cadence allows. That cadence is the
  configured interval, except that after a slow tick the worker catches up with shorter gaps, down to
  `minSamplingIntervalMs`. Why it is a flag and not a state:
  [ARCHITECTURE.md section 7.2](ARCHITECTURE.md#72-pause-and-resume).

**Pause and resume are a toggle, not a counter.** Two overlapping spans will pause the engine when the
first one ends. Counting is the caller's job, and the count must live independently of the engine because
`pause()`/`resume()` do nothing while the engine is not running:

```swift
final class ProfilingDemand {
    private let lock = NSLock()
    private var depth = 0

    func begin() { lock.lock(); depth += 1; apply(); lock.unlock() }
    func end()   { lock.lock(); depth = max(0, depth - 1); apply(); lock.unlock() }

    /// Call again right after a successful `start`, so work already in flight is sampled.
    func apply() {
        if depth > 0 { ProfilingEngine.shared.resume() } else { ProfilingEngine.shared.pause() }
    }
}
```

(`begin`/`end` hold the lock while calling `apply()`; the engine calls take no locks of yours.)

## 6. Reading samples

```swift
func retrieveSamples(from startTime: UInt64, through endTime: UInt64) -> ProfilingEngine.RetrieveResult
```

| Result | Meaning | What to do |
|---|---|---|
| `.success(ProfilingResult, isComplete:)` | The samples whose timestamp is in `[startTime, endTime]` (**both ends inclusive**), oldest first. Empty if none match, or if `startTime > endTime`. `isComplete` is `false` when the read returned fewer samples than the range held: it met a record it could not trust, or the writer evicted part of the range while it read. What is returned is valid either way. | Use it. |
| `.notStarted` | The engine has no buffer: never started, its backing was torn down, or watchOS. | Nothing to read. |
| `.busy` | The internal gate was held for more than 10 ms, or the buffer was being reset. | Retry shortly. |
| `.faulted(reason:)` | The sampler faulted. **Returned even for samples captured before the fault.** | See section 9. |
| `.corrupt` | The ring buffer's positions are inconsistent, so nothing could be read. A bug or memory corruption. | Log it. The next `start` resets or replaces the buffer. |

Retrieval is a **non-destructive copy**. You can call it repeatedly, while running, paused or stopped, and
the same samples come back until the ring overwrites them. It is not per-session filtering: it returns
whatever is in the buffer for the range you ask. Do not call it from a hot path; it takes the gate and
allocates in proportion to the result.

### `ProfilingResult`

```swift
public struct ProfilingResult: Equatable, Sendable {
    public let samples: [ProfilingSample]
    public let frames: [UInt]      // every sample's frames, in order, in one flat array
}
public struct ProfilingSample: Hashable, Sendable {
    public let timestamp: UInt64
    public let frames: StackFrames // RandomAccessCollection of UInt, zero-based
    public let threadState: ThreadState   // nested enum ProfilingSample.ThreadState
    public let flags: Flags        // nested OptionSet: .idle, .swapped, .truncated, .externallySuspended
}
```

`sample.frames` is a `StackFrames`: a zero-based, read-only view into the result's flat `frames` array,
so `sample.frames[0]` is that sample's frame 0 and building it copies nothing. Two `StackFrames` (and two
samples) are equal when they hold the same addresses, whichever result they came from. Two results are
equal when their samples are.

- Frame 0 is the program counter of the main thread at the instant it was suspended; the rest are return
  addresses from the top of the stack down. Return-address pointer authentication bits are stripped.
- Addresses are **raw, runtime (ASLR-slid) addresses**. The result has no image list and no symbols. To
  symbolicate, capture the process's loaded images (UUID, load address) yourself and look up each return
  address as `address - 1` (the call site) and frame 0 as is.
- A tick whose walk produces no frames writes no sample, so a sample always has at least one frame.
- `threadState` is the main thread's run state read just before the suspend (`.running`, `.waiting`, …,
  `.unknown` when `thread_info` failed or the raw value is one this build does not recognize). See [PROFILING-THREAD-STATE.md](../EmbraceProfilingSampler/PROFILING-THREAD-STATE.md).
- `flags` holds `.truncated` when the stack was deeper than `maxFramesPerSample` (the outermost frames are
  missing), and `.idle` or `.swapped` when `thread_info` reported the main thread idle or swapped out.
  `.externallySuspended` means something else already had the main thread suspended (a garbage
  collector stopping the world, another sampling profiler, a hang detector or a debugger): the stack
  shows where the thread was frozen, not code it was running, so label or discount those samples rather
  than count them as time in that code.

### Timestamps and other clocks

`ProfilingSample.timestamp` is `clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)` in nanoseconds, read while the
main thread is suspended, so it is accurate to the walk. `retrieveSamples` takes the same clock. The SDK's
other main-thread sampling already uses it: `EmbraceBacktrace.timestamp` and the hang service's
`StallTriggeredSampler` both read `CLOCK_MONOTONIC_RAW`, so their timestamps compare directly with a
profiling sample's.

Do **not** compare it with `Date`, `CACurrentMediaTime()`, `ProcessInfo.systemUptime`,
`DispatchTime.now()` or `mach_absolute_time()` (`CLOCK_UPTIME_RAW`): they are different clocks with
different origins, some of which do not advance while the device sleeps.

To turn a `Date` (a span's start or end, a session's start) into a range, pair a `Date` with a monotonic
reading once, close to when you use it:

```swift
struct ClockAnchor {
    let wall = Date()
    let mono = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)

    func monotonic(for date: Date) -> UInt64 {
        let delta = Int64((date.timeIntervalSince(wall) * 1_000_000_000).rounded())
        return delta >= 0 ? mono &+ UInt64(delta) : mono &- min(mono, UInt64(-delta))
    }
}

let anchor = ClockAnchor()
let range = anchor.monotonic(for: spanStart)...anchor.monotonic(for: spanEnd)
_ = ProfilingEngine.shared.retrieveSamples(from: range.lowerBound, through: range.upperBound)
```

The error is however much the wall clock moved relative to the monotonic clock since the anchor (NTP, a
user setting the time, sleep). Where you can, record `clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)` at the
moment of the event itself instead of converting from a `Date`.

### Statistics

`statistics` reports what the sampler has done since the last successful `start`: what it cost the main
thread and what it saw. It reads counters directly, without the engine's gate, so it never blocks and
is cheap enough to poll from any thread.

```swift
let stats = ProfilingEngine.shared.statistics
let suspended = stats.suspension
print("""
    \(stats.samplesWritten) samples, \(stats.samplesDroppedEmpty) dropped, \(stats.walksTruncated) truncated
    main thread suspended \(suspended.totalNanoseconds) ns in total, \
    p50 ≤ \(suspended.p50Nanoseconds ?? 0) ns, p99 ≤ \(suspended.p99Nanoseconds ?? 0) ns, max \(suspended.maxNanoseconds) ns
    """)
```

| Field | Meaning |
|---|---|
| `samplesAttempted` | Ticks, while not paused, that tried to sample. Equals `samplesWritten + samplesDroppedEmpty` once stopped, unless the session faulted. |
| `samplesWritten`, `samplesDroppedEmpty` | Samples written, and attempts that captured no frames. |
| `walksTruncated` | Written samples with the `truncated` flag. |
| `walkEndReasons` | Why each walk stopped, every `WalkEndReason` present. `nullFramePointer` is the normal end; many `outOfBounds` or `misaligned` ends suggest code built without frame pointers. |
| `suspension` | Total and longest suspension, a 16-bucket log2 histogram (microseconds), and p50/p99 estimated from it: an upper bound within a factor of two, capped at the max. |
| `intervalOverruns` | Ticks so late that even the minimum interval could not keep the cadence. |
| `samplesExternallySuspended` | Samples with the `externallySuspended` flag: a GC, another profiler, a hang detector or a debugger already held the thread. |
| `asyncFramesWalked` | Frames the walker followed through Swift async code. |
| `workerPolicyRequested` | The session's `configuration.workerPolicy`: `nil` when it left the choice to the engine. |
| `workerPolicyApplied` | What the worker runs (`AppliedWorkerPolicy`): `.realtime`; `.interactive` when asked for or when the kernel refused realtime; `.unchanged` when it could set neither (not expected). `nil` until the worker has applied one. |
| `workerRealtimeKernReturn` | The kernel's `kern_return_t` for a realtime request: 0 unless it refused it (and 0 for `.interactive`). |
| `workerRealtimeDemotedSamples` | Samples after which a realtime worker found the kernel had demoted it to timeshare scheduling. The kernel does that to a backgrounded app, so this most likely counts samples taken in the background: overrunning the computation budget costs a deadline, not the policy, and the kernel's CPU failsafe needs about a second of continuous CPU. Checked once per sample, after the main thread is resumed. |
| `workerRealtimeAtExit` | For a realtime worker that exited normally, whether it was still realtime then; `false` most likely means the session stopped while the app was backgrounded. `nil` when not known (no realtime, still running, or a fault). |
| `workerWasDemoted` | `workerRealtimeDemotedSamples > 0` or `workerRealtimeAtExit == false`. |

The counters and the worker policy fields reset when a session starts and keep their values after it stops
or faults, until the next start launches a worker. They are meant to go to the server together: one read
gives the counters and the threading mode they were measured under. Send the app's state (foreground or
background) with them, and don't turn realtime off on a demotion alone: a demotion with the app in the
background is expected. Suspension stalls with the app in the foreground, or refusals, are the signal. While a session runs, fields are read one at a time and may be a sample apart; read after the
engine is inactive for exact values. On watchOS every counter is zero.

## 7. File-backed mode and recovery

File-backed mode persists the ring buffer so that a crash, `SIGKILL`, watchdog termination or Jetsam kill
does not lose the session's samples. The kernel owns the dirty pages of the `MAP_SHARED` mapping and writes
them back however the process dies; there is no I/O on the sampling path.

### 7.1 Starting

```swift
let sessionId = ProfilingSessionID(sessionUUID)              // or ProfilingSessionID.random(); keep it

DispatchQueue.global(qos: .utility).async {                  // never on the main thread
    let result = ProfilingEngine.shared.start(
        storage: .file(directory: profilingDirectory,        // a URL you own
                       sessionId: sessionId),
        paused: true)
    // handle `result` as in section 4
}
```

- **`directory`** is created, with intermediate directories, if it does not exist. The module applies no
  path policy of its own. The session file is `<sessionId.hexString>.embprof` (32 lowercase hex digits),
  created with mode `0600` and, on data-protection platforms, protection class B
  (`NSFileProtectionCompleteUnlessOpen`) so an open file keeps accepting writes while the device is locked.
  On a device the start fails with `.storageSetupFailed(.createStore(stage: .protection, ...))` if the
  class cannot be set or the file ends up in class A (`NSFileProtectionComplete`), which would fault the
  sampler once the device locks.
  Its size is the page-aligned capacity plus two pages.
- **`sessionId`** is a `ProfilingSessionID`, a wrapper around a `UUID`, so the id the host already keeps
  for its session (an `EmbraceIdentifier` is built from one) maps to it directly. It must be **unique per
  session**: the file is created with `O_TRUNC`, so reusing an id destroys the earlier file's contents.
- **`start` does blocking filesystem work on the calling thread** (`createDirectory`, `open`, `ftruncate`,
  `mmap`, `mprotect`) and never hops to another queue. Call it off the main thread.
- A `start` on a running engine returns `.alreadyActive` (or `.configMismatch`) and ignores `storage`. On
  an engine that is still stopping it returns `.previousSessionStopping` and creates no file; start again
  once `isActive` is `false`.
- A file-backed `start` that fails after creating its session file (for example `.samplerStartFailed`)
  removes that file, so it is not listed as recoverable next launch. It never removes an earlier
  session's file.
- The active session's file is never listed by `recoverableSessions(in:)` and never deleted by `delete(_:)`.

### 7.2 Flushing

```swift
@discardableResult func flush() -> ProfilingEngine.FlushResult   // .flushed, .notFileBacked, .busy
```

Call it on `willResignActive` / `didEnterBackground` and `willTerminate`. It issues `msync(MS_ASYNC)`
over the data and footer: it is cheap and does not block. In in-memory mode it does nothing and returns
`.notFileBacked`.

It is **not** needed to survive process death; the kernel already owns the pages. What it narrows is the
window for the cases the kernel cannot cover, such as device power loss or a kernel panic while the app is
suspended. `MS_ASYNC` only schedules write-back, so it is a best-effort reduction of that window, not a
durability guarantee. If the gate is contended it does nothing and returns `.busy`.

### 7.3 Clean stop and `finalizeStorage()`

`finalizeStorage()` writes the "finalized" tombstone (format version 0) into the session file, which makes
recovery report nothing for it. It **discards the on-disk samples**: the whole file is marked "disregard".
So it is the last step, and it has two preconditions, both yours to satisfy:

```swift
func stopCleanly(from start: UInt64, through end: UInt64) -> ProfilingResult? {
    let engine = ProfilingEngine.shared
    engine.stop()
    guard engine.waitUntilInactive(timeout: 2) else { return nil }   // 1. worker exited; no more writes
    guard case let .success(result, _) = engine.retrieveSamples(from: start, through: end)
    else { return nil }                                      // 2. take the live copy first
    // persist or forward `result` here, then:
    let finalized = engine.finalizeStorage()                 // 3. tombstone
    if finalized != .finalized { print("session left recoverable: \(finalized)") }
    return result
}
```

- **Retrieve first.** Finalizing deletes the only on-disk copy, and recovery will not return it. (After
  `finalizeStorage()` the in-memory mapping is still readable until the next `start`, but do not rely on it.)
- **Wait until `!isActive` first.** While the worker is alive `finalizeStorage()` does nothing and returns
  `.stillActive`, by design, so a premature call leaves the session recoverable instead of losing samples
  that were never reported.
- It also does nothing, and returns `.busy`, if the gate is contended.
- After a fault it does nothing either and returns `.faulted`. `retrieveSamples` refuses to read a faulted
  session, so the file is left for recovery at the next launch instead of being discarded unread
  (section 9).
- If you never finalize, that session is listed as `.recoverable` at the next launch and `recover(_:)`
  returns the samples you already took live. That is a harmless duplicate, and you can `delete(_:)` it.
- **Finalize before starting the next file-backed session.** `start` tears the previous store down
  without a tombstone, so the old file would otherwise be reported as recoverable next launch, duplicates
  and all.
- In in-memory mode it does nothing and returns `.notFileBacked`.

| `FinalizeResult` | Meaning |
|---|---|
| `.finalized` | The tombstone was written. The only result that changed the file. |
| `.notFileBacked` | In-memory, not started, or watchOS. |
| `.stillActive` | The worker is alive; the session stays recoverable. |
| `.faulted` | The sampler faulted; the session stays recoverable. |
| `.busy` | The gate was contended; the session stays recoverable. Retry. |
| `.writeFailed` | The metadata page could not be made writable, so no tombstone was written. The session stays recoverable and is listed again next launch; delete it then. |

### 7.4 Recovering at the next launch

```swift
func recoverableSessions(in directory: URL) throws -> [RecoverableSession]   // throws RecoveryListError
func recover(_ session: RecoverableSession) -> SessionRecoveryResult
@discardableResult func delete(_ session: RecoverableSession) -> DeleteResult
```

Run the whole job on a background queue.

**`recoverableSessions(in:)`** reads file metadata and the 16-byte identity of each `*.embprof` file; it does
not load samples. It returns handles sorted oldest first by `lastModified`, and returns `[]` if the
directory does not exist. It skips the active session's file. It also **silently skips** files that are not
`.embprof`, files whose name stem is not a session id's 32 hex digits, files that are not ours, and files
it could not read this launch (for example still locked by
data protection early after boot). Those stay on disk and are looked at again next launch; there is no API
that lists or deletes them.

It and `delete(_:)` wait up to 250 ms for the internal gate, longer than other calls, because they run off
the main thread at launch and must know which file is the live session's. `recoverableSessions(in:)`
throws `RecoveryListError`:

| `RecoveryListError` | Meaning | What to do |
|---|---|---|
| `.busy` | The gate stayed held, so the live session's file could not be ruled out. Nothing was listed. | Call it again later. |
| `.ioError(errno:)` | The directory could not be read, or the path is not a directory (`ENOTDIR`). | Log it; retry next launch. |

A `RecoverableSession` carries `sessionId` (the `ProfilingSessionID` the session was started with, parsed
from the file name), `lastModified`, `byteSize` and `status`. `lastModified` is the file's modification time,
only approximately when the last sample was written. `byteSize` is the file's size on disk, which is fixed
at creation (the page-aligned capacity plus two pages), so it says nothing about how many samples the file
holds. Its file URL is internal, so you act on it only through `recover(_:)` and `delete(_:)`.

| `status` | Meaning |
|---|---|
| `.recoverable` | Format version is not 0: has, or may have, samples. It can still fail to parse. |
| `.finalized` | Version 0: `finalizeStorage()` ran. Nothing to recover; safe to delete. Also a file-backed `start` killed while creating its file, before or after the magic was written: no samples. (The format also uses version 0 for a file mid-mutation, but the engine never mutates a file in place.) |

**`recover(_:)`** is read-only: it never writes, tombstones or deletes. It is synchronous and maps the
file, so call it off the main thread.

| `SessionRecoveryResult` | Meaning | Action |
|---|---|---|
| `.recovered(ProfilingResult, isComplete:)` | Samples parsed, oldest first. May be empty. `isComplete` is `false` if the walk stopped at a torn, zeroed, garbage or out-of-time-order record and dropped the rest. | Hand them off, then `delete`. |
| `.finalized` | Cleanly finalized. | `delete`. |
| `.unreadable(.notOurs)` | Magic mismatch. | `delete`. |
| `.unreadable(.corrupt)` | Ours, failed validation. | `delete`. |
| `.unreadable(.unsupportedVersion)` | Written by a newer build, under another page or pointer size, or a status this build does not know. | Keep it for a build that can read it, subject to your retention. |
| `.unreadable(.ioError(errno:))` | A syscall failed; often transient. `errno` is `nil` when none was set. | Leave it and retry next launch. |

A torn, zeroed, garbage or out-of-time-order record inside the committed data stops the walk at that record
(a timestamp lower than the record before it, or than the file's creation time, is what exposes the stale
bytes of an unflushed page after the ring has wrapped). Everything before
it is returned as `.recovered`, with `isComplete == false` to say the rest was dropped. A walk that read
every committed record, including an empty file, reports `true`. Don't read `false` as "the app crashed":
the writer seals each record before advancing the committed end, so the record a crash interrupts is past
that end and an ordinary crash reports `true`. `false` means damage such as power loss with the control
page written back ahead of the data, or corruption.

```swift
func recoverPreviousSessions(in directory: URL) {
    let engine = ProfilingEngine.shared
    guard let handles = try? engine.recoverableSessions(in: directory) else { return }  // retry later
    for handle in handles {                                     // oldest first
        switch engine.recover(handle) {                         // one handle at a time
        case .recovered(let result, _):
            if persist(result, forSession: handle.sessionId) {  // your code
                engine.delete(handle)
            }
        case .finalized:
            engine.delete(handle)
        case .unreadable(let failure):
            switch failure {
            case .notOurs, .corrupt:            engine.delete(handle)
            case .unsupportedVersion, .ioError: break           // keep, and let retention decide
            }
        }
    }
}
```

| `DeleteResult` | Meaning |
|---|---|
| `.deleted` | The file was removed. |
| `.alreadyGone` | It was already gone. |
| `.isActiveSession` | The handle names the live session's file, which is never deleted. |
| `.busy` | The gate stayed held, so the live session's file could not be ruled out. Nothing was done; retry. |
| `.failed(errno:)` | `unlink` failed. |

**Process one handle at a time.** A `.recovered` result holds the whole session in memory (on the order
of the file size: up to about 10 MB of frames plus the sample array). Recover, hand off, release, and
only then take the next.

**Retention is the host's job.** The module never deletes anything. At minimum you need:

- delete a handle once its samples are safely handed off, or it is `.finalized`, `.notOurs` or `.corrupt`;
- an age or count limit for what you keep on purpose (`.unsupportedVersion`, repeated `.ioError`);
- a sweep of the directory by file age for what the API hides (unknown and unreadable files), taking care
  not to remove the active session's file.

**Recovered data is raw and relative to a dead process.**

- Timestamps are the previous process's `CLOCK_MONOTONIC_RAW`. The Swift API exposes no wall-clock anchor
  for them: `lastModified` is the file's modification time, which is only approximately the time of the last
  sample. The file's descriptor does record `created_wall_ns` and `created_uptime_ns`, but they are not
  surfaced. If you need to place recovered samples on a wall clock, record your own anchor for each session
  when you start it.
- Addresses carry the previous process's ASLR slide. The v1 file stores no image table, so symbolicating
  recovered samples needs the previous process's image list, which you must have saved yourself.

## 8. Threading

`ProfilingEngine` is a final class marked `@unchecked Sendable`. Every method may be called from any
thread.

| Call | Blocking | Notes |
|---|---|---|
| `start` | Spins up to 10 ms on the gate. File-backed: blocking filesystem I/O. | Off the main thread when file-backed. |
| `stop`, `pause`, `resume` | None. A relaxed or CAS atomic. | Any thread, any rate. |
| `state`, `isActive`, `isCapturing`, `statistics` | None. | `isActive` also joins and cleans up the worker thread once it has exited. |
| `waitUntilInactive` | Sleeps in 1 ms steps until inactive or the timeout. | Off the main thread. |
| `retrieveSamples` | Spins up to 10 ms; allocates in proportion to the result. | Not for hot paths. |
| `flush`, `finalizeStorage` | Spins up to 10 ms; return `.busy` on contention. | |
| `recoverableSessions`, `recover`, `delete` | Filesystem I/O (`recover` maps the file). | Off the main thread. `recoverableSessions` and `delete` spin up to 250 ms on the gate, then report `.busy` rather than guess. |

The internal gate is a plain atomic flag, never a kernel-owned lock, so a contended call sleeps and gives
up after its timeout instead of waiting out a suspension of the main thread (which lasts forever if a
failed resume leaves it suspended); that is why contended calls return `.busy`. The reasoning is in
[ARCHITECTURE.md section 8](ARCHITECTURE.md#8-concurrency-model).

**The sampler only ever samples the main thread.** If the module was loaded from a background thread
(such as `dlopen`), the first `start` must come from the main thread, or it returns
`.samplerStartFailed(.noMainThread)`;
that first call would then also do file I/O on the main thread if it is file-backed. An app that links the
package normally loads it on the main thread and does not hit this
([ARCHITECTURE.md section 4.3](ARCHITECTURE.md#43-emb_sampler--orchestration)).

Do not call the engine from a signal handler or crash handler: none of it is async-signal-safe.

## 9. FAULTED

If the sampler hits a condition it cannot recover from, it enters a terminal `FAULTED` state for the rest
of the process. What causes it, and why the worker is leaked on purpose, is in
[ARCHITECTURE.md section 7](ARCHITECTURE.md#7-lifecycle-and-state-machine).

What you see:

| API | After a fault |
|---|---|
| `state` | `.faulted(reason:)`: the reason, plus the Mach error (`kern_return_t`) when a thread suspend or resume failed |
| `start` | `.faulted(reason:)` |
| `retrieveSamples` | `.faulted(reason:)` for **every** range, including samples captured before the fault |
| `isActive`, `isCapturing` | `false` |
| `waitUntilInactive` | `true` at once (not active) |
| `flush` | `.flushed`, if the file-backed store is still mapped |
| `stop`, `pause`, `resume` | no-ops; `pause`/`resume` return `false` |
| `finalizeStorage` | `.faulted`: the file is left recoverable |

What to do:

1. Log the fault's reason once and stop calling the engine; do not retry `start`. The process cannot recover it.
2. **Leave a faulted file-backed session's file.** `retrieveSamples` refuses to read it, so
   `finalizeStorage()` does nothing after a fault rather than discard samples nobody has seen. Recovery
   at the next launch returns what the worker wrote before the fault.
3. Keep the host SDK running; a profiler fault is not a reason to stop anything else.

## 10. watchOS

The module compiles on watchOS and the C sampler is excluded (`TARGET_OS_WATCH`), because the Mach thread
APIs it relies on are unavailable. Every call is a harmless no-op:

| API | watchOS |
|---|---|
| `start` | `.notSupported` |
| `retrieveSamples` | `.notStarted` |
| `recover` | `.unreadable(.ioError(errno: ENOTSUP))` (unreachable: no handle can exist) |
| `recoverableSessions(in:)` | `[]` |
| `delete(_:)` | `.failed(errno: ENOTSUP)` (unreachable: no handle can exist) |
| `flush`, `finalizeStorage` | `.notFileBacked` |
| `pause()` / `resume()` | `false` |
| `state` | `.idle` |
| `isActive`, `isCapturing` | `false` |
| `waitUntilInactive` | `true` |
| `stop` | nothing |

You do not need `#if os(watchOS)` around calls, but there is nothing to profile there.

## 11. Pitfalls

What to do, in one line each, with the section that explains it. The known issues behind the last few are
tracked in [DECISIONS.md section 8](DECISIONS.md#8-open-issues-and-follow-ups).

1. **`stop()` is not "stopped".** Wait with `waitUntilInactive(timeout:)` before restarting, finalizing or
   assuming the buffer is quiet; `isCapturing == false` is not enough, and `start` right after `stop` can return
   `.previousSessionStopping` or `.started` depending on timing (section 4).
2. **Retrieve before any `start`.** A `start` that finds the sampler inactive discards the previous
   samples as it sets up, so even one that then fails (`.storageSetupFailed`, `.samplerStartFailed`) has
   already taken them (section 4).
3. **Finalize last, and only after retrieving.** `finalizeStorage()` discards the on-disk samples, and does
   nothing while the worker is alive, after a fault, or when the gate is contended; check that it returned
   `.finalized`. Finalize before
   starting the next file-backed session, or the old file is listed as recoverable; forgetting it only
   costs a duplicate to `delete` (sections 7.3 and 9).
4. **Pass a fresh `sessionId` every time and keep it.** Reusing one truncates the earlier file
   (section 7.1).
5. **Keep disk work off the main thread:** a file-backed `start`, `recoverableSessions`, `recover` and
   `delete` (sections 7.1 and 7.4).
6. **Use one clock.** Only `CLOCK_MONOTONIC_RAW` matches sample timestamps; converting from `Date` is
   approximate (section 6).
7. **Count pause/resume yourself,** apart from the engine's state, and treat a `false` return as "nothing
   happened" (section 5).
8. **Treat recovery as lossy.** Timestamps and ASLR slides belong to a dead process; check
    `isComplete` for a cut-short session; some files are hidden from the API, so keep your own
    directory sweep; a `.busy` from `recoverableSessions` means try again, not "nothing there". Process one
    session at a time and release it (section 7.4).
9. **Other main-thread suspenders.** The sampler suspends the main thread on every tick. Another sampler
    doing the same (for example a hang sampler) doubles the suspensions; Mach suspend counts nest, so it is
    safe, but not free.
