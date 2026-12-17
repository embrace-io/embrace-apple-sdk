//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#ifndef emb_stress_marker_h
#define emb_stress_marker_h

#include <TargetConditionals.h>

#if TARGET_OS_OSX

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Recurse `depth` frames into the marker function, then spin there forever. Never returns.
///
/// The stress helper calls this on its main thread, which is the thread the profiler samples, so every
/// sample of a spinning helper holds `depth` return addresses and a program counter inside
/// [`emb_stress_marker_lo()`, `emb_stress_marker_hi()`). Built with frame pointers so the walker can
/// follow the chain.
void emb_stress_marker_spin(size_t depth);

/// Whether the calling thread of `emb_stress_marker_spin` has reached the bottom of its recursion.
bool emb_stress_marker_is_spinning(void);

/// The first address of the marker function.
uintptr_t emb_stress_marker_lo(void);

/// The first address after the marker function: the start of a function defined right after it.
uintptr_t emb_stress_marker_hi(void);

/// Arms `emb_stress_kill_hook`: it raises `SIGKILL` on the `hits`-th call with `point`, an
/// `emb_test_point_t` value. Call before installing the hook.
void emb_stress_kill_arm(int point, int64_t hits);

/// A kill-point hook for `emb_profiling_set_test_point_hook_for_testing`. It runs on the engine's
/// threads at the kill points, so it does only what is async-signal-safe: an atomic count, and on the
/// armed hit `SIGKILL` to the process, after which it parks the calling thread until the process is gone.
void emb_stress_kill_hook(int point);

#ifdef __cplusplus
}
#endif

#endif /* TARGET_OS_OSX */

#endif /* emb_stress_marker_h */
