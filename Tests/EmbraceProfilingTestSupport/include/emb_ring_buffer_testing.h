//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#ifndef emb_ring_buffer_testing_h
#define emb_ring_buffer_testing_h

#include <TargetConditionals.h>

#if !TARGET_OS_WATCH

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------------------------------------------------------------------------
// TEST-ONLY APIs
//
// These functions are defined in EmbraceProfilingSampler (emb_ring_buffer.c and
// emb_profile_store.c). The ring buffer and the store are opaque outside that module;
// these give tests the few internals they check. Do NOT call them from production code.
//
// The handles are spelled as struct pointers so this header needs nothing from
// EmbraceProfilingSampler: `struct emb_ring_buffer *` is `emb_ring_buffer_t *`, and
// `struct emb_profile_store *` is `emb_profile_store_t *` (both are OpaquePointer in Swift).
// ---------------------------------------------------------------------------

struct emb_ring_buffer;
struct emb_profile_store;

/// TEST-ONLY: The start of the buffer's double-mapped data region (2 × capacity bytes, the upper half
/// aliasing the lower). NULL if buf is NULL.
uint8_t *emb_ring_buffer_data_for_testing(struct emb_ring_buffer *buf);

/// TEST-ONLY: The writer's seqlock counter (next_seq in the control block). 0 if buf is NULL.
uint64_t emb_ring_buffer_next_seq_for_testing(const struct emb_ring_buffer *buf);

/// TEST-ONLY: Overwrite write_pos in the control block, to simulate a corrupt control block.
/// No-op if buf is NULL.
void emb_ring_buffer_set_write_pos_for_testing(struct emb_ring_buffer *buf, uint64_t write_pos);

/// TEST-ONLY kill points (DECISIONS TS-8). The values mirror the sampler's private
/// `emb_test_point_t` (emb_profiling_internal.h); keep the two the same.
typedef enum {
    /// emb_ring_buffer_write: the eviction is published (oldest_pos), the new record not yet started.
    EMB_TEST_POINT_RING_AFTER_EVICTION = 1,
    /// emb_ring_buffer_write: the record is copied and sealed, write_pos not yet advanced.
    EMB_TEST_POINT_RING_BEFORE_PUBLISH = 2,
    /// The store's version write (finalize, and the test-only reset): the metadata page is writable,
    /// format_version not yet stored.
    EMB_TEST_POINT_STORE_VERSION_UNPROTECTED = 3,
} emb_test_point_t;

/// TEST-ONLY: Install `hook`, called with an `emb_test_point_t` value at every kill point on whatever
/// thread reaches it (the sampler's worker for the ring points, the finalizing caller for the store
/// point), or pass NULL to remove it. None is reached while the main thread is suspended, but the ring
/// points run on the sampler's hot path: keep the hook short and async-signal-safe. A hook that kills
/// the process must not return afterwards: SIGKILL sent to itself is not immediate, and other threads keep
/// running, so send it with `kill(getpid(), SIGKILL)` and park the thread in `pause()` (DECISIONS.md
/// TS-8). The ring-after-eviction point fires on every write, whether or not anything was evicted.
/// Defined in emb_ring_buffer.c.
void emb_profiling_set_test_point_hook_for_testing(void (*hook)(int point));

// ---------------------------------------------------------------------------
// TEST-ONLY state helpers, defined in this test-support target (emb_ring_buffer_test_state.c), not in
// EmbraceProfilingSampler. They reach the ring buffer's reader count and resetting flag through a
// mirror of its private layout, checked on every call against the data pointer and capacity the
// sampler exports; each returns false, changing nothing, if that check fails or buf is NULL.
// ---------------------------------------------------------------------------

/// TEST-ONLY: Count one more reader inside the buffer, as `emb_ring_buffer_read_range` does while it
/// runs, so a test can hold a reader in place deterministically. Pair with
/// `emb_ring_buffer_release_reader_for_testing`.
bool emb_ring_buffer_hold_reader_for_testing(struct emb_ring_buffer *buf);

/// TEST-ONLY: Undo one `emb_ring_buffer_hold_reader_for_testing`.
bool emb_ring_buffer_release_reader_for_testing(struct emb_ring_buffer *buf);

/// TEST-ONLY: Set or clear the flag `emb_ring_buffer_reset` holds while it clears the buffer, so a test
/// can read as if a reset were in progress. Clear it again before the test ends.
bool emb_ring_buffer_set_resetting_for_testing(struct emb_ring_buffer *buf, bool resetting);

/// TEST-ONLY: Overwrite the buffer's recorded capacity, so a test can make a record "too large" for a
/// ring on a platform whose pages (16 KB on arm64) are bigger than the largest record the sampler
/// writes. The mapping is not changed, so a smaller value only shrinks the usable window. Restore the
/// original capacity (read it with `emb_ring_buffer_capacity` first) before the buffer is destroyed or
/// anything else uses it, and only while no sampler or reader is using the buffer.
bool emb_ring_buffer_set_capacity_for_testing(struct emb_ring_buffer *buf, size_t capacity);

/// TEST-ONLY: Clear the store's buffer for reuse within the same process, reusing the same file.
/// Transactional: format_version → 0, memset the data region + reset positions, format_version → 1.
/// A crash mid-reset leaves version 0 so recovery disregards the half-cleared file. Returns false if a
/// concurrent reader blocked the reset (the file is left intact and valid). The engine never calls
/// this: a file-backed start always creates a new file. NOT async-safe.
bool emb_profile_store_reset(struct emb_profile_store *store);

#ifdef __cplusplus
}
#endif

#endif /* !TARGET_OS_WATCH */

#endif /* emb_ring_buffer_testing_h */
