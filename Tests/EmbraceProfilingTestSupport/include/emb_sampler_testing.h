//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#ifndef emb_sampler_testing_h
#define emb_sampler_testing_h

#include <TargetConditionals.h>

#if !TARGET_OS_WATCH

#include <mach/mach_types.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------------------------------------------------------------------------
// TEST-ONLY APIs
//
// These functions are defined in EmbraceProfilingSampler (emb_sampler.c).
// They exist solely for unit testing. Do NOT call them from production code.
// ---------------------------------------------------------------------------

/// TEST-ONLY: Reset sampler from STOPPED or FAULTED back to clean STOPPED state.
/// Clears fault reason. Returns false if sampler is active (STARTING/RUNNING/STOPPING/etc).
bool emb_sampler_reset_for_testing(void);

/// TEST-ONLY: Force the sampler into FAULTED state with the given reason.
/// The reason is copied internally, so it does not need static storage duration.
/// Pass NULL to use the default fault reason.
void emb_sampler_inject_fault_for_testing(const char *reason);

/// TEST-ONLY: Override the cached main thread ports.
/// Allows the sampler to target a test thread instead of the real main thread.
/// Pass MACH_PORT_NULL / NULL to clear the cache (next start() will re-resolve).
void emb_sampler_set_main_thread_for_testing(thread_t mach_thread, pthread_t pthread);

/// TEST-ONLY race hook: called at the top of emb_sampler_start, before it reaps a finished previous
/// session, on the caller's thread. NULL (the default) calls nothing. Lets a test change the sampler's
/// state between the Swift engine's checks and the C start.
void emb_sampler_set_start_hook_for_testing(void (*hook)(void));

/// TEST-ONLY race hook: called on a new worker thread before its STARTING -> RUNNING transition, so a
/// hook that blocks holds the session in STARTING. NULL (the default) calls nothing. A blocked worker
/// must be released before the test ends, or every later stop waits on it.
void emb_sampler_set_worker_starting_hook_for_testing(void (*hook)(void));

// TEST-ONLY worker scheduling, an experiment for README Q3 (the worker's priority). The values match
// emb_profiling_internal.h's.
#define EMB_SAMPLER_WORKER_POLICY_NONE (-1)      // No worker has applied a policy yet.
#define EMB_SAMPLER_WORKER_POLICY_INITIATED 0    // QOS_CLASS_USER_INITIATED: the default, and the fallback.
#define EMB_SAMPLER_WORKER_POLICY_INTERACTIVE 1  // QOS_CLASS_USER_INTERACTIVE.
#define EMB_SAMPLER_WORKER_POLICY_REALTIME 2     // THREAD_TIME_CONSTRAINT_POLICY on the worker's Mach thread.

/// TEST-ONLY: how the worker of the next start is scheduled (a session already running keeps its own).
/// False for a value that is not a policy. emb_sampler_reset_for_testing sets it back to INITIATED.
bool emb_sampler_set_worker_policy_for_testing(int32_t policy);

/// TEST-ONLY: the current or most recent session's worker scheduling. `requested` is what the session asked
/// for (NONE before any start); `applied` what its worker applied (the request, or INITIATED when the request
/// failed; NONE until the worker has applied one); `realtime_kr` thread_policy_set's kern_return_t for a
/// realtime request; `realtime_at_exit` 1 when an applied realtime policy was still in force as the worker
/// exited, 0 when the kernel had taken it away, -1 when not known. Any pointer may be NULL.
void emb_sampler_get_worker_policy_for_testing(int32_t *requested, int32_t *applied, int32_t *realtime_kr,
                                               int32_t *realtime_at_exit);

/// TEST-ONLY: the realtime policy's period, computation and constraint (ns) the current or most recent
/// session's worker asked for; zeros unless it asked for REALTIME. Any pointer may be NULL.
void emb_sampler_get_worker_realtime_parameters_for_testing(uint64_t *period_ns, uint64_t *computation_ns,
                                                            uint64_t *constraint_ns);

#ifdef __cplusplus
}
#endif

#endif /* !TARGET_OS_WATCH */

#endif /* emb_sampler_testing_h */
