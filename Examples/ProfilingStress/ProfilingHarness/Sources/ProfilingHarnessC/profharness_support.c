//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#include "profharness_support.h"

#if !TARGET_OS_WATCH

#include <fcntl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// MARK: - Clock

uint64_t profharness_now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

void profharness_sleep_ns(uint64_t nanoseconds) {
    struct timespec request = {
        .tv_sec = (time_t)(nanoseconds / 1000000000ull),
        .tv_nsec = (long)(nanoseconds % 1000000000ull),
    };
    struct timespec remaining;
    while (nanosleep(&request, &remaining) != 0) {
        request = remaining;
    }
}

// MARK: - Atomics

struct profharness_atomic {
    _Atomic uint64_t value;
};

profharness_atomic_t *profharness_atomic_create(uint64_t initial) {
    profharness_atomic_t *cell = calloc(1, sizeof(*cell));
    if (cell != NULL) {
        atomic_init(&cell->value, initial);
    }
    return cell;
}

void profharness_atomic_destroy(profharness_atomic_t *cell) {
    free(cell);
}

uint64_t profharness_atomic_load(const profharness_atomic_t *cell) {
    return atomic_load_explicit(&((profharness_atomic_t *)cell)->value, memory_order_acquire);
}

void profharness_atomic_store(profharness_atomic_t *cell, uint64_t value) {
    atomic_store_explicit(&cell->value, value, memory_order_release);
}

uint64_t profharness_atomic_exchange(profharness_atomic_t *cell, uint64_t value) {
    return atomic_exchange_explicit(&cell->value, value, memory_order_acq_rel);
}

uint64_t profharness_atomic_add(profharness_atomic_t *cell, uint64_t delta) {
    return atomic_fetch_add_explicit(&cell->value, delta, memory_order_acq_rel) + delta;
}

void profharness_atomic_store_max(profharness_atomic_t *cell, uint64_t value) {
    uint64_t current = atomic_load_explicit(&cell->value, memory_order_relaxed);
    while (value > current
           && !atomic_compare_exchange_weak_explicit(&cell->value, &current, value,
                                                     memory_order_acq_rel, memory_order_relaxed)) {
    }
}

bool profharness_atomic_compare_exchange(profharness_atomic_t *cell, uint64_t expected, uint64_t desired) {
    return atomic_compare_exchange_strong_explicit(&cell->value, &expected, desired,
                                                   memory_order_acq_rel, memory_order_acquire);
}

// MARK: - Main thread

static _Atomic thread_t g_main_thread = MACH_PORT_NULL;

bool profharness_capture_main_thread(void) {
    if (!pthread_main_np()) {
        return atomic_load_explicit(&g_main_thread, memory_order_acquire) != MACH_PORT_NULL;
    }
    // pthread_mach_thread_np returns the port without adding a reference, so
    // there is nothing to deallocate.
    atomic_store_explicit(&g_main_thread, pthread_mach_thread_np(pthread_self()), memory_order_release);
    return true;
}

__attribute__((constructor))
static void profharness_support_init(void) {
    // Best effort: an image loaded on the main thread captures it here.
    (void)profharness_capture_main_thread();
}

int32_t profharness_main_thread_suspend_count(void) {
    const thread_t main_thread = atomic_load_explicit(&g_main_thread, memory_order_acquire);
    if (main_thread == MACH_PORT_NULL) {
        return -1;
    }
    thread_basic_info_data_t info;
    mach_msg_type_number_t count = THREAD_BASIC_INFO_COUNT;
    if (thread_info(main_thread, THREAD_BASIC_INFO, (thread_info_t)&info, &count) != KERN_SUCCESS) {
        return -1;
    }
    return (int32_t)info.suspend_count;
}

// MARK: - Abort guard

profharness_guard_action_t profharness_guard_decide(profharness_guard_state_t *state, uint64_t now_ns, uint64_t heartbeat,
                                                    bool watching, uint64_t abort_at_ns, uint64_t stale_ns) {
    const uint64_t gap = (state->last_tick_ns != 0 && now_ns > state->last_tick_ns) ? now_ns - state->last_tick_ns : 0;
    state->last_tick_ns = now_ns;
    if (abort_at_ns != 0) {
        // Triggered: the watchdog is writing the report and may block there; only the deadline counts.
        return now_ns >= abort_at_ns ? PROFHARNESS_GUARD_ABORT_TRIGGERED : PROFHARNESS_GUARD_WAIT;
    }
    if (!watching) {
        state->was_watching = false;
        return PROFHARNESS_GUARD_WAIT;
    }
    if (!state->was_watching || heartbeat != state->last_heartbeat || gap >= PROFHARNESS_GUARD_PROCESS_GAP_NS) {
        // Watching just began, the watchdog beat, or the whole process was suspended: start the clock again.
        state->was_watching = true;
        state->last_heartbeat = heartbeat;
        state->last_change_ns = now_ns;
        return PROFHARNESS_GUARD_WAIT;
    }
    return now_ns - state->last_change_ns >= stale_ns ? PROFHARNESS_GUARD_ABORT_HEARTBEAT : PROFHARNESS_GUARD_WAIT;
}

#define GUARD_TEXT_CAPACITY 1024

static pthread_once_t g_abort_guard_once = PTHREAD_ONCE_INIT;
static _Atomic bool g_abort_guard_armed;
static _Atomic bool g_guard_watching;
static _Atomic uint64_t g_guard_heartbeat;
static _Atomic uint64_t g_guard_abort_at_ns;
// Written by configure before watching starts (a release store of g_guard_watching publishes them),
// read only by the guard thread as it dies.
static char g_guard_marker_path[GUARD_TEXT_CAPACITY];
static char g_guard_heartbeat_line[GUARD_TEXT_CAPACITY];
static char g_guard_trigger_line[GUARD_TEXT_CAPACITY];

static void guard_write_all(int fd, const char *text, size_t length) {
    while (length > 0) {
        const ssize_t written = write(fd, text, length);
        if (written <= 0) {
            return;
        }
        text += written;
        length -= (size_t)written;
    }
}

__attribute__((noreturn)) static void guard_fire(const char *line) {
    const size_t length = strnlen(line, GUARD_TEXT_CAPACITY);
    guard_write_all(STDOUT_FILENO, line, length);
    guard_write_all(STDERR_FILENO, line, length);
    if (g_guard_marker_path[0] != '\0') {
        const int fd = open(g_guard_marker_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) {
            guard_write_all(fd, line, length);
            (void)fsync(fd);
            (void)close(fd);
        }
    }
    abort();
}

static void *abort_guard_main(void *arg) {
    (void)arg;
    (void)pthread_setname_np("com.embrace.profharness.abort-guard");
    profharness_guard_state_t state = {0};
    for (;;) {
        profharness_sleep_ns(PROFHARNESS_GUARD_TICK_NS);
        const bool watching = atomic_load_explicit(&g_guard_watching, memory_order_acquire);
        const uint64_t heartbeat = atomic_load_explicit(&g_guard_heartbeat, memory_order_acquire);
        const uint64_t abort_at = atomic_load_explicit(&g_guard_abort_at_ns, memory_order_acquire);
        switch (profharness_guard_decide(&state, profharness_now_ns(), heartbeat, watching, abort_at, PROFHARNESS_GUARD_STALE_NS)) {
        case PROFHARNESS_GUARD_WAIT:
            break;
        case PROFHARNESS_GUARD_ABORT_TRIGGERED:
            guard_fire(g_guard_trigger_line[0] != '\0' ? g_guard_trigger_line : "PROFHARNESS_DEADLOCK {\"reason\":\"deadlockReportTimedOut\"}\n");
        case PROFHARNESS_GUARD_ABORT_HEARTBEAT:
            guard_fire(g_guard_heartbeat_line[0] != '\0' ? g_guard_heartbeat_line : "PROFHARNESS_DEADLOCK {\"reason\":\"watchdogHeartbeatStopped\"}\n");
        }
    }
    return NULL;
}

static void abort_guard_create(void) {
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_t thread;
    if (pthread_create(&thread, &attributes, abort_guard_main, NULL) == 0) {
        atomic_store_explicit(&g_abort_guard_armed, true, memory_order_release);
    }
    pthread_attr_destroy(&attributes);
}

bool profharness_abort_guard_arm(void) {
    pthread_once(&g_abort_guard_once, abort_guard_create);
    return atomic_load_explicit(&g_abort_guard_armed, memory_order_acquire);
}

void profharness_abort_guard_configure(const char *marker_path, const char *heartbeat_line, const char *trigger_line) {
    (void)strlcpy(g_guard_marker_path, marker_path != NULL ? marker_path : "", sizeof(g_guard_marker_path));
    (void)strlcpy(g_guard_heartbeat_line, heartbeat_line != NULL ? heartbeat_line : "", sizeof(g_guard_heartbeat_line));
    (void)strlcpy(g_guard_trigger_line, trigger_line != NULL ? trigger_line : "", sizeof(g_guard_trigger_line));
}

void profharness_abort_guard_watch(bool watching) {
    atomic_store_explicit(&g_guard_watching, watching, memory_order_release);
}

void profharness_abort_guard_beat(void) {
    atomic_fetch_add_explicit(&g_guard_heartbeat, 1, memory_order_release);
}

void profharness_abort_guard_trigger(uint32_t delay_ms) {
    if (!atomic_load_explicit(&g_abort_guard_armed, memory_order_acquire)) {
        return;
    }
    const uint64_t at = profharness_now_ns() + (uint64_t)delay_ms * 1000000ull;
    uint64_t expected = 0;
    // The first trigger wins; a later one never postpones the abort.
    (void)atomic_compare_exchange_strong_explicit(&g_guard_abort_at_ns, &expected, at != 0 ? at : 1,
                                                  memory_order_acq_rel, memory_order_relaxed);
}

// MARK: - Burners

struct profharness_burners {
    _Atomic bool stop;
    uint32_t count;
    pthread_t threads[];
};

static void *burner_main(void *arg) {
    profharness_burners_t *burners = arg;
    (void)pthread_setname_np("com.embrace.profharness.burner");
    volatile uint64_t accumulator = 1;
    while (!atomic_load_explicit(&burners->stop, memory_order_relaxed)) {
        for (uint32_t i = 0; i < 4096; i++) {
            accumulator = accumulator * 6364136223846793005ull + 1442695040888963407ull;
        }
    }
    (void)accumulator;
    return NULL;
}

profharness_burners_t *profharness_burners_start(uint32_t count) {
    profharness_burners_t *burners = calloc(1, sizeof(*burners) + (size_t)count * sizeof(pthread_t));
    if (burners == NULL) {
        return NULL;
    }
    atomic_init(&burners->stop, false);
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_USER_INTERACTIVE, 0);
    for (uint32_t i = 0; i < count; i++) {
        if (pthread_create(&burners->threads[burners->count], &attributes, burner_main, burners) == 0) {
            burners->count++;
        }
    }
    pthread_attr_destroy(&attributes);
    if (burners->count == 0) {
        free(burners);
        return NULL;
    }
    return burners;
}

uint32_t profharness_burners_count(const profharness_burners_t *burners) {
    return burners == NULL ? 0 : burners->count;
}

void profharness_burners_stop(profharness_burners_t *burners) {
    if (burners == NULL) {
        return;
    }
    atomic_store_explicit(&burners->stop, true, memory_order_relaxed);
    for (uint32_t i = 0; i < burners->count; i++) {
        pthread_join(burners->threads[i], NULL);
    }
    free(burners);
}

#endif /* !TARGET_OS_WATCH */
