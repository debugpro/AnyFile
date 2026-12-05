#ifndef SEARCH_KERNELS_H
#define SEARCH_KERNELS_H
#include <stddef.h>
#include <stdint.h>

typedef struct EMCancel EMCancel;
EMCancel *em_cancel_create(void);
void em_cancel_set(EMCancel *token);
int em_cancelled(const EMCancel *token);
void em_cancel_destroy(EMCancel *token);

typedef struct { uint32_t row; uint32_t rank; } EMHit;
typedef struct {
    uint32_t start, end;
    uint64_t count;
    int representation; /* 0 sparse, 1 bitmap, 2 materialized */
    uint32_t *rows;
    uint64_t *bits;
    size_t capacity;
    EMHit *top;
    size_t top_count;
    size_t allocated_bytes;
    int status; /* 0 complete, 1 cancelled, 2 allocation failure */
    double scan_rank_ms;
    double finalize_ms;
} EMChunk;

/* offsets has row_count+1 elements; each row is an independent UTF-8 key. */
EMChunk *em_search_chunk(const uint8_t *keys, const uint32_t *offsets,
                        const uint8_t *kinds, uint32_t start, uint32_t end,
                        const uint8_t *needle, size_t needle_len,
                        int kind, size_t top_k, int simd, int materialized,
                        const EMCancel *cancel);

/* A bounded query page may borrow several immutable physical name ranges.
 * Offsets remain absolute into keys. logical_rows maps each physical row to a
 * unique logical page row, or UINT16_MAX for a deleted/unselected row. The
 * owning Swift snapshot validates bounds and uniqueness before this call.
 * Logical rows, including kind overrides, are the only public result IDs. */
typedef struct {
    const uint8_t *keys;
    const uint32_t *offsets;
    const uint16_t *logical_rows;
    uint32_t row_count;
} EMSearchFragment;
EMChunk *em_search_fragments(const EMSearchFragment *fragments, size_t fragment_count,
                            const uint8_t *logical_kinds, uint32_t start, uint32_t end,
                            const uint8_t *needle, size_t needle_len,
                            int kind, size_t top_k, int simd, int materialized,
                            const EMCancel *cancel);
void em_chunk_destroy(EMChunk *chunk);
int em_chunk_contains(const EMChunk *chunk, uint32_t row);
/* Advances cursor in ascending row order without materializing all matches. */
size_t em_chunk_next(const EMChunk *chunk, uint32_t *cursor, uint32_t *out, size_t cap);
int em_hit_better(EMHit a, EMHit b);
#endif
