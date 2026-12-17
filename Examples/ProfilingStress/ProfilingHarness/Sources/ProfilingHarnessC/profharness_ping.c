//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#include "profharness_support.h"

#if !TARGET_OS_WATCH

#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <unistd.h>

// The watchdog's ping channel (profharness_support.h explains why it is a pipe and not a CFRunLoopSource
// signal).

struct profharness_ping {
    int read_fd;
    int write_fd;
    dispatch_source_t source;
    _Atomic uint64_t pending;
    _Atomic uint64_t sent;
    _Atomic uint64_t answered;
    _Atomic uint64_t send_failures;
    _Atomic uint64_t max_latency_ns;
    _Atomic uint64_t histogram[PROFHARNESS_LATENCY_BUCKETS];
};

int32_t profharness_latency_bucket(uint64_t nanoseconds) {
    const uint64_t milliseconds = nanoseconds / 1000000ull;
    if (milliseconds == 0) {
        return 0;
    }
    const int32_t bucket = 64 - __builtin_clzll(milliseconds);
    return bucket < PROFHARNESS_LATENCY_BUCKETS - 1 ? bucket : PROFHARNESS_LATENCY_BUCKETS - 1;
}

// On the main thread, from the main queue, when ping bytes are waiting in the pipe.
static void ping_answer(void *context) {
    profharness_ping_t *ping = context;
    const uint64_t now = profharness_now_ns();
    char drain[64];
    while (read(ping->read_fd, drain, sizeof(drain)) > 0) {
    }
    const uint64_t sent = atomic_exchange_explicit(&ping->pending, 0, memory_order_acq_rel);
    if (sent == 0 || now < sent) {
        return;  // a withdrawn send, or nothing pending
    }
    const uint64_t latency = now - sent;
    atomic_fetch_add_explicit(&ping->answered, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&ping->histogram[profharness_latency_bucket(latency)], 1, memory_order_relaxed);
    uint64_t current = atomic_load_explicit(&ping->max_latency_ns, memory_order_relaxed);
    while (latency > current
           && !atomic_compare_exchange_weak_explicit(&ping->max_latency_ns, &current, latency,
                                                     memory_order_relaxed, memory_order_relaxed)) {
    }
}

// After the source is cancelled, so no answer can run any more.
static void ping_cancelled(void *context) {
    profharness_ping_t *ping = context;
    (void)close(ping->read_fd);
    (void)close(ping->write_fd);
    dispatch_release(ping->source);
    free(ping);
}

static bool set_flags(int fd) {
    const int status = fcntl(fd, F_GETFL);
    return status >= 0 && fcntl(fd, F_SETFL, status | O_NONBLOCK) == 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0;
}

profharness_ping_t *profharness_ping_create(void) {
    profharness_ping_t *ping = calloc(1, sizeof(*ping));
    if (ping == NULL) {
        return NULL;
    }
    int fds[2];
    if (pipe(fds) != 0) {
        free(ping);
        return NULL;
    }
    ping->read_fd = fds[0];
    ping->write_fd = fds[1];
    if (!set_flags(ping->read_fd) || !set_flags(ping->write_fd)) {
        (void)close(ping->read_fd);
        (void)close(ping->write_fd);
        free(ping);
        return NULL;
    }
    ping->source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)ping->read_fd, 0, dispatch_get_main_queue());
    if (ping->source == NULL) {
        (void)close(ping->read_fd);
        (void)close(ping->write_fd);
        free(ping);
        return NULL;
    }
    dispatch_set_context(ping->source, ping);
    dispatch_source_set_event_handler_f(ping->source, ping_answer);
    dispatch_source_set_cancel_handler_f(ping->source, ping_cancelled);
    dispatch_resume(ping->source);
    return ping;
}

uint64_t profharness_ping_pending(const profharness_ping_t *ping) {
    if (ping == NULL) {
        return 0;
    }
    return atomic_load_explicit(&((profharness_ping_t *)ping)->pending, memory_order_acquire);
}

int32_t profharness_ping_send(profharness_ping_t *ping, uint64_t now_ns) {
    if (ping == NULL) {
        return EBADF;
    }
    uint64_t stamp = now_ns != 0 ? now_ns : 1;
    // Pending first, so an answer that runs before write returns finds it.
    atomic_store_explicit(&ping->pending, stamp, memory_order_release);
    atomic_fetch_add_explicit(&ping->sent, 1, memory_order_relaxed);
    static const char byte = 'p';
    ssize_t written;
    do {
        written = write(ping->write_fd, &byte, 1);
    } while (written < 0 && errno == EINTR);
    if (written == 1 || (written < 0 && errno == EAGAIN)) {
        // EAGAIN: the pipe is full of pings the main thread has not drained yet; the next drain answers this one.
        return 0;
    }
    const int32_t error = written < 0 ? errno : EIO;
    // The write failed: withdraw the ping rather than leave it to look like a stall.
    (void)atomic_compare_exchange_strong_explicit(&ping->pending, &stamp, 0, memory_order_acq_rel, memory_order_relaxed);
    atomic_fetch_add_explicit(&ping->send_failures, 1, memory_order_relaxed);
    return error;
}

void profharness_ping_stats(const profharness_ping_t *ping, profharness_ping_stats_t *out) {
    *out = (profharness_ping_stats_t){0};
    if (ping == NULL) {
        return;
    }
    profharness_ping_t *cell = (profharness_ping_t *)ping;
    out->sent = atomic_load_explicit(&cell->sent, memory_order_relaxed);
    out->answered = atomic_load_explicit(&cell->answered, memory_order_relaxed);
    out->send_failures = atomic_load_explicit(&cell->send_failures, memory_order_relaxed);
    out->max_latency_ns = atomic_load_explicit(&cell->max_latency_ns, memory_order_relaxed);
    for (int i = 0; i < PROFHARNESS_LATENCY_BUCKETS; i++) {
        out->histogram[i] = atomic_load_explicit(&cell->histogram[i], memory_order_relaxed);
    }
}

void profharness_ping_destroy(profharness_ping_t *ping) {
    if (ping == NULL) {
        return;
    }
    // Frees the channel from the cancel handler, once no answer can run.
    dispatch_source_cancel(ping->source);
}

#endif /* !TARGET_OS_WATCH */
