#include "search_kernels.h"
#include <string.h>

static int digit(uint8_t value) { return value >= '0' && value <= '9'; }

int em_natural_compare(const uint8_t *left, size_t left_length,
                       const uint8_t *right, size_t right_length) {
    size_t a = 0, b = 0;
    while (a < left_length && b < right_length) {
        if (digit(left[a]) && digit(right[b])) {
            size_t az = a, bz = b;
            while (az < left_length && left[az] == '0') ++az;
            while (bz < right_length && right[bz] == '0') ++bz;
            size_t ae = az, be = bz;
            while (ae < left_length && digit(left[ae])) ++ae;
            while (be < right_length && digit(right[be])) ++be;
            if (ae - az != be - bz) return ae - az < be - bz ? -1 : 1;
            if (ae != az) {
                int order = memcmp(left + az, right + bz, ae - az);
                if (order) return order < 0 ? -1 : 1;
            }
            a = ae; b = be;
        } else {
            if (left[a] != right[b]) return left[a] < right[b] ? -1 : 1;
            ++a; ++b;
        }
    }
    return a == left_length && b == right_length ? 0 : a == left_length ? -1 : 1;
}

/* Overflow is an ordered bucket above all finite UInt64 values, never a wrapped
 * integer. The caller already proved the first byte is a digit. */
static int number(const uint8_t *key, size_t length, uint64_t *result) {
    uint64_t value = 0;
    for (size_t i = 0; i < length && digit(key[i]); ++i) {
        unsigned next = key[i] - '0';
        if (value > UINT64_MAX / 10 || (value == UINT64_MAX / 10 && next > UINT64_MAX % 10)) return 0;
        value = value * 10 + next;
    }
    *result = value;
    return 1;
}

int em_natural_sort_initialize(EMNaturalSortPlan *plan, const uint8_t *key, size_t length) {
    if (!plan || (length && !key)) return -2;
    memset(plan, 0, sizeof(*plan));
    size_t i = 0;
    while (i < length && i < EM_NATURAL_PREFIX_CAPACITY && !digit(key[i])) {
        plan->prefix[i] = key[i]; ++i;
    }
    plan->prefix_length = (uint32_t)i;
    plan->numeric = i < length && digit(key[i]);
    plan->minimum = UINT64_MAX;
    plan->initialized = 1;
    return 0;
}

static int shape(const EMNaturalSortPlan *plan, const EMSearchFragment *sources,
                 size_t source_count, const uint32_t *addresses, uint32_t logical_count,
                 const uint64_t *coordinates, size_t count, uint32_t page) {
    return plan && plan->initialized == 1 && plan->prefix_length <= EM_NATURAL_PREFIX_CAPACITY &&
        plan->numeric <= 1 && plan->has_finite <= 1 &&
        (!plan->has_finite || plan->minimum <= plan->maximum) &&
        sources && source_count && source_count <= 16 && (addresses || source_count == 1) &&
        logical_count <= 4096 && (!count || coordinates) && page < (1u << 20);
}

static int span(const EMSearchFragment *sources, size_t source_count, const uint32_t *addresses,
                uint32_t logical_count, uint64_t coordinate, uint32_t page,
                const uint8_t **key, size_t *length) {
    if (coordinate >> 32 != page) return 0;
    uint32_t row = (uint32_t)coordinate;
    if (row >= logical_count) return 0;
    uint32_t physical = addresses ? addresses[row] : row;
    size_t source = addresses ? physical >> 16 : 0;
    if (addresses) physical &= 0xffff;
    if (source >= source_count || physical >= sources[source].row_count || !sources[source].offsets) return 0;
    const EMSearchFragment *view = sources + source;
    uint32_t start = view->offsets[physical], end = view->offsets[physical + 1];
    if (start > end || (end && !view->keys)) return 0;
    static const uint8_t empty = 0;
    *key = view->keys ? view->keys + start : &empty;
    *length = (size_t)end - start;
    return 1;
}

int em_natural_sort_observe(EMNaturalSortPlan *plan, const EMSearchFragment *sources,
    size_t source_count, const uint32_t *addresses, uint32_t logical_count,
    const uint64_t *coordinates, size_t count, uint32_t page, const EMCancel *cancel) {
    if (!shape(plan, sources, source_count, addresses, logical_count, coordinates, count, page)) return -2;
    for (size_t i = 0; i < count; ++i) {
        if (!(i & 4095) && em_cancelled(cancel)) return -1;
        const uint8_t *key; size_t length;
        if (!span(sources, source_count, addresses, logical_count, coordinates[i], page, &key, &length)) return -2;
        size_t common = 0, limit = plan->prefix_length < length ? plan->prefix_length : length;
        while (common < limit && key[common] == plan->prefix[common]) ++common;
        if (common < plan->prefix_length) {
            plan->prefix_length = (uint32_t)common; plan->numeric = 0;
        }
        if (plan->numeric) {
            if (length <= common || !digit(key[common])) { plan->numeric = 0; continue; }
            uint64_t value;
            if (number(key + common, length - common, &value)) {
                if (value < plan->minimum) plan->minimum = value;
                if (value > plan->maximum) plan->maximum = value;
                plan->has_finite = 1;
            }
        }
    }
    return 0;
}

int em_natural_sort_pack(const EMNaturalSortPlan *plan, const EMSearchFragment *sources,
    size_t source_count, const uint32_t *addresses, uint32_t logical_count,
    uint64_t *coordinates, size_t count, uint32_t page, const EMCancel *cancel) {
    if (!shape(plan, sources, source_count, addresses, logical_count, coordinates, count, page)) return -2;
    unsigned shift = 0;
    if (plan->numeric && plan->has_finite) {
        uint64_t span = plan->maximum - plan->minimum;
        while ((span >> shift) > UINT32_MAX) ++shift;
    }
    for (size_t i = 0; i < count; ++i) {
        if (!(i & 4095) && em_cancelled(cancel)) return -1;
        const uint8_t *key; size_t length;
        uint64_t address = coordinates[i];
        if (!span(sources, source_count, addresses, logical_count, address, page, &key, &length) ||
            length < plan->prefix_length ||
            (plan->prefix_length && memcmp(key, plan->prefix, plan->prefix_length))) return -2;
        key += plan->prefix_length; length -= plan->prefix_length;
        uint32_t prefix = 0;
        if (plan->numeric) {
            if (!length || !digit(key[0])) return -2;
            uint64_t value;
            if (!number(key, length, &value)) prefix = UINT32_MAX;
            else {
                if (!plan->has_finite || value < plan->minimum || value > plan->maximum) return -2;
                prefix = (uint32_t)((value - plan->minimum) >> shift);
            }
        } else {
            for (size_t j = 0; j < length && j < 4; ++j) {
                int numeric = digit(key[j]);
                prefix |= (uint32_t)(numeric ? '0' : key[j]) << (24 - (unsigned)j * 8);
                if (numeric) break;
            }
        }
        coordinates[i] = (uint64_t)prefix << 32 | page << 12 | (uint32_t)address;
    }
    return 0;
}

static int flat_shape(const EMNaturalSortPlan *plan, const EMSearchFragment *source,
                      const uint64_t *coordinates, size_t count) {
    return plan && plan->initialized == 1 && plan->prefix_length <= EM_NATURAL_PREFIX_CAPACITY &&
        plan->numeric <= 1 && plan->has_finite <= 1 &&
        (!plan->has_finite || plan->minimum <= plan->maximum) &&
        source && source->offsets && (!count || coordinates);
}

static int observe_flat(EMNaturalSortPlan *plan, const EMSearchFragment *source,
    const uint64_t *coordinates, size_t count, const uint32_t *selected_key, const EMCancel *cancel) {
    if (!flat_shape(plan, source, coordinates, count)) return -2;
    for (size_t i = 0; i < count; ++i) {
        if (!(i & 4095) && em_cancelled(cancel)) return -1;
        if (selected_key && coordinates[i] >> 32 != *selected_key) continue;
        const uint8_t *key; size_t length;
        if (!span(source, 1, NULL, source->row_count, (uint32_t)coordinates[i], 0, &key, &length)) return -2;
        size_t common = 0, limit = plan->prefix_length < length ? plan->prefix_length : length;
        while (common < limit && key[common] == plan->prefix[common]) ++common;
        if (common < plan->prefix_length) { plan->prefix_length = (uint32_t)common; plan->numeric = 0; }
        if (plan->numeric) {
            if (length <= common || !digit(key[common])) { plan->numeric = 0; continue; }
            uint64_t value;
            if (number(key + common, length - common, &value)) {
                if (value < plan->minimum) plan->minimum = value;
                if (value > plan->maximum) plan->maximum = value;
                plan->has_finite = 1;
            }
        }
    }
    return 0;
}

int em_natural_sort_observe_flat(EMNaturalSortPlan *plan, const EMSearchFragment *source,
    const uint64_t *coordinates, size_t count, const EMCancel *cancel) {
    return observe_flat(plan, source, coordinates, count, NULL, cancel);
}

int em_natural_sort_observe_bucket(EMNaturalSortPlan *plan, const EMSearchFragment *source,
    const uint64_t *coordinates, size_t count, uint32_t key, const EMCancel *cancel) {
    return observe_flat(plan, source, coordinates, count, &key, cancel);
}

int em_natural_sort_pack_flat(const EMNaturalSortPlan *plan, const EMSearchFragment *source,
    uint64_t *coordinates, size_t count, const EMCancel *cancel) {
    if (!flat_shape(plan, source, coordinates, count)) return -2;
    unsigned shift = 0;
    if (plan->numeric && plan->has_finite) {
        uint64_t range = plan->maximum - plan->minimum;
        while ((range >> shift) > UINT32_MAX) ++shift;
    }
    for (size_t i = 0; i < count; ++i) {
        if (!(i & 4095) && em_cancelled(cancel)) return -1;
        const uint8_t *key; size_t length;
        uint32_t row = (uint32_t)coordinates[i];
        if (!span(source, 1, NULL, source->row_count, row, 0, &key, &length) ||
            length < plan->prefix_length ||
            (plan->prefix_length && memcmp(key, plan->prefix, plan->prefix_length))) return -2;
        key += plan->prefix_length; length -= plan->prefix_length;
        uint32_t prefix = 0;
        if (plan->numeric) {
            if (!length || !digit(key[0])) return -2;
            uint64_t value;
            if (!number(key, length, &value)) prefix = UINT32_MAX;
            else {
                if (!plan->has_finite || value < plan->minimum || value > plan->maximum) return -2;
                prefix = (uint32_t)((value - plan->minimum) >> shift);
            }
        } else {
            for (size_t j = 0; j < length && j < 4; ++j) {
                int numeric = digit(key[j]);
                prefix |= (uint32_t)(numeric ? '0' : key[j]) << (24 - (unsigned)j * 8);
                if (numeric) break;
            }
        }
        coordinates[i] = (uint64_t)prefix << 32 | row;
    }
    return 0;
}
