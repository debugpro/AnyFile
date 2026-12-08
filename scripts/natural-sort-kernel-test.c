/* Standalone memory-safety probe. From the repository root:
 * xcrun clang -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
 *   -fno-omit-frame-pointer -I Sources/CSearchKernels/include \
 *   scripts/natural-sort-kernel-test.c Sources/CSearchKernels/natural_sort.c \
 *   Sources/CSearchKernels/search_kernels.c -o /tmp/anyfile-natural-sort-test
 * /tmp/anyfile-natural-sort-test
 * Swift tests provide the independent order oracle. */
#include "search_kernels.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

struct Guard { uint8_t *base; size_t size; };
static struct Guard guard(void) {
    size_t size = (size_t)getpagesize();
    void *base = mmap(NULL, size * 2, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(base != MAP_FAILED);
    assert(!mprotect((uint8_t *)base + size, size, PROT_NONE));
    return (struct Guard){base, size};
}
static void *tail(struct Guard value, size_t length) {
    assert(length <= value.size); return value.base + value.size - length;
}
static void release(struct Guard value) { assert(!munmap(value.base, value.size * 2)); }

int main(void) {
    struct Guard names = guard(), other = guard(), index = guard(), hits = guard(), mapping = guard();
    uint32_t *offsets = tail(index, sizeof(uint32_t) * 2);
    uint64_t *coordinate = tail(hits, sizeof(uint64_t));
    uint32_t *address = tail(mapping, sizeof(uint32_t));
    size_t cases = 0;
    for (size_t length = 0; length <= 512; ++length) {
        for (unsigned mode = 0; mode < 3; ++mode) {
            uint8_t *key = tail(names, length);
            memset(key, mode == 0 ? 'a' : mode == 1 ? '0' : '9', length);
            if (length) key[length - 1] = mode == 0 ? '2' : 'a';
            uint8_t *right = tail(other, length);
            memcpy(right, key, length);
            assert(em_natural_compare(key, length, right, length) == 0);
            assert(em_natural_compare(key, length, NULL, 0) == (length ? 1 : 0));
            assert(em_natural_compare(NULL, 0, right, length) == (length ? -1 : 0));
            if (length) {
                right[length - 1] = mode == 0 ? '3' : 'b';
                assert(em_natural_compare(key, length, right, length) < 0);
                assert(em_natural_compare(right, length, key, length) > 0);
            }
            offsets[0] = 0; offsets[1] = (uint32_t)length;
            EMSearchFragment source = {key, offsets, NULL, 1};
            EMNaturalSortPlan plan;
            assert(!em_natural_sort_initialize(&plan, key, length));
            *coordinate = UINT64_C(11) << 32;
            assert(!em_natural_sort_observe(&plan, &source, 1, NULL, 1, coordinate, 1, 11, NULL));
            assert(!em_natural_sort_pack(&plan, &source, 1, NULL, 1, coordinate, 1, 11, NULL));
            assert((uint32_t)*coordinate == (11u << 12));
            *coordinate = UINT64_C(0xdeadbeef) << 32;
            assert(!em_natural_sort_initialize(&plan, key, length));
            assert(!em_natural_sort_observe_bucket(&plan, &source, coordinate, 1, 0xdeadbeef, NULL));
            assert(!em_natural_sort_observe_flat(&plan, &source, coordinate, 1, NULL));
            assert(!em_natural_sort_pack_flat(&plan, &source, coordinate, 1, NULL));
            assert((uint32_t)*coordinate == 0);
            ++cases;
        }
    }
    offsets[0] = offsets[1] = 0;
    EMSearchFragment empty = {NULL, offsets, NULL, 1};
    EMNaturalSortPlan plan;
    assert(!em_natural_sort_initialize(&plan, NULL, 0));
    *coordinate = 0;
    assert(!em_natural_sort_observe(&plan, &empty, 1, NULL, 1, coordinate, 1, 0, NULL));
    assert(!em_natural_sort_pack(&plan, &empty, 1, NULL, 1, coordinate, 1, 0, NULL));
    assert(!*coordinate);
    assert(!em_natural_sort_observe_flat(&plan, &empty, coordinate, 1, NULL));
    assert(!em_natural_sort_pack_flat(&plan, &empty, coordinate, 1, NULL));
    *coordinate = 1;
    assert(em_natural_sort_observe_bucket(&plan, &empty, coordinate, 1, 0, NULL) == -2);
    assert(em_natural_sort_observe_flat(&plan, &empty, coordinate, 1, NULL) == -2);
    assert(em_natural_sort_pack_flat(&plan, &empty, coordinate, 1, NULL) == -2);
    assert(em_natural_sort_observe(&plan, &empty, 1, NULL, 1, coordinate, 1, 0, NULL) == -2);
    assert(em_natural_sort_pack(&plan, &empty, 1, NULL, 1, coordinate, 1, 0, NULL) == -2);
    *coordinate = UINT64_C(1) << 32;
    assert(em_natural_sort_observe(&plan, &empty, 1, NULL, 1, coordinate, 1, 0, NULL) == -2);
    *coordinate = 0;
    *address = 1;
    assert(em_natural_sort_observe(&plan, &empty, 1, address, 1, coordinate, 1, 0, NULL) == -2);
    *address = 1u << 16;
    assert(em_natural_sort_pack(&plan, &empty, 1, address, 1, coordinate, 1, 0, NULL) == -2);
    assert(em_natural_sort_observe(&plan, NULL, 0, NULL, 1, coordinate, 1, 0, NULL) == -2);
    assert(em_natural_sort_pack(&plan, &empty, 1, NULL, 4097, coordinate, 1, 0, NULL) == -2);
    EMCancel *cancel = em_cancel_create(); assert(cancel); em_cancel_set(cancel);
    assert(em_natural_sort_observe(&plan, &empty, 1, NULL, 1, coordinate, 1, 0, cancel) == -1);
    assert(em_natural_sort_pack(&plan, &empty, 1, NULL, 1, coordinate, 1, 0, cancel) == -1);
    assert(em_natural_sort_observe_flat(&plan, &empty, coordinate, 1, cancel) == -1);
    assert(em_natural_sort_observe_bucket(&plan, &empty, coordinate, 1, 7, cancel) == -1);
    assert(em_natural_sort_pack_flat(&plan, &empty, coordinate, 1, cancel) == -1);
    assert(!*coordinate); em_cancel_destroy(cancel);
    release(names); release(other); release(index); release(hits); release(mapping);
    printf("PASS: %zu guard-page name spans, empty arena, invalid coordinates/fragments and cancellation\n", cases);
    return 0;
}
