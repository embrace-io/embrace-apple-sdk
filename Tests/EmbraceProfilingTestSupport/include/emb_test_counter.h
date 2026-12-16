//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#ifndef emb_test_counter_h
#define emb_test_counter_h

#include <TargetConditionals.h>

#if !TARGET_OS_WATCH

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// A process-wide atomic counter for test callbacks that the sampler's worker runs while it has the
/// target thread suspended. It is lock-free and does not allocate, so a callback may bump it there,
/// and the test thread may read it while the worker is still running. Swift globals cannot do either.
void emb_test_counter_reset(void);

/// Add one to the counter.
void emb_test_counter_increment(void);

/// The counter's current value.
int64_t emb_test_counter_get(void);

#ifdef __cplusplus
}
#endif

#endif /* !TARGET_OS_WATCH */

#endif /* emb_test_counter_h */
