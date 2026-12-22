//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// The C half of the lockStorm workload. Each step takes, at least once, the
// locks a suspended main thread is most likely to be holding when the sampler
// suspends it (README F2): malloc's, os_log's, dyld's loader lock, a pthread
// mutex and libdispatch's queue machinery. The Swift half adds ObjC message
// sends in autorelease pools, NSLock and Swift generic metadata lookups.

#include "profharness_support.h"

#if !TARGET_OS_WATCH

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <os/log.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static const size_t k_allocation_sizes[] = { 16, 48, 256, 1024, 4096, 65536, 300000 };
#define PROFHARNESS_ALLOCATION_SIZE_COUNT (sizeof(k_allocation_sizes) / sizeof(k_allocation_sizes[0]))

static pthread_mutex_t g_storm_mutex = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_storm_shared_counter;  // guarded by g_storm_mutex

static dispatch_once_t g_storm_once;
static dispatch_queue_t g_storm_queue;
static os_log_t g_storm_log;

static void storm_setup(void *context) {
    (void)context;
    g_storm_queue = dispatch_queue_create("com.embrace.profharness.storm", DISPATCH_QUEUE_SERIAL);
    g_storm_log = os_log_create("io.embrace.profharness", "lockStorm");
}

static void storm_sync_work(void *context) {
    uint64_t *value = context;
    *value += 1;
}

void profharness_lock_storm_step(uint64_t iteration) {
    dispatch_once_f(&g_storm_once, NULL, storm_setup);

    // malloc/free of varied sizes; touching the block keeps it from being
    // optimized out and dirties the pages large blocks come with.
    void *blocks[PROFHARNESS_ALLOCATION_SIZE_COUNT];
    for (size_t i = 0; i < PROFHARNESS_ALLOCATION_SIZE_COUNT; i++) {
        const size_t size = k_allocation_sizes[(i + iteration) % PROFHARNESS_ALLOCATION_SIZE_COUNT];
        blocks[i] = malloc(size);
        if (blocks[i] != NULL) {
            memset(blocks[i], (int)(iteration & 0xFF), size < 512 ? size : 512);
        }
    }
    for (size_t i = 0; i < PROFHARNESS_ALLOCATION_SIZE_COUNT; i++) {
        free(blocks[i]);
    }

    // os_log: a debug message every step (cheap when debug logging is off, but
    // it still checks the log's state), a default-level one every 64th step.
    os_log_debug(g_storm_log, "storm step %llu", (unsigned long long)iteration);
    if ((iteration & 63) == 0) {
        os_log(g_storm_log, "storm step %llu", (unsigned long long)iteration);
    }

    // dyld's loader lock, without loading anything.
    void *handle = dlopen("/usr/lib/libSystem.B.dylib", RTLD_NOLOAD | RTLD_LAZY);
    if (handle != NULL) {
        dlclose(handle);
    }

    pthread_mutex_lock(&g_storm_mutex);
    g_storm_shared_counter += iteration;
    pthread_mutex_unlock(&g_storm_mutex);

    uint64_t value = iteration;
    dispatch_sync_f(g_storm_queue, &value, storm_sync_work);
}

#endif /* !TARGET_OS_WATCH */
