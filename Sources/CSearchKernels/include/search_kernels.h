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
enum {
    EM_PATTERN_CONTAINS = 0, EM_PATTERN_PREFIX = 1, EM_PATTERN_SUFFIX = 2,
    EM_PATTERN_PREFIX_SUFFIX = 3, EM_PATTERN_GENERAL = 4, EM_PATTERN_SCALAR_GAP = 5,
    EM_PATTERN_STAR = 256, EM_PATTERN_ANY = 257
};
/* All spans are borrowed for the synchronous call. Keys and literals are valid
 * normalized UTF-8. General tokens are literal bytes, STAR or ANY; ANY consumes
 * one Unicode scalar. PREFIX_SUFFIX concatenates its two literal anchors.
 * SCALAR_GAP applies the scalar constraint between those anchors. */
typedef struct {
    int mode;
    const uint8_t *literal;
    size_t literal_len, prefix_len;
    const uint16_t *tokens;
    size_t token_count;
    size_t required_scalars;
    int exact_scalars;
} EMFilenamePattern;
/* Returns 1/0 for a match/miss, -1 for cooperative cancellation. */
int em_filename_matches(const uint8_t *key, size_t key_len,
                        const EMFilenamePattern *pattern, int simd,
                        const EMCancel *cancel);
typedef struct {
    uint32_t start, end;
    uint64_t count;
    int representation; /* 0 sparse, 1 bitmap, 2 materialized */
    uint32_t *rows;
    uint64_t *bits;
    uint32_t *ranks; /* Bitmap prefix counts, one per eight words plus sentinel. */
    size_t capacity;
    EMHit *top;
    size_t top_count;
    size_t allocated_bytes;
    int status; /* 0 complete, 1 cancelled, 2 allocation failure, 3 invalid ordered input */
    double scan_rank_ms;
    double finalize_ms;
} EMChunk;

/* offsets has row_count+1 elements; each row is an independent UTF-8 key.
 * An optional filename plan fuses full matching into the scan and requires
 * top_k == 0. A null plan preserves literal/ranking semantics. */
EMChunk *em_search_chunk(const uint8_t *keys, const uint32_t *offsets,
                        const uint8_t *kinds, uint32_t start, uint32_t end,
                        const uint8_t *needle, size_t needle_len,
                        int kind, size_t top_k, int simd, int materialized,
                        const EMCancel *cancel, const EMFilenamePattern *pattern);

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
/* Temporary natural-sort proof, never persisted. Do not modify members outside
 * these functions. Shared literal bytes contain no ASCII digit. Numeric keys
 * are monotone range sketches; collisions still require the exact comparator.
 * Sources/offsets are validated borrowed spans as above. coordinates pack page
 * high32 / logical row low32, with <=4096 logical rows and page <2^20.
 * Each call returns 0 complete, -1 cancelled, -2 invalid coordinates/plan.
 * Observe EVERY matched row before packing any row of the same immutable set.
 * Packing rewrites only the caller's unpublished eight-byte hit buffer. */
enum { EM_NATURAL_PREFIX_CAPACITY = 256 };

/* Exact natural order over validated normalized UTF-8 spans. Leading zeros
 * have no weight; arbitrary-length ASCII digit runs never use fixed integers.
 * NULL is permitted only for an empty span. No pointer is retained. */
int em_natural_compare(const uint8_t *left, size_t left_length,
                       const uint8_t *right, size_t right_length);
typedef struct {
    uint8_t prefix[EM_NATURAL_PREFIX_CAPACITY];
    uint32_t prefix_length, numeric, has_finite, initialized;
    uint64_t minimum, maximum;
} EMNaturalSortPlan;
int em_natural_sort_initialize(EMNaturalSortPlan *plan, const uint8_t *key, size_t length);
int em_natural_sort_observe(EMNaturalSortPlan *plan, const EMSearchFragment *sources,
    size_t source_count, const uint32_t *addresses, uint32_t logical_count,
    const uint64_t *coordinates, size_t count, uint32_t page, const EMCancel *cancel);
int em_natural_sort_pack(const EMNaturalSortPlan *plan, const EMSearchFragment *sources,
    size_t source_count, const uint32_t *addresses, uint32_t logical_count,
    uint64_t *coordinates, size_t count, uint32_t page, const EMCancel *cancel);
/* Same proof over a validated flat canonical source, with high32 temporary
 * key / low32 canonical row coordinates. High words are ignored on input;
 * packing replaces only high words. Not limited to one 4096-row query page.
 * All rows in a collision group must be observed before repacking the group. */
int em_natural_sort_observe_flat(EMNaturalSortPlan *plan, const EMSearchFragment *source,
    const uint64_t *coordinates, size_t count, const EMCancel *cancel);
/* Observe every row with this high-word key, without a per-row side array.
 * Unselected rows do not enter the proof; the caller validates the full input.
 * Used only to choose between two exact sorting algorithms. */
int em_natural_sort_observe_bucket(EMNaturalSortPlan *plan, const EMSearchFragment *source,
    const uint64_t *coordinates, size_t count, uint32_t key, const EMCancel *cancel);
int em_natural_sort_pack_flat(const EMNaturalSortPlan *plan, const EMSearchFragment *source,
    uint64_t *coordinates, size_t count, const EMCancel *cancel);
EMChunk *em_search_fragments(const EMSearchFragment *fragments, size_t fragment_count,
                            const uint8_t *logical_kinds, uint32_t start, uint32_t end,
                            const uint8_t *needle, size_t needle_len,
                            int kind, size_t top_k, int simd, int materialized,
                            const EMCancel *cancel, const EMFilenamePattern *pattern);
/* Intersect an immutable selection with a filename predicate. For fragments,
 * addresses packs high16 source / low16 physical row, validated by Swift.
 * Flat spans are used when addresses is null. No predecessor data is retained. */
EMChunk *em_filter_filename_chunk(const EMChunk *previous,
                                 const uint8_t *keys, const uint32_t *offsets,
                                 const EMSearchFragment *sources, size_t source_count,
                                 const uint32_t *addresses, const EMFilenamePattern *pattern,
                                 int simd, const EMCancel *cancel);
/* Gather exact membership into positions of a previously sorted packed order.
 * Each source is one complete logical page selection (start == 0). Coordinates
 * pack page in the high bits, row in row_bits low bits. No filename bytes,
 * source selections or order pointers are retained. Status 3 means bad input. */
EMChunk *em_ordered_chunk(const EMChunk *const *sources, size_t source_count,
                          const uint32_t *order, size_t order_count,
                          uint32_t start, uint32_t end, unsigned row_bits,
                          const EMCancel *cancel);
/* Exact membership subset proof for equal logical spans: 1/0, -1 cancelled,
 * -2 invalid spans. Does not retain either selection. */
int em_chunk_is_subset(const EMChunk *selection, const EMChunk *coverage, const EMCancel *cancel);
void em_chunk_destroy(EMChunk *chunk);
int em_chunk_contains(const EMChunk *chunk, uint32_t row);
/* Advances cursor in ascending row order without materializing all matches. */
size_t em_chunk_next(const EMChunk *chunk, uint32_t *cursor, uint32_t *out, size_t cap);
int em_chunk_select(const EMChunk *chunk, uint64_t ordinal, uint32_t *row);
int em_chunk_rank(const EMChunk *chunk, uint32_t row, uint64_t *ordinal);
/* Strictly ascending validated rows; produces an unranked adaptive selection. */
EMChunk *em_chunk_from_rows(uint32_t start, uint32_t end, const uint32_t *rows,
                            size_t count, const EMCancel *cancel);
int em_hit_better(EMHit a, EMHit b);
#endif
