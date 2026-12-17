//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// Built with -fno-omit-frame-pointer (Package.swift cSettings for this target) so the sampler's
// frame-pointer walker can follow the marker's recursion on every architecture.

#include "emb_stress_marker.h"

#if TARGET_OS_OSX

#include <stdatomic.h>

#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static atomic_bool g_spinning = false;

// The marker function. The volatile local read after the recursive call keeps every frame (no tail
// call), and the loop at the bottom never blocks, so a sample always lands inside this function. The
// function defined right after it marks where it ends.
__attribute__((noinline, disable_tail_calls))
void emb_stress_marker_spin(size_t depth) {
    volatile size_t anchor = depth;
    if (depth > 0) {
        emb_stress_marker_spin(depth - 1);
    } else {
        atomic_store_explicit(&g_spinning, true, memory_order_release);
        for (;;) {
            __asm__ volatile("" ::: "memory");
        }
    }
    (void)anchor;
}

// External linkage, not static: clang defers emitting a static function until something references it,
// which could place it anywhere after its caller, while external definitions are emitted in order.
void emb_stress_marker_end(void);

__attribute__((noinline))
void emb_stress_marker_end(void) {
    __asm__ volatile("");
}

static uintptr_t strip_code_pointer(void (*fn)(void)) {
#if __has_feature(ptrauth_calls)
    return (uintptr_t)ptrauth_strip((void *)fn, ptrauth_key_function_pointer);
#else
    return (uintptr_t)fn;
#endif
}

bool emb_stress_marker_is_spinning(void) {
    return atomic_load_explicit(&g_spinning, memory_order_acquire);
}

uintptr_t emb_stress_marker_lo(void) {
    return strip_code_pointer((void (*)(void))emb_stress_marker_spin);
}

uintptr_t emb_stress_marker_hi(void) {
    return strip_code_pointer(emb_stress_marker_end);
}

#endif /* TARGET_OS_OSX */
