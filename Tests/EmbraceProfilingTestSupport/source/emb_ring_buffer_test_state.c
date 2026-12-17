//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#include "emb_ring_buffer_testing.h"

#if !TARGET_OS_WATCH

#include <stdatomic.h>
#include <stddef.h>

// The ring buffer's layout is private to EmbraceProfilingSampler (source/emb_profiling_internal.h),
// and this target cannot include that header. The helpers below need only the capacity, the reader
// count and the resetting flag, so they mirror the layout up to those fields. Each call first checks the mirror
// against the accessors the sampler exports (data pointer and capacity); if the private struct has
// changed, the helpers refuse (return false) rather than write to the wrong field, and the tests that
// use them fail.

// Defined in EmbraceProfilingSampler (emb_ring_buffer.h), which this target does not import.
size_t emb_ring_buffer_capacity(const struct emb_ring_buffer *buf);

struct emb_ring_buffer_mirror {
    uint8_t *data;
    size_t capacity;
    void *control;
    bool owns_resources;
    _Atomic uint32_t active_readers;
    _Atomic bool resetting;
};

static struct emb_ring_buffer_mirror *checked_mirror(struct emb_ring_buffer *buf)
{
    if (buf == NULL) {
        return NULL;
    }
    struct emb_ring_buffer_mirror *mirror = (struct emb_ring_buffer_mirror *)(void *)buf;
    if (mirror->data != emb_ring_buffer_data_for_testing(buf) ||
        mirror->capacity != emb_ring_buffer_capacity(buf) || mirror->control == NULL) {
        return NULL;
    }
    return mirror;
}

bool emb_ring_buffer_hold_reader_for_testing(struct emb_ring_buffer *buf)
{
    struct emb_ring_buffer_mirror *mirror = checked_mirror(buf);
    if (mirror == NULL) {
        return false;
    }
    atomic_fetch_add_explicit(&mirror->active_readers, 1, memory_order_seq_cst);
    return true;
}

bool emb_ring_buffer_release_reader_for_testing(struct emb_ring_buffer *buf)
{
    struct emb_ring_buffer_mirror *mirror = checked_mirror(buf);
    if (mirror == NULL) {
        return false;
    }
    atomic_fetch_sub_explicit(&mirror->active_readers, 1, memory_order_seq_cst);
    return true;
}

bool emb_ring_buffer_set_resetting_for_testing(struct emb_ring_buffer *buf, bool resetting)
{
    struct emb_ring_buffer_mirror *mirror = checked_mirror(buf);
    if (mirror == NULL) {
        return false;
    }
    atomic_store_explicit(&mirror->resetting, resetting, memory_order_seq_cst);
    return true;
}

bool emb_ring_buffer_set_capacity_for_testing(struct emb_ring_buffer *buf, size_t capacity)
{
    struct emb_ring_buffer_mirror *mirror = checked_mirror(buf);
    if (mirror == NULL || capacity == 0) {
        return false;
    }
    mirror->capacity = capacity;
    return true;
}

#endif /* !TARGET_OS_WATCH */
