//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#include "emb_test_counter.h"

#if !TARGET_OS_WATCH

#include <stdatomic.h>

static _Atomic int64_t g_counter;

void emb_test_counter_reset(void)
{
    atomic_store_explicit(&g_counter, 0, memory_order_seq_cst);
}

void emb_test_counter_increment(void)
{
    atomic_fetch_add_explicit(&g_counter, 1, memory_order_seq_cst);
}

int64_t emb_test_counter_get(void)
{
    return atomic_load_explicit(&g_counter, memory_order_seq_cst);
}

#endif /* !TARGET_OS_WATCH */
