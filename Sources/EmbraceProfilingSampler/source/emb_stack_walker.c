//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#include "emb_stack_walker.h"

#if !TARGET_OS_WATCH

#include <mach/mach.h>
#include <ptrauth.h>

// Architecture-specific thread state access.
#if defined(__arm64__) || defined(__aarch64__)
  #define EMB_THREAD_STATE_FLAVOR  ARM_THREAD_STATE64
  #define EMB_THREAD_STATE_COUNT   ARM_THREAD_STATE64_COUNT
  typedef arm_thread_state64_t     emb_thread_state_t;
  #define EMB_GET_PC(s) ((void *)arm_thread_state64_get_pc(s))
  #define EMB_GET_FP(s) ((void *)arm_thread_state64_get_fp(s))
#elif defined(__x86_64__)
  #define EMB_THREAD_STATE_FLAVOR  x86_THREAD_STATE64
  #define EMB_THREAD_STATE_COUNT   x86_THREAD_STATE64_COUNT
  typedef x86_thread_state64_t     emb_thread_state_t;
  #define EMB_GET_PC(s) ((void *)(s).__rip)
  #define EMB_GET_FP(s) ((void *)(s).__rbp)
#endif

bool emb_stack_walk(thread_t thread,
                    const void *stack_bottom,
                    const void *stack_top,
                    uintptr_t *frames_out,
                    size_t max_frames,
                    size_t *count_out,
                    bool *is_truncated,
                    emb_stack_walk_info_t *info_out)
{
    emb_stack_walk_info_t unused_info;
    emb_stack_walk_info_t *info = info_out != NULL ? info_out : &unused_info;
    info->end_reason = EMB_WALK_END_INVALID_ARGS;
    info->async_frames = 0;

    if (frames_out == NULL || count_out == NULL || max_frames == 0
        || stack_bottom == NULL || stack_top == NULL
        || stack_bottom >= stack_top) {
        return false;
    }
    *count_out = 0;
    if (is_truncated != NULL) {
        *is_truncated = false;
    }

    emb_thread_state_t state;
    mach_msg_type_number_t state_count = EMB_THREAD_STATE_COUNT;
    kern_return_t kr = thread_get_state(thread,
                                        EMB_THREAD_STATE_FLAVOR,
                                        (thread_state_t)&state,
                                        &state_count);
    if (kr != KERN_SUCCESS) {
        info->end_reason = EMB_WALK_END_GET_STATE_FAILED;
        return false;
    }

    void *pc = EMB_GET_PC(state);
    void *fp = EMB_GET_FP(state);
    size_t count = 0;

    if (pc != NULL) {
        frames_out[count++] = (uintptr_t)pc;
    }

    // Walk the frame pointer chain.
    // Each frame record is: [saved_fp, return_address]
    // Frame pointers must be aligned to sizeof(void *) * 2 bytes
    // (16 bytes on the supported 64-bit architectures).
    // We dereference both words of the record, so the whole record — not just fp — must lie
    // within the stack; a bare `fp < stack_top` check would let record[1] read up to one word
    // past stack_top.
    const size_t record_bytes = sizeof(void *) * 2;
    const uintptr_t swift_async_frame_tag = (uintptr_t)1 << 60;  // same bit on arm64 and x86_64
    const uintptr_t fp_align_mask = record_bytes - 1;
    emb_stack_walk_end_t end_reason;
    for (;;) {
        if (fp == NULL) {
            end_reason = EMB_WALK_END_NULL_FP;
            break;
        }
        if (fp < stack_bottom || (uintptr_t)fp > (uintptr_t)stack_top - record_bytes) {
            end_reason = EMB_WALK_END_OUT_OF_BOUNDS;
            break;
        }
        if (((uintptr_t)fp & fp_align_mask) != 0) {
            end_reason = EMB_WALK_END_MISALIGNED;
            break;
        }

        void **record = (void **)fp;
        void *ret_addr = ptrauth_strip(record[1], ptrauth_key_return_address);

        // Buffer full: if the chain still holds a real frame, we are truncating.
        if (count == max_frames) {
            if (ret_addr != NULL) {
                if (is_truncated != NULL) {
                    *is_truncated = true;
                }
                end_reason = EMB_WALK_END_MAX_FRAMES;
            } else {
                end_reason = EMB_WALK_END_NULL_RETURN;
            }
            break;
        }

        if (ret_addr == NULL) {
            end_reason = EMB_WALK_END_NULL_RETURN;
            break;
        }

        frames_out[count++] = (uintptr_t)ret_addr;

        // A Swift async function saves its caller's frame pointer with bit 60 set (an "extended
        // frame"; its async context sits in the slot just below the record). The caller's frame
        // pointer is the value with the tag cleared, which is how libunwind and lldb read it.
        // Without this the bounds check above would end the walk at the first async frame. The walk
        // continues through the machine stack (executor, run loop, main); the logical chain of
        // awaiting callers lives in heap-allocated async contexts and is not followed.
        const uintptr_t saved_fp = (uintptr_t)record[0];
        if ((saved_fp & swift_async_frame_tag) != 0) {
            info->async_frames++;
        }
        void *next_fp = (void *)(saved_fp & ~swift_async_frame_tag);

        if (next_fp == NULL) {
            end_reason = EMB_WALK_END_NULL_FP;
            break;
        }
        if ((uintptr_t)next_fp <= (uintptr_t)fp) {
            end_reason = EMB_WALK_END_NON_INCREASING_FP;
            break;
        }
        fp = next_fp;
    }

    info->end_reason = end_reason;
    *count_out = count;
    return true;
}

#endif /* !TARGET_OS_WATCH */
