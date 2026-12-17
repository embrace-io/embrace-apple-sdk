//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

/// Async-safe frame-pointer stack walker for suspended Mach threads.
///
/// Principles of operation:
///
/// - Calls thread_get_state (a Mach trap) to read the target thread's PC
///   and frame pointer (FP). The PC becomes the first captured frame.
/// - Walks the FP chain: each stack frame is a [saved_FP, return_address]
///   pair. The return address is captured (after stripping ARM64 PAC via
///   ptrauth_strip), then the walker advances to the saved FP.
/// - Stops when: max_frames reached, FP leaves the provided stack bounds,
///   FP is misaligned, FP or return address is NULL, or FP stops ascending
///   (cycle guard). The optional info out-parameter says which
///   (emb_stack_walk_end_t).
///
/// Async-safety:
///
/// - The only kernel interaction is thread_get_state (a Mach trap, never
///   blocks). Everything else is pointer arithmetic within caller-provided
///   stack bounds.
/// - This is essential because the target thread is suspended and may hold
///   any userspace lock; the walker must never attempt to acquire one.
/// - Callers must resolve stack bounds (pthread_get_stackaddr_np /
///   pthread_get_stacksize_np) *before* suspending the thread, since those
///   pthread APIs are not async-safe.

#ifndef emb_stack_walker_h
#define emb_stack_walker_h

#include <TargetConditionals.h>

#if !TARGET_OS_WATCH

#include <mach/mach_types.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Why a frame-pointer walk stopped. The values are fixed: new reasons are appended before
/// EMB_WALK_END_COUNT, which sizes per-reason counter arrays (emb_sampler_stats_t).
typedef enum {
    EMB_WALK_END_NULL_FP           = 0, // The chain ended: a saved frame pointer (or the thread's own) was NULL.
    EMB_WALK_END_NULL_RETURN       = 1, // A frame record's return address was NULL.
    EMB_WALK_END_NON_INCREASING_FP = 2, // A saved frame pointer did not point higher up the stack (cycle guard).
    EMB_WALK_END_OUT_OF_BOUNDS     = 3, // The frame pointer, or the record it points to, left the stack bounds.
    EMB_WALK_END_MISALIGNED        = 4, // The frame pointer was not 16-byte aligned.
    EMB_WALK_END_MAX_FRAMES        = 5, // The buffer filled while the chain still had a frame (is_truncated).
    EMB_WALK_END_GET_STATE_FAILED  = 6, // thread_get_state failed; nothing was captured.
    EMB_WALK_END_INVALID_ARGS      = 7, // The walk was refused for bad arguments; nothing was captured.
    EMB_WALK_END_COUNT
} emb_stack_walk_end_t;

/// What a walk found besides its frames. Every field is written on every call, failures included.
typedef struct {
    emb_stack_walk_end_t end_reason; // Why the walk stopped.
    uint32_t async_frames;           // Frame records whose saved frame pointer carried the Swift async
                                     // tag (bit 60), counted as the walk captured them.
} emb_stack_walk_info_t;

/// Walk the frame pointer chain of the given thread, storing return addresses
/// into `frames_out`. At most `max_frames` will be captured. The actual count
/// is written to `count_out`.
///
/// Async-safe: only calls `thread_get_state` (a Mach trap) and walks memory
/// within the provided stack bounds. Callers must resolve stack bounds before
/// the target thread is suspended (pthread APIs are not async-safe).
///
/// @param thread       Mach thread port (must be suspended).
/// @param stack_bottom Lowest valid stack address.
/// @param stack_top    First address past the top of the stack (treated exclusively); typically the value returned by `pthread_get_stackaddr_np`.
/// @param frames_out   Output buffer for frame addresses.
/// @param max_frames   Capacity of frames_out.
/// @param count_out    On return, the number of frames captured.
/// @param is_truncated Optional (may be NULL). On return, true if the walk stopped
///                     because `max_frames` was reached while the chain still had
///                     at least one more frame.
/// @param info_out     Optional (may be NULL). On return, why the walk stopped and how many Swift async
///                     frames it followed. Written on failure too (GET_STATE_FAILED or INVALID_ARGS).
/// @return true on success, false on failure.
bool emb_stack_walk(thread_t thread,
                    const void *stack_bottom,
                    const void *stack_top,
                    uintptr_t *frames_out,
                    size_t max_frames,
                    size_t *count_out,
                    bool *is_truncated,
                    emb_stack_walk_info_t *info_out);

#ifdef __cplusplus
}
#endif

#endif /* !TARGET_OS_WATCH */

#endif /* emb_stack_walker_h */
