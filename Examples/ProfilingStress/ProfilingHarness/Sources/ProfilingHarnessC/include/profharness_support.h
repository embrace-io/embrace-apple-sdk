//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

/// C helpers for the Swift harness: clocks, atomics, the main thread's suspend count, the watchdog's ping
/// channel, the abort guard, marker accounting and the lockStorm and cpuContention workloads. Not part of
/// the app-facing ABI (`profharness.h`).
///
/// The watchdog thread uses the clock, atomic, suspend-count, ping-send and heartbeat helpers in its loop.
/// None of them allocates or takes a userland lock (each is an atomic or a system call), so the watchdog
/// keeps running when the main thread is suspended holding the malloc lock or a run-loop lock, which is
/// the deadlock (F2) it exists to catch.

#ifndef profharness_support_h
#define profharness_support_h

#include <TargetConditionals.h>

#if !TARGET_OS_WATCH

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// MARK: - Clock

/// `clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)`: the clock profiling sample timestamps use.
uint64_t profharness_now_ns(void);

/// Sleeps the calling thread for `nanoseconds` (nanosleep). Allocation-free.
void profharness_sleep_ns(uint64_t nanoseconds);

// MARK: - Atomics

/// A 64-bit atomic cell. Opaque, because Swift cannot import a C `_Atomic` field.
typedef struct profharness_atomic profharness_atomic_t;

profharness_atomic_t *profharness_atomic_create(uint64_t initial);
void profharness_atomic_destroy(profharness_atomic_t *cell);
uint64_t profharness_atomic_load(const profharness_atomic_t *cell);
void profharness_atomic_store(profharness_atomic_t *cell, uint64_t value);
/// Stores `value` and returns the previous value.
uint64_t profharness_atomic_exchange(profharness_atomic_t *cell, uint64_t value);
/// Adds `delta` and returns the new value.
uint64_t profharness_atomic_add(profharness_atomic_t *cell, uint64_t delta);
/// Raises the cell to `value` if `value` is larger.
void profharness_atomic_store_max(profharness_atomic_t *cell, uint64_t value);
/// Stores `desired` if the cell holds `expected`; returns whether it did.
bool profharness_atomic_compare_exchange(profharness_atomic_t *cell, uint64_t expected, uint64_t desired);

// MARK: - Main thread

/// Records the main thread's Mach port. Call it on the main thread (the watchdog does at start; an image
/// loaded on the main thread also records it as it loads). Returns whether the port is known.
bool profharness_capture_main_thread(void);

/// The main thread's Mach suspend count (`thread_info`, `THREAD_BASIC_INFO`), or -1 when it cannot be
/// read (the port was never captured). Callable from any thread; allocation-free.
int32_t profharness_main_thread_suspend_count(void);

// MARK: - Ping channel

/// How the watchdog asks the main thread to answer without taking a lock the main thread might hold.
///
/// `CFRunLoopSourceSignal` and `CFRunLoopWakeUp` take the source's and the run loop's locks, so a main
/// thread suspended inside CFRunLoop would block the watchdog too. Instead the watchdog writes one byte to
/// a non-blocking pipe (`write(2)`: a system call, no userland lock, no allocation; a full pipe already
/// holds a ping). A dispatch read source on the main queue, which the main run loop drains in its common
/// modes, wakes on it, and its handler, on the main thread, swaps the pending ping's timestamp out of an
/// atomic and records the reply's latency in atomics. Whatever the kernel and libdispatch do to deliver
/// the event happens on their threads, never the watchdog's. (A Mach message with a zero send timeout
/// would do the same, but `mach_msg` is unavailable on tvOS.)
typedef struct profharness_ping profharness_ping_t;

/// Log2 buckets of milliseconds for reply latencies: [0] < 1 ms, [k] 2^(k-1)-2^k ms, the last everything
/// above.
#define PROFHARNESS_LATENCY_BUCKETS 16

typedef struct {
    uint64_t sent;
    uint64_t answered;
    /// Writes that failed (other than a full pipe); each one is withdrawn, not left pending.
    uint64_t send_failures;
    uint64_t max_latency_ns;
    uint64_t histogram[PROFHARNESS_LATENCY_BUCKETS];
} profharness_ping_stats_t;

/// Creates the pipe and its read source on the main queue. NULL if either cannot be made.
profharness_ping_t *profharness_ping_create(void);

/// The send time of the ping not yet answered, or 0 when every ping was answered. Any thread.
uint64_t profharness_ping_pending(const profharness_ping_t *ping);

/// Records `now_ns` as the pending ping and writes the ping byte without waiting (a full pipe already
/// holds a ping, which is fine). Returns 0, or the `errno` of a failed write. Allocation-free and
/// lock-free.
int32_t profharness_ping_send(profharness_ping_t *ping, uint64_t now_ns);

void profharness_ping_stats(const profharness_ping_t *ping, profharness_ping_stats_t *out);

/// Cancels the source; the channel is freed once no answer can run. Any thread. Read the stats first.
void profharness_ping_destroy(profharness_ping_t *ping);

/// The `PROFHARNESS_LATENCY_BUCKETS` bucket of a latency.
int32_t profharness_latency_bucket(uint64_t nanoseconds);

// MARK: - Abort guard

/// A thread that makes sure a deadlocked run dies, with every thread's stack in the crash report, even
/// when the watchdog itself is stuck.
///
/// It wakes every 50 ms and aborts in two cases:
/// - the watchdog asked it to (`profharness_abort_guard_trigger`, on a detected deadlock, before it
///   writes the report, because writing allocates and can block on a lock the suspended main thread
///   holds), once the delay has passed;
/// - it is watching (`profharness_abort_guard_watch(true)`, for the length of a run) and the watchdog's
///   heartbeat (`profharness_abort_guard_beat`, once per loop) has not moved for
///   `PROFHARNESS_GUARD_STALE_NS`: the watchdog is blocked, so nothing else would notice a deadlock.
///
/// Before it aborts it writes the line `profharness_abort_guard_configure` gave it to standard output,
/// standard error and the marker file, with `write(2)` from static buffers: no allocation, no stdio lock.
#define PROFHARNESS_GUARD_TICK_NS 50000000ull
/// How long the heartbeat may stand still while watching.
#define PROFHARNESS_GUARD_STALE_NS 3000000000ull
/// A gap this long between the guard's own wake-ups means the whole process was suspended (the app was
/// in the background), not the watchdog: the heartbeat's clock starts again.
#define PROFHARNESS_GUARD_PROCESS_GAP_NS 1000000000ull

typedef enum {
    PROFHARNESS_GUARD_WAIT = 0,
    /// The watchdog's trigger delay passed.
    PROFHARNESS_GUARD_ABORT_TRIGGERED = 1,
    /// The heartbeat stood still for the stale time while watching.
    PROFHARNESS_GUARD_ABORT_HEARTBEAT = 2,
} profharness_guard_action_t;

/// What the guard remembers between wake-ups. Zero-initialize it.
typedef struct {
    uint64_t last_tick_ns;
    uint64_t last_heartbeat;
    uint64_t last_change_ns;
    bool was_watching;
} profharness_guard_state_t;

/// The guard's decision at one wake-up, apart from its thread and clock so tests can drive it.
/// `abort_at_ns` is the trigger's deadline (0: not triggered); once triggered, the heartbeat no longer
/// matters.
profharness_guard_action_t profharness_guard_decide(profharness_guard_state_t *state, uint64_t now_ns, uint64_t heartbeat,
                                                    bool watching, uint64_t abort_at_ns, uint64_t stale_ns);

/// Creates, once per process, the guard thread. Call it while the process is healthy (the watchdog does
/// at start): creating a thread allocates. Returns whether the guard is running.
bool profharness_abort_guard_arm(void);

/// Copies what the guard writes before it aborts: the marker file's path (NULL or empty: no file) and
/// the line for each reason (each at most 1023 bytes; longer is cut). Call before watching.
void profharness_abort_guard_configure(const char *marker_path, const char *heartbeat_line, const char *trigger_line);

/// Starts or stops watching the heartbeat. The watchdog watches from its start to its stop.
void profharness_abort_guard_watch(bool watching);

/// The watchdog's heartbeat. Allocation-free.
void profharness_abort_guard_beat(void);

/// Tells the guard to abort `delay_ms` from now, whatever else happens. Allocation-free. Does nothing if
/// the guard was never armed.
void profharness_abort_guard_trigger(uint32_t delay_ms);

// MARK: - Markers

/// Time spent inside the marker functions since the process started, on any thread.
typedef struct {
    uint64_t spin_ns;
    uint64_t spin_calls;
    uint64_t leaf_ns;
    uint64_t leaf_calls;
} profharness_marker_totals_t;

void profharness_marker_totals(profharness_marker_totals_t *out);

/// The address range `[*start, *end)` of the section that holds the marker functions, in the loaded
/// image. Returns false when it cannot be found.
bool profharness_marker_range(uintptr_t *start, uintptr_t *end);

// MARK: - Workloads

/// One round of the C half of lockStorm: malloc and free of varied sizes, `os_log`, `dlopen` with
/// `RTLD_NOLOAD`, a `pthread_mutex` and a `dispatch_sync` to a serial queue. `iteration` varies the sizes.
void profharness_lock_storm_step(uint64_t iteration);

/// Threads that burn CPU at `QOS_CLASS_USER_INTERACTIVE` until stopped (cpuContention).
typedef struct profharness_burners profharness_burners_t;

/// Starts `count` burner threads; NULL if none could be started.
profharness_burners_t *profharness_burners_start(uint32_t count);
/// The number of threads actually started.
uint32_t profharness_burners_count(const profharness_burners_t *burners);
/// Stops and joins the threads, then frees `burners`.
void profharness_burners_stop(profharness_burners_t *burners);

// MARK: - The engine's worker scheduling

// The engine's TEST-ONLY switch for how its worker thread is scheduled (USER_INTERACTIVE unless a test asks
// otherwise), defined in EmbraceProfilingSampler's emb_sampler.c. Its prototypes are in emb_profiling_internal.h,
// which isn't a public header, so the harness declares them here, as the engine's tests do in
// emb_sampler_testing.h; the values match.
#define PROFHARNESS_WORKER_POLICY_NONE (-1)  // No request (the engine's default); nothing applied yet.
#define PROFHARNESS_WORKER_POLICY_INITIATED 0
#define PROFHARNESS_WORKER_POLICY_INTERACTIVE 1
#define PROFHARNESS_WORKER_POLICY_REALTIME 2

/// How the worker of the engine's next start is scheduled; NONE clears the request, so the default runs. False for
/// a value that is not a policy.
bool emb_sampler_set_worker_policy_for_testing(int32_t policy);

/// The current or most recent session's worker scheduling: what it asked for (NONE for no request), what it
/// applied (NONE until then), thread_policy_set's kern_return_t for a realtime request, and whether a worker that
/// applied realtime was still scheduled as realtime as it exited (1; 0 once demoted; -1 when not known). Any
/// pointer may be NULL.
void emb_sampler_get_worker_policy_for_testing(int32_t *requested, int32_t *applied, int32_t *realtime_kr,
                                               int32_t *realtime_at_exit);

/// The realtime period, computation and constraint (ns) the most recent session's worker asked for; zeros
/// unless it asked for realtime. Any pointer may be NULL.
void emb_sampler_get_worker_realtime_parameters_for_testing(uint64_t *period_ns, uint64_t *computation_ns,
                                                            uint64_t *constraint_ns);

#ifdef __cplusplus
}
#endif

#endif /* !TARGET_OS_WATCH */

#endif /* profharness_support_h */
