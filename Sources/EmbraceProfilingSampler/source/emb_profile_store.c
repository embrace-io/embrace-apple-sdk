//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#include "emb_profile_store.h"

#if !TARGET_OS_WATCH

#include "emb_profiling_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>     // vm_page_size
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

// Data-protection Class B == NSFileProtectionCompleteUnlessOpen. It is the only class we use: it keeps
// an already-open file writable while the device is locked, which is exactly this file's lifetime (we
// hold it open for the whole session). The protection-class enum constants (PROTECTION_CLASS_*) are NOT
// exported by the public SDK headers — only the F_SETPROTECTIONCLASS / F_GETPROTECTIONCLASS commands
// are — so we use the documented integer values directly. Class A (NSFileProtectionComplete) is
// defined only to detect a file that ended up in it: its keys are evicted while the device is locked,
// so a store into the mapping would fault.
#define EMB_PROTECTION_CLASS_A 1
#define EMB_PROTECTION_CLASS_B 2

struct emb_profile_store {
    int fd;
    void *base;               // base of the address-space reservation
    size_t reserve_size;      // total reserved bytes (for munmap)
    size_t data_capacity;     // page-aligned data region size
    size_t footer_bytes;      // page-aligned footer size
    size_t page;              // vm page size used at creation
    void *footer;             // start of the mapped footer ([control page][metadata page]); for flush
    void *meta_page;          // the write-once metadata page (mprotect-toggled for version writes)
    emb_profile_ident_t *ident; // frozen identity within the metadata page
    emb_ring_buffer_t *ring;  // attached ring buffer (owns_resources == false)
};

/// Write `version` into the frozen identity, briefly toggling the write-once metadata
/// page to RW. The version field is the file's transactional validity/tombstone marker
/// (PROFILING-DISK-FORMAT.md §5): 0 = "disregard"; a real version = recoverable.
static bool store_set_version(emb_profile_store_t *store, uint64_t version)
{
    // Toggle the write-once metadata page to RW just for this write. mprotect on our own mapped page is
    // not expected to fail in practice — this is purely defensive. If the unprotect does fail the page
    // is still read-only — writing would SIGBUS and crash the host app — so bail and leave the current
    // version intact. Worst case the file keeps version 1 and is re-reported as recoverable next launch
    // (a harmless false positive: recovery finds a valid file whose records were already retrieved),
    // never a fault. Returns whether the version was written.
    if (mprotect(store->meta_page, store->page, PROT_READ | PROT_WRITE) != 0) { return false; }
    // TEST-ONLY kill point: the page is writable but the version is unchanged, so a process killed
    // here leaves the file exactly as it was (for finalize: version 1, still recoverable).
    emb_run_test_point_hook(EMB_TEST_POINT_STORE_VERSION_UNPROTECTED);
    store->ident->format_version = version;
    (void)mprotect(store->meta_page, store->page, PROT_READ);  // best-effort re-protect
    return true;
}

static size_t round_up_to_page(size_t n, size_t page)
{
    return (n + page - 1) & ~(page - 1);
}

emb_profile_store_t *emb_profile_store_create(const char *path,
                                              size_t capacity_bytes,
                                              const uint8_t session_id[static 16],
                                              int *errno_out,
                                              emb_profile_store_stage_t *stage_out)
{
    int dummy_errno = 0;
    if (errno_out == NULL) { errno_out = &dummy_errno; }
    *errno_out = 0;
    emb_profile_store_stage_t dummy_stage = EMB_PROFILE_STORE_STAGE_NONE;
    if (stage_out == NULL) { stage_out = &dummy_stage; }
    *stage_out = EMB_PROFILE_STORE_STAGE_NONE;

    if (path == NULL || capacity_bytes == 0) {
        *errno_out = EINVAL;
        *stage_out = EMB_PROFILE_STORE_STAGE_INVALID_ARGS;
        return NULL;
    }

    const size_t page = (size_t)vm_page_size;
    const size_t data_capacity = round_up_to_page(capacity_bytes, page);
    // Footer = one RW control-block page + one write-once metadata page.
    const size_t footer_bytes = 2 * page;
    const size_t guard_bytes = page;
    const off_t  file_size = (off_t)(data_capacity + footer_bytes);
    const size_t reserve_size = 2 * data_capacity + guard_bytes + footer_bytes;

    // --- open + size the file ---
    // O_NOFOLLOW: the directory is caller-provided, so refuse to follow a symlink at the final
    // path component (matches the symlink hardening in recovery). O_TRUNC: a file already at `path`,
    // for example an earlier session that used the same id, is truncated and its samples are lost
    // (and a later failure here unlinks it).
    int fd = open(path, O_RDWR | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
    if (fd < 0) {
        *errno_out = errno;
        *stage_out = EMB_PROFILE_STORE_STAGE_OPEN;
        return NULL;
    }

    // Every failure after a successful open removes the file at `path`: it holds no samples, and a
    // partly built one would be left behind invisible to the recovery API (peek reports NOT_OURS) or,
    // on a late failure, listed as recoverable. The unlink and close results are ignored: the create
    // has already failed, and the caller is told why by errno_out and stage_out.

#if !TARGET_OS_OSX
    // Class B = NSFileProtectionCompleteUnlessOpen: an open file keeps accepting writes while the
    // device is locked (we hold it open for the whole session). Applied on every data-protection
    // platform (iOS/iPadOS/tvOS/visionOS); excluded on macOS, where F_SETPROTECTIONCLASS is
    // meaningless and the host C-layer tests run.
    //
    // A file left in class A (a directory or an app entitlement defaulting to
    // NSFileProtectionComplete) would fault the sampler's next store into the mapping once the device
    // locks, so on a device the class is checked: ENOTSUP / EINVAL mean the volume has no data
    // protection (nothing can lock, so nothing to set); any other failure, or a read-back of class A,
    // fails the create. The read-back is trusted only when it answers: a successful set already put
    // the file in class B. The simulator runs on the host's filesystem and never locks, so there the
    // set stays best-effort.
    if (fcntl(fd, F_SETPROTECTIONCLASS, EMB_PROTECTION_CLASS_B) != 0) {
#if !TARGET_OS_SIMULATOR
        if (errno != ENOTSUP && errno != EINVAL) {
            *errno_out = errno;
            *stage_out = EMB_PROFILE_STORE_STAGE_PROTECTION;
            close(fd);
            unlink(path);
            return NULL;
        }
#endif
    } else {
#if !TARGET_OS_SIMULATOR
        if (fcntl(fd, F_GETPROTECTIONCLASS) == EMB_PROTECTION_CLASS_A) {
            *errno_out = 0;  // not an errno failure
            *stage_out = EMB_PROFILE_STORE_STAGE_PROTECTION;
            close(fd);
            unlink(path);
            return NULL;
        }
#endif
    }
#endif
    if (ftruncate(fd, file_size) != 0) {
        *errno_out = errno;
        *stage_out = EMB_PROFILE_STORE_STAGE_FTRUNCATE;
        close(fd);
        unlink(path);
        return NULL;
    }

    // --- reserve address space, then place the double-mapped data + guard + footer ---
    void *base = mmap(NULL, reserve_size, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (base == MAP_FAILED) {
        *errno_out = errno;
        *stage_out = EMB_PROFILE_STORE_STAGE_RESERVE;
        close(fd);
        unlink(path);
        return NULL;
    }

    uint8_t *b = (uint8_t *)base;
    // Lower half + aliased upper half: both MAP_SHARED over file offset 0, so a record that
    // wraps past the end is written through the alias into the single file region.
    *stage_out = EMB_PROFILE_STORE_STAGE_MAP;  // until the mappings below are all in place
    if (mmap(b, data_capacity, PROT_READ | PROT_WRITE,
             MAP_SHARED | MAP_FIXED, fd, 0) == MAP_FAILED) { goto fail; }
    if (mmap(b + data_capacity, data_capacity, PROT_READ | PROT_WRITE,
             MAP_SHARED | MAP_FIXED, fd, 0) == MAP_FAILED) { goto fail; }
    // Guard page at b + 2*data_capacity stays PROT_NONE (never mapped over) — §7 (guard page).
    uint8_t *footer = b + 2 * data_capacity + guard_bytes;
    if (mmap(footer, footer_bytes, PROT_READ | PROT_WRITE,
             MAP_SHARED | MAP_FIXED, fd, (off_t)data_capacity) == MAP_FAILED) { goto fail; }
    *stage_out = EMB_PROFILE_STORE_STAGE_NONE;

    // --- footer layout: [control page][write-once metadata page] ---
    // Control block at the start of the footer (its own RW page); zero from ftruncate, so the
    // fresh session's write_pos/oldest_pos/next_seq are all 0.
    emb_ring_control_t *control = (emb_ring_control_t *)footer;

    // Descriptor at the start of the metadata page; identity at the very end of the file;
    // trailer immediately before identity.
    uint8_t *meta = footer + page;
    emb_profile_descriptor_t *desc = (emb_profile_descriptor_t *)meta;
    emb_profile_ident_t *ident =
        (emb_profile_ident_t *)(footer + footer_bytes - sizeof(emb_profile_ident_t));
    emb_profile_trailer_v1_t *trailer =
        (emb_profile_trailer_v1_t *)((uint8_t *)ident - sizeof(emb_profile_trailer_v1_t));

    // --- write the write-once metadata ---
    desc->created_uptime_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    desc->created_wall_ns   = clock_gettime_nsec_np(CLOCK_REALTIME);
    memcpy(desc->session_id, session_id, sizeof(desc->session_id));  // required: [static 16]
    desc->image_table_offset = 0;  // absent in v1
    desc->image_table_bytes  = 0;

    trailer->footer_offset       = data_capacity;
    trailer->data_capacity       = data_capacity;
    trailer->page_size           = (uint32_t)page;
    trailer->record_header_bytes = (uint16_t)sizeof(emb_ring_record_header_t);
    trailer->pointer_bytes       = (uint16_t)sizeof(uintptr_t);
    trailer->footer_bytes        = (uint32_t)footer_bytes;
    trailer->trailer_bytes       = (uint32_t)sizeof(emb_profile_trailer_v1_t);

    ident->magic = EMB_PROFILE_FILE_MAGIC;
    // Commit LAST: a crash before this leaves format_version == 0 → recovery disregards the file (§5).
    ident->format_version = EMB_PROFILE_FORMAT_VER;

    // --- harden: drop the write-once metadata page to read-only (control page stays RW) ---
    // Best-effort: the store is fully functional whether or not this succeeds (write-once protection is
    // defense-in-depth). Failing it here would discard a working store AND leave an already-committed
    // file on disk, so we don't treat it as fatal.
    (void)mprotect(meta, page, PROT_READ);

    // --- attach a ring buffer over the data region + mapped control block ---
    emb_ring_buffer_t *ring = emb_ring_buffer_attach(b, data_capacity, control);
    if (ring == NULL) {
        *errno_out = ENOMEM;
        *stage_out = EMB_PROFILE_STORE_STAGE_ALLOC;
        goto fail;
    }

    emb_profile_store_t *store = calloc(1, sizeof(*store));
    if (store == NULL) {
        *errno_out = ENOMEM;
        *stage_out = EMB_PROFILE_STORE_STAGE_ALLOC;
        emb_ring_buffer_destroy(ring);
        goto fail;
    }
    store->fd            = fd;
    store->base          = base;
    store->reserve_size  = reserve_size;
    store->data_capacity = data_capacity;
    store->footer_bytes  = footer_bytes;
    store->page          = page;
    store->footer        = footer;
    store->meta_page     = meta;
    store->ident         = ident;
    store->ring          = ring;
    return store;

fail:
    if (*errno_out == 0) { *errno_out = errno; }
    munmap(base, reserve_size);
    close(fd);
    unlink(path);
    return NULL;
}

emb_ring_buffer_t *emb_profile_store_buffer(emb_profile_store_t *store)
{
    return store ? store->ring : NULL;
}

// TEST-ONLY: declared in EmbraceProfilingTestSupport's emb_ring_buffer_testing.h. The engine never
// resets a file in place (a file-backed start always creates a new file).
bool emb_profile_store_reset(emb_profile_store_t *store)
{
    if (store == NULL) { return false; }
    // Transactional reset (PROFILING-DISK-FORMAT.md §5): bracket the mutation with the
    // version marker so a crash mid-reset leaves format_version == 0 → recovery disregards a half-cleared
    // file. The file length never changes within a process run, so we reuse the same mapping/file.
    store_set_version(store, EMB_PROFILE_FORMAT_INVALID);
    bool ok = emb_ring_buffer_reset(store->ring);  // memset data + reset positions (reader-safe)
    store_set_version(store, EMB_PROFILE_FORMAT_VER);  // consistent again (also restores on reader-blocked reset)
    return ok;
}

bool emb_profile_store_finalize(emb_profile_store_t *store)
{
    if (store == NULL) { return false; }
    // Clean-stop tombstone (PROFILING-DISK-FORMAT.md §5): version → 0 marks the file "finalized" so
    // recovery reports nothing for it (its samples were already retrieved via the live
    // retrieveSamples path before the clean stop). We never delete — Embrace owns deletion.
    return store_set_version(store, EMB_PROFILE_FORMAT_INVALID);
}

void emb_profile_store_flush(emb_profile_store_t *store)
{
    if (store == NULL) { return; }
    // Async flush of dirty pages to the file. Process death (including Jetsam) does not need this, since
    // the kernel writes MAP_SHARED pages back regardless; it narrows the power-loss / kernel-panic
    // window while the app is suspended. The lower data
    // half covers the file data region (the upper half aliases the same file pages); the footer holds the
    // control block + metadata. MS_ASYNC: schedule writeback, don't block.
    //
    // The order of these two calls does not matter. MS_ASYNC only schedules writeback — it gives no
    // ordering or completion guarantee, least of all across two separate calls — so it can't enforce
    // "data durable before footer durable" regardless of which we issue first. Correctness doesn't need
    // it to: recovery tolerates a footer that's ahead of its data. If the footer commits a record whose
    // data page never reached disk, then before the ring first wraps that page is still ftruncate
    // zero-fill, so the record walk sees frame_count == 0 and stops there (stopped_early). After a
    // wrap the page holds the previous lap's bytes instead; the walk stops there when a timestamp runs
    // backwards (see emb_profile_recover).
    msync(store->base, store->data_capacity, MS_ASYNC);
    msync(store->footer, store->footer_bytes, MS_ASYNC);  // exact mapped footer base (no guard-size coupling)
}

void emb_profile_store_destroy(emb_profile_store_t *store)
{
    if (store == NULL) { return; }
    // The ring buffer was attached (owns_resources == false), so this frees only the wrapper —
    // never the mapping or the control block, which the store owns and unmaps below.
    if (store->ring != NULL) { emb_ring_buffer_destroy(store->ring); }
    if (store->base != NULL) { munmap(store->base, store->reserve_size); }
    if (store->fd >= 0)      { close(store->fd); }
    free(store);
}

// MARK: - Recovery (read-only)

// Open a candidate file read-only without following symlinks, retrying on EINTR so a signal landing
// during launch-time recovery doesn't spuriously fail the open.
static int recover_open(const char *path)
{
    int fd;
    do { fd = open(path, O_RDONLY | O_NOFOLLOW); } while (fd < 0 && errno == EINTR);
    return fd;
}

// Read exactly `n` bytes at `off`. Loops over partial reads and retries EINTR — a signal during the
// launch-time recovery read must not fail an otherwise-valid file. Returns false on a short read
// (EOF before `n`) or a real I/O error; on false, `errno` always describes the failure — the pread
// error, or 0 for EOF, which sets no errno of its own.
//
// Callers don't distinguish EOF from an I/O error: every offset here is validated in-bounds against
// the fstat'd file_size before the read, and a file's length is fixed at create (ftruncate) and never
// changes afterwards — recovery only ever reads files whose writer is already dead. So a short read
// isn't reachable, and a genuinely truncated file is rejected earlier (it loses the tail where the
// identity lives) as NOT_OURS/CORRUPT, never as an I/O error.
static bool pread_exact(int fd, void *buf, size_t n, off_t off)
{
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < n) {
        ssize_t r = pread(fd, p + got, n - got, off + (off_t)got);
        if (r > 0) { got += (size_t)r; continue; }
        if (r < 0 && errno == EINTR) { continue; }
        if (r == 0) { errno = 0; }  // EOF sets no errno — never leave a stale one for the caller
        return false;
    }
    return true;
}

/// True when the identity is all zero bytes: what ftruncate leaves before emb_profile_store_create writes
/// the magic. A real file always has the magic; a foreign file is vanishingly unlikely to end in 16
/// zero bytes AND carry a session-file name, which the caller also checks.
static bool ident_is_zero(const emb_profile_ident_t *ident)
{
    return ident->magic == 0 && ident->format_version == 0;
}

emb_profile_recover_status_t emb_profile_recover(const char *path,
                                                 emb_profile_record_cb emit,
                                                 void *ctx,
                                                 int *errno_out,
                                                 bool *stopped_early_out)
{
    int dummy_errno = 0;
    if (errno_out == NULL) { errno_out = &dummy_errno; }
    *errno_out = 0;
    bool dummy_stopped_early = false;
    if (stopped_early_out == NULL) { stopped_early_out = &dummy_stopped_early; }
    *stopped_early_out = false;

    if (path == NULL) { *errno_out = EINVAL; return EMB_PROFILE_RECOVER_IO_ERROR; }

    // O_NOFOLLOW: don't traverse a symlink left in the recovery directory (hardening for untrusted
    // input). recover_open retries EINTR so a signal during the read doesn't spuriously fail.
    int fd = recover_open(path);
    if (fd < 0) { *errno_out = errno; return EMB_PROFILE_RECOVER_IO_ERROR; }

    emb_profile_recover_status_t status = EMB_PROFILE_RECOVER_CORRUPT;

    struct stat st;
    if (fstat(fd, &st) != 0) { *errno_out = errno; status = EMB_PROFILE_RECOVER_IO_ERROR; goto done; }
    if (!S_ISREG(st.st_mode)) { status = EMB_PROFILE_RECOVER_NOT_OURS; goto done; }  // dirs/devices/etc.
    const off_t file_size = st.st_size;
    // An interrupted create (see emb_profile_peek): nothing was ever written, so nothing to recover.
    if (file_size == 0) { status = EMB_PROFILE_RECOVER_FINALIZED; goto done; }
    if (file_size < (off_t)(sizeof(emb_profile_ident_t) + sizeof(emb_profile_trailer_v1_t))) {
        goto done;  // too small to be valid → CORRUPT
    }

    // --- frozen identity at EOF − 16: magic + version gate ---
    emb_profile_ident_t ident;
    if (!pread_exact(fd, &ident, sizeof(ident), file_size - (off_t)sizeof(ident))) {
        *errno_out = errno; status = EMB_PROFILE_RECOVER_IO_ERROR; goto done;
    }
    if (ident_is_zero(&ident)) { status = EMB_PROFILE_RECOVER_FINALIZED; goto done; }  // interrupted create
    if (ident.magic != EMB_PROFILE_FILE_MAGIC) { status = EMB_PROFILE_RECOVER_NOT_OURS; goto done; }
    if (ident.format_version == EMB_PROFILE_FORMAT_INVALID) { status = EMB_PROFILE_RECOVER_FINALIZED; goto done; }
    if (ident.format_version != EMB_PROFILE_FORMAT_VER) { status = EMB_PROFILE_RECOVER_UNSUPPORTED; goto done; }

    // --- v1 trailer (immediately before the identity), validated ---
    emb_profile_trailer_v1_t tr;
    const off_t trailer_off = file_size - (off_t)sizeof(ident) - (off_t)sizeof(tr);
    if (!pread_exact(fd, &tr, sizeof(tr), trailer_off)) {
        *errno_out = errno; status = EMB_PROFILE_RECOVER_IO_ERROR; goto done;
    }
    // A file written under a different page size or pointer size is not damaged: this process just
    // cannot map or parse it (a 4 KB-page simulator file read on a 16 KB-page host, say). Report it as
    // UNSUPPORTED, which callers keep, rather than CORRUPT, which they may discard.
    if (tr.page_size != (uint32_t)vm_page_size || tr.pointer_bytes != (uint16_t)sizeof(uintptr_t)) {
        status = EMB_PROFILE_RECOVER_UNSUPPORTED;
        goto done;
    }
    if (tr.record_header_bytes != (uint16_t)sizeof(emb_ring_record_header_t) ||
        tr.data_capacity == 0 ||
        (tr.data_capacity % (uint64_t)vm_page_size) != 0 ||        // must be page-aligned
        tr.data_capacity > (uint64_t)file_size ||                  // can't exceed the real file (anti-overflow)
        tr.footer_bytes < 2 * (uint64_t)vm_page_size ||            // at least control + metadata page
        tr.footer_offset != tr.data_capacity ||
        (off_t)(tr.data_capacity + tr.footer_bytes) != file_size) {
        goto done;  // mismatch → CORRUPT (record-size / out-of-range rejected here)
    }
    const size_t data_capacity = (size_t)tr.data_capacity;

    // --- descriptor (start of the metadata page, one page into the footer): created_uptime_ns ---
    // In bounds: the trailer check above guarantees footer_bytes >= 2 pages after data_capacity.
    emb_profile_descriptor_t desc;
    if (!pread_exact(fd, &desc, sizeof(desc), (off_t)data_capacity + (off_t)tr.page_size)) {
        *errno_out = errno; status = EMB_PROFILE_RECOVER_IO_ERROR; goto done;
    }

    // --- control block (read from the file, validated below): write_pos@0, oldest_pos@8 ---
    uint64_t write_pos = 0, oldest_pos = 0;
    if (!pread_exact(fd, &write_pos, sizeof(write_pos), (off_t)data_capacity) ||
        !pread_exact(fd, &oldest_pos, sizeof(oldest_pos), (off_t)data_capacity + (off_t)sizeof(uint64_t))) {
        *errno_out = errno; status = EMB_PROFILE_RECOVER_IO_ERROR; goto done;
    }
    if (oldest_pos > write_pos || (write_pos - oldest_pos) > data_capacity) {
        goto done;  // inconsistent positions → discard (CORRUPT)
    }
    if (write_pos == oldest_pos) { status = EMB_PROFILE_RECOVER_OK; goto done; }  // empty — nothing to emit

    // --- double-map the data region (read-only) so wrapped records are contiguous ---
    const size_t map_reserve = 2 * data_capacity;
    void *base = mmap(NULL, map_reserve, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (base == MAP_FAILED) { *errno_out = errno; status = EMB_PROFILE_RECOVER_IO_ERROR; goto done; }
    uint8_t *b = (uint8_t *)base;
    if (mmap(b, data_capacity, PROT_READ, MAP_SHARED | MAP_FIXED, fd, 0) == MAP_FAILED ||
        mmap(b + data_capacity, data_capacity, PROT_READ, MAP_SHARED | MAP_FIXED, fd, 0) == MAP_FAILED) {
        *errno_out = errno;
        munmap(base, map_reserve);
        status = EMB_PROFILE_RECOVER_IO_ERROR; goto done;
    }

    // --- walk records oldest_pos → write_pos, stopping at the first record it cannot trust ---
    // write_pos/oldest_pos are absolute monotonic byte counters (indexed via % data_capacity), so over
    // a long session write_pos grows large — we must NOT cap it. Loop invariant: oldest_pos <= pos <=
    // write_pos and (write_pos - oldest_pos) <= data_capacity. We therefore compare on the remaining
    // span `write_pos - pos` (subtraction, never underflows) instead of `pos + size` — the latter can
    // overflow uint64 on a crafted file whose write_pos sits within one record of UINT64_MAX, which
    // would defeat the overrun guard and read past the 2*data_capacity mapping. With the subtraction
    // form, rsize <= write_pos - pos <= data_capacity, so (pos % data_capacity) + rsize <= 2*cap-1,
    // always inside the double map.
    // Each break below is a `break`, never a `continue`: the thing that's untrustworthy in every case
    // is the record's own frame_count/seq, which is exactly what we'd need to compute rsize and find
    // where the next record begins. With no trustworthy stride there is no safe way to skip forward —
    // guessing one would emit misaligned frame pointers to the callback, which is worse than stopping.
    // This is not mid-stream resync: damage inside the committed span (an unflushed page, a record
    // that fails validation) drops everything after it. An ordinary crash does not cause a stop: the
    // writer seals a record (even seq) before it advances write_pos, so oldest_pos..write_pos holds
    // only sealed records, and the record being written when the process died lies beyond write_pos.
    // Records emitted before the break are valid, so
    // reaching the bottom with EMB_PROFILE_RECOVER_OK is the intended partial-recovery contract (the
    // empty write_pos == oldest_pos case above returns OK with zero records for the same reason);
    // *stopped_early_out tells the caller whether any records were dropped.
    //
    // Timestamps must not run backwards. The sole writer of a persisted ring is the sampler, whose
    // CLOCK_MONOTONIC_RAW timestamps never decrease and are never older than the descriptor's
    // created_uptime_ns (same clock, read at create). A data page that never reached disk is zero-fill
    // only until the ring first wraps; after that it holds the previous lap's bytes, which can parse
    // as plausible records. Their timestamps are older than the record before them, so the walk stops
    // there. A created_uptime_ns of 0 means none was recorded, and only the order check applies.
    const size_t hdr_size = sizeof(emb_ring_record_header_t);
    uint64_t pos = oldest_pos;
    uint64_t min_timestamp_ns = desc.created_uptime_ns;
    while (write_pos - pos >= hdr_size) {
        const emb_ring_record_header_t *h =
            (const emb_ring_record_header_t *)(b + (pos % data_capacity));
        if (h->seq & 1u) { break; }                            // odd seq: unsealed, which a committed record never is (damage)
        if (h->frame_count == 0) { break; }                    // zeroed page (never flushed, before the first wrap) — not a real record
        if (h->frame_count > EMB_MAX_STACK_FRAMES) { break; }  // garbage
        const size_t rsize = hdr_size + (size_t)h->frame_count * sizeof(uintptr_t);
        if (rsize > write_pos - pos) { break; }                // record overruns committed data
        if (h->timestamp_ns < min_timestamp_ns) { break; }     // time ran backwards: stale lap or garbage
        if (emit != NULL) {
            const uintptr_t *frames = (const uintptr_t *)((const uint8_t *)h + hdr_size);
            emit(ctx, h->timestamp_ns, h->thread_state, h->flags, frames, h->frame_count);
        }
        min_timestamp_ns = h->timestamp_ns;
        pos += rsize;
    }

    munmap(base, map_reserve);
    // Every valid record advances pos by exactly its size, so pos lands on write_pos only when the walk
    // consumed the whole committed span. Any break above, or a remainder too short for a header, leaves
    // it short: the records from pos to write_pos were not emitted.
    *stopped_early_out = (pos != write_pos);
    status = EMB_PROFILE_RECOVER_OK;

done:
    close(fd);
    return status;
}

emb_profile_peek_status_t emb_profile_peek(const char *path)
{
    if (path == NULL) { return EMB_PROFILE_PEEK_NOT_OURS; }

    // A file we can't open/stat/read may still be one of ours — it could be locked under data
    // protection (Class B) at launch, or hit a transient EINTR/EIO — so those map to INDETERMINATE,
    // NOT to NOT_OURS, so the caller doesn't permanently write it off. Only a readable regular file
    // whose magic doesn't match is definitively NOT_OURS.
    int fd = recover_open(path);
    if (fd < 0) { return EMB_PROFILE_PEEK_INDETERMINATE; }

    emb_profile_peek_status_t result;
    struct stat st;
    emb_profile_ident_t ident;
    if (fstat(fd, &st) != 0) {
        result = EMB_PROFILE_PEEK_INDETERMINATE;                       // couldn't stat
    } else if (!S_ISREG(st.st_mode)) {
        result = EMB_PROFILE_PEEK_NOT_OURS;                           // not a regular file
    } else if (st.st_size == 0) {
        result = EMB_PROFILE_PEEK_EMPTY;                              // create killed before ftruncate
    } else if (st.st_size < (off_t)sizeof(ident)) {
        result = EMB_PROFILE_PEEK_NOT_OURS;                           // too small; create never makes this
    } else if (!pread_exact(fd, &ident, sizeof(ident), st.st_size - (off_t)sizeof(ident))) {
        result = EMB_PROFILE_PEEK_INDETERMINATE;                       // couldn't read the identity
    } else if (ident_is_zero(&ident)) {
        result = EMB_PROFILE_PEEK_EMPTY;                              // create killed before the magic
    } else if (ident.magic != EMB_PROFILE_FILE_MAGIC) {
        result = EMB_PROFILE_PEEK_NOT_OURS;                           // read it — magic mismatch
    } else {
        result = (ident.format_version == EMB_PROFILE_FORMAT_INVALID)
            ? EMB_PROFILE_PEEK_FINALIZED
            : EMB_PROFILE_PEEK_RECOVERABLE;
    }
    close(fd);
    return result;
}

#endif /* !TARGET_OS_WATCH */
