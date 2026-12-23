//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// The marker functions. This target is built with -fno-omit-frame-pointer,
// -mno-omit-leaf-frame-pointer and -fno-optimize-sibling-calls (Package.swift),
// so each marker pushes a frame record and neither calls nor is called through
// a tail call. Both live in their own section, so the stack-quality check can
// match a frame by address range: a frame is in a marker exactly when its
// address is in that section, whatever the symbol table says.

#include "profharness.h"
#include "profharness_support.h"

#if !TARGET_OS_WATCH

#include <dlfcn.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <stdatomic.h>
#include <time.h>

#define PROFHARNESS_MARKER_SEGMENT "__TEXT"
#define PROFHARNESS_MARKER_SECTION "__profh_marker"
#define PROFHARNESS_MARKER_ATTRIBUTES \
    __attribute__((noinline, used, section(PROFHARNESS_MARKER_SEGMENT "," PROFHARNESS_MARKER_SECTION ",regular,pure_instructions")))

static _Atomic uint64_t g_spin_ns;
static _Atomic uint64_t g_spin_calls;
static _Atomic uint64_t g_leaf_ns;
static _Atomic uint64_t g_leaf_calls;

// Iterations of pure arithmetic between clock reads. The clock read is a call
// into libsystem that pushes no frame record, so a sample landing in it sees
// the marker's caller instead of the marker; reading it rarely keeps that
// share of samples near zero (one read per few microseconds of spinning).
#define PROFHARNESS_SPIN_ITERATIONS 512

// Spins until the monotonic clock passes `deadline_ns`. Inlined into each
// marker, so the spinning instructions are the marker's own.
#define PROFHARNESS_SPIN_UNTIL(deadline_ns)                                   \
    do {                                                                      \
        volatile uint64_t accumulator = 0;                                    \
        while (clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) < (deadline_ns)) {  \
            for (uint32_t i = 0; i < PROFHARNESS_SPIN_ITERATIONS; i++) {      \
                accumulator = accumulator * 31u + i;                          \
            }                                                                 \
        }                                                                     \
        (void)accumulator;                                                    \
    } while (0)

PROFHARNESS_MARKER_ATTRIBUTES
void profharness_marker_spin(uint32_t milliseconds) {
    const uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    const uint64_t deadline = start + (uint64_t)milliseconds * 1000000ull;
    PROFHARNESS_SPIN_UNTIL(deadline);
    const uint64_t elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start;
    atomic_fetch_add_explicit(&g_spin_ns, elapsed, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_spin_calls, 1, memory_order_relaxed);
}

PROFHARNESS_MARKER_ATTRIBUTES
void profharness_marker_leaf(uint32_t microseconds) {
    const uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    const uint64_t deadline = start + (uint64_t)microseconds * 1000ull;
    PROFHARNESS_SPIN_UNTIL(deadline);
    const uint64_t elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start;
    atomic_fetch_add_explicit(&g_leaf_ns, elapsed, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_leaf_calls, 1, memory_order_relaxed);
}

// Runs `iterations` of the same arithmetic as the spin, with no deadline: the
// work, not the clock, sets its length, so a suspension in the middle makes
// the call longer by as long as the thread was off the CPU. The clock is read
// only at the start and the end, for the duty cycle, which counts it as leaf
// time.
PROFHARNESS_MARKER_ATTRIBUTES
void profharness_marker_work(uint64_t iterations) {
    const uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    volatile uint64_t accumulator = 0;
    for (uint64_t i = 0; i < iterations; i++) {
        accumulator = accumulator * 31u + i;
    }
    (void)accumulator;
    const uint64_t elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start;
    atomic_fetch_add_explicit(&g_leaf_ns, elapsed, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_leaf_calls, 1, memory_order_relaxed);
}

void profharness_marker_totals(profharness_marker_totals_t *out) {
    if (out == NULL) {
        return;
    }
    out->spin_ns = atomic_load_explicit(&g_spin_ns, memory_order_relaxed);
    out->spin_calls = atomic_load_explicit(&g_spin_calls, memory_order_relaxed);
    out->leaf_ns = atomic_load_explicit(&g_leaf_ns, memory_order_relaxed);
    out->leaf_calls = atomic_load_explicit(&g_leaf_calls, memory_order_relaxed);
}

bool profharness_marker_range(uintptr_t *start, uintptr_t *end) {
    if (start == NULL || end == NULL) {
        return false;
    }
    Dl_info info;
    if (dladdr((const void *)&profharness_marker_spin, &info) == 0 || info.dli_fbase == NULL) {
        return false;
    }
    unsigned long size = 0;
    const uint8_t *data = getsectiondata((const struct mach_header_64 *)info.dli_fbase,
                                         PROFHARNESS_MARKER_SEGMENT, PROFHARNESS_MARKER_SECTION, &size);
    if (data == NULL || size == 0) {
        return false;
    }
    *start = (uintptr_t)data;
    *end = (uintptr_t)data + size;
    return true;
}

#endif /* !TARGET_OS_WATCH */
