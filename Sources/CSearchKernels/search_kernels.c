#include "search_kernels.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

struct EMCancel { atomic_bool value; };
/* Empty validated arenas may have a null base. Normalize once before row
 * offset arithmetic; even adding zero to NULL is undefined in C. */
static const uint8_t empty_arena = 0;
EMCancel *em_cancel_create(void) {
    EMCancel *t = malloc(sizeof(*t));
    if (t) atomic_init(&t->value, 0);
    return t;
}
void em_cancel_set(EMCancel *t) { if (t) atomic_store_explicit(&t->value, 1, memory_order_relaxed); }
int em_cancelled(const EMCancel *t) { return t && atomic_load_explicit(&t->value, memory_order_relaxed); }
void em_cancel_destroy(EMCancel *t) { free(t); }
static double now_ms(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec * 1000.0 + (double)t.tv_nsec / 1000000.0;
}

/* Returns SIZE_MAX on no match. Vector loads stay inside [text, text+n). */
/* General scalar/long-needle path. An extra middle anchor is used only for
 * long needles with equal endpoints and a distinct middle byte; complete
 * verification remains mandatory. Every vector load stays inside the span. */
static inline __attribute__((always_inline)) size_t find_bytes_general(const uint8_t *text, size_t n, const uint8_t *q, size_t m, int simd) {
    if (!m) return 0;
    if (m > n) return SIZE_MAX;
    size_t i = 0, starts = n - m + 1;
#if defined(__aarch64__)
    if (simd) {
        uint8x16_t first = vdupq_n_u8(q[0]), last = vdupq_n_u8(q[m-1]);
        size_t middle=m/2;
        int use_middle=m>8 && q[0]==q[m-1] && q[middle]!=q[0];
        uint8x16_t middle_value=vdupq_n_u8(use_middle?q[middle]:0);
        for (; starts - i >= 16; i += 16) {
            uint8x16_t a = vceqq_u8(vld1q_u8(text+i), first);
            uint8x16_t b = vceqq_u8(vld1q_u8(text+i+m-1), last);
            /* Two 0xff byte lanes become two nibbles after SHRN. Keep one
             * bit per nibble and visit only candidates with CTZ, avoiding a
             * vector spill followed by sixteen scalar lane tests. */
            uint8x16_t mask = vandq_u8(a,b);
            if (__builtin_expect(!vmaxvq_u8(mask),1)) continue;
            if(use_middle) {
                mask=vandq_u8(mask,vceqq_u8(vld1q_u8(text+i+middle),middle_value));
                if(!vmaxvq_u8(mask))continue;
            }
            uint8x8_t nibbles = vshrn_n_u16(vreinterpretq_u16_u8(mask),4);
            uint64_t candidates = vget_lane_u64(vreinterpret_u64_u8(nibbles),0) & UINT64_C(0x1111111111111111);
            do {
                size_t j = (size_t)__builtin_ctzll(candidates) >> 2;
                if (m <= 2 || memcmp(text+i+j+1,q+1,m-2)==0) return i+j;
                candidates &= candidates - 1;
            } while (candidates);
        }
    }
#else
    (void)simd;
#endif
    for (; i<starts; ++i)
        if (text[i] == q[0] && text[i+m-1] == q[m-1] && (m <= 2 || memcmp(text+i+1,q+1,m-2)==0)) return i;
    return SIZE_MAX;
}

#if defined(__aarch64__)
/* memcpy permits unaligned word loads without aliasing UB. For 4...8 bytes,
 * the first/last four-byte windows cover the complete literal. */
static inline int short_literal_equal(const uint8_t *text,const uint8_t *q,size_t m,size_t anchor) {
    if(m==3){size_t remaining=anchor==1?2:1;return text[remaining]==q[remaining];}
    uint32_t a,b;memcpy(&a,text,4);memcpy(&b,q,4);
    if(a!=b)return 0;
    if(m==4)return 1;
    memcpy(&a,text+m-4,4);memcpy(&b,q+m-4,4);return a==b;
}
#endif
static inline __attribute__((always_inline)) size_t find_bytes(const uint8_t *text,size_t n,const uint8_t *q,size_t m,int simd) {
#if defined(__aarch64__)
    /* Single-byte queries need one equality vector, not duplicate anchors. */
    if(simd && m==1) {
        if(!n)return SIZE_MAX;
        if(text[0]==q[0])return 0;
        uint8x16_t value=vdupq_n_u8(q[0]);size_t i=0;
        for(;n-i>=16;i+=16) {
            uint8x16_t mask=vceqq_u8(vld1q_u8(text+i),value);
            if(!vmaxvq_u8(mask))continue;
            uint8x8_t nibbles=vshrn_n_u16(vreinterpretq_u16_u8(mask),4);
            uint64_t candidates=vget_lane_u64(vreinterpret_u64_u8(nibbles),0)&UINT64_C(0x1111111111111111);
            return i+((size_t)__builtin_ctzll(candidates)>>2);
        }
        for(;i<n;++i)if(text[i]==q[0])return i;
        return SIZE_MAX;
    }
    if(simd && m>=3 && m<=8) {
        if(m>n)return SIZE_MAX;
        size_t i=0,starts=n-m+1,anchor=(q[0]==q[m-1] && q[m/2]!=q[0])?m/2:m-1;
        uint8x16_t first=vdupq_n_u8(q[0]),second=vdupq_n_u8(q[anchor]);
        for(;starts-i>=16;i+=16) {
            uint8x16_t mask=vandq_u8(vceqq_u8(vld1q_u8(text+i),first),vceqq_u8(vld1q_u8(text+i+anchor),second));
            if(!vmaxvq_u8(mask))continue;
            uint8x8_t nibbles=vshrn_n_u16(vreinterpretq_u16_u8(mask),4);
            uint64_t candidates=vget_lane_u64(vreinterpret_u64_u8(nibbles),0)&UINT64_C(0x1111111111111111);
            do {
                size_t lane=(size_t)__builtin_ctzll(candidates)>>2;
                if(short_literal_equal(text+i+lane,q,m,anchor))return i+lane;
                candidates&=candidates-1;
            }while(candidates);
        }
        for(;i<starts;++i)if(text[i]==q[0] && text[i+anchor]==q[anchor] && short_literal_equal(text+i,q,m,anchor))return i;
        return SIZE_MAX;
    }
#endif
    return find_bytes_general(text,n,q,m,simd);
}

/* Count normalized Unicode scalars, not UTF-8 bytes. Validated UTF-8 permits
 * cheap length bounds and SIMD counts of non-continuation bytes. */
static int scalar_gap_matches(const uint8_t *key,size_t n,size_t wanted,int exact,int simd,const EMCancel *cancel) {
    if(n<wanted)return 0;
    if(!exact && (wanted<=1 || n/4>=wanted))return 1;
    if(exact && n/4+(n%4!=0)>wanted)return 0;
    size_t count=0,i=0;
#if defined(__aarch64__)
    if(simd)for(;n-i>=16;i+=16) {
        if((i&4095)==0 && em_cancelled(cancel))return -1;
        uint8x16_t tails=vceqq_u8(vandq_u8(vld1q_u8(key+i),vdupq_n_u8(0xc0)),vdupq_n_u8(0x80));
        count+=16-vaddvq_u8(vshrq_n_u8(tails,7));
        if(count>wanted)return exact?0:1;
        if(!exact && count==wanted)return 1;
    }
#else
    (void)simd;
#endif
    for(;i<n;++i) {
        if((i&4095)==0 && em_cancelled(cancel))return -1;
        count+=(key[i]&0xc0)!=0x80;
        if(count>wanted)return exact?0:1;
        if(!exact && count==wanted)return 1;
    }
    return count==wanted;
}
int em_filename_matches(const uint8_t *key,size_t n,const EMFilenamePattern *p,int simd,const EMCancel *cancel) {
    size_t m=p->literal_len;
    if(p->mode==EM_PATTERN_CONTAINS)return find_bytes(key,n,p->literal,m,simd)!=SIZE_MAX;
    if(p->mode!=EM_PATTERN_GENERAL) {
        if(n<m)return 0;
        if(p->mode==EM_PATTERN_SCALAR_GAP) {
            if(p->prefix_len>m)return 0;
            size_t a=p->prefix_len,b=m-a;
            if((a && memcmp(key,p->literal,a)) || (b && memcmp(key+n-b,p->literal+a,b)))return 0;
            return scalar_gap_matches(a?key+a:key,n-m,p->required_scalars,p->exact_scalars,simd,cancel);
        }
        if(!m)return 1;
        if(p->mode==EM_PATTERN_PREFIX)return memcmp(key,p->literal,m)==0;
        if(p->mode==EM_PATTERN_SUFFIX)return memcmp(key+n-m,p->literal,m)==0;
        if(p->mode!=EM_PATTERN_PREFIX_SUFFIX || p->prefix_len>m)return 0;
        size_t a=p->prefix_len,b=m-a;
        return (!a || memcmp(key,p->literal,a)==0) && (!b || memcmp(key+n-b,p->literal+a,b)==0);
    }
    size_t position=0,token=0,star=SIZE_MAX,retry=0,steps=0;
    while(position<n) {
        if((++steps&4095)==0 && em_cancelled(cancel))return -1;
        if(token<p->token_count && p->tokens[token]==EM_PATTERN_STAR) {
            star=token++;retry=position;
        } else if(token<p->token_count && p->tokens[token]==EM_PATTERN_ANY) {
            ++position;while(position<n && (key[position]&0xc0)==0x80)++position;
            ++token;
        } else if(token<p->token_count && p->tokens[token]==key[position]) {
            ++position;++token;
        } else if(star!=SIZE_MAX && retry<n) {
            ++retry;while(retry<n && (key[retry]&0xc0)==0x80)++retry;
            position=retry;token=star+1;
        } else return 0;
    }
    while(token<p->token_count && p->tokens[token]==EM_PATTERN_STAR)++token;
    return token==p->token_count;
}

int em_hit_better(EMHit a, EMHit b) { return a.rank != b.rank ? a.rank > b.rank : a.row < b.row; }
static int hit_compare(const void *pa, const void *pb) {
    EMHit a=*(const EMHit *)pa, b=*(const EMHit *)pb;
    return em_hit_better(a,b) ? -1 : em_hit_better(b,a) ? 1 : 0;
}
/* The heap root is the worst retained hit. */
static void retain_hit(EMHit *heap, size_t *count, size_t k, EMHit hit) {
    if (!k) return;
    if (*count < k) {
        size_t i=(*count)++; heap[i]=hit;
        while (i) {
            size_t p=(i-1)/2;
            if (!em_hit_better(heap[p],heap[i])) break;
            EMHit tmp=heap[p];heap[p]=heap[i];heap[i]=tmp;i=p;
        }
    } else if (em_hit_better(hit,heap[0])) {
        heap[0]=hit; size_t i=0;
        for (;;) {
            size_t left=i*2+1; if (left>=k) break;
            size_t worst=left, right=left+1;
            if (right<k && em_hit_better(heap[left],heap[right])) worst=right;
            if (!em_hit_better(heap[i],heap[worst])) break;
            EMHit tmp=heap[i];heap[i]=heap[worst];heap[worst]=tmp;i=worst;
        }
    }
}
static int boundary(uint8_t c) { return c==' ' || c=='_' || c=='-' || c=='.' || c=='/' || c=='(' || c=='['; }
static uint32_t rank_name(const uint8_t *name, size_t n, const uint8_t *q, size_t m, size_t first, int simd) {
    if (!m) return 0;
    if (n==m) return 4;
    if (!first) return 3;
    size_t pos=first;
    while (pos != SIZE_MAX) {
        if (pos && boundary(name[pos-1])) return 2;
        size_t from=pos+1;
        if (from>n || m>n-from) break;
        size_t next=find_bytes(name+from,n-from,q,m,simd);
        if (next==SIZE_MAX) break;
        pos=from+next;
    }
    return 1;
}

static int record_match(EMChunk *c, uint32_t row) {
    size_t words=((size_t)c->end-c->start+63)/64;
    size_t dense_bytes=words*sizeof(uint64_t);
    if (c->representation==0 && (c->count+1)*sizeof(uint32_t)>dense_bytes) {
        uint64_t *bits=calloc(words,sizeof(uint64_t)); if (!bits) return 0;
        for (size_t i=0;i<c->count;++i) { uint32_t r=c->rows[i]-c->start;bits[r/64]|=UINT64_C(1)<<(r%64); }
        free(c->rows);c->rows=NULL;c->capacity=0;c->bits=bits;c->representation=1;
    }
    if (c->representation==1) {
        uint32_t r=row-c->start;c->bits[r/64]|=UINT64_C(1)<<(r%64);
    } else {
        if (c->count==c->capacity) {
            size_t cap=c->capacity ? c->capacity*2 : 16;
            uint32_t *p=realloc(c->rows,cap*sizeof(uint32_t));if (!p)return 0;
            c->rows=p;c->capacity=cap;
        }
        c->rows[c->count]=row;
    }
    ++c->count;return 1;
}

static void finish_matches(EMChunk *c, size_t top_capacity) {
    size_t words=((size_t)c->end-c->start+63)/64, blocks=(words+7)/8;
    if(!c->status && c->representation==1) {
        c->ranks=malloc((blocks+1)*sizeof(uint32_t));
        if(!c->ranks)c->status=2;
        else {
            uint32_t count=0;
            for(size_t block=0;block<blocks;++block) {
                c->ranks[block]=count;
                size_t end=words<(block+1)*8?words:(block+1)*8;
                for(size_t word=block*8;word<end;++word)count+=(uint32_t)__builtin_popcountll(c->bits[word]);
            }
            c->ranks[blocks]=count;
        }
    }
    c->allocated_bytes=sizeof(*c)+top_capacity*sizeof(EMHit)+c->capacity*sizeof(uint32_t)+
        (c->bits?words*sizeof(uint64_t):0)+(c->ranks?(blocks+1)*sizeof(uint32_t):0);
}

/* Empty unfiltered queries are the complete interval. Construct the result in
 * its final representation instead of visiting names or growing a sparse list.
 * Work remains cancellable in at most 4096-row blocks, including array mode. */
static int match_interval(EMChunk *c,size_t k,const EMCancel *cancel) {
    size_t rows=(size_t)c->end-c->start;
    if(!rows)return 1;
    if(c->representation==2) {
        c->rows=malloc(rows*sizeof(uint32_t));if(!c->rows)return 0;
        c->capacity=rows;
        for(size_t first=0;first<rows;first+=4096) {
            if(em_cancelled(cancel)){c->status=1;return 1;}
            size_t end=rows-first>4096?first+4096:rows;
            for(size_t i=first;i<end;++i)c->rows[i]=c->start+(uint32_t)i;
        }
    } else {
        size_t words=(rows+63)/64;
        c->bits=malloc(words*sizeof(uint64_t));if(!c->bits)return 0;
        c->representation=1;
        for(size_t first=0;first<words;first+=64) {
            if(em_cancelled(cancel)){c->status=1;return 1;}
            size_t count=words-first>64?64:words-first;
            memset(c->bits+first,0xff,count*sizeof(uint64_t));
        }
        if(rows%64)c->bits[words-1]=(UINT64_C(1)<<(rows%64))-1;
    }
    c->count=rows;c->top_count=k;
    for(size_t i=0;i<k;++i)c->top[i]=(EMHit){c->start+(uint32_t)i,0};
    return 1;
}

EMChunk *em_search_chunk(const uint8_t *keys,const uint32_t *off,const uint8_t *kinds,
                        uint32_t start,uint32_t end,const uint8_t *q,size_t m,
                        int kind,size_t k,int simd,int materialized,const EMCancel *cancel,const EMFilenamePattern *pattern) {
    if(!keys)keys=&empty_arena;
    if(pattern && pattern->mode==EM_PATTERN_CONTAINS)pattern=NULL;
    int anchored=pattern && pattern->mode!=EM_PATTERN_GENERAL;
    EMChunk *c=calloc(1,sizeof(*c));if (!c)return NULL;
    c->start=start;c->end=end;c->representation=materialized?2:0;
    if (k > (size_t)end-start) k = (size_t)end-start;
    c->top=k?malloc(k*sizeof(EMHit)):NULL;
    if(k&&!c->top){c->status=2;return c;}
    double began=now_ms();
    if(!m && kind<0 && !pattern) {
        if(!match_interval(c,k,cancel))c->status=2;
        goto complete;
    }
    uint32_t row=start;
    size_t pos=off[start];
    while (row<end) {
        if (em_cancelled(cancel)) {c->status=1;break;}
        /* Bounded scans guarantee cancellation even for a zero-hit query. */
        uint32_t block_end=end-row>4096?row+4096:end;
        size_t block_limit=off[block_end];
        while(row<block_end) {
            size_t match=0;
            if(anchored) {
                if(kind>=0 && kinds[row]!=(uint8_t)kind){++row;continue;}
                int valid=em_filename_matches(keys+off[row],off[row+1]-off[row],pattern,simd,cancel);
                if(valid<0){c->status=1;break;}
                if(!valid){++row;continue;}
            } else if(kind>=0 || !m || m>64) {
                /* Long literals rarely fit short filenames. Scan per row so a
                 * repeated byte run across names cannot create huge numbers
                 * of impossible cross-boundary candidates. */
                if(kind>=0 && kinds[row]!=(uint8_t)kind){++row;continue;}
                match=find_bytes(keys+off[row],off[row+1]-off[row],q,m,simd);
                if(match==SIZE_MAX){++row;continue;}
            } else {
                if(pos<off[row])pos=off[row];
                size_t found=find_bytes(keys+pos,block_limit-pos,q,m,simd);
                if(found==SIZE_MAX){row=block_end;pos=block_limit;break;}
                size_t absolute=pos+found;
                /* Locate the containing row; bounded linear search then binary search. */
                unsigned steps=0;
                while(row<block_end && off[row+1]<=absolute && steps++<8)++row;
                if(row<block_end && off[row+1]<=absolute) {
                    uint32_t lo=row,hi=block_end;
                    while(lo<hi){uint32_t mid=lo+(hi-lo)/2;if(off[mid+1]<=absolute)lo=mid+1;else hi=mid;}row=lo;
                }
                if(row>=block_end){pos=block_limit;break;}
                /* A later start in this row has even less room for the literal. */
                if(m>off[row+1]-absolute){++row;pos=off[row];continue;}
                match=absolute-off[row];
            }
            if(pattern && !anchored) {
                int valid=em_filename_matches(keys+off[row],off[row+1]-off[row],pattern,simd,cancel);
                if(valid<0){c->status=1;break;}
                if(!valid){++row;pos=off[row];continue;}
            }
            if(!record_match(c,row)){c->status=2;break;}
            if(k) {
                EMHit h={row,rank_name(keys+off[row],off[row+1]-off[row],q,m,match,simd)};
                retain_hit(c->top,&c->top_count,k,h);
            }
            ++row;pos=off[row];
        }
        if(c->status)break;
        pos=off[row];
    }
complete:
    c->scan_rank_ms=now_ms()-began;
    double finishing=now_ms();
    if(c->top_count>1)qsort(c->top,c->top_count,sizeof(EMHit),hit_compare);
    finish_matches(c,k);
    c->finalize_ms=now_ms()-finishing;
    return c;
}
static int logical_row_compare(const void *left, const void *right) {
    uint32_t a=*(const uint32_t *)left,b=*(const uint32_t *)right;
    return a<b?-1:a>b?1:0;
}

EMChunk *em_search_fragments(const EMSearchFragment *fragments,size_t fragment_count,
                            const uint8_t *logical_kinds,uint32_t start,uint32_t end,
                            const uint8_t *q,size_t m,int kind,size_t k,int simd,
                            int materialized,const EMCancel *cancel,const EMFilenamePattern *pattern) {
    if(pattern && pattern->mode==EM_PATTERN_CONTAINS)pattern=NULL;
    int anchored=pattern && pattern->mode!=EM_PATTERN_GENERAL;
    EMChunk *c=calloc(1,sizeof(*c));if(!c)return NULL;
    c->start=start;c->end=end;c->representation=materialized?2:0;
    if(k>(size_t)end-start)k=(size_t)end-start;
    c->top=k?malloc(k*sizeof(EMHit)):NULL;
    if(k&&!c->top){c->status=2;return c;}
    double began=now_ms();
    for(size_t fragment=0;fragment<fragment_count && !c->status;++fragment) {
        if(em_cancelled(cancel)){c->status=1;break;}
        const EMSearchFragment *f=&fragments[fragment];
        if(!f->row_count)continue;
        const uint8_t *keys=f->keys?f->keys:&empty_arena;const uint32_t *off=f->offsets;
        const uint16_t *logical=f->logical_rows;
        uint32_t row=0;size_t pos=off[0];
        while(row<f->row_count) {
            if(em_cancelled(cancel)){c->status=1;break;}
            uint32_t block_end=f->row_count-row>4096?row+4096:f->row_count;
            size_t block_limit=off[block_end];
            while(row<block_end) {
                size_t match=0;
                if(anchored || kind>=0 || !m || m>64) {
                    uint32_t output=logical[row];
                    if(output==UINT16_MAX || output<start || output>=end ||
                       (kind>=0 && logical_kinds[output]!=(uint8_t)kind)){++row;continue;}
                    if(anchored) {
                        int valid=em_filename_matches(keys+off[row],off[row+1]-off[row],pattern,simd,cancel);
                        if(valid<0){c->status=1;break;}
                        if(!valid){++row;continue;}
                    } else {
                        match=find_bytes(keys+off[row],off[row+1]-off[row],q,m,simd);
                        if(match==SIZE_MAX){++row;continue;}
                    }
                } else {
                    // Keep the existing bulk SIMD scan over each shared arena;
                    // a logical-row gather does not force one scan per filename.
                    if(pos<off[row])pos=off[row];
                    size_t found=find_bytes(keys+pos,block_limit-pos,q,m,simd);
                    if(found==SIZE_MAX){row=block_end;pos=block_limit;break;}
                    size_t absolute=pos+found;unsigned steps=0;
                    while(row<block_end && off[row+1]<=absolute && steps++<8)++row;
                    if(row<block_end && off[row+1]<=absolute) {
                        uint32_t lo=row,hi=block_end;
                        while(lo<hi){uint32_t mid=lo+(hi-lo)/2;if(off[mid+1]<=absolute)lo=mid+1;else hi=mid;}row=lo;
                    }
                    if(row>=block_end){pos=block_limit;break;}
                    if(m>off[row+1]-absolute){++row;pos=off[row];continue;}
                    match=absolute-off[row];
                }
                uint32_t output=logical[row];
                if(output!=UINT16_MAX && output>=start && output<end) {
                    if(pattern && !anchored) {
                        int valid=em_filename_matches(keys+off[row],off[row+1]-off[row],pattern,simd,cancel);
                        if(valid<0){c->status=1;break;}
                        if(!valid){++row;pos=off[row];continue;}
                    }
                    if(!record_match(c,output)){c->status=2;break;}
                    if(k) {
                        EMHit h={output,rank_name(keys+off[row],off[row+1]-off[row],q,m,match,simd)};
                        retain_hit(c->top,&c->top_count,k,h);
                    }
                }
                ++row;pos=off[row];
            }
            if(c->status)break;
            pos=off[row];
        }
    }
    c->scan_rank_ms=now_ms()-began;
    double finishing=now_ms();
    // Fragments are scanned in physical order. Cursor and contains retain their
    // existing logical ascending-order contract for both sparse representations.
    if(c->representation!=1 && c->count>1)qsort(c->rows,c->count,sizeof(uint32_t),logical_row_compare);
    if(c->top_count>1)qsort(c->top,c->top_count,sizeof(EMHit),hit_compare);
    finish_matches(c,k);
    c->finalize_ms=now_ms()-finishing;
    return c;
}
EMChunk *em_filter_filename_chunk(const EMChunk *previous,const uint8_t *keys,const uint32_t *off,
                                 const EMSearchFragment *sources,size_t source_count,
                                 const uint32_t *addresses,const EMFilenamePattern *pattern,
                                 int simd,const EMCancel *cancel) {
    if(!keys)keys=&empty_arena;
    EMChunk *c=calloc(1,sizeof(*c));if(!c)return NULL;
    c->start=previous->start;c->end=previous->end;
    double began=now_ms();uint32_t cursor=c->start,rows[4096];size_t count;
    while((count=em_chunk_next(previous,&cursor,rows,4096))) {
        if(em_cancelled(cancel)){c->status=1;break;}
        for(size_t i=0;i<count;++i) {
            uint32_t row=rows[i],physical=row;
            const uint8_t *arena=keys;const uint32_t *offsets=off;
            if(addresses) {
                uint32_t address=addresses[row],source=address>>16;physical=address&0xffff;
                if(source>=source_count || physical>=sources[source].row_count){c->status=2;break;}
                arena=sources[source].keys?sources[source].keys:&empty_arena;offsets=sources[source].offsets;
            }
            int matched=em_filename_matches(arena+offsets[physical],offsets[physical+1]-offsets[physical],pattern,simd,cancel);
            if(matched<0){c->status=1;break;}
            if(matched && !record_match(c,row)){c->status=2;break;}
        }
        if(c->status)break;
    }
    c->scan_rank_ms=now_ms()-began;
    double finishing=now_ms();finish_matches(c,0);c->finalize_ms=now_ms()-finishing;
    return c;
}
EMChunk *em_ordered_chunk(const EMChunk *const *sources,size_t source_count,
                          const uint32_t *order,size_t order_count,
                          uint32_t start,uint32_t end,unsigned row_bits,const EMCancel *cancel) {
    EMChunk *c=calloc(1,sizeof(*c));if(!c)return NULL;
    c->start=start;c->end=end;
    if(row_bits==0 || row_bits>=32 || start>end || end>order_count ||
       (end>start && (!order || !sources))){c->status=3;return c;}
    const uint32_t mask=(UINT32_C(1)<<row_bits)-1;
    for(uint32_t position=start;position<end;++position) {
        if(!(position%4096) && em_cancelled(cancel)){c->status=1;break;}
        uint32_t coordinate=order[position],page=coordinate>>row_bits,row=coordinate&mask;
        if(page>=source_count || !sources[page] || sources[page]->status ||
           sources[page]->start!=0 || row>=sources[page]->end){c->status=3;break;}
        const EMChunk *source=sources[page];
        if((source->count==source->end || em_chunk_contains(source,row)) && !record_match(c,position)) {
            c->status=2;break;
        }
    }
    finish_matches(c,0);return c;
}
int em_chunk_is_subset(const EMChunk *selection,const EMChunk *coverage,const EMCancel *cancel) {
    if(!selection || !coverage || selection->status || coverage->status || selection->start>selection->end ||
       selection->start!=coverage->start || selection->end!=coverage->end)return -2;
    if(em_cancelled(cancel))return -1;
    if(selection->count>coverage->count)return 0;
    if(!selection->count || coverage->count==(uint64_t)coverage->end-coverage->start)return 1;
    if(selection->representation==1 && coverage->representation==1) {
        size_t words=((size_t)selection->end-selection->start+63)/64;
        for(size_t i=0;i<words;++i) {
            if(!(i%64) && em_cancelled(cancel))return -1;
            if(selection->bits[i]&~coverage->bits[i])return 0;
        }
    } else {
        uint32_t cursor=selection->start,rows[4096];size_t count;
        while((count=em_chunk_next(selection,&cursor,rows,4096))) {
            if(em_cancelled(cancel))return -1;
            for(size_t i=0;i<count;++i)if(!em_chunk_contains(coverage,rows[i]))return 0;
        }
    }
    return 1;
}
void em_chunk_destroy(EMChunk *c){if(c){free(c->rows);free(c->bits);free(c->ranks);free(c->top);free(c);}}
int em_chunk_contains(const EMChunk *c,uint32_t row){
    if(row<c->start||row>=c->end)return 0;
    if(c->representation==1){uint32_t i=row-c->start;return (int)((c->bits[i/64]>>(i%64))&1);}
    size_t lo=0,hi=c->count;while(lo<hi){size_t mid=lo+(hi-lo)/2;if(c->rows[mid]<row)lo=mid+1;else hi=mid;}
    return lo<c->count&&c->rows[lo]==row;
}
size_t em_chunk_next(const EMChunk *c,uint32_t *cursor,uint32_t *out,size_t cap){
    uint32_t row=*cursor<c->start?c->start:*cursor;size_t count=0;
    if(row>=c->end||!cap)return 0;
    if(c->representation!=1){
        size_t lo=0,hi=c->count;while(lo<hi){size_t mid=lo+(hi-lo)/2;if(c->rows[mid]<row)lo=mid+1;else hi=mid;}
        for(size_t i=lo;i<c->count&&count<cap;++i)out[count++]=c->rows[i];
    }else{
        size_t word=(row-c->start)/64,words=((size_t)c->end-c->start+63)/64;
        uint64_t bits=c->bits[word] & (UINT64_MAX<<((row-c->start)%64));
        while(word<words){
            while(bits&&count<cap){unsigned bit=__builtin_ctzll(bits);out[count++]=c->start+(uint32_t)(word*64+bit);bits&=bits-1;}
            if(count==cap)break;
            if(++word<words)bits=c->bits[word];
        }
    }
    *cursor=count?out[count-1]+1:c->end;return count;
}

int em_chunk_select(const EMChunk *c,uint64_t ordinal,uint32_t *row) {
    if(c->status || ordinal>=c->count)return 0;
    if(c->representation!=1){*row=c->rows[ordinal];return 1;}
    size_t words=((size_t)c->end-c->start+63)/64,blocks=(words+7)/8,lo=0,hi=blocks;
    while(lo<hi){size_t mid=lo+(hi-lo)/2;if(c->ranks[mid]<=ordinal)lo=mid+1;else hi=mid;}
    size_t word=(lo-1)*8;uint64_t remaining=ordinal-c->ranks[lo-1];
    for(;word<words;++word) {
        uint64_t bits=c->bits[word];unsigned count=(unsigned)__builtin_popcountll(bits);
        if(remaining>=count){remaining-=count;continue;}
        while(remaining){bits&=bits-1;--remaining;}
        *row=c->start+(uint32_t)(word*64+(unsigned)__builtin_ctzll(bits));return 1;
    }
    return 0;
}

int em_chunk_rank(const EMChunk *c,uint32_t row,uint64_t *ordinal) {
    if(c->status || row<c->start || row>=c->end)return 0;
    if(c->representation!=1) {
        size_t lo=0,hi=c->count;
        while(lo<hi){size_t mid=lo+(hi-lo)/2;if(c->rows[mid]<row)lo=mid+1;else hi=mid;}
        if(lo==c->count || c->rows[lo]!=row)return 0;
        *ordinal=lo;return 1;
    }
    uint32_t local=row-c->start;size_t word=local/64;unsigned bit=local%64;
    if(!(c->bits[word]&(UINT64_C(1)<<bit)))return 0;
    uint64_t rank=c->ranks[word/8];
    for(size_t i=word/8*8;i<word;++i)rank+=(unsigned)__builtin_popcountll(c->bits[i]);
    rank+=(unsigned)__builtin_popcountll(c->bits[word]&((UINT64_C(1)<<bit)-1));
    *ordinal=rank;return 1;
}

EMChunk *em_chunk_from_rows(uint32_t start,uint32_t end,const uint32_t *rows,size_t count,const EMCancel *cancel) {
    EMChunk *c=calloc(1,sizeof(*c));if(!c)return NULL;
    c->start=start;c->end=end;
    for(size_t i=0;i<count;++i) {
        if(!(i%4096) && em_cancelled(cancel)){c->status=1;break;}
        if(rows[i]<start || rows[i]>=end || (i && rows[i]<=rows[i-1]) || !record_match(c,rows[i])){c->status=2;break;}
    }
    finish_matches(c,0);return c;
}
