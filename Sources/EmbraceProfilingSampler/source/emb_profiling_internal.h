//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

/// Private to EmbraceProfilingSampler: the ring buffer's layout, the internal attach entry point,
/// and the on-disk structures of the file format. Nothing here is in the module's public headers, so
/// callers reach a ring buffer only through the functions in emb_ring_buffer.h, and the layouts can
/// change without breaking them.
///
/// The on-disk layouts below are specified in PROFILING-DISK-FORMAT.md section 3, and the
/// static asserts at the end pin them to it: a change that moves a field breaks the build instead of
/// silently changing the format.

#ifndef emb_profiling_internal_h
#define emb_profiling_internal_h

#include <TargetConditionals.h>

#if !TARGET_OS_WATCH

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "emb_profile_store.h"
#include "emb_ring_buffer.h"

#ifdef __cplusplus
extern "C" {
#endif

// MARK: - Ring buffer

/// Control block holding the writer/reader positions. Relocated out of
/// emb_ring_buffer_t so it can be backed either by a small anonymous allocation
/// (in-memory buffers) or by a file-backed mapped footer page (persistent buffers,
/// PROFILING-DISK-FORMAT.md §3) — the same struct, only the backing differs.
typedef struct {
    _Atomic uint64_t write_pos;     // Monotonically increasing write position.
    _Atomic uint64_t oldest_pos;    // Position of the oldest surviving record.
    uint64_t next_seq;              // Writer-local seqlock counter (single-writer).
    _Atomic uint32_t status_flags;  // Reserved (file-backed lifecycle is signaled via the footer
                                    // format_version, not here — PROFILING-DISK-FORMAT.md §5).
} emb_ring_control_t;

struct emb_ring_buffer {
    uint8_t *data;                    // Double-mapped virtual region (2 × capacity).
    size_t capacity;                  // Usable buffer size in bytes (page-aligned).
    emb_ring_control_t *control;      // write_pos / oldest_pos / next_seq (anon- or file-backed).
    bool owns_resources;              // true: this buffer owns `data` (vm) and `control` (heap) and frees
                                      // them on destroy. false: a file-backed store owns the mapping.
    _Atomic uint32_t active_readers;  // Number of concurrent read_range calls (for reset safety).
    _Atomic bool resetting;           // True while reset is in progress.
                                      // Uses Dekker-style mutual exclusion with active_readers:
                                      // both sides use seq_cst to prevent ARM64 store-buffer
                                      // reordering. See emb_ring_buffer_reset and read_range.
};

/// Create a ring buffer over caller-provided, externally-owned backing memory.
///
/// Used by `emb_profile_store` for file-backed buffers: the store builds the
/// double-mapped file region and the (mapped) control block, then attaches a ring
/// buffer over them. The returned buffer has `owns_resources == false`, so
/// `emb_ring_buffer_destroy` frees only the wrapper — never `data` or `control`
/// (the store owns and unmaps those).
///
/// This function does NOT modify `*control` — the caller sets the positions (0 for
/// a freshly truncated file; the persisted values for recovery).
///
/// This function is NOT async-safe.
///
/// @param data     Double-mapped region of 2×capacity bytes (lower half + aliased upper half).
/// @param capacity Page-aligned usable capacity in bytes (the data region size).
/// @param control  Caller-owned control block (anon or mapped).
/// @return A newly allocated buffer wrapper, or NULL on bad args / allocation failure.
emb_ring_buffer_t *emb_ring_buffer_attach(uint8_t *data, size_t capacity, emb_ring_control_t *control);

// MARK: - Test-only entry points

// Defined in this module for the tests, and declared for them in
// Tests/EmbraceProfilingTestSupport/include/emb_ring_buffer_testing.h (the emb_sampler_testing.h
// pattern). Production code never calls them; they are declared here only so their definitions have
// a prototype.
uint8_t *emb_ring_buffer_data_for_testing(emb_ring_buffer_t *buf);
uint64_t emb_ring_buffer_next_seq_for_testing(const emb_ring_buffer_t *buf);
void emb_ring_buffer_set_write_pos_for_testing(emb_ring_buffer_t *buf, uint64_t write_pos);
void emb_profiling_set_test_point_hook_for_testing(void (*hook)(int point));
bool emb_profile_store_reset(emb_profile_store_t *store);

// MARK: - On-disk structures (format version 1)

/// Write-once static descriptor (written at create), at the start of the metadata page.
typedef struct {
    uint64_t created_uptime_ns;   // CLOCK_MONOTONIC_RAW at creation
    uint64_t created_wall_ns;     // wall clock at creation (session correlation)
    uint8_t session_id[16];       // opaque 128-bit id supplied by the caller
    uint64_t image_table_offset;  // reserved for a future image table (symbolication); always 0 in v1
    uint64_t image_table_bytes;   // reserved; always 0 in v1 (see PROFILING-DISK-FORMAT.md appendix)
} emb_profile_descriptor_t;

/// FROZEN identity — the LAST bytes of the file. Same layout in every format version, forever.
/// Discovered via fstat + read(EOF − sizeof(emb_profile_ident_t)) — placing it at EOF (not the front)
/// lets a reader find it without knowing the file's size or format version first, so any other field
/// can grow or move between versions (see PROFILING-DISK-FORMAT.md §2.1).
typedef struct {
    uint64_t magic;           // EMB_PROFILE_FILE_MAGIC
    uint64_t format_version;  // selects the parser for everything else; 0 = "disregard this file"
} emb_profile_ident_t;

/// Version-specific trailer — sits immediately before the identity struct. v1 layout.
typedef struct {
    uint64_t footer_offset;        // == data_capacity; where the footer begins
    uint64_t data_capacity;        // ring data region size in bytes (page-aligned)
    uint32_t page_size;            // page size used at creation
    uint16_t record_header_bytes;  // sizeof(emb_ring_record_header_t), validated on recovery
    uint16_t pointer_bytes;        // sizeof(uintptr_t) == 8
    uint32_t footer_bytes;         // total footer size
    uint32_t trailer_bytes;        // on-disk size of THIS version's trailer, so a newer build can step
                                   // back from the identity to it without assuming its own sizeof
} emb_profile_trailer_v1_t;

// MARK: - Layout pins (PROFILING-DISK-FORMAT.md §3)

// Control block: the first footer page. Recovery reads write_pos and oldest_pos at these offsets.
_Static_assert(offsetof(emb_ring_control_t, write_pos) == 0, "control: write_pos must be at offset 0");
_Static_assert(offsetof(emb_ring_control_t, oldest_pos) == 8, "control: oldest_pos must be at offset 8");
_Static_assert(offsetof(emb_ring_control_t, next_seq) == 16, "control: next_seq must be at offset 16");
_Static_assert(offsetof(emb_ring_control_t, status_flags) == 24, "control: status_flags must be at offset 24");
_Static_assert(sizeof(emb_ring_control_t) == 32, "control block must stay 32 bytes");

// Descriptor: the start of the metadata page.
_Static_assert(offsetof(emb_profile_descriptor_t, created_uptime_ns) == 0, "descriptor layout changed");
_Static_assert(offsetof(emb_profile_descriptor_t, created_wall_ns) == 8, "descriptor layout changed");
_Static_assert(offsetof(emb_profile_descriptor_t, session_id) == 16, "descriptor layout changed");
_Static_assert(offsetof(emb_profile_descriptor_t, image_table_offset) == 32, "descriptor layout changed");
_Static_assert(offsetof(emb_profile_descriptor_t, image_table_bytes) == 40, "descriptor layout changed");
_Static_assert(sizeof(emb_profile_descriptor_t) == 48, "descriptor must stay 48 bytes");

// Identity: the last 16 bytes of the file, in every format version.
_Static_assert(offsetof(emb_profile_ident_t, magic) == 0, "identity: magic must be at offset 0");
_Static_assert(offsetof(emb_profile_ident_t, format_version) == 8, "identity: format_version must be at offset 8");
_Static_assert(sizeof(emb_profile_ident_t) == 16, "frozen identity must stay 16 bytes, forever");

// v1 trailer: immediately before the identity.
_Static_assert(offsetof(emb_profile_trailer_v1_t, footer_offset) == 0, "v1 trailer layout changed");
_Static_assert(offsetof(emb_profile_trailer_v1_t, data_capacity) == 8, "v1 trailer layout changed");
_Static_assert(offsetof(emb_profile_trailer_v1_t, page_size) == 16, "v1 trailer layout changed");
_Static_assert(offsetof(emb_profile_trailer_v1_t, record_header_bytes) == 20, "v1 trailer layout changed");
_Static_assert(offsetof(emb_profile_trailer_v1_t, pointer_bytes) == 22, "v1 trailer layout changed");
_Static_assert(offsetof(emb_profile_trailer_v1_t, footer_bytes) == 24, "v1 trailer layout changed");
_Static_assert(offsetof(emb_profile_trailer_v1_t, trailer_bytes) == 28, "v1 trailer layout changed");
_Static_assert(sizeof(emb_profile_trailer_v1_t) == 32, "v1 trailer must stay 32 bytes");

// ---------------------------------------------------------------------------
// TEST-ONLY kill points (DECISIONS TS-8). A test installs one hook with
// emb_profiling_set_test_point_hook_for_testing (declared in the test-support target's
// emb_ring_buffer_testing.h, which mirrors these values) and is called at each point below, so a
// stress helper can raise SIGKILL exactly inside a window too narrow for a random kill. NULL unless a
// test installs one: production pays one atomic load of NULL per call site. No point runs while the
// main thread is suspended: the sampler writes its record after thread_resume, and finalize runs on
// the caller's thread.
// ---------------------------------------------------------------------------

typedef enum {
    /// emb_ring_buffer_write: the eviction is published (oldest_pos), the new record not yet started.
    EMB_TEST_POINT_RING_AFTER_EVICTION = 1,
    /// emb_ring_buffer_write: the record is copied and sealed (even seq), write_pos not yet advanced.
    EMB_TEST_POINT_RING_BEFORE_PUBLISH = 2,
    /// store_set_version: the metadata page is writable, format_version not yet stored.
    EMB_TEST_POINT_STORE_VERSION_UNPROTECTED = 3,
} emb_test_point_t;

typedef void (*emb_test_point_hook_fn)(int point);

/// The installed hook; defined in emb_ring_buffer.c. Hidden: not part of the module's interface.
__attribute__((visibility("hidden"))) extern _Atomic(emb_test_point_hook_fn) emb_g_test_point_hook;

static inline void emb_run_test_point_hook(emb_test_point_t point) {
    emb_test_point_hook_fn fn = atomic_load_explicit(&emb_g_test_point_hook, memory_order_acquire);
    if (fn != NULL) { fn((int)point); }
}

#ifdef __cplusplus
}
#endif

#endif /* !TARGET_OS_WATCH */

#endif /* emb_profiling_internal_h */
