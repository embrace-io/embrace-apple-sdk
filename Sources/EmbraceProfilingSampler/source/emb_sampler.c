//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#include "emb_sampler.h"

#if !TARGET_OS_WATCH

#include <mach/mach_time.h>
#include <mach/thread_act.h>
#include <os/log.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdlib.h>

#include "emb_profiling_internal.h"
#include "emb_ring_buffer.h"
#include "emb_stack_walker.h"

static os_log_t g_profiling_log;

static inline os_log_t emb_profiling_log(void) {
    return g_profiling_log;
}

static const uint64_t NS_PER_MS = 1000000ULL;
static const int CAS_SUCCESS = 0;
static const int EMB_SAMPLER_STARTING_OR_STOPPING_MASK = EMB_SAMPLER_STARTING | EMB_SAMPLER_STOPPING;

static emb_ring_buffer_t *g_buffer;        // Note: owned by the caller, not us.
static pthread_t g_worker;                 // Stored before the worker first runs (it is created
                                           // suspended, or gated in sanitizer builds); read only by the
                                           // reaper. See emb_sampler_start.
static _Atomic int g_state = EMB_SAMPLER_STOPPED;
static _Atomic bool g_paused = false;      // When true (and state is RUNNING), worker skips
                                           // sample capture but continues its wake cadence.
                                           // Reset to config.start_paused on each start.
static emb_sampler_config_t g_config;      // Config used to start the sampler.
static uintptr_t *g_stack_frames;          // Pre-allocated frame buffer.
static uint64_t g_interval_ticks;          // Target ticks between samples.
static uint64_t g_min_interval_ticks;      // Floor: smallest gap when recovering from drift.
static uint64_t g_max_interval_ticks;      // Ceiling: safeguard against huge sleeps.
static thread_t g_main_thread;             // Mach port, resolved once at start.
static const char *g_fault_reason;         // Human-readable fault reason (static string, never freed).
static _Atomic int g_fault_kr = KERN_SUCCESS; // kern_return_t of the failed thread_suspend/thread_resume
                                           // that faulted the sampler; KERN_SUCCESS for any other fault.
                                           // A lock-free atomic, so it may be stored inside the suspend
                                           // window. Published by sampler_fault's release store.

static thread_t g_main_mach_thread_cached = MACH_PORT_NULL;
static pthread_t g_main_pthread_cached = NULL;

// EMB_SAMPLER_GATED_CREATE: ThreadSanitizer and AddressSanitizer builds create the worker with plain
// pthread_create behind a start gate instead of suspended. Neither runtime intercepts
// pthread_create_suspended_np, so it never registers the worker: TSan then crashes on the worker's
// first instrumented access, and ASan aborts when the reaper joins a thread it does not know.
// Production builds are unaffected. See emb_sampler_start and DECISIONS.md SA-12.
#if defined(__has_feature)
#if __has_feature(thread_sanitizer) || __has_feature(address_sanitizer)
#define EMB_SAMPLER_GATED_CREATE 1
#endif
#endif

#ifdef EMB_SAMPLER_GATED_CREATE
// Held by emb_sampler_start from before pthread_create until g_worker is stored. The worker takes it
// once, as its first act, so it cannot run before the store.
static pthread_mutex_t g_worker_start_gate = PTHREAD_MUTEX_INITIALIZER;
#endif

// TEST-ONLY race hooks, installed by the *_hook_for_testing functions below. NULL unless a test sets
// one, so production pays one atomic load per start and per worker. Neither runs while the main thread
// is suspended.
typedef void (*emb_sampler_test_hook_fn)(void);
static _Atomic(emb_sampler_test_hook_fn) g_test_hook_start_entry = NULL;      // top of emb_sampler_start
static _Atomic(emb_sampler_test_hook_fn) g_test_hook_worker_starting = NULL;  // worker, before STARTING -> RUNNING

static inline void run_test_hook(_Atomic(emb_sampler_test_hook_fn) *hook) {
    emb_sampler_test_hook_fn fn = atomic_load_explicit(hook, memory_order_acquire);
    if (fn != NULL) { fn(); }
}

/// Attempt to cache main thread info if the current thread is the main thread.
/// Returns true if main thread info is available (either just resolved or previously cached).
///
/// Thread-safety: safe to call from the constructor (single-threaded) and from
/// emb_sampler_start (CAS-gated STARTING state, so at most one caller).
static bool resolve_main_thread_if_current(void) {
    if (g_main_mach_thread_cached != MACH_PORT_NULL) {
        return true;
    }
    if (!pthread_main_np()) {
        return false;
    }
    g_main_pthread_cached = pthread_self();
    g_main_mach_thread_cached = pthread_mach_thread_np(g_main_pthread_cached);
    return g_main_mach_thread_cached != MACH_PORT_NULL;
}

__attribute__((constructor))
static void emb_sampler_init(void) {
    g_profiling_log = os_log_create("com.embrace.profiling", "sampler");
    // Best-effort: cache main thread info if the constructor runs on main (the
    // common case for statically linked SPM targets). If it runs on a non-main
    // thread (e.g. dlopen from a background thread), we defer resolution to the
    // first emb_sampler_start() call made from the main thread.
    resolve_main_thread_if_current();
}

static inline emb_sampler_state_t sampler_get_state(void) {
    return (emb_sampler_state_t)atomic_load_explicit(&g_state, memory_order_acquire);
}

/// Returns CAS_SUCCESS (0) on success, or the actual state on failure.
/// Enum values are all non-zero (power-of-2), so 0 is unambiguous.
///
/// MEMORY ORDERING: a successful CAS is acq_rel. Each transition hands the
/// non-atomic globals (g_worker, g_stack_frames, g_buffer, g_config, ...) from
/// one owner to the next, so the winner must both publish its own writes
/// (release) and see the previous owner's (acquire). With release alone, the
/// start that wins STOPPED -> STARTING was not ordered after the reaper's
/// REAPING -> STOPPED, so its g_stack_frames / g_buffer writes could race the
/// reaper's free and NULL stores, and the reaper's ZOMBIE -> REAPING did not
/// see the worker's and starter's writes before it joined g_worker. A failed
/// CAS is acquire, so the returned state can be acted on.
static inline int sampler_cas_state(emb_sampler_state_t expected, emb_sampler_state_t desired) {
    int e = expected;
    if (atomic_compare_exchange_strong_explicit(&g_state, &e, desired,
                                                memory_order_acq_rel,
                                                memory_order_acquire)) {
        return CAS_SUCCESS;
    }
    return e;
}

/// Tries to CAS from each state in valid_from_mask to desired.
/// Invariant: valid_from_mask has at least one set bit.
/// Returns CAS_SUCCESS (0) on first successful CAS.
/// Returns actual state if no CAS succeeds (i.e. actual state is not in the mask).
static inline int sampler_cas_multi(int valid_from_mask, emb_sampler_state_t desired) {
    int actual = CAS_SUCCESS;
    int remaining = valid_from_mask;
    while (remaining) {
        int bit = remaining & (-remaining);  // isolate lowest set bit
        actual = sampler_cas_state((emb_sampler_state_t)bit, desired);
        if (actual == CAS_SUCCESS) {
            break;
        }
        remaining &= ~bit;
    }
    return actual;
}


/// Unconditional store to FAULTED. Terminal emergency, no precondition needed.
/// The reason must be a non-NULL string literal (or static-lifetime buffer).
/// Do not pass NULL; a fallback string will be used but this indicates a bug
/// in the caller.
///
/// INTENTIONAL LEAK PHILOSOPHY:
/// When we fault, the worker thread and g_stack_frames are abandoned. We do
/// not join the thread or free the buffer because:
///   1. The fault conditions (dead Mach port, state violation) mean the runtime
///      is broken; attempting cleanup risks further undefined behavior.
///   2. The worker thread may be stuck (e.g. target thread left suspended with
///      a dead port), so pthread_join could block indefinitely.
///   3. Leaking a few KB is preferable to risking deadlock or use-after-free.
///
/// MEMORY ORDERING CONTRACT:
/// The non-atomic write to g_fault_reason happens-before the release-store to
/// g_state. Readers who observe FAULTED via acquire-load (sampler_get_state)
/// are guaranteed to see the correct reason string.
static inline void sampler_fault(const char *reason) {
    g_fault_reason = reason ? reason : "no reason given";
    atomic_store_explicit(&g_state, EMB_SAMPLER_FAULTED, memory_order_release);
}

/// sampler_fault for a failed Mach call: records its kern_return_t first, so a reader that sees
/// FAULTED (acquire) also sees the code. Async-signal-safe (one relaxed atomic store, then
/// sampler_fault's stores), so it may run with the main thread still suspended.
static inline void sampler_fault_kr(const char *reason, kern_return_t kr) {
    atomic_store_explicit(&g_fault_kr, (int)kr, memory_order_relaxed);
    sampler_fault(reason);
}


/// Validated state transition. Tries CAS from each state in valid_from_mask to desired.
/// Invariant: valid_from_mask has at least one set bit.
/// Returns true on first successful CAS.
/// If no CAS succeeds, (i.e. actual state is not in the mask), logs error, faults, and returns false.
static inline bool sampler_checked_transition(int valid_from_mask, emb_sampler_state_t desired) {
    int actual = sampler_cas_multi(valid_from_mask, desired);
    if (actual == CAS_SUCCESS) {
        return true;
    }
    os_log_error(emb_profiling_log(),
                 "State violation: expected mask 0x%x, actual 0x%x", valid_from_mask, actual);
    if (actual != EMB_SAMPLER_FAULTED) {
        sampler_fault("state machine violation");
    }
    return false;
}

static inline uint64_t clamp_u64(uint64_t val, uint64_t min, uint64_t max) {
    if (val < min) return min;
    if (val > max) return max;
    return val;
}

/// Field-by-field equality check for emb_sampler_config_t.
///
/// memcmp is unsafe here because the struct contains trailing or interior
/// padding (e.g. 7 bytes after the bool start_paused on 64-bit) that the
/// caller may not have zero-initialized.
///
/// **Maintenance contract**: when adding a field to emb_sampler_config_t,
/// add it to this function. The _Static_assert below catches the case where
/// the struct's size changes without a corresponding update here.
static inline bool sampler_configs_equal(const emb_sampler_config_t *a,
                                         const emb_sampler_config_t *b) {
    return a->sampling_interval_ms == b->sampling_interval_ms
        && a->min_sampling_interval_ms == b->min_sampling_interval_ms
        && a->max_frames == b->max_frames
        && a->min_frames == b->min_frames
        && a->fallback_walker == b->fallback_walker
        && a->start_paused == b->start_paused;
}

// 4 + 4 + 4 + 4 + 8 (fn ptr) + 1 (bool) + 7 trailing padding = 32 on 64-bit.
// All target platforms (iOS/tvOS/macOS/watchOS) are 64-bit on supported
// hardware. If a maintainer adds a field and the size changes, this assert
// triggers a build break that must be addressed by updating
// sampler_configs_equal above.
_Static_assert(sizeof(emb_sampler_config_t) == 32,
    "emb_sampler_config_t size changed; update sampler_configs_equal.");

/// The capture step, run while the worker holds the main thread suspended: the timestamp, the
/// frame-pointer walk into g_stack_frames and, below min_frames, the fallback walker. Returns the
/// number of frames to write (0 drops the sample). Async-signal-safe, like the whole suspended window.
///
/// A function of its own so it can be left uninstrumented by TSan and ASan, like emb_stack_walk (see
/// EMB_SUSPENDED_THREAD_NO_SANITIZE). The fallback walker is the caller's code and keeps whatever
/// instrumentation it was built with.
EMB_SUSPENDED_THREAD_NO_SANITIZE
static size_t sampler_capture_suspended(emb_fallback_stack_walker_fn fallback_walker, void *stack_bottom,
                                        void *stack_top, uint64_t *timestamp_ns, bool *stack_truncated)
{
    *timestamp_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);

    size_t frame_count = 0;
    bool truncated = false;
    // The return value is ignored on purpose. It is false only for bad arguments or a
    // thread_get_state failure, which happens on process teardown or a broken runtime.
    // Neither is worth faulting the sampler over, and nothing can be logged inside this
    // section. frame_count reflects whatever was captured (0 on failure, and a
    // zero-frame sample is not written); the fallback below gets a chance at it.
    emb_stack_walk(g_main_thread, stack_bottom, stack_top, g_stack_frames, g_config.max_frames, &frame_count,
                   &truncated);

    if (frame_count < g_config.min_frames && fallback_walker != NULL) {
        bool fb_truncated = false;
        int result = fallback_walker(g_main_thread, g_stack_frames, (int)g_config.max_frames, &fb_truncated);
        // A result <= 0 drops the sample: it replaces the primary walk's frames, even a few it
        // had captured, with none, and a zero-frame sample is not written.
        if (result < 0) {
            frame_count = 0;
        } else {
            frame_count = (size_t)result;
            // Defense-in-depth: a misbehaving fallback could over-report; clamp to the buffer
            // capacity we handed it so the subsequent write never reads past g_stack_frames.
            if (frame_count > g_config.max_frames) {
                frame_count = g_config.max_frames;
            }
            truncated = fb_truncated;
        }
    }

    *stack_truncated = truncated;
    return frame_count;
}

static void *sampler_thread_func(void *arg) {
    (void)arg;

#ifdef EMB_SAMPLER_GATED_CREATE
    // Wait until emb_sampler_start has stored g_worker: the sanitizer builds' stand-in for being
    // created suspended.
    pthread_mutex_lock(&g_worker_start_gate);
    pthread_mutex_unlock(&g_worker_start_gate);
#endif

    run_test_hook(&g_test_hook_worker_starting);

    // Verify we're in the expected state and transition to RUNNING.
    // If stop() was called during startup, state is STOPPING, so skip
    // straight to ZOMBIE. Any other state is a bug, so we fault.
    if (sampler_cas_state(EMB_SAMPLER_STARTING, EMB_SAMPLER_RUNNING) != CAS_SUCCESS) {
        sampler_checked_transition(EMB_SAMPLER_STOPPING, EMB_SAMPLER_ZOMBIE);
        return NULL;
    }

    // USER_INITIATED: one tier below the main thread's USER_INTERACTIVE.
    // The sampler holds the main thread suspended during the stack walk
    // (~microseconds), so it must complete promptly to minimize stall.
    // USER_INITIATED prevents priority inversion from utility/background
    // work without competing with the main thread itself. The QoS is
    // irrelevant while the worker sleeps between samples.
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);

    const emb_fallback_stack_walker_fn fallback_walker = g_config.fallback_walker;

    uint64_t next_deadline = mach_absolute_time();

    while (sampler_get_state() == EMB_SAMPLER_RUNNING) {
        // Pause check: if paused, skip the suspend+walk+write block but
        // continue the wake cadence. The worker stays in RUNNING state; the
        // pause flag is orthogonal to the state machine. This bounds
        // suspension frequency to the configured rate even under rapid
        // pause/resume cycles. Relaxed load is sufficient: there's no data
        // dependency between this flag and the sample buffer.
        if (!atomic_load_explicit(&g_paused, memory_order_relaxed)) {
            // Re-read stack bounds each cycle. pthread_get_stackaddr_np/stacksize_np
            // are safe to call from any thread and read directly from the pthread
            // struct. Done before thread_suspend so we're outside the async-safe section.
            size_t stack_size = pthread_get_stacksize_np(g_main_pthread_cached);
            void *stack_top = pthread_get_stackaddr_np(g_main_pthread_cached);
            void *stack_bottom = (uint8_t *)stack_top - stack_size;

            // Capture the main thread's run state BEFORE suspending it
            // (PROFILING-THREAD-STATE.md §2):
            // thread_info is a mach_msg RPC, not async-signal-safe, so it must not run inside the
            // suspend window. Held in locals consumed by the post-resume write below.
            uint8_t thread_state = EMB_THREAD_RUN_STATE_UNKNOWN;
            uint8_t record_flags = 0;
            // Outputs of the capture step, initialised here rather than inside the suspend window: in a TSan
            // test build (-O0) these stores are instrumented, and TSan's runtime must not run while main is
            // suspended (DECISIONS.md SA-16).
            uint64_t timestamp_ns = 0;
            bool stack_truncated = false;
            {
                thread_basic_info_data_t info;
                mach_msg_type_number_t info_count = THREAD_BASIC_INFO_COUNT;
                if (thread_info(g_main_thread, THREAD_BASIC_INFO,
                                (thread_info_t)&info, &info_count) == KERN_SUCCESS) {
                    thread_state = (uint8_t)info.run_state;  // values mirror TH_STATE_*
                    // Remap Mach flags into our own packed layout (NOT a raw copy of info.flags).
                    if (info.flags & TH_FLAGS_IDLE)    { record_flags |= EMB_RECORD_FLAG_IDLE; }
                    if (info.flags & TH_FLAGS_SWAPPED) { record_flags |= EMB_RECORD_FLAG_SWAPPED; }
                    // Someone else already holds the thread suspended: a stop-the-world GC, another
                    // sampling profiler, a hang detector or a debugger. The sample then shows where the
                    // thread was frozen, not where it was spending time, and a consumer can say so.
                    // Read before our own suspend, so it can miss a suspension that starts in between.
                    if (info.suspend_count > 0) { record_flags |= EMB_RECORD_FLAG_EXTERNALLY_SUSPENDED; }
                }
            }

            const kern_return_t suspend_kr = thread_suspend(g_main_thread);
            if (suspend_kr != KERN_SUCCESS) {
                // Most likely the Mach port is dead/invalid (thread terminated or port recycled), but
                // nothing here checks which; emb_sampler_get_fault_kern_return() has the code.
                // We go directly to FAULTED, bypassing the normal STOPPING→ZOMBIE→
                // REAPING→STOPPED path. The worker thread returns without being joined,
                // and g_stack_frames is leaked. See sampler_fault() for rationale.
                // The thread is not suspended here, so logging is safe.
                os_log_error(emb_profiling_log(), "Worker thread exiting: thread_suspend failed (kr %d)", suspend_kr);
                sampler_fault_kr("thread_suspend failed", suspend_kr);
                return NULL;
            }

            // ====================================================================
            // BEGIN ASYNC-SAFE SECTION
            // - Do NOT call sampler_checked_transition
            // - Do NOT emit logs
            // - Do NOT allocate
            // - Do NOT lock

            size_t frame_count =
                sampler_capture_suspended(fallback_walker, stack_bottom, stack_top, &timestamp_ns, &stack_truncated);

            const kern_return_t resume_kr = thread_resume(g_main_thread);
            if (resume_kr != KERN_SUCCESS) {
                // Most likely the Mach port is dead/invalid (unchecked; the code is recorded). The
                // target thread is left suspended (if it still exists) because we have no valid port
                // to resume it, and retrying would fail identically. Same fault
                // path as thread_suspend: direct to FAULTED, worker thread and
                // g_stack_frames are leaked. See sampler_fault() for rationale.
                // No log: the target may still be suspended, holding the os_log lock.
                sampler_fault_kr("thread_resume failed", resume_kr);
                return NULL;
            }

            // END ASYNC-SAFE SECTION
            // ====================================================================

            // Write the captured stack trace to the ring buffer.
            // In normal operation this succeeds: the Swift layer's minimum buffer size
            // (ProfilingConfiguration's bufferCapacityBytes range) is far larger than a max-size record.
            // emb_sampler_start does not itself check max_frames against the buffer
            // capacity, so a C caller with an undersized buffer, or a buffer destroyed
            // externally, fails here and the sampler faults.
            if (frame_count > 0) {
                uint8_t flags = record_flags;
                if (stack_truncated) { flags |= EMB_RECORD_FLAG_TRUNCATED; }
                emb_ring_write_status_t ws =
                    emb_ring_buffer_write(g_buffer, timestamp_ns, g_stack_frames, frame_count,
                                          thread_state, flags);
                if (ws == EMB_RING_WRITE_CORRUPTION_DETECTED) {
                    sampler_fault("ring buffer corruption detected");
                    return NULL;
                } else if (ws != EMB_RING_WRITE_OK) {
                    sampler_fault("ring buffer write failed (buffer corrupt or misconfigured)");
                    return NULL;
                }
            }
        }

        if (sampler_get_state() != EMB_SAMPLER_RUNNING) {
            break;
        }

        next_deadline += g_interval_ticks;

        // Clamp the sleep to [min, max] interval from now. If the deadline
        // is too low (e.g. from a slow fallback walker), we'd end up doing
        // back-to-back samples, starving the main thread of runtime. If too
        // high, we could effectively lock up this worker thread.
        uint64_t now = mach_absolute_time();
        next_deadline = clamp_u64(next_deadline, now + g_min_interval_ticks, now + g_max_interval_ticks);

        mach_wait_until(next_deadline);
    }

    sampler_checked_transition(EMB_SAMPLER_STOPPING, EMB_SAMPLER_ZOMBIE);
    return NULL;
}

/// Clean up resources from a finished previous session.
///
/// CAS-gated: only one caller wins the ZOMBIE -> REAPING transition.
/// Losers (and callers in any other state) return immediately.
static void cleanup_previous_session(void) {
    if (sampler_cas_state(EMB_SAMPLER_ZOMBIE, EMB_SAMPLER_REAPING) != CAS_SUCCESS) {
        return;
    }

    pthread_join(g_worker, NULL);
    free(g_stack_frames);
    g_stack_frames = NULL;
    g_buffer = NULL;
    sampler_checked_transition(EMB_SAMPLER_REAPING, EMB_SAMPLER_STOPPED);
}

emb_sampler_config_status_t emb_sampler_config_validate(const emb_sampler_config_t *config) {
    if (config == NULL) {
        return EMB_SAMPLER_CONFIG_NULL;
    }
    if (config->sampling_interval_ms < EMB_SAMPLER_MIN_INTERVAL_MS) {
        return EMB_SAMPLER_CONFIG_INTERVAL_TOO_SHORT;
    }
    // Integer division, as ProfilingConfiguration does it: the floor must leave the drift recovery at
    // least half the target interval.
    if (config->min_sampling_interval_ms == 0 ||
        config->min_sampling_interval_ms >= config->sampling_interval_ms / 2) {
        return EMB_SAMPLER_CONFIG_MIN_INTERVAL_OUT_OF_RANGE;
    }
    if (config->max_frames == 0 || config->max_frames > EMB_MAX_STACK_FRAMES) {
        return EMB_SAMPLER_CONFIG_MAX_FRAMES_OUT_OF_RANGE;
    }
    if (config->min_frames > config->max_frames) {
        return EMB_SAMPLER_CONFIG_MIN_FRAMES_EXCEEDS_MAX;
    }
    return EMB_SAMPLER_CONFIG_OK;
}

emb_sampler_start_result_t emb_sampler_start(emb_ring_buffer_t *buffer, emb_sampler_config_t config, int *err_out) {
    int dummy_err = 0;
    if (err_out == NULL) { err_out = &dummy_err; }
    *err_out = 0;

    // Clamp before any comparison so the idempotency check on the RUNNING path
    // sees the same value that will be stored in g_config.
    if (config.max_frames > EMB_MAX_STACK_FRAMES) {
        os_log_debug(emb_profiling_log(),
                     "Clamping max_frames from %u to %d", config.max_frames, EMB_MAX_STACK_FRAMES);
        config.max_frames = EMB_MAX_STACK_FRAMES;
    }

    run_test_hook(&g_test_hook_start_entry);

    // Reap any finished previous session.
    cleanup_previous_session();

    // Gate: CAS STOPPED -> STARTING. Only one caller can win.
    int state = sampler_cas_state(EMB_SAMPLER_STOPPED, EMB_SAMPLER_STARTING);
    switch (state) {
        case CAS_SUCCESS:          // We won the CAS race to STARTING.
            // Initialize the pause flag immediately after winning the CAS to
            // STARTING. emb_sampler_pause/resume accept STARTING (so callers
            // can pause synchronously after start() returns without waiting
            // for the worker to reach RUNNING). To avoid having such a call
            // silently overwritten by start()'s initialization, this store
            // is placed as close to the CAS as possible. The residual race
            // (between the CAS publishing STARTING and this store) is
            // bounded by a few CPU instructions and is not observable in
            // practice — and even if it lost, the caller can re-invoke pause
            // once the worker reaches RUNNING.
            atomic_store_explicit(&g_paused, config.start_paused, memory_order_relaxed);
            break;
        case EMB_SAMPLER_RUNNING:  // Already running; check if config+buffer match.
            // Distinct from OK so a caller can tell "a session was already there" from "this call
            // started one". A caller that picked its buffer from an earlier state snapshot needs that:
            // only OK means a new worker is now writing to the buffer it passed.
            if (buffer == g_buffer && sampler_configs_equal(&config, &g_config)) {
                return EMB_SAMPLER_START_ALREADY_RUNNING;
            }
            return EMB_SAMPLER_START_CONFIG_MISMATCH;
        case EMB_SAMPLER_FAULTED:  // We're permanently broken.
            return EMB_SAMPLER_START_FAULTED;
        case EMB_SAMPLER_STARTING: // Someone else is starting.
            // Not BUSY: a session is coming up, not going away. g_buffer/g_config are not compared,
            // because the STARTING owner may still be writing them (they are plain, non-atomic stores).
            return EMB_SAMPLER_START_IN_PROGRESS;
        case EMB_SAMPLER_STOPPING: // We haven't finished stopping yet.
        case EMB_SAMPLER_ZOMBIE:   // We haven't finished stopping yet.
        case EMB_SAMPLER_REAPING:  // We haven't finished stopping yet.
            return EMB_SAMPLER_START_BUSY;
        default:
            // BUG: We forgot to handle a new state that was added.
            os_log_error(emb_profiling_log(), "emb_sampler_start failed: unhandled state %d", state);
            sampler_fault("unhandled state in emb_sampler_start");
            return EMB_SAMPLER_START_FAULTED;
    }

    // We own the STARTING state. Validate config. The failure logs below are errors, not debug: they
    // run outside any suspend window, and each names why a start the caller asked for did not happen.

    if (buffer == NULL) {
        os_log_error(emb_profiling_log(), "emb_sampler_start failed: null buffer");
        sampler_checked_transition(EMB_SAMPLER_STARTING_OR_STOPPING_MASK, EMB_SAMPLER_STOPPED);
        return EMB_SAMPLER_START_INVALID_ARGS;
    }
    const emb_sampler_config_status_t config_status = emb_sampler_config_validate(&config);
    if (config_status != EMB_SAMPLER_CONFIG_OK) {
        os_log_error(emb_profiling_log(), "emb_sampler_start failed: invalid config (status %d)", (int)config_status);
        sampler_checked_transition(EMB_SAMPLER_STARTING_OR_STOPPING_MASK, EMB_SAMPLER_STOPPED);
        return EMB_SAMPLER_START_INVALID_ARGS;
    }

    // Resolve main thread info. The constructor caches it when loaded on main;
    // if that missed (e.g. dlopen from a background thread), try again now.
    if (!resolve_main_thread_if_current()) {
        os_log_error(emb_profiling_log(),
                     "emb_sampler_start failed: main thread info unavailable"
                     " (call start() from the main thread at least once)");
        sampler_checked_transition(EMB_SAMPLER_STARTING_OR_STOPPING_MASK, EMB_SAMPLER_STOPPED);
        return EMB_SAMPLER_START_NO_MAIN_THREAD;
    }

    g_stack_frames = malloc((size_t)config.max_frames * sizeof(*g_stack_frames));
    if (g_stack_frames == NULL) {
        os_log_error(emb_profiling_log(), "emb_sampler_start failed: frame buffer allocation");
        sampler_checked_transition(EMB_SAMPLER_STARTING_OR_STOPPING_MASK, EMB_SAMPLER_STOPPED);
        return EMB_SAMPLER_START_NO_MEMORY;
    }

    // Compute intervals in mach absolute time ticks.
    //
    // mach_timebase_info is not expected to fail, but an uninitialized or zero numer would divide by
    // zero below. Fall back to 1:1 then. That is the real ratio on Intel and the x86_64 simulator; on
    // Apple silicon (125:3, ~41.7 ns per tick) it makes every interval about 41x longer than asked,
    // so the sampler suspends the main thread less often, never more. Logged as an error.
    mach_timebase_info_data_t timebase = { 0, 0 };
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.numer == 0 || timebase.denom == 0) {
        os_log_error(emb_profiling_log(), "mach_timebase_info failed or returned zero; assuming 1:1 ticks");
        timebase.numer = 1;
        timebase.denom = 1;
    }
    g_interval_ticks =
        ((uint64_t)config.sampling_interval_ms * NS_PER_MS * timebase.denom)
        / timebase.numer;
    g_min_interval_ticks =
        ((uint64_t)config.min_sampling_interval_ms * NS_PER_MS * timebase.denom)
        / timebase.numer;
    // Upper bound: 2x target interval. Purely a safeguard against a bad
    // deadline miscalculation producing a huge sleep.
    g_max_interval_ticks = 2 * g_interval_ticks;

    g_buffer = buffer;
    g_config = config;
    g_main_thread = g_main_mach_thread_cached;

    // Note: g_paused was initialized at the top of this function, immediately
    // after the CAS to STARTING. See the comment there for rationale.

    // Worker thread will handle the transition to RUNNING.
    //
    // The worker is created SUSPENDED and resumed only once its handle is in g_worker. pthread_create
    // may store the handle after the new thread has started running, and the worker can reach ZOMBIE
    // without us: a stop() moves STARTING -> STOPPING, the worker skips to ZOMBIE, and any thread's
    // is_active() then reaps, joining g_worker. With a plain pthread_create that join could read a
    // stale or zero handle, while the real worker was never joined and the late store then overwrote
    // g_worker under the next session. Created suspended, the worker cannot run, and so cannot reach
    // ZOMBIE, before the store below. The thread_resume system call orders the store before
    // everything the worker does, and the worker's CAS to ZOMBIE then carries it to the reaper's CAS
    // to REAPING (see sampler_cas_state for the ordering).
    //
    // Sanitizer builds (EMB_SAMPLER_GATED_CREATE, see its definition for why) create the worker running
    // instead, behind g_worker_start_gate: start holds the gate until g_worker is stored, and the
    // worker takes it before touching anything. Unlocking the gate stands in for thread_resume (it
    // orders the store before the worker's first act the same way) and cannot fail.
    pthread_t worker;
#ifdef EMB_SAMPLER_GATED_CREATE
    pthread_mutex_lock(&g_worker_start_gate);
    const int create_err = pthread_create(&worker, NULL, sampler_thread_func, NULL);
#else
    const int create_err = pthread_create_suspended_np(&worker, NULL, sampler_thread_func, NULL);
#endif
    if (create_err != 0) {
#ifdef EMB_SAMPLER_GATED_CREATE
        pthread_mutex_unlock(&g_worker_start_gate);  // No worker exists to wait on it.
#endif
        os_log_error(emb_profiling_log(), "emb_sampler_start failed: thread creation failure (%d)", create_err);
        free(g_stack_frames);
        g_stack_frames = NULL;
        sampler_checked_transition(EMB_SAMPLER_STARTING_OR_STOPPING_MASK, EMB_SAMPLER_STOPPED);
        *err_out = create_err;
        return EMB_SAMPLER_START_THREAD_CREATE_FAILED;
    }
    g_worker = worker;

#ifdef EMB_SAMPLER_GATED_CREATE
    // Nothing the worker reads is written after this point.
    pthread_mutex_unlock(&g_worker_start_gate);
#else
    const mach_port_t worker_port = pthread_mach_thread_np(worker);
    const kern_return_t resume_kr = worker_port == MACH_PORT_NULL ? KERN_INVALID_ARGUMENT : thread_resume(worker_port);
    if (resume_kr != KERN_SUCCESS) {
        // The worker exists but can never run, so it can never be joined or reach ZOMBIE. Same
        // philosophy as a runtime fault (see sampler_fault): leak the thread and the frame buffer and
        // go terminal, rather than leave a STARTING state no worker will ever move.
        os_log_error(emb_profiling_log(), "emb_sampler_start failed: could not resume the new worker");
        sampler_fault_kr("could not resume the new worker thread", resume_kr);
        return EMB_SAMPLER_START_THREAD_CREATE_FAILED;
    }
#endif

    return EMB_SAMPLER_START_OK;
}

void emb_sampler_stop(void) {
    // sampler_cas_multi tries RUNNING first, then STARTING. If the worker moves STARTING -> RUNNING
    // between those two attempts, both fail and a single pass loses the stop, leaving the session
    // RUNNING. That window is exactly where a caller stops a session it has just started (the Swift
    // engine does so when emb_sampler_start returns OK on a backing it kept), so retry while the state
    // that defeated the CAS is still stoppable. Every retry needs another thread to have changed the
    // state; the worker's STARTING -> RUNNING is one-way, so without a concurrent start this loops at
    // most twice. Any other state (already STOPPING, ZOMBIE, FAULTED, ...) ends the loop as before.
    const int stoppable = EMB_SAMPLER_RUNNING | EMB_SAMPLER_STARTING;
    int actual;
    do {
        actual = sampler_cas_multi(stoppable, EMB_SAMPLER_STOPPING);
    } while (actual != CAS_SUCCESS && (actual & stoppable) != 0);
}

bool emb_sampler_pause(void) {
    // Accept both RUNNING and STARTING. STARTING is necessary so a caller
    // doing start() then immediately pause() (synchronously, from the same
    // thread) sees their pause take effect even if the worker thread hasn't
    // yet won its STARTING→RUNNING CAS. The worker reads g_paused on its
    // first loop iteration after winning the CAS, so a flag set during
    // STARTING is observed.
    emb_sampler_state_t state = sampler_get_state();
    if (state != EMB_SAMPLER_RUNNING && state != EMB_SAMPLER_STARTING) {
        return false;
    }
    atomic_store_explicit(&g_paused, true, memory_order_relaxed);
    return true;
}

bool emb_sampler_resume(void) {
    // Symmetric with pause: accept STARTING so a caller can resume
    // immediately after a start with start_paused set without waiting for the
    // worker to reach RUNNING.
    emb_sampler_state_t state = sampler_get_state();
    if (state != EMB_SAMPLER_RUNNING && state != EMB_SAMPLER_STARTING) {
        return false;
    }
    atomic_store_explicit(&g_paused, false, memory_order_relaxed);
    return true;
}

bool emb_sampler_is_paused(void) {
    return atomic_load_explicit(&g_paused, memory_order_relaxed);
}

bool emb_sampler_is_active(void) {
    switch (sampler_get_state()) {
        case EMB_SAMPLER_ZOMBIE:
            cleanup_previous_session();
            return false;
        case EMB_SAMPLER_STARTING:
        case EMB_SAMPLER_RUNNING:
        case EMB_SAMPLER_STOPPING:
            return true;
        default:
            return false;
    }
}

emb_sampler_state_t emb_sampler_get_state(void) {
    return sampler_get_state();
}

const char *emb_sampler_get_fault_reason(void) {
    if (sampler_get_state() != EMB_SAMPLER_FAULTED) {
        return NULL;
    }
    return g_fault_reason;
}

kern_return_t emb_sampler_get_fault_kern_return(void) {
    // The acquire load of FAULTED synchronizes with sampler_fault's release store, which follows the
    // relaxed store of the code in sampler_fault_kr.
    if (sampler_get_state() != EMB_SAMPLER_FAULTED) {
        return KERN_SUCCESS;
    }
    return (kern_return_t)atomic_load_explicit(&g_fault_kr, memory_order_relaxed);
}

// ---------------------------------------------------------------------------
// TEST-ONLY APIs
// ---------------------------------------------------------------------------

bool emb_sampler_reset_for_testing(void) {
    // When resetting from FAULTED: the production leak philosophy intentionally
    // skipped pthread_join and free(g_stack_frames) on fault. We accept those
    // leaks here too — reset_for_testing is only called between test cases where
    // isolation matters more than resource cleanup.
    emb_sampler_state_t state = sampler_get_state();
    if (state != EMB_SAMPLER_STOPPED && state != EMB_SAMPLER_FAULTED) {
        return false;
    }
    g_fault_reason = NULL;
    atomic_store_explicit(&g_fault_kr, KERN_SUCCESS, memory_order_relaxed);
    atomic_store_explicit(&g_paused, false, memory_order_relaxed);
    atomic_store_explicit(&g_state, EMB_SAMPLER_STOPPED, memory_order_release);
    return true;
}

// Static buffer for injected fault reasons. Callers from Swift pass
// temporaries (automatic String-to-const char* bridging), so we must
// copy the string to storage with process lifetime.
static char g_injected_fault_reason[256];

void emb_sampler_inject_fault_for_testing(const char *reason) {
    // NOTE: The strlcpy to the static buffer is not thread-safe vs concurrent
    // reads of g_fault_reason. This is acceptable because inject_fault is
    // test-only code that runs in serialized setUp/tearDown contexts.
    if (reason) {
        strlcpy(g_injected_fault_reason, reason, sizeof(g_injected_fault_reason));
        sampler_fault(g_injected_fault_reason);
    } else {
        sampler_fault(NULL);
    }
}

void emb_sampler_set_main_thread_for_testing(thread_t mach_thread, pthread_t pthread) {
    g_main_mach_thread_cached = mach_thread;
    g_main_pthread_cached = pthread;
}

void emb_sampler_set_start_hook_for_testing(void (*hook)(void)) {
    atomic_store_explicit(&g_test_hook_start_entry, hook, memory_order_release);
}

void emb_sampler_set_worker_starting_hook_for_testing(void (*hook)(void)) {
    atomic_store_explicit(&g_test_hook_worker_starting, hook, memory_order_release);
}

#endif /* !TARGET_OS_WATCH */
