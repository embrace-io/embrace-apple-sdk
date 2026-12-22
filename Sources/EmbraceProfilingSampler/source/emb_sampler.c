//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#include "emb_sampler.h"

#if !TARGET_OS_WATCH

#include "emb_profiling_internal.h"
#include "emb_ring_buffer.h"
#include "emb_stack_walker.h"

#include <mach/mach_time.h>
#include <mach/thread_act.h>
#include <mach/thread_policy.h>
#include <os/log.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdlib.h>

static os_log_t g_profiling_log;

static inline os_log_t emb_profiling_log(void) {
    return g_profiling_log;
}

static const uint64_t NS_PER_MS = 1000000ULL;
static const int CAS_SUCCESS = 0;
static const int EMB_SAMPLER_STARTING_OR_STOPPING_MASK = EMB_SAMPLER_STARTING | EMB_SAMPLER_STOPPING;

static emb_ring_buffer_t *g_buffer;        // Note: owned by the caller, not us.
static pthread_t g_worker;                 // Stored before the worker first runs (it is created
                                           // suspended); read only by the reaper. See emb_sampler_start.
static _Atomic int g_state = EMB_SAMPLER_STOPPED;
static _Atomic bool g_paused = false;      // When true (and state is RUNNING), worker skips
                                           // sample capture but continues its wake cadence.
                                           // Reset to config.start_paused on each start.
static emb_sampler_config_t g_config;      // Config used to start the sampler.
static uintptr_t *g_stack_frames;          // Pre-allocated frame buffer.
static uint64_t g_interval_ticks;          // Target ticks between samples.
static uint64_t g_min_interval_ticks;      // Floor: smallest gap when recovering from drift.
static uint64_t g_max_interval_ticks;      // Ceiling: safeguard against huge sleeps.
static uint64_t g_jitter_ticks;            // Width of each wake-up's random delay past its deadline:
                                           // the interval (see the worker loop).
static thread_t g_main_thread;             // Mach port, resolved once at start.
static const char *g_fault_reason;         // Human-readable fault reason (static string, never freed).
static _Atomic int g_fault_kr = KERN_SUCCESS; // kern_return_t of the failed thread_suspend/thread_resume
                                           // that faulted the sampler; KERN_SUCCESS for any other fault.
                                           // A lock-free atomic, so it may be stored inside the suspend
                                           // window. Published by sampler_fault's release store.

static uint32_t g_timebase_numer = 1;      // mach_absolute_time -> ns, cached by emb_sampler_start for
static uint32_t g_timebase_denom = 1;      // the worker's suspension timing.

// The counters emb_sampler_get_stats reports (emb_sampler_stats_t, field for field). The worker is the
// only writer, so each update is a relaxed load and store rather than a read-modify-write; readers on
// other threads use relaxed loads and accept that fields may be from slightly different moments. The
// worker never updates them inside the suspend window: samples_attempted before it, the rest after
// thread_resume.
typedef struct {
    _Atomic uint64_t samples_attempted;
    _Atomic uint64_t samples_written;
    _Atomic uint64_t samples_dropped_empty;
    _Atomic uint64_t walks_truncated;
    _Atomic uint64_t walk_end_reason[EMB_WALK_END_COUNT];
    _Atomic uint64_t suspend_ns_total;
    _Atomic uint64_t suspend_ns_max;
    _Atomic uint64_t suspend_ns_histogram[EMB_SAMPLER_SUSPEND_HISTOGRAM_BUCKETS];
    _Atomic uint64_t interval_overruns;
    _Atomic uint64_t samples_externally_suspended;
    _Atomic uint64_t async_frames_walked;
    // The worker's scheduling (SA-17): set by worker_policy_record_reset at start, then by the worker.
    _Atomic uint32_t worker_policy_requested;
    _Atomic uint32_t worker_policy_applied;
    _Atomic int32_t worker_realtime_kern_return;
    _Atomic int32_t worker_realtime_at_exit;
    _Atomic uint64_t worker_realtime_demoted_samples;
} sampler_stats_storage_t;

static sampler_stats_storage_t g_stats;

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "the stats counters must be lock-free 64-bit atomics");

static inline uint64_t stat_load(_Atomic uint64_t *counter) {
    return atomic_load_explicit(counter, memory_order_relaxed);
}

/// Worker only (single writer): add `n` without a read-modify-write.
static inline void stat_add(_Atomic uint64_t *counter, uint64_t n) {
    atomic_store_explicit(counter, stat_load(counter) + n, memory_order_relaxed);
}

static inline void stat_clear(_Atomic uint64_t *counter) {
    atomic_store_explicit(counter, 0, memory_order_relaxed);
}

/// Zero every counter. Called only while no worker runs (from emb_sampler_start before it resumes the new
/// worker, and from reset_for_testing), so it races only with readers. The scheduling fields are
/// worker_policy_record_reset's, called beside it.
static void sampler_stats_reset(void) {
    stat_clear(&g_stats.samples_attempted);
    stat_clear(&g_stats.samples_written);
    stat_clear(&g_stats.samples_dropped_empty);
    stat_clear(&g_stats.walks_truncated);
    for (int i = 0; i < EMB_WALK_END_COUNT; i++) { stat_clear(&g_stats.walk_end_reason[i]); }
    stat_clear(&g_stats.suspend_ns_total);
    stat_clear(&g_stats.suspend_ns_max);
    for (int i = 0; i < EMB_SAMPLER_SUSPEND_HISTOGRAM_BUCKETS; i++) { stat_clear(&g_stats.suspend_ns_histogram[i]); }
    stat_clear(&g_stats.interval_overruns);
    stat_clear(&g_stats.samples_externally_suspended);
    stat_clear(&g_stats.async_frames_walked);
    stat_clear(&g_stats.worker_realtime_demoted_samples);
}

/// The histogram bucket for a suspension of `ns`: [0] below 1 µs, then [k] for [2^(k-1), 2^k) µs, with
/// the last bucket open-ended (>= 2^14 µs, about 16.4 ms).
static inline int suspend_histogram_bucket(uint64_t ns) {
    const uint64_t us = ns / 1000;
    if (us == 0) {
        return 0;
    }
    const int bucket = 64 - __builtin_clzll(us);  // 1 for 1 µs, 2 for 2-3 µs, 3 for 4-7 µs, ...
    return bucket < EMB_SAMPLER_SUSPEND_HISTOGRAM_BUCKETS ? bucket : EMB_SAMPLER_SUSPEND_HISTOGRAM_BUCKETS - 1;
}

/// Worker only, after thread_resume: record one suspension of `ticks` mach_absolute_time units.
static void sampler_stats_record_suspension(uint64_t ticks) {
    const uint64_t ns = ticks * g_timebase_numer / g_timebase_denom;
    stat_add(&g_stats.suspend_ns_total, ns);
    if (ns > stat_load(&g_stats.suspend_ns_max)) {
        atomic_store_explicit(&g_stats.suspend_ns_max, ns, memory_order_relaxed);
    }
    stat_add(&g_stats.suspend_ns_histogram[suspend_histogram_bucket(ns)], 1);
}

// Worker scheduling (DECISIONS.md SA-17). The caller chooses the policy in emb_sampler_config_t.worker_policy;
// the worker applies g_config's once as it starts and records what it applied in g_stats, beside the counters.
// The realtime parameters it asked for are kept for the TEST-ONLY reader.
static _Atomic uint64_t g_worker_rt_period_ns = 0;
static _Atomic uint64_t g_worker_rt_computation_ns = 0;
static _Atomic uint64_t g_worker_rt_constraint_ns = 0;
// TEST-ONLY seams, both zero (off) unless a test sets them; production pays one relaxed load each. The first is
// a kern_return_t to report in place of calling thread_policy_set, to drive the realtime-refused fallback, read
// once per worker. The second is a reading (1 realtime, 2 demoted) to report in place of the worker's own
// THREAD_BASIC_INFO check, to drive the demotion path, read at each check.
static _Atomic int32_t g_test_realtime_refusal = KERN_SUCCESS;
static _Atomic int32_t g_test_realtime_reading = 0;

/// The realtime policy's computation budget and constraint (see sampler_apply_worker_policy).
static const uint64_t WORKER_RT_COMPUTATION_NS = 500 * 1000ULL;
static const uint64_t WORKER_RT_CONSTRAINT_NS = 1000 * 1000ULL;

/// Called with sampler_stats_reset, while no worker runs: the new session's requested policy, and nothing
/// applied yet.
static void worker_policy_record_reset(emb_sampler_worker_policy_t requested)
{
    atomic_store_explicit(&g_stats.worker_policy_requested, (uint32_t)requested, memory_order_relaxed);
    atomic_store_explicit(&g_stats.worker_policy_applied, (uint32_t)EMB_SAMPLER_WORKER_POLICY_DEFAULT,
                          memory_order_relaxed);
    atomic_store_explicit(&g_stats.worker_realtime_kern_return, KERN_SUCCESS, memory_order_relaxed);
    atomic_store_explicit(&g_stats.worker_realtime_at_exit, 0, memory_order_relaxed);
    atomic_store_explicit(&g_worker_rt_period_ns, 0, memory_order_relaxed);
    atomic_store_explicit(&g_worker_rt_computation_ns, 0, memory_order_relaxed);
    atomic_store_explicit(&g_worker_rt_constraint_ns, 0, memory_order_relaxed);
}

/// mach_absolute_time units for `ns` at the timebase `numer`:`denom`; 0 when they don't fit in 32 bits, as
/// thread_time_constraint_policy_data_t needs (callers decide what 0 means). Pure, so tests can call it through
/// emb_sampler_ns_to_ticks32_for_testing with any timebase.
static inline uint32_t ns_to_ticks32(uint64_t ns, uint32_t numer, uint32_t denom)
{
    if (numer == 0 || (denom != 0 && ns > UINT64_MAX / denom)) {
        return 0;
    }
    const uint64_t ticks = ns * denom / numer;
    return ticks > UINT32_MAX ? 0 : (uint32_t)ticks;
}

/// ns_to_ticks32 with the timebase emb_sampler_start cached.
static inline uint32_t worker_ns_to_ticks(uint64_t ns)
{
    return ns_to_ticks32(ns, g_timebase_numer, g_timebase_denom);
}

/// Nanoseconds for `ticks` mach_absolute_time units, the inverse of worker_ns_to_ticks.
static inline uint64_t worker_ticks_to_ns(uint32_t ticks)
{
    return (uint64_t)ticks * g_timebase_numer / g_timebase_denom;
}

/// Worker only, once at its start, outside any suspend window: schedules the worker as the session's config
/// asks (DEFAULT is REALTIME) and records what it applied. Returns true when it applied realtime.
static bool sampler_apply_worker_policy(emb_sampler_worker_policy_t policy)
{
    const bool realtime_wanted = policy != EMB_SAMPLER_WORKER_POLICY_INTERACTIVE;  // DEFAULT or REALTIME

    // USER_INTERACTIVE first, whatever was asked: it is the INTERACTIVE policy, and the fallback when the kernel
    // refuses realtime, since a thread_policy_set that fails puts the QoS back. One that succeeds removes it, and
    // the thread can't take a QoS class again (pthread_set_qos_class_self_np then fails with EPERM, even after a
    // demotion or a switch back to THREAD_STANDARD_POLICY; checked on macOS). So a realtime worker the kernel
    // demotes runs timeshare with no QoS floor: at the background throttle while the app is backgrounded (as
    // every thread of a backgrounded app does), or at the task's base priority, below USER_INTERACTIVE, after the
    // CPU failsafe (about 1 s of continuous CPU on macOS, which a worker that blocks every tick does not reach).
    // The kernel gives realtime back when either ends, so nothing here re-applies it.
    emb_sampler_worker_policy_t applied = pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0
                                              ? EMB_SAMPLER_WORKER_POLICY_INTERACTIVE
                                              : EMB_SAMPLER_WORKER_POLICY_UNCHANGED;
    kern_return_t kr = KERN_SUCCESS;

    if (realtime_wanted) {
        // The time-constraint parameters, from the sampling interval and what one sample costs:
        // - period: the sampling interval (at least EMB_SAMPLER_MIN_INTERVAL_MS, 10 ms). The worker wakes once
        //   per interval on average from mach_wait_until (each wake-up a random delay of up to an interval
        //   past its deadline, SA-18), and the period tells the scheduler to expect it that often. It is
        //   fixed for the session (a different interval is a new session, which applies its own). An interval
        //   too long for 32-bit ticks (past about 179 s at Apple silicon's 125:3 timebase, 4.29 s at 1:1) asks
        //   for period 0, which the kernel reads as aperiodic, rather than a wrong period.
        // - computation: 500 us of CPU per wake-up. One sample is the thread_info RPC (a few us), the suspend
        //   window (tens of us: about 10 us mean on the simulator, a p99 under 64 us on an iPhone) and the ring
        //   write (a few us), so typically 20-60 us; the budget also covers the rare 0.5 ms walk an iPhone
        //   shows (about 1 in 1,000). At 10 ms it is 5% of the period. Overrunning it costs the worker its
        //   deadline for that period, not its realtime policy.
        // - constraint: 1 ms. The sample must be done within 1 ms of the wake-up, so the scheduler has to start
        //   the worker within 0.5 ms of it, ahead of any USER_INTERACTIVE thread. Capped at the period, and the
        //   computation at the constraint.
        // - preemptible: the worker may be preempted inside its computation as long as the constraint is met,
        //   so a slow sample can't hold a core.
        // A paused worker still wakes once per period on average, reads the pause flag and sleeps again, a
        // few us of its computation; it never spins.
        const uint64_t period_ns = (uint64_t)g_config.sampling_interval_ms * NS_PER_MS;
        const uint64_t constraint_ns = WORKER_RT_CONSTRAINT_NS < period_ns ? WORKER_RT_CONSTRAINT_NS : period_ns;
        const uint64_t computation_ns =
            WORKER_RT_COMPUTATION_NS < constraint_ns ? WORKER_RT_COMPUTATION_NS : constraint_ns;
        thread_time_constraint_policy_data_t rt = {
            .period = worker_ns_to_ticks(period_ns),
            .computation = worker_ns_to_ticks(computation_ns),
            .constraint = worker_ns_to_ticks(constraint_ns),
            .preemptible = TRUE,
        };
        atomic_store_explicit(&g_worker_rt_period_ns, worker_ticks_to_ns(rt.period), memory_order_relaxed);
        atomic_store_explicit(&g_worker_rt_computation_ns, worker_ticks_to_ns(rt.computation), memory_order_relaxed);
        atomic_store_explicit(&g_worker_rt_constraint_ns, worker_ticks_to_ns(rt.constraint), memory_order_relaxed);
        const kern_return_t refusal = (kern_return_t)atomic_load_explicit(&g_test_realtime_refusal, memory_order_relaxed);
        kr = refusal != KERN_SUCCESS
                 ? refusal
                 : thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY,
                                     (thread_policy_t)&rt, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
        if (kr == KERN_SUCCESS) {
            applied = EMB_SAMPLER_WORKER_POLICY_REALTIME;
        }
    }

    atomic_store_explicit(&g_stats.worker_realtime_kern_return, (int32_t)kr, memory_order_relaxed);
    atomic_store_explicit(&g_stats.worker_policy_applied, (uint32_t)applied, memory_order_relaxed);
    if (realtime_wanted ? applied != EMB_SAMPLER_WORKER_POLICY_REALTIME
                        : applied != EMB_SAMPLER_WORKER_POLICY_INTERACTIVE) {
        os_log_error(emb_profiling_log(), "worker policy %d could not be applied (kr %d); the worker runs policy %d",
                     (int)policy, (int)kr, (int)applied);
    }
    return applied == EMB_SAMPLER_WORKER_POLICY_REALTIME;
}

/// Worker only, outside any suspend window: whether a worker that applied realtime is still scheduled that way.
/// thread_policy_get can't tell: a thread the kernel demoted keeps its time-constraint parameters as its saved
/// mode and reads them back unchanged. THREAD_BASIC_INFO's policy shows the mode it runs in now: POLICY_RR while
/// realtime, POLICY_TIMESHARE once demoted. The demotion to expect is the throttle on a backgrounded (darwinbg)
/// process; the CPU failsafe needs about a second of continuous CPU. One Mach call, like the main thread's
/// thread_info each sample. 1 realtime, 2 demoted, 0 when the call failed
/// (emb_sampler_stats_t.worker_realtime_at_exit's values).
static int32_t sampler_worker_realtime_now(thread_t self)
{
    const int32_t injected = atomic_load_explicit(&g_test_realtime_reading, memory_order_relaxed);
    if (injected != 0) {
        return injected;
    }
    thread_basic_info_data_t info;
    mach_msg_type_number_t count = THREAD_BASIC_INFO_COUNT;
    if (thread_info(self, THREAD_BASIC_INFO, (thread_info_t)&info, &count) != KERN_SUCCESS) {
        return 0;
    }
    return info.policy != POLICY_TIMESHARE ? 1 : 2;
}

/// Worker only, as it exits normally (state STOPPING; a worker leaving after a fault skips it): records whether
/// its realtime policy was still in effect, and logs a demotion at info level, since a session stopped while the
/// app is backgrounded is expected to show one. One reading at exit, so a demotion the kernel lifted before then
/// shows only in worker_realtime_demoted_samples.
static void sampler_record_worker_policy_at_exit(bool realtime, thread_t self)
{
    if (!realtime || atomic_load_explicit(&g_state, memory_order_acquire) != EMB_SAMPLER_STOPPING) {
        return;
    }
    const int32_t at_exit = sampler_worker_realtime_now(self);
    atomic_store_explicit(&g_stats.worker_realtime_at_exit, at_exit, memory_order_relaxed);
    const uint64_t demoted = stat_load(&g_stats.worker_realtime_demoted_samples);
    if (at_exit == 2 || demoted > 0) {
        os_log_info(emb_profiling_log(), "realtime worker was demoted to timeshare (%llu samples; at exit: %d)",
                     (unsigned long long)demoted, (int)at_exit);
    }
}

static thread_t g_main_mach_thread_cached = MACH_PORT_NULL;
static pthread_t g_main_pthread_cached = NULL;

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

/// xorshift64*: the worker's source for its wake-up jitter. No lock, no system call, never zero once
/// seeded non-zero. Statistical quality is ample for spreading wake-ups; nothing here needs to be
/// unpredictable.
static inline uint64_t sampler_next_random(uint64_t *state) {
    uint64_t x = *state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    *state = x;
    return x * 0x2545F4914F6CDD1DULL;
}

/// A uniform value in [0, bound), or 0 when bound is 0.
static inline uint64_t sampler_random_below(uint64_t *state, uint64_t bound) {
    return (uint64_t)(((__uint128_t)sampler_next_random(state) * bound) >> 64);
}

/// The policy a config's worker_policy runs: DEFAULT is REALTIME. Configs compare by it, so a caller (remote
/// config) that goes from leaving the policy to the engine to asking for realtime explicitly still gets
/// ALREADY_RUNNING, not CONFIG_MISMATCH. emb_sampler_stats_t keeps the raw value.
static inline emb_sampler_worker_policy_t sampler_resolved_worker_policy(emb_sampler_worker_policy_t policy) {
    return policy == EMB_SAMPLER_WORKER_POLICY_DEFAULT ? EMB_SAMPLER_WORKER_POLICY_REALTIME : policy;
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
        && a->start_paused == b->start_paused
        && sampler_resolved_worker_policy(a->worker_policy) == sampler_resolved_worker_policy(b->worker_policy);
}

// 4 + 4 + 4 + 4 + 8 (fn ptr) + 1 (bool) + 3 padding + 4 (worker_policy) = 32 on 64-bit. worker_policy
// took 4 of the 7 trailing padding bytes, so the size did not change; a field added after it will.
// All target platforms (iOS/tvOS/macOS/watchOS) are 64-bit on supported
// hardware. If a maintainer adds a field and the size changes, this assert
// triggers a build break that must be addressed by updating
// sampler_configs_equal above.
_Static_assert(sizeof(emb_sampler_config_t) == 32,
    "emb_sampler_config_t size changed; update sampler_configs_equal.");

static void *sampler_thread_func(void *arg) {
    (void)arg;

    // Named first, so crash reports, Instruments and thread listings identify the worker from its first
    // instruction. Darwin's pthread_setname_np names the calling thread; a failure only costs the name.
    (void)pthread_setname_np(EMB_SAMPLER_WORKER_THREAD_NAME);

    run_test_hook(&g_test_hook_worker_starting);

    // Verify we're in the expected state and transition to RUNNING.
    // If stop() was called during startup, state is STOPPING, so skip
    // straight to ZOMBIE. Any other state is a bug, so we fault.
    if (sampler_cas_state(EMB_SAMPLER_STARTING, EMB_SAMPLER_RUNNING) != CAS_SUCCESS) {
        sampler_checked_transition(EMB_SAMPLER_STOPPING, EMB_SAMPLER_ZOMBIE);
        return NULL;
    }

    // Realtime by default, USER_INTERACTIVE when the config asks for it or the
    // kernel refuses realtime (DECISIONS.md SA-17). The worker holds the main
    // thread suspended during the stack walk, so whenever it is preempted
    // inside that window the main thread stalls with it: at USER_INITIATED a
    // loaded phone held it suspended for up to 113 ms, and at USER_INTERACTIVE
    // up to 19 ms, where realtime stayed under 60 us. Applied after the name,
    // before the first sample and outside any suspend window.
    const thread_t worker_self = pthread_mach_thread_np(pthread_self());
    const bool realtime = sampler_apply_worker_policy(g_config.worker_policy);

    const emb_fallback_stack_walker_fn fallback_walker = g_config.fallback_walker;

    // The schedule: one deadline per interval, without jitter. The worker wakes a random delay past each
    // one (see the end of the loop), so its wake-ups are never in step with work paced by a timer.
    // `jitter` is the current iteration's delay past its own deadline: 0 for the first, immediate sample.
    uint64_t next_deadline = mach_absolute_time();
    uint64_t jitter = 0;
    uint64_t jitter_state = 0;
    while (jitter_state == 0) {
        arc4random_buf(&jitter_state, sizeof(jitter_state));
    }

    while (sampler_get_state() == EMB_SAMPLER_RUNNING) {
        // Pause check: if paused, skip the suspend+walk+write block but
        // continue the wake cadence. The worker stays in RUNNING state; the
        // pause flag is orthogonal to the state machine. This bounds
        // suspension frequency to the configured rate even under rapid
        // pause/resume cycles. Relaxed load is sufficient: there's no data
        // dependency between this flag and the sample buffer.
        if (!atomic_load_explicit(&g_paused, memory_order_relaxed)) {
            stat_add(&g_stats.samples_attempted, 1);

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

            // Suspension time runs from just before thread_suspend to just after thread_resume.
            // mach_absolute_time reads the clock in user space (commpage), so it is safe to call here.
            const uint64_t suspend_start_ticks = mach_absolute_time();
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

            uint64_t timestamp_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);

            size_t frame_count = 0;
            bool stack_truncated = false;
            emb_stack_walk_info_t walk_info = { EMB_WALK_END_INVALID_ARGS, 0 };
            // The return value is ignored on purpose. It is false only for bad arguments or a
            // thread_get_state failure, which happens on process teardown or a broken runtime.
            // Neither is worth faulting the sampler over, and nothing can be logged inside this
            // section. frame_count reflects whatever was captured (0 on failure, and a
            // zero-frame sample is not written); the fallback below gets a chance at it.
            emb_stack_walk(g_main_thread,
                           stack_bottom,
                           stack_top,
                           g_stack_frames,
                           g_config.max_frames,
                           &frame_count,
                           &stack_truncated,
                           &walk_info);

            if (frame_count < g_config.min_frames && fallback_walker != NULL) {
                bool fb_truncated = false;
                int result = fallback_walker(g_main_thread,
                                             g_stack_frames,
                                             (int)g_config.max_frames,
                                             &fb_truncated);
                // A result <= 0 drops the sample: it replaces the primary walk's frames, even a few it
                // had captured, with none, and a zero-frame sample is not written.
                if (result < 0) {
                    frame_count = 0;
                } else {
                    frame_count = (size_t)result;
                    // Defense-in-depth: a misbehaving fallback could over-report; clamp to the buffer
                    // capacity we handed it so the subsequent write never reads past g_stack_frames.
                    if (frame_count > g_config.max_frames) { frame_count = g_config.max_frames; }
                    stack_truncated = fb_truncated;
                }
            }

            const kern_return_t resume_kr = thread_resume(g_main_thread);
            const uint64_t suspend_end_ticks = mach_absolute_time();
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

            sampler_stats_record_suspension(suspend_end_ticks - suspend_start_ticks);
            if ((unsigned)walk_info.end_reason < EMB_WALK_END_COUNT) {
                stat_add(&g_stats.walk_end_reason[walk_info.end_reason], 1);
            }
            stat_add(&g_stats.async_frames_walked, walk_info.async_frames);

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
                stat_add(&g_stats.samples_written, 1);
                if (flags & EMB_RECORD_FLAG_TRUNCATED) { stat_add(&g_stats.walks_truncated, 1); }
                if (flags & EMB_RECORD_FLAG_EXTERNALLY_SUSPENDED) { stat_add(&g_stats.samples_externally_suspended, 1); }
            } else {
                stat_add(&g_stats.samples_dropped_empty, 1);
            }

            // Whether the kernel demoted a realtime worker: one Mach call, after the resume and the write.
            if (realtime && sampler_worker_realtime_now(worker_self) == 2) {
                stat_add(&g_stats.worker_realtime_demoted_samples, 1);
            }
        }

        if (sampler_get_state() != EMB_SAMPLER_RUNNING) {
            break;
        }

        next_deadline += g_interval_ticks;

        // An overrun: this iteration ended more than (interval - min interval) after the wake-up it was
        // scheduled for (its deadline plus its jitter), so the next deadline, kept at the same offset,
        // would come sooner than the min interval from now. Re-anchor the schedule there instead of
        // catching up with back-to-back samples, which would starve the main thread of runtime. A
        // deadline too far ahead (a miscalculation) is pulled back so the worker can't sleep for good.
        uint64_t now = mach_absolute_time();
        if (next_deadline + jitter < now + g_min_interval_ticks) {
            stat_add(&g_stats.interval_overruns, 1);
            next_deadline = now + g_min_interval_ticks - jitter;  // > 0: now + min > next_deadline + jitter
        }
        if (next_deadline > now + g_max_interval_ticks) { next_deadline = now + g_max_interval_ticks; }

        // Wake a uniform random delay in [0, interval) past the deadline (DECISIONS.md SA-18), but never
        // sooner than the min interval from now. Without the delay a worker that wakes on time, as a
        // realtime one does to within microseconds, samples work paced by a timer or the display at the
        // same phase every time and can miss it altogether: A2's asyncStream consumer, 150 us of every
        // 1 ms, was in 1-5 of 801 samples at realtime against 64-133 at USER_INTERACTIVE. A delay
        // across the whole interval puts each sample at a uniform point of its own interval, whatever
        // the work's period; the floor nudges the few that would land within the min interval of the
        // last one later. The deadlines stay one interval apart, so the mean rate is the interval's.
        jitter = sampler_random_below(&jitter_state, g_jitter_ticks);
        uint64_t wake = next_deadline + jitter;
        if (wake < now + g_min_interval_ticks) { wake = now + g_min_interval_ticks; }
        mach_wait_until(wake);
    }

    sampler_record_worker_policy_at_exit(realtime, worker_self);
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
    if (config->worker_policy != EMB_SAMPLER_WORKER_POLICY_DEFAULT &&
        config->worker_policy != EMB_SAMPLER_WORKER_POLICY_REALTIME &&
        config->worker_policy != EMB_SAMPLER_WORKER_POLICY_INTERACTIVE) {
        return EMB_SAMPLER_CONFIG_WORKER_POLICY_UNKNOWN;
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
    // Upper bound on a deadline: 2x target interval from now (so a sleep of at most 3x with the jitter).
    // Purely a safeguard against a bad deadline miscalculation producing a huge sleep.
    g_max_interval_ticks = 2 * g_interval_ticks;
    g_jitter_ticks = g_interval_ticks;
    g_timebase_numer = timebase.numer;
    g_timebase_denom = timebase.denom;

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
    pthread_t worker;
    const int create_err = pthread_create_suspended_np(&worker, NULL, sampler_thread_func, NULL);
    if (create_err != 0) {
        os_log_error(emb_profiling_log(), "emb_sampler_start failed: thread creation failure (%d)", create_err);
        free(g_stack_frames);
        g_stack_frames = NULL;
        sampler_checked_transition(EMB_SAMPLER_STARTING_OR_STOPPING_MASK, EMB_SAMPLER_STOPPED);
        *err_out = create_err;
        return EMB_SAMPLER_START_THREAD_CREATE_FAILED;
    }
    g_worker = worker;

    // Zero the counters while no worker can write them: the previous session's was joined before STOPPED,
    // and this one cannot run until the resume below, which orders these stores before its first update.
    sampler_stats_reset();
    worker_policy_record_reset(config.worker_policy);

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

void emb_sampler_get_stats(emb_sampler_stats_t *out) {
    if (out == NULL) {
        return;
    }
    out->samples_attempted = stat_load(&g_stats.samples_attempted);
    out->samples_written = stat_load(&g_stats.samples_written);
    out->samples_dropped_empty = stat_load(&g_stats.samples_dropped_empty);
    out->walks_truncated = stat_load(&g_stats.walks_truncated);
    for (int i = 0; i < EMB_WALK_END_COUNT; i++) { out->walk_end_reason[i] = stat_load(&g_stats.walk_end_reason[i]); }
    out->suspend_ns_total = stat_load(&g_stats.suspend_ns_total);
    out->suspend_ns_max = stat_load(&g_stats.suspend_ns_max);
    for (int i = 0; i < EMB_SAMPLER_SUSPEND_HISTOGRAM_BUCKETS; i++) {
        out->suspend_ns_histogram[i] = stat_load(&g_stats.suspend_ns_histogram[i]);
    }
    out->interval_overruns = stat_load(&g_stats.interval_overruns);
    out->samples_externally_suspended = stat_load(&g_stats.samples_externally_suspended);
    out->async_frames_walked = stat_load(&g_stats.async_frames_walked);
    out->worker_policy_requested =
        (emb_sampler_worker_policy_t)atomic_load_explicit(&g_stats.worker_policy_requested, memory_order_relaxed);
    out->worker_policy_applied =
        (emb_sampler_worker_policy_t)atomic_load_explicit(&g_stats.worker_policy_applied, memory_order_relaxed);
    out->worker_realtime_kern_return = atomic_load_explicit(&g_stats.worker_realtime_kern_return, memory_order_relaxed);
    out->worker_realtime_at_exit = atomic_load_explicit(&g_stats.worker_realtime_at_exit, memory_order_relaxed);
    out->worker_realtime_demoted_samples = stat_load(&g_stats.worker_realtime_demoted_samples);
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
    sampler_stats_reset();
    worker_policy_record_reset(EMB_SAMPLER_WORKER_POLICY_DEFAULT);
    atomic_store_explicit(&g_test_realtime_refusal, KERN_SUCCESS, memory_order_relaxed);
    atomic_store_explicit(&g_test_realtime_reading, 0, memory_order_relaxed);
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

void emb_sampler_set_worker_realtime_refusal_for_testing(kern_return_t kr)
{
    atomic_store_explicit(&g_test_realtime_refusal, (int32_t)kr, memory_order_relaxed);
}

void emb_sampler_set_worker_realtime_reading_for_testing(int32_t reading)
{
    atomic_store_explicit(&g_test_realtime_reading, reading, memory_order_relaxed);
}

uint32_t emb_sampler_ns_to_ticks32_for_testing(uint64_t ns, uint32_t numer, uint32_t denom)
{
    return ns_to_ticks32(ns, numer, denom);
}

void emb_sampler_get_worker_realtime_parameters_for_testing(uint64_t *period_ns, uint64_t *computation_ns,
                                                            uint64_t *constraint_ns)
{
    if (period_ns != NULL) {
        *period_ns = atomic_load_explicit(&g_worker_rt_period_ns, memory_order_relaxed);
    }
    if (computation_ns != NULL) {
        *computation_ns = atomic_load_explicit(&g_worker_rt_computation_ns, memory_order_relaxed);
    }
    if (constraint_ns != NULL) {
        *constraint_ns = atomic_load_explicit(&g_worker_rt_constraint_ns, memory_order_relaxed);
    }
}

#endif /* !TARGET_OS_WATCH */
