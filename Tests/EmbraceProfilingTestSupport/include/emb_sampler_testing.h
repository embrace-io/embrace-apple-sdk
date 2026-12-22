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

/// TEST-ONLY: makes every later worker that asks for realtime (DEFAULT or REALTIME) report `kr` as
/// thread_policy_set's result instead of calling it, as if the kernel refused, so it falls back to
/// USER_INTERACTIVE (DECISIONS.md SA-17). KERN_SUCCESS (the default) calls thread_policy_set again.
/// emb_sampler_reset_for_testing clears it. Read once as each worker starts.
void emb_sampler_set_worker_realtime_refusal_for_testing(kern_return_t kr);

/// TEST-ONLY: makes a realtime worker's scheduling checks (after each sample, and at exit) report `reading` (1
/// still realtime, 2 demoted to timeshare) instead of asking the kernel, to drive the demotion path. 0 (the
/// default) asks the kernel again. emb_sampler_reset_for_testing clears it.
void emb_sampler_set_worker_realtime_reading_for_testing(int32_t reading);

/// TEST-ONLY: the 32-bit mach_absolute_time ticks the worker would ask for, for `ns` at the timebase
/// `numer`:`denom`; 0 when they don't fit (the worker then asks for period 0, aperiodic), and 0 for a zero
/// `numer`.
uint32_t emb_sampler_ns_to_ticks32_for_testing(uint64_t ns, uint32_t numer, uint32_t denom);

/// TEST-ONLY: the realtime policy's period, computation and constraint (ns) the current or most recent
/// session's worker asked for; zeros unless it asked for realtime. A period of 0 is aperiodic (an interval
/// too long for 32-bit ticks). Any pointer may be NULL.
void emb_sampler_get_worker_realtime_parameters_for_testing(uint64_t *period_ns, uint64_t *computation_ns,
                                                            uint64_t *constraint_ns);

#ifdef __cplusplus
}
#endif

#endif /* !TARGET_OS_WATCH */

#endif /* emb_sampler_testing_h */
