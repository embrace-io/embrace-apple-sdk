//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#include "emb_ring_buffer.h"

#if !TARGET_OS_WATCH

#include "emb_profiling_internal.h"

#include <mach/mach.h>
#include <mach/vm_map.h>
#include <os/log.h>
#include <stdlib.h>
#include <string.h>

// mach_vm_* functions are macOS-only; on iOS/tvOS we use vm_* equivalents
#if TARGET_OS_OSX
#include <mach/mach_vm.h>
typedef mach_vm_address_t emb_vm_address_t;
typedef mach_vm_size_t emb_vm_size_t;
#define emb_vm_allocate mach_vm_allocate
#define emb_vm_remap mach_vm_remap
#define emb_vm_deallocate mach_vm_deallocate
#else
typedef vm_address_t emb_vm_address_t;
typedef vm_size_t emb_vm_size_t;
#define emb_vm_allocate vm_allocate
#define emb_vm_remap vm_remap
#define emb_vm_deallocate vm_deallocate
#endif

// Internal write header with atomic seq for the seqlock protocol.
// Layout-compatible with the public emb_ring_record_header_t.
typedef struct {
    _Atomic uint32_t seq;
    uint16_t frame_count;
    uint8_t  thread_state;
    uint8_t  flags;
    uint64_t timestamp_ns;
} emb_ring_write_header_t;

_Static_assert(sizeof(emb_ring_write_header_t) == sizeof(emb_ring_record_header_t),
               "write header must match public header layout");
_Static_assert(_Alignof(emb_ring_write_header_t) == _Alignof(emb_ring_record_header_t),
               "write header alignment must match public header");
_Static_assert(offsetof(emb_ring_write_header_t, seq) == offsetof(emb_ring_record_header_t, seq),
               "seq offset mismatch");
_Static_assert(offsetof(emb_ring_write_header_t, frame_count) == offsetof(emb_ring_record_header_t, frame_count),
               "frame_count offset mismatch");
_Static_assert(offsetof(emb_ring_write_header_t, thread_state) == offsetof(emb_ring_record_header_t, thread_state),
               "thread_state offset mismatch");
_Static_assert(offsetof(emb_ring_write_header_t, flags) == offsetof(emb_ring_record_header_t, flags),
               "flags offset mismatch");
_Static_assert(offsetof(emb_ring_write_header_t, timestamp_ns) == offsetof(emb_ring_record_header_t, timestamp_ns),
               "timestamp_ns offset mismatch");

static const size_t header_size = sizeof(emb_ring_record_header_t);
static const size_t frame_size = sizeof(uintptr_t);

/// Calculate the size of a record with the given number of frames.
/// This will work out to the header size + 8 bytes per frame.
static inline size_t record_size(size_t frame_count)
{
    return header_size + frame_size * frame_count;
}

static size_t round_size_up_to_page_boundary(size_t size)
{
    size_t page = vm_page_size;
    return (size + page - 1) & ~(page - 1);
}

emb_ring_buffer_t *emb_ring_buffer_create(size_t capacity_bytes, kern_return_t *kr_out)
{
    kern_return_t kr_dummy;
    if (kr_out == NULL) { kr_out = &kr_dummy; }
    *kr_out = KERN_SUCCESS;

    const size_t capacity = round_size_up_to_page_boundary(capacity_bytes);
    if (capacity == 0) {
        *kr_out = KERN_INVALID_ARGUMENT;
        return NULL;
    }

    // Allocate a contiguous virtual region of 2 * capacity.
    // The second half will be remapped to alias the first half's physical pages,
    // so writes past the end of the first half seamlessly wrap around.
    const emb_vm_size_t half = (emb_vm_size_t)capacity;
    const emb_vm_size_t region_size = half * 2;

    bool remap_succeeded = false;

    emb_vm_address_t region = 0;
    kern_return_t kr = emb_vm_allocate(mach_task_self(),
                                       &region,
                                       region_size,
                                       VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS) {
        *kr_out = kr;
        return NULL;
    }

    // Remap the first half's physical pages over the second half.
    // copy = false so both halves share the same physical pages rather than
    // getting an independent copy.
    emb_vm_address_t second_half = region + half;
    vm_prot_t cur_prot = VM_PROT_NONE;
    vm_prot_t max_prot = VM_PROT_NONE;

    kr = emb_vm_remap(mach_task_self(),
                      &second_half,
                      half,
                      0,                                   // alignment mask
                      VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                      mach_task_self(),
                      region,                              // source = first half
                      false,                               // copy
                      &cur_prot,
                      &max_prot,
                      VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) {
        *kr_out = kr;
        goto fail;
    }

    remap_succeeded = true;

    // Sanity-check: with VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE this branch is
    // unreachable — the kernel must place the mapping at the requested address.
    if (second_half != region + half) {
        *kr_out = KERN_FAILURE;
        goto fail;
    }

    emb_ring_buffer_t *buf = calloc(1, sizeof(*buf));
    if (buf == NULL) {
        *kr_out = KERN_RESOURCE_SHORTAGE;
        goto fail;
    }

    // In-memory buffers own a heap-allocated control block. (File-backed buffers
    // attach a mapped footer control block instead — see emb_profile_store_create.)
    emb_ring_control_t *control = calloc(1, sizeof(*control));
    if (control == NULL) {
        free(buf);
        *kr_out = KERN_RESOURCE_SHORTAGE;
        goto fail;
    }

    buf->data           = (uint8_t *)region;
    buf->capacity       = capacity;
    buf->control        = control;
    buf->owns_resources = true;
    buf->control->next_seq   = 0;
    atomic_store_explicit(&buf->control->write_pos,    0, memory_order_relaxed);
    atomic_store_explicit(&buf->control->oldest_pos,   0, memory_order_relaxed);
    atomic_store_explicit(&buf->control->status_flags, 0, memory_order_relaxed);
    atomic_store_explicit(&buf->active_readers, 0, memory_order_relaxed);
    atomic_store_explicit(&buf->resetting, false, memory_order_relaxed);

    return buf;

fail:
    if (remap_succeeded) {
        // After vm_remap with VM_FLAGS_OVERWRITE the region may have been split
        // into two VM map entries. Deallocate each half independently.
        emb_vm_deallocate(mach_task_self(), region,        half);
        emb_vm_deallocate(mach_task_self(), region + half, half);
    } else {
        // vm_remap failed. VM_FLAGS_OVERWRITE may have already torn out the
        // second half before failing, so we can only safely free the first half.
        // The second half is either still part of the original allocation (and
        // this covers it) or already gone.
        // Note: vm_deallocate on XNU handles partially-mapped ranges gracefully,
        // so passing the full region_size is safe even if parts are already gone.
        emb_vm_deallocate(mach_task_self(), region, region_size);
    }
    return NULL;
}

emb_ring_buffer_t *emb_ring_buffer_attach(uint8_t *data, size_t capacity, emb_ring_control_t *control)
{
    if (data == NULL || control == NULL || capacity == 0) {
        return NULL;
    }
    emb_ring_buffer_t *buf = calloc(1, sizeof(*buf));
    if (buf == NULL) {
        return NULL;
    }
    buf->data           = data;
    buf->capacity       = capacity;
    buf->control        = control;          // caller-owned (mapped footer or anon)
    buf->owns_resources = false;            // store owns data + control; destroy frees only the wrapper
    atomic_store_explicit(&buf->active_readers, 0, memory_order_relaxed);
    atomic_store_explicit(&buf->resetting, false, memory_order_relaxed);
    // Deliberately does NOT touch *control — the caller sets the positions.
    return buf;
}

void emb_ring_buffer_destroy(emb_ring_buffer_t *buf)
{
    if (buf == NULL) {
        return;
    }
    // For in-memory buffers we own the VM region and the heap control block.
    // For file-backed buffers (owns_resources == false) the store owns the mapping
    // and the mapped control block, so we must not free them here.
    if (buf->owns_resources) {
        // Deallocate the full 2 × capacity virtual region (both the original
        // allocation and the remap share the same address range).
        emb_vm_deallocate(mach_task_self(),
                          (emb_vm_address_t)buf->data,
                          (emb_vm_size_t)buf->capacity * 2);
        free(buf->control);
    }
    free(buf);
}

bool emb_ring_buffer_reset(emb_ring_buffer_t *buf)
{
    if (buf == NULL) {
        return false;
    }

    // Dekker-style mutual exclusion with read_range:
    // Both sides use seq_cst on their respective flag/counter to prevent
    // ARM64 store-buffer reordering (the classic two-flag pattern).
    atomic_store_explicit(&buf->resetting, true, memory_order_seq_cst);

    if (atomic_load_explicit(&buf->active_readers, memory_order_seq_cst) > 0) {
        atomic_store_explicit(&buf->resetting, false, memory_order_seq_cst);
        return false;
    }

    memset(buf->data, 0, buf->capacity);
    buf->control->next_seq = 0;
    atomic_store_explicit(&buf->control->write_pos, 0, memory_order_release);
    atomic_store_explicit(&buf->control->oldest_pos, 0, memory_order_release);

    atomic_store_explicit(&buf->resetting, false, memory_order_seq_cst);
    return true;
}

size_t emb_ring_buffer_capacity(const emb_ring_buffer_t *buf)
{
    if (buf == NULL) {
        return 0;
    }
    return buf->capacity;
}

emb_ring_write_status_t emb_ring_buffer_write(emb_ring_buffer_t *buf,
                                               uint64_t timestamp_ns,
                                               const uintptr_t *frames,
                                               size_t frame_count,
                                               uint8_t thread_state,
                                               uint8_t flags)
{
    if (buf == NULL || (frames == NULL && frame_count > 0)) {
        return EMB_RING_WRITE_BAD_ARGS;
    }

    // frame_count is stored as uint16 in the record header (16-byte layout), so reject
    // anything that would truncate. The recovery scanner's invariants (no committed
    // record has frame_count == 0 or > EMB_MAX_STACK_FRAMES) are guaranteed at the
    // *sampler* — the sole writer of persisted/file-backed buffers, which only writes
    // when frame_count > 0 and clamps max_frames <= EMB_MAX_STACK_FRAMES. This generic
    // ring buffer stays general-purpose (0-frame records remain valid for in-memory use).
    if (frame_count > UINT16_MAX) {
        return EMB_RING_WRITE_BAD_ARGS;
    }

    // Record size for the requested frame count.
    size_t record_size_needed = record_size(frame_count);

    // A single record must fit within the buffer capacity.
    if (record_size_needed > buf->capacity) {
        return EMB_RING_WRITE_RECORD_TOO_LARGE;
    }

    // Current write position (monotonically increasing byte offset).
    uint64_t write_pos = atomic_load_explicit(&buf->control->write_pos, memory_order_relaxed);
    // relaxed: the writer is the only thread that advances oldest_pos, so no
    // synchronisation is needed here — we only need our own prior stores.
    uint64_t oldest_pos = atomic_load_explicit(&buf->control->oldest_pos, memory_order_relaxed);

    // Evict old records that would be overlapped by this write.
    // The loop condition: oldest_pos + capacity < write_pos + record_size
    // This means the oldest record would be overwritten.
    bool corruption_detected = false;
    while (oldest_pos + buf->capacity < write_pos + record_size_needed) {
        // Read the header of the oldest record to determine its size.
        // Safe: we're the single writer and this is our own committed record.
        size_t offset = oldest_pos % buf->capacity;
        emb_ring_write_header_t *old_header = (emb_ring_write_header_t *)(buf->data + offset);
        size_t old_frame_count = old_header->frame_count;
        size_t old_record_size = record_size(old_frame_count);

        // Guard against corrupted headers (e.g. bit flip, stale VM page).
        // A valid record is always <= capacity (enforced by the write path).
        // On corruption, evict everything to prevent cascading garbage reads.
        if (old_record_size > buf->capacity) {
            oldest_pos = write_pos;
            atomic_store_explicit(&buf->control->oldest_pos, oldest_pos, memory_order_release);
            corruption_detected = true;
            break;
        }

        // Advance oldest_pos past this record.
        oldest_pos += old_record_size;

        // Publish the new oldest_pos.
        atomic_store_explicit(&buf->control->oldest_pos, oldest_pos, memory_order_release);
    }

    if (corruption_detected) {
        return EMB_RING_WRITE_CORRUPTION_DETECTED;
    }

    // Full barrier: ensures the oldest_pos advance(s) above are globally visible
    // before the data writes below. Without this, ARM64's weak ordering allows
    // subsequent stores (the memcpy into evicted space) to become visible to
    // readers before the oldest_pos release store, causing undetectable torn reads
    // for readers that use oldest_pos to guard against eviction.
    //
    // Concrete failure without this fence:
    //   Writer                           Reader
    //   ------                           ------
    //   memcpy(new data over old)        load oldest_pos → sees OLD value
    //   store(oldest_pos, release)       read header at old position → TORN
    //
    // ARM64 allows the memcpy stores to become globally visible before the
    // release store to oldest_pos. The reader sees oldest_pos unchanged,
    // concludes its position is safe, but the data has already been
    // overwritten. The seq_cst fence closes this window.
    atomic_thread_fence(memory_order_seq_cst);

    // TEST-ONLY kill point: the eviction above is published, nothing of the new record is written. A
    // process killed here leaves a file whose committed span lost the evicted records and does not
    // include this one.
    emb_run_test_point_hook(EMB_TEST_POINT_RING_AFTER_EVICTION);

    // Now that space is guaranteed, mark the record as "writing" via seqlock.
    //
    // NOTE: The seqlock (odd seq = writing, even seq = stable) is an advisory
    // defence-in-depth mechanism. Primary read correctness comes from the
    // oldest_pos protocol in emb_ring_buffer_read_range, which checks whether
    // the writer has evicted the reader's position. The seq field provides an
    // additional signal that readers can use to detect a mid-write record, but
    // the read path does NOT rely on a full seqlock acquire/release handshake
    // for data consistency.
    size_t offset = write_pos % buf->capacity;
    emb_ring_write_header_t *header = (emb_ring_write_header_t *)(buf->data + offset);

    // Set seq to odd (writing). A release store orders the writer's EARLIER
    // stores before it; it does NOT stop the frame and header writes that follow
    // from becoming visible first, so a reader can see new data under an even
    // seq. That is why the seqlock is advisory only: read correctness rests on
    // oldest_pos (the eviction above, published before the data by the seq_cst
    // fence) and on the reader re-checking oldest_pos after an acquire fence.
    atomic_store_explicit(&header->seq, (uint32_t)(buf->control->next_seq | 1), memory_order_release);

    // Copy frame data into the buffer.
    uintptr_t *dest_frames = (uintptr_t *)(header + 1);
    memcpy(dest_frames, frames, frame_count * sizeof(*dest_frames));

    // Write the header fields (frame_count, thread_state, flags, timestamp).
    header->frame_count = (uint16_t)frame_count;
    header->thread_state = thread_state;
    header->flags = flags;
    header->timestamp_ns = timestamp_ns;

    // Seal the seqlock (transition to even = stable).
    atomic_store_explicit(&header->seq, (uint32_t)buf->control->next_seq, memory_order_release);

    // TEST-ONLY kill point: the record is complete and sealed but lies past write_pos, so a process
    // killed here leaves it outside the committed span (PROFILING-DISK-FORMAT.md section 6).
    emb_run_test_point_hook(EMB_TEST_POINT_RING_BEFORE_PUBLISH);

    // Advance write_pos by the actual record size.
    atomic_store_explicit(&buf->control->write_pos, write_pos + record_size(frame_count), memory_order_release);

    // Increment the seqlock counter for the next write.
    buf->control->next_seq += 2;

    return EMB_RING_WRITE_OK;
}

/// Read a record header directly from the live ring buffer at the given
/// absolute position. The double-mapping guarantees contiguous access.
static inline emb_ring_record_header_t read_live_header(emb_ring_buffer_t *buf,
                                                         uint64_t absolute_pos) {
    size_t offset = (size_t)(absolute_pos % buf->capacity);
    const emb_ring_write_header_t *whdr =
        (const emb_ring_write_header_t *)(buf->data + offset);
    emb_ring_record_header_t hdr;
    hdr.seq          = atomic_load_explicit(&whdr->seq, memory_order_acquire);
    hdr.frame_count  = whdr->frame_count;
    hdr.thread_state = whdr->thread_state;
    hdr.flags        = whdr->flags;
    hdr.timestamp_ns = whdr->timestamp_ns;
    return hdr;
}

emb_ring_read_result_t emb_ring_buffer_read_range(emb_ring_buffer_t *buf,
                                                   uint64_t start_ns,
                                                   uint64_t end_ns,
                                                   uint8_t *output,
                                                   size_t output_size)
{
    emb_ring_read_result_t result = {0};
    result.status = EMB_RING_READ_OK;

    if (buf == NULL || output == NULL || output_size == 0) {
        result.status = EMB_RING_READ_BAD_ARGS;
        return result;
    }

    // Track active readers so emb_ring_buffer_reset can detect concurrent use.
    atomic_fetch_add_explicit(&buf->active_readers, 1, memory_order_seq_cst);

    // Dekker-style check: after incrementing active_readers (seq_cst),
    // check if a reset is in progress. The seq_cst on both sides prevents
    // ARM64 store-buffer reordering that could let both sides miss each other.
    if (atomic_load_explicit(&buf->resetting, memory_order_seq_cst)) {
        atomic_fetch_sub_explicit(&buf->active_readers, 1, memory_order_release);
        result.status = EMB_RING_READ_RESETTING;
        return result;
    }

    // Snapshot the occupied region boundaries: write_pos FIRST, then oldest_pos.
    //
    // The writer publishes each eviction (oldest_pos) before the write_pos that follows it. Loading
    // oldest_pos first would let one write land between the two loads, pairing a stale oldest_pos
    // with a fresh write_pos whose eviction it has not seen: write_pos - oldest_pos then exceeds the
    // capacity on a perfectly healthy buffer. Loading write_pos first (acquire) synchronizes with the
    // writer's release store of it, so the evictions that made room for it happen-before our
    // oldest_pos load, which therefore returns them or something newer. With this order,
    // write_pos - oldest_pos <= capacity always holds for a healthy buffer, and a larger span is
    // real corruption of the control block.
    const uint64_t write_pos = atomic_load_explicit(&buf->control->write_pos, memory_order_acquire);
    uint64_t oldest_pos = atomic_load_explicit(&buf->control->oldest_pos, memory_order_acquire);

    // oldest_pos can pass our write_pos snapshot only if the writer wrapped a whole capacity between
    // the two loads, so treat that, like a genuinely empty buffer, as nothing to read.
    if (oldest_pos >= write_pos) {
        atomic_fetch_sub_explicit(&buf->active_readers, 1, memory_order_release);
        result.status = EMB_RING_READ_EMPTY;
        return result;
    }

    const uint64_t total_data = write_pos - oldest_pos;
    if (total_data > buf->capacity) {
        atomic_fetch_sub_explicit(&buf->active_readers, 1, memory_order_release);
        result.status = EMB_RING_READ_CORRUPT;
        return result;
    }

    // ========================================================================
    // Phase 1: Scan live buffer headers to find the byte range to copy.
    //
    // THREE CHECKS (not the engine's four concurrency layers; this is all inside the ring protocol):
    //
    // 1. PRIMARY (write_pos): scan_pos never advances past write_pos. This
    //    prevents reading uncommitted records. The record_size > (write_pos -
    //    scan_pos) check catches corrupted frame_count values that would
    //    extend past committed data.
    //
    // 2. EVICTION SAFETY (oldest_pos + seq_cst fence): Before and after
    //    reading each header, we check whether oldest_pos has advanced past
    //    our scan_pos. The seq_cst fence in the write path guarantees that
    //    if we observe oldest_pos unchanged, the data at our position has
    //    not been overwritten. If oldest_pos has advanced, we skip forward.
    //    Each re-check is preceded by an acquire fence, which keeps the plain
    //    reads before it (headers, the phase-2 copy) from being performed
    //    after the re-check load.
    //
    // 3. ADVISORY (seqlock seq field): The odd-seq check (hdr.seq & 1)
    //    provides defense-in-depth torn-read detection, but the read path
    //    does NOT rely on a full seqlock acquire/release handshake for data
    //    consistency. It is a belt-and-suspenders signal: if we happen to
    //    read a header mid-write, the odd seq causes us to stop scanning
    //    rather than parse garbage.
    //
    // Records between oldest_pos and write_pos are committed (even seq, stable
    // data). The writer only writes at write_pos. The seq_cst fence in the
    // write path guarantees that if we observe oldest_pos unchanged after
    // reading a header, the header data was not overwritten by a wrapping write.
    // ========================================================================

    uint64_t scan_pos = oldest_pos;

    // Every exit below that drops records the range still held (an untrustworthy header, or the
    // writer evicting past our write_pos snapshot) sets result.stopped_early. Reaching write_pos, or
    // the first record after end_ns, is a normal end.

    // Skip records before start_ns.
    while (scan_pos + header_size <= write_pos) {
        // Check if the writer evicted past our position.
        uint64_t current_oldest = atomic_load_explicit(&buf->control->oldest_pos, memory_order_acquire);
        if (current_oldest > scan_pos) {
            scan_pos = current_oldest;
            if (scan_pos >= write_pos) {
                // Everything up to our snapshot was evicted mid-scan.
                result.stopped_early = true;
                goto done;
            }
            continue;
        }

        emb_ring_record_header_t hdr = read_live_header(buf, scan_pos);

        // Re-check oldest_pos after reading. The seq_cst fence in the writer
        // guarantees that if oldest_pos hasn't advanced past us, the data at
        // our position has not been overwritten. The acquire fence keeps the
        // plain header reads above from being satisfied after this load (an
        // acquire load orders only what follows it; ARM64 could otherwise read
        // the header late, after a wrapping write, and still pass the check).
        atomic_thread_fence(memory_order_acquire);
        current_oldest = atomic_load_explicit(&buf->control->oldest_pos, memory_order_acquire);
        if (current_oldest > scan_pos) {
            scan_pos = current_oldest;
            if (scan_pos >= write_pos) {
                result.stopped_early = true;
                goto done;
            }
            continue;
        }

        if (hdr.seq & 1) {
            result.stopped_early = true;
            goto done;
        }
        const size_t fc = hdr.frame_count;
        const size_t rsize = record_size(fc);
        if (rsize > (size_t)(write_pos - scan_pos)) {
            result.stopped_early = true;
            goto done;
        }

        if (hdr.timestamp_ns >= start_ns) { break; }
        scan_pos += rsize;
    }

    uint64_t copy_start = scan_pos;

    // Find end of matching range, counting records as we go.
    size_t scan_record_count = 0;
    while (scan_pos + header_size <= write_pos) {
        uint64_t current_oldest = atomic_load_explicit(&buf->control->oldest_pos, memory_order_acquire);
        if (current_oldest > scan_pos) {
            // Record evicted. Restart from new oldest position.
            copy_start = current_oldest;
            scan_pos = current_oldest;
            scan_record_count = 0;
            if (scan_pos >= write_pos) {
                result.stopped_early = true;
                goto done;
            }
            continue;
        }

        emb_ring_record_header_t hdr = read_live_header(buf, scan_pos);

        // Same seqlock-reader ordering as above: header reads before the re-check.
        atomic_thread_fence(memory_order_acquire);
        current_oldest = atomic_load_explicit(&buf->control->oldest_pos, memory_order_acquire);
        if (current_oldest > scan_pos) {
            // Record evicted. Restart from new oldest position.
            copy_start = current_oldest;
            scan_pos = current_oldest;
            scan_record_count = 0;
            if (scan_pos >= write_pos) {
                result.stopped_early = true;
                goto done;
            }
            continue;
        }

        // An untrustworthy header ends the range here; the records before it are still returned.
        if (hdr.seq & 1) {
            result.stopped_early = true;
            break;
        }
        const size_t fc = hdr.frame_count;
        const size_t rsize = record_size(fc);
        if (rsize > (size_t)(write_pos - scan_pos)) {
            result.stopped_early = true;
            break;
        }

        if (hdr.timestamp_ns > end_ns) { break; }
        scan_pos += rsize;
        scan_record_count++;
    }

    const uint64_t copy_end = scan_pos;

    if (copy_end <= copy_start) {
        goto done;
    }

    // ========================================================================
    // Phase 2: Targeted copy of just the matching range.
    // ========================================================================

    const size_t range_size = (size_t)(copy_end - copy_start);
    size_t copy_size = range_size;
    if (copy_size > output_size) {
        copy_size = output_size;
    }

    memcpy(output, buf->data + (copy_start % buf->capacity), copy_size);

    // ========================================================================
    // Phase 3: Post-copy validation.
    //
    // Re-check oldest_pos. If it hasn't advanced into our copy range, all
    // records are intact. If it has, records from post_oldest onward are
    // guaranteed stable (the writer only overwrites behind oldest_pos), so
    // we can compute the skip offset directly without per-record torn-read
    // checks.
    // ========================================================================

    // The acquire fence orders the memcpy's reads before this load, so a copy
    // that raced a wrapping write cannot pass the check below (seqlock-reader
    // pattern: data reads, acquire fence, then the sequence re-check).
    atomic_thread_fence(memory_order_acquire);
    uint64_t post_oldest = atomic_load_explicit(&buf->control->oldest_pos, memory_order_acquire);

    // Fast path: no eviction reached our copy range, so all records intact.
    if (post_oldest <= copy_start) {
        result.records_offset = 0;
        if (copy_size < range_size) {
            // Output was truncated. Recount records that actually fit.
            size_t local_offset = 0;
            size_t fitted_count = 0;
            while (local_offset + header_size <= copy_size) {
                const emb_ring_record_header_t *hdr =
                    (const emb_ring_record_header_t *)(output + local_offset);
                const size_t rsize = record_size(hdr->frame_count);
                if (rsize > copy_size - local_offset) { break; }
                fitted_count++;
                local_offset += rsize;
            }
            result.record_count = fitted_count;
            result.total_bytes = local_offset;
            result.status = EMB_RING_READ_TRUNCATED;
        } else {
            result.record_count = scan_record_count;
            result.total_bytes = copy_size;
        }
        goto done;
    }

    // Eviction advanced into our copy range. Records from post_oldest onward
    // are stable (the writer hasn't touched them), so skip the evicted prefix
    // and count the remaining records.
    size_t evicted = (size_t)(post_oldest - copy_start);
    if (evicted >= copy_size) {
        // Everything we copied was evicted during the copy.
        result.stopped_early = true;
        goto done;
    }

    {
        // A small output buffer cut the copy short: what fits is returned, as TRUNCATED.
        const bool output_truncated = copy_size < range_size;
        size_t local_offset = evicted;
        size_t record_count = 0;

        while (local_offset + header_size <= copy_size) {
            const emb_ring_record_header_t *hdr =
                (const emb_ring_record_header_t *)(output + local_offset);
            if (hdr->seq & 1) {
                result.stopped_early = true;
                break;
            }
            const size_t fc = hdr->frame_count;
            const size_t rsize = record_size(fc);
            if (rsize > copy_size - local_offset) {
                if (!output_truncated) { result.stopped_early = true; }
                break;
            }
            if (hdr->timestamp_ns > end_ns) { break; }
            record_count++;
            local_offset += rsize;
        }

        result.records_offset = evicted;
        result.record_count = record_count;
        result.total_bytes = local_offset - evicted;
        if (output_truncated) { result.status = EMB_RING_READ_TRUNCATED; }
    }

done:
    atomic_fetch_sub_explicit(&buf->active_readers, 1, memory_order_release);
    return result;
}

// ---------------------------------------------------------------------------
// TEST-ONLY APIs (declared in EmbraceProfilingTestSupport's emb_ring_buffer_testing.h)
// ---------------------------------------------------------------------------

uint8_t *emb_ring_buffer_data_for_testing(emb_ring_buffer_t *buf)
{
    return buf ? buf->data : NULL;
}

uint64_t emb_ring_buffer_next_seq_for_testing(const emb_ring_buffer_t *buf)
{
    return buf ? buf->control->next_seq : 0;
}

_Atomic(emb_test_point_hook_fn) emb_g_test_point_hook = NULL;

// TEST-ONLY: declared in EmbraceProfilingTestSupport's emb_ring_buffer_testing.h.
void emb_profiling_set_test_point_hook_for_testing(void (*hook)(int point))
{
    atomic_store_explicit(&emb_g_test_point_hook, hook, memory_order_release);
}

void emb_ring_buffer_set_write_pos_for_testing(emb_ring_buffer_t *buf, uint64_t write_pos)
{
    if (buf == NULL) { return; }
    atomic_store_explicit(&buf->control->write_pos, write_pos, memory_order_release);
}

#endif /* !TARGET_OS_WATCH */
