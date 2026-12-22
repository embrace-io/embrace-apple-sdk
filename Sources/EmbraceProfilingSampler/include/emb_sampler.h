//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

/// Lock-free profiling sampler that periodically captures stack traces of the
/// main thread.
///
/// Principles of operation:
///
/// A dedicated worker thread runs a timer loop that, on each tick, suspends
/// the main thread via its Mach port, walks the stack to capture frame
/// addresses, then immediately resumes the main thread. The suspension
/// window is kept to microseconds, just long enough for the stack walk.
///
/// The critical constraint is that the main thread may hold *any* lock when
/// it is suspended (malloc, objc runtime, os_log, etc.). Everything the
/// worker does while the main thread is suspended must therefore be
/// async-signal-safe: no allocation, no locks, no syscalls that can block.
/// This rules out most of libc, and all of Objective-C and Swift.
///
/// Stack walking uses a fast frame-pointer chain walker (emb_stack_walker)
/// that reads thread register state via the Mach thread_get_state trap and
/// then follows FP -> LR pairs within validated stack bounds. If the primary
/// walker produces fewer frames than a configurable minimum (e.g. leaf
/// functions compiled without frame pointers), an optional fallback walker
/// callback is invoked while the thread is still suspended. The fallback
/// must also be async-safe.
///
/// Captured samples (timestamp + frame addresses) are appended to a
/// caller-owned ring buffer (emb_ring_buffer). The ring buffer is
/// single-writer / multiple-reader. Readers validate what they copy against
/// the writer's eviction position (oldest_pos; an advisory seqlock adds a
/// second check), so the writer (this sampler) never blocks. Readers on other
/// threads can query by time range without interfering with sampling.
///
/// Lifecycle is governed by an atomic state machine (see emb_sampler_state_t
/// below). All transitions use CAS to guarantee single-owner semantics:
/// only one thread can start, and only one thread can reap. The stop path
/// is non-blocking: it flips a flag and the worker exits on its next
/// iteration. Unrecoverable errors (dead Mach port, state violation)
/// transition to a terminal FAULTED state, intentionally leaking the worker
/// thread and frame buffer rather than risking deadlock or use-after-free
/// during cleanup.

#ifndef emb_sampler_h
#define emb_sampler_h

#include <TargetConditionals.h>

#if !TARGET_OS_WATCH

#include <mach/mach_types.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>

#include "emb_ring_buffer.h"
#include "emb_stack_walker.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Sampler lifecycle states.
///
/// Transitions:
///   STOPPED  -> STARTING  (start called. CAS-gated, single winner)
///   STARTING -> RUNNING   (worker thread begins sampling)
///   STARTING -> STOPPING  (stop requested before worker began)
///   STARTING -> STOPPED   (setup failed. reverted)
///   RUNNING  -> STOPPING  (stop requested)
///   STOPPING -> ZOMBIE    (worker exits)
///   ZOMBIE   -> REAPING   (cleanup begins. CAS-gated, single winner)
///   REAPING  -> STOPPED   (cleanup complete)
///   RUNNING  -> FAULTED   (thread_suspend/resume failure. terminal)
///   STOPPING -> FAULTED   (thread_suspend/resume failure. terminal)
///   STOPPING -> STOPPED   (start setup failed; reverted via sampler_checked_transition)
///   RUNNING  -> FAULTED   (ring buffer write failure)
///   STARTING -> FAULTED   (unhandled state or state machine violation)
/// Bit assignments are ordered so that the most common CAS target in
/// multi-state masks has the lowest bit, allowing `sampler_cas_multi`
/// (which iterates LSB-first) to succeed on the first attempt in the
/// typical case. Specifically, RUNNING is less than STARTING because
/// `emb_sampler_stop` CAS-es from {RUNNING, STARTING} and the sampler
/// is almost always RUNNING when stop is called.
typedef enum {
    EMB_SAMPLER_STOPPED  = 1 << 0,  // No worker, no resources (initial + post-stop).
    EMB_SAMPLER_RUNNING  = 1 << 1,  // Worker active, sampling.
    EMB_SAMPLER_STARTING = 1 << 2,  // Setup in progress (CAS-gated, single owner).
    EMB_SAMPLER_STOPPING = 1 << 3,  // Stop requested, worker still alive.
    EMB_SAMPLER_ZOMBIE   = 1 << 4,  // Worker exited, needs join + cleanup.
    EMB_SAMPLER_REAPING  = 1 << 5,  // Cleanup in progress (join + free).
    EMB_SAMPLER_FAULTED  = 1 << 6,  // Unrecoverable runtime error, permanently dead.
                                    // Intentionally terminal: the worker thread and
                                    // g_stack_frames are leaked (not joined/freed).
                                    // Recovery is impossible in production because the
                                    // fault conditions (dead Mach port, state machine
                                    // violation) indicate a broken runtime. The only
                                    // path back to STOPPED is reset_for_testing, which
                                    // accepts the leaks for test isolation.
} emb_sampler_state_t;

/// Fallback stack walker callback.
///
/// Called when the primary frame-pointer walker yields fewer than
/// `min_frames`. The target thread is already suspended when invoked.
///
/// Must be async-signal-safe: no allocation, no locks, no libc calls that
/// can block. The sampler holds the target thread suspended across this
/// call, so any blocking or allocating work here risks deadlock (e.g. if
/// the suspended thread holds the malloc lock).
///
/// Designed to match the signature of ksbt_captureBacktraceFromSuspendedMachThread
/// (see kstenerud/KSCrash#816).
///
/// @param thread        Mach thread port (already suspended).
/// @param frames_out    Output buffer for frame addresses.
/// @param max_frames    Capacity of frames_out.
/// @param is_truncated  Set to true if the stack exceeded max_frames.
/// @return Number of frames captured (>0 on success); <=0 indicates failure or no frames found.
///         A result <= 0 drops the sample, even if the primary walker had captured some frames.
typedef int (*emb_fallback_stack_walker_fn)(thread_t thread,
                                            uintptr_t *frames_out,
                                            int max_frames,
                                            bool *is_truncated);

/// How the worker thread is scheduled (DECISIONS.md SA-17). The caller chooses it per session in
/// emb_sampler_config_t.worker_policy, so the SDK can set it from remote config and turn realtime off in
/// the field. The values are fixed: new ones are appended.
typedef enum {
    EMB_SAMPLER_WORKER_POLICY_DEFAULT     = 0, // The engine's default, REALTIME. A zero-initialized config gets it.
    EMB_SAMPLER_WORKER_POLICY_REALTIME    = 1, // THREAD_TIME_CONSTRAINT_POLICY (period: the sampling interval;
                                               // computation 0.5 ms; constraint 1 ms; preemptible) over
                                               // QOS_CLASS_USER_INTERACTIVE. If the kernel refuses it, the worker
                                               // runs at USER_INTERACTIVE and says so in emb_sampler_stats_t.
    EMB_SAMPLER_WORKER_POLICY_INTERACTIVE = 2, // QOS_CLASS_USER_INTERACTIVE, the main thread's own QoS class.
    EMB_SAMPLER_WORKER_POLICY_UNCHANGED   = 3, // Reported only, never valid in a config: the worker could set
                                               // neither realtime nor USER_INTERACTIVE, so it runs as it was
                                               // created (emb_sampler_stats_t.worker_policy_applied).
} emb_sampler_worker_policy_t;

/// Configuration for the profiling sampler.
///
/// The sampler aims to sample at `sampling_interval_ms`. If a sample
/// overruns (e.g. a slow fallback walker), subsequent sleeps are shortened
/// to catch up, but never below `min_sampling_interval_ms`. The min floor
/// exists to prevent pathological cases where drift recovery degenerates
/// into back-to-back sampling, starving the main thread of runtime.
/// Each wake-up comes a uniform random delay in `[0, sampling_interval_ms)`
/// past its deadline, but never sooner than `min_sampling_interval_ms`
/// after the last iteration, so samples never fall in step with periodic
/// work; the mean rate stays one sample per interval.
///
/// **Maintenance note**: when adding, removing, or reordering fields here,
/// you MUST update `sampler_configs_equal` in `emb_sampler.c`. A
/// `_Static_assert` on `sizeof(emb_sampler_config_t)` next to that helper
/// will catch most cases by triggering a build break, but it cannot catch
/// a new field that fits in existing padding without changing the size.
///
/// The rules a config must meet are emb_sampler_config_validate's (below).
///
/// **Zero-initialize it** (`emb_sampler_config_t config = {0};` or a designated initializer) before setting
/// fields. worker_policy sits where the struct used to have trailing padding, so code written before it
/// existed that fills the fields one by one can leave garbage there; start then rejects the config
/// (EMB_SAMPLER_CONFIG_WORKER_POLICY_UNKNOWN) or, by chance, runs a policy nobody chose.
typedef struct {
    uint32_t sampling_interval_ms;                // Target interval between samples (ms).
                                                  // Must be >= EMB_SAMPLER_MIN_INTERVAL_MS.
    uint32_t min_sampling_interval_ms;            // Minimum interval when recovering from drift (ms).
                                                  // Must be > 0 and < sampling_interval_ms / 2.
    uint32_t max_frames;                          // Maximum frames per sample. Must be 1...EMB_MAX_STACK_FRAMES
                                                  // (emb_sampler_start clamps a larger value first).
    uint32_t min_frames;                          // Minimum frames before fallback to alternate stack walk (0 = no fallback).
                                                  // Must be <= max_frames.
                                                  // 3 is the useful floor: fewer is at most the PC plus one bad frame.
    emb_fallback_stack_walker_fn fallback_walker; // Fallback stack walker (NULL = no fallback).
    bool start_paused;                            // If true, sampler comes up in RUNNING state but skips
                                                  // samples until emb_sampler_resume() is called. The worker
                                                  // thread is alive and waking on cadence; only the
                                                  // suspend+walk+write block is gated.
    emb_sampler_worker_policy_t worker_policy;    // How the worker is scheduled. 0 (DEFAULT) is the engine's
                                                  // default, realtime. Applied once as the session's worker
                                                  // starts; a running session keeps its own. Configs compare
                                                  // with DEFAULT taken as REALTIME (ALREADY_RUNNING, not
                                                  // CONFIG_MISMATCH, for one that only makes it explicit).
} emb_sampler_config_t;

/// Shortest sampling interval a config may ask for, in milliseconds.
#define EMB_SAMPLER_MIN_INTERVAL_MS 10u

/// Outcome of emb_sampler_config_validate: OK, or the first rule the config breaks.
typedef enum {
    EMB_SAMPLER_CONFIG_OK                        = 0,
    EMB_SAMPLER_CONFIG_NULL                      = 1, // The config pointer is NULL.
    EMB_SAMPLER_CONFIG_INTERVAL_TOO_SHORT        = 2, // sampling_interval_ms < EMB_SAMPLER_MIN_INTERVAL_MS.
    EMB_SAMPLER_CONFIG_MIN_INTERVAL_OUT_OF_RANGE = 3, // Not 0 < min_sampling_interval_ms < sampling_interval_ms / 2.
    EMB_SAMPLER_CONFIG_MAX_FRAMES_OUT_OF_RANGE   = 4, // Not 1 <= max_frames <= EMB_MAX_STACK_FRAMES.
    EMB_SAMPLER_CONFIG_MIN_FRAMES_EXCEEDS_MAX    = 5, // min_frames > max_frames.
    EMB_SAMPLER_CONFIG_WORKER_POLICY_UNKNOWN     = 6, // worker_policy is not an emb_sampler_worker_policy_t value.
} emb_sampler_config_status_t;

/// Check a config against the rules emb_sampler_start enforces. The interval division is integer
/// division, as in `sampling_interval_ms / 2`. emb_sampler_start clamps max_frames to
/// EMB_MAX_STACK_FRAMES before it validates, so a config this rejects only for a max_frames above that
/// cap still starts; callers that want the strict answer call this first.
///
/// Pure function of its argument: no state, no logging. Safe to call from any thread.
emb_sampler_config_status_t emb_sampler_config_validate(const emb_sampler_config_t *config);

/// Result of an emb_sampler_start() call.
///
/// OK means this call started a fresh session; it is never returned for a session that was already
/// there. A caller that chose its buffer from an earlier snapshot of the state (e.g. it kept the old
/// buffer because emb_sampler_is_active() said a worker might still write to it) can rely on that:
/// OK means the old worker exited after the snapshot and a new one now writes to the buffer it passed.
///
/// The values are fixed: new codes are appended. 3 was EMB_SAMPLER_START_ERROR, which covered every
/// failure that codes 6 to 10 now name; it is retired and never returned.
typedef enum {
    EMB_SAMPLER_START_OK                   = 0,  // This call won STOPPED -> STARTING and created a fresh worker.
    EMB_SAMPLER_START_BUSY                 = 1,  // A previous session is still stopping/being reaped. Retry later.
    EMB_SAMPLER_START_CONFIG_MISMATCH      = 2,  // Already running with a different config or buffer.
    EMB_SAMPLER_START_ALREADY_RUNNING      = 4,  // Already RUNNING with the same config+buffer. Nothing was changed.
    EMB_SAMPLER_START_IN_PROGRESS          = 5,  // Another start owns STARTING; its worker has not reached RUNNING
                                                 // yet. Config and buffer are not compared (the owner may still be
                                                 // writing them).
    EMB_SAMPLER_START_INVALID_ARGS         = 6,  // NULL buffer, or emb_sampler_config_validate rejected the config.
    EMB_SAMPLER_START_FAULTED              = 7,  // The sampler is FAULTED (permanent); see emb_sampler_get_fault_reason.
    EMB_SAMPLER_START_NO_MAIN_THREAD       = 8,  // The main thread is not known yet: call start from the main thread
                                                 // once (see emb_sampler_start).
    EMB_SAMPLER_START_NO_MEMORY            = 9,  // The frame buffer could not be allocated.
    EMB_SAMPLER_START_THREAD_CREATE_FAILED = 10, // The worker thread could not be created (err_out has the error
                                                 // number), or was created but could not be resumed (err_out is 0
                                                 // and the sampler is now FAULTED).
} emb_sampler_start_result_t;

/// Start sampling the main thread into the given ring buffer.
///
/// May be called from any thread. Main thread info is captured at load
/// time via a constructor. If main thread is unavailable, returns NO_MAIN_THREAD.
///
/// If the library was loaded from a background thread (e.g. via dlopen) and
/// ``start`` has never been called from the main thread, main thread info may be
/// unavailable. In that case, call ``start`` at least once from the main thread
/// to cache the main thread port; subsequent calls from any thread will succeed.
///
/// The buffer is NOT owned by the sampler. The caller must ensure it
/// outlives the sampler (i.e. do not destroy the buffer while
/// emb_sampler_is_active() returns true).
///
/// Idempotent for the same config+buffer: if the sampler is already
/// running with identical arguments, returns ALREADY_RUNNING without changing
/// anything. OK is returned only by the call that started a fresh session.
///
/// If another call is still starting a session (STARTING), returns IN_PROGRESS.
///
/// If a previous session is still shutting down or being reaped, returns
/// BUSY without blocking. Callers should retry later.
///
/// If the sampler is already running with a different config or buffer,
/// returns CONFIG_MISMATCH. Callers should stop the current session first.
///
/// A failure after this call won STOPPED -> STARTING reverts to STOPPED and returns its cause:
/// INVALID_ARGS (null buffer, or a config emb_sampler_config_validate rejects after max_frames is
/// clamped), NO_MAIN_THREAD, NO_MEMORY or THREAD_CREATE_FAILED. Returns FAULTED if the sampler is in
/// its permanent faulted state.
///
/// @param err_out On THREAD_CREATE_FAILED, receives the error number pthread_create_suspended_np
///                returned, or 0 if the thread was created but could not be resumed. 0 for every
///                other result. May be NULL.
emb_sampler_start_result_t emb_sampler_start(emb_ring_buffer_t *buffer, emb_sampler_config_t config, int *err_out);

/// Request the sampler to stop.
///
/// This is non-blocking and fire-and-forget: it signals the worker thread
/// to exit and returns immediately with no feedback. The worker thread
/// will stop on its next iteration (within two sampling intervals, since
/// each wake-up comes up to an interval past its deadline). Poll
/// emb_sampler_is_active() to determine when the worker has actually exited.
///
/// Idempotent: safe to call when already stopped or already stopping.
/// No-op if the sampler is not in RUNNING or STARTING state. A stop that races
/// the worker's STARTING -> RUNNING step still lands (it retries the CAS).
void emb_sampler_stop(void);

/// Pause the sampler.
///
/// The worker thread continues to wake at the configured sampling cadence,
/// but skips the suspend+walk+write block until ``emb_sampler_resume`` is
/// called. No new samples are added to the ring buffer; existing samples
/// remain readable.
///
/// Pause/resume bypass the engine gate and use only an atomic store on a
/// dedicated bool (separate from the state machine). They are safe to call
/// from any thread at high frequency.
///
/// Observation latency: up to two sampling intervals. The worker observes the
/// pause flag at the top of each loop iteration, so a pause request mid-sleep
/// will not take effect until the current `mach_wait_until` wake-up, which
/// comes up to an interval past its deadline.
/// The wake cadence does not depend on the flag, so pause/resume cycles cannot
/// raise the sampling rate: the worker suspends the main thread at most once per
/// wake-up, and wake-ups are at least min_sampling_interval_ms apart.
///
/// Returns true if the request was applied (sampler was in STARTING or RUNNING
/// state, so a synchronous start-then-pause works). Returns false otherwise (no-op).
bool emb_sampler_pause(void);

/// Resume sampling after a pause.
///
/// Returns true if the request was applied (sampler was in STARTING or RUNNING
/// state). Returns false otherwise (no-op).
bool emb_sampler_resume(void);

/// Returns true if the sampler is currently paused.
///
/// This reflects the pause flag, not a separate state. The sampler must be
/// in RUNNING state for the flag to have any effect; querying this in any
/// other state returns the last value of the flag (which is reset to the
/// `start_paused` config value on each `emb_sampler_start`).
bool emb_sampler_is_paused(void);

/// Returns true if the sampler is active (STARTING, RUNNING, or STOPPING).
///
/// While active, the resources being used by the sampler MUST NOT be freed!
///
/// Returns false if the sampler was never started, has finished stopping,
/// is in a faulted state, was never able to start, or is in ZOMBIE or REAPING.
///
/// If the worker has exited (ZOMBIE state), this function reaps it on the calling
/// thread: it joins the worker and frees the frame buffer before returning false,
/// so polling until false guarantees a fully clean state. A thread that finds
/// REAPING (another thread is mid-reap) returns false without waiting for that
/// reap to finish.
bool emb_sampler_is_active(void);

/// Get the current state of the sampler.
///
/// Note: EMB_SAMPLER_RUNNING means the worker is actively capturing stack
/// traces. This is distinct from emb_sampler_is_active() which returns true
/// only for STARTING, RUNNING and STOPPING (false in ZOMBIE, REAPING, STOPPED and
/// FAULTED). Unlike emb_sampler_is_active(), this does not reap a ZOMBIE worker.
emb_sampler_state_t emb_sampler_get_state(void);

/// Get the fault reason string, or NULL if the sampler is not faulted.
///
/// The returned pointer is valid for the lifetime of the process (static storage).
/// Do not free it. The text names the step that failed, not a guessed cause: for a failed
/// thread_suspend or thread_resume, emb_sampler_get_fault_kern_return() has the Mach error.
const char *emb_sampler_get_fault_reason(void);

/// Get the kern_return_t of the failed thread_suspend or thread_resume that faulted the sampler
/// (the main thread's, or the resume of a newly created worker).
///
/// Returns KERN_SUCCESS if the sampler is not faulted, or if the fault had another cause (a ring
/// write failure, a state-machine violation).
kern_return_t emb_sampler_get_fault_kern_return(void);

/// Buckets in emb_sampler_stats_t.suspend_ns_histogram.
#define EMB_SAMPLER_SUSPEND_HISTOGRAM_BUCKETS 16

/// The name the sampler gives its worker thread, as crash reports, Instruments and thread listings show it.
#define EMB_SAMPLER_WORKER_THREAD_NAME "com.embrace.profiling.sampler"

/// What the sampler has done since the last successful emb_sampler_start: counters for its own cost and
/// for what it saw, and how its worker was scheduled. Every counter counts up from zero; the worker_*
/// fields describe the session's scheduling and follow the counters' lifecycle.
///
/// "Attempted" means a worker iteration that was not paused and so tried to suspend the main thread. Every
/// attempt that resumes the thread ends in exactly one of: a written sample, or a dropped empty one
/// (samples_attempted == samples_written + samples_dropped_empty; a fault leaves its last attempt with
/// neither).
typedef struct {
    uint64_t samples_attempted;            // Unpaused worker iterations that tried to sample.
    uint64_t samples_written;              // Records written to the ring buffer.
    uint64_t samples_dropped_empty;        // Attempts that captured no frames, so wrote nothing (a failed
                                           // thread_get_state, or a fallback walker that returned <= 0).
    uint64_t walks_truncated;              // Written records carrying EMB_RECORD_FLAG_TRUNCATED.
    uint64_t walk_end_reason[EMB_WALK_END_COUNT]; // Why each attempt's frame-pointer walk stopped, indexed
                                           // by emb_stack_walk_end_t. Counts the primary walk even when the
                                           // fallback walker then replaced its frames.
    uint64_t suspend_ns_total;             // Time the main thread was held suspended, summed (ns).
    uint64_t suspend_ns_max;               // The longest single suspension (ns).
    uint64_t suspend_ns_histogram[EMB_SAMPLER_SUSPEND_HISTOGRAM_BUCKETS]; // Suspensions by duration, in
                                           // log2 buckets of microseconds: [0] < 1 µs, [1] 1-2 µs, [2] 2-4 µs,
                                           // ... [14] 8.19-16.4 ms, [15] >= 16.4 ms.
    uint64_t interval_overruns;            // Iterations that finished so late that even the drift floor
                                           // (min_sampling_interval_ms) could not keep the cadence: the next
                                           // wake-up was pushed back to the floor.
    uint64_t samples_externally_suspended; // Written records carrying EMB_RECORD_FLAG_EXTERNALLY_SUSPENDED: the
                                           // thread was already suspended by someone else when sampled.
    uint64_t async_frames_walked;          // Frame records the walker followed through a Swift async frame
                                           // pointer (bit 60 set), summed over every attempt.
    emb_sampler_worker_policy_t worker_policy_requested; // The session's config.worker_policy, as given
                                           // (DEFAULT when the caller left it to the engine).
    emb_sampler_worker_policy_t worker_policy_applied; // What the worker runs: REALTIME, or INTERACTIVE when
                                           // asked for or when the kernel refused realtime; UNCHANGED when it
                                           // could set neither. DEFAULT (0) until the worker has applied one.
    int32_t worker_realtime_kern_return;   // thread_policy_set's kern_return_t for a realtime request:
                                           // KERN_SUCCESS unless the kernel refused it (and for INTERACTIVE).
    int32_t worker_realtime_at_exit;       // For an applied realtime policy, read as the worker exits normally:
                                           // 1 still realtime, 2 timeshare (the kernel had demoted it, most
                                           // likely because the app was backgrounded). 0 when not known: no
                                           // realtime, the session still running, or a fault.
    uint64_t worker_realtime_demoted_samples; // Attempts after which a realtime worker found itself scheduled
                                           // timeshare. The kernel throttles a backgrounded (darwinbg) process
                                           // that way, so this most likely counts samples taken while the app
                                           // was in the background, not a scheduling problem: overrunning the
                                           // 0.5 ms computation costs a deadline, not the policy, and the CPU
                                           // failsafe needs about a second of continuous CPU. A demoted worker
                                           // has no QoS floor (DECISIONS.md SA-17); the kernel restores realtime
                                           // when the state ends. Checked once per attempt, after the main
                                           // thread is resumed; paused ticks are not checked.
} emb_sampler_stats_t;

/// Copy the sampler's counters into `out`. Safe on any thread, at any time, in any state; never blocks.
///
/// The counters reset to zero when emb_sampler_start launches a worker (before it runs; also when
/// resuming that worker then fails and faults the sampler) and keep their values after the session stops
/// or faults, until the next start launches one.
///
/// Each field is read on its own (relaxed atomic loads) while the worker may still be writing, so the
/// result is not a consistent snapshot: one field may be a sample ahead of another, and the identity in
/// the struct's comment may be off by one while a session runs. Read it after the sampler stops for an
/// exact one. NULL `out` does nothing.
void emb_sampler_get_stats(emb_sampler_stats_t *out);

#ifdef __cplusplus
}
#endif

#endif /* !TARGET_OS_WATCH */

#endif /* emb_sampler_h */
