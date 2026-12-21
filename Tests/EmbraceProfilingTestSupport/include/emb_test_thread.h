//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#ifndef emb_test_thread_h
#define emb_test_thread_h

#include <TargetConditionals.h>

#if !TARGET_OS_WATCH

#include <mach/mach_types.h>
#include <pthread.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque handle to a test thread.
typedef struct emb_test_thread *emb_test_thread_t;

/// Create a thread that recurses to the given stack depth then spins.
/// The thread is running (not suspended) on return.
/// Returns NULL on failure.
emb_test_thread_t emb_test_thread_create(size_t stack_depth);

/// Returns the Mach thread port for the test thread.
thread_t emb_test_thread_get_port(emb_test_thread_t t);

/// Returns the pthread for the test thread. The test already holds it, so there is no need to look it
/// up from the port with pthread_from_mach_thread_np.
pthread_t emb_test_thread_get_pthread(emb_test_thread_t t);

/// Signal the thread to stop and wait for it to exit, then free resources. pthread_join returns
/// before the kernel has finished terminating the thread, so for a short while afterwards the port
/// can still name a live thread.
void emb_test_thread_destroy(emb_test_thread_t t);

#ifdef __cplusplus
}
#endif

#endif /* !TARGET_OS_WATCH */

#endif /* emb_test_thread_h */
