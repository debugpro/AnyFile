#include "search_kernels.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

struct EMCancel { atomic_bool value; };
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
static size_t find_bytes(const uint8_t *text, size_t n, const uint8_t *q, size_t m, int simd) {
    if (!m) return 0;
    if (m > n) return SIZE_MAX;
    size_t i = 0, starts = n - m + 1;
#if defined(__aarch64__)
    if (simd) {
        uint8x16_t first = vdupq_n_u8(q[0]), last = vdupq_n_u8(q[m-1]);
        for (; starts - i >= 16; i += 16) {
            uint8x16_t a = vceqq_u8(vld1q_u8(text+i), first);
            uint8x16_t b = vceqq_u8(vld1q_u8(text+i+m-1), last);
            uint8x16_t candidates = vandq_u8(a, b);
            if (vmaxvq_u8(candidates)) {
                uint8_t lanes[16]; vst1q_u8(lanes, candidates);
                for (size_t j=0; j<16; ++j)
                    if (lanes[j] && (m <= 2 || memcmp(text+i+j+1, q+1, m-2) == 0)) return i+j;
            }
        }
    }
#else
    (void)simd;
#endif
    for (; i<starts; ++i)
        if (text[i] == q[0] && text[i+m-1] == q[m-1] && (m <= 2 || memcmp(text+i+1,q+1,m-2)==0)) return i;
    return SIZE_MAX;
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

EMChunk *em_search_chunk(const uint8_t *keys,const uint32_t *off,const uint8_t *kinds,
                        uint32_t start,uint32_t end,const uint8_t *q,size_t m,
                        int kind,size_t k,int simd,int materialized,const EMCancel *cancel) {
    EMChunk *c=calloc(1,sizeof(*c));if (!c)return NULL;
    c->start=start;c->end=end;c->representation=materialized?2:0;
    if (k > (size_t)end-start) k = (size_t)end-start;
    c->top=k?malloc(k*sizeof(EMHit)):NULL;
    if(k&&!c->top){c->status=2;return c;}
    double began=now_ms();
    uint32_t row=start;
    size_t pos=off[start];
    while (row<end) {
        if (em_cancelled(cancel)) {c->status=1;break;}
        /* Bounded scans guarantee cancellation even for a zero-hit query. */
        uint32_t block_end=end-row>4096?row+4096:end;
        size_t block_limit=off[block_end];
        while(row<block_end) {
            size_t match=0;
            if(kind>=0 || !m) {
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
                if(m>off[row+1]-absolute){pos=absolute+1;continue;}
                match=absolute-off[row];
            }
            if(!record_match(c,row)){c->status=2;break;}
            EMHit h={row,rank_name(keys+off[row],off[row+1]-off[row],q,m,match,simd)};
            retain_hit(c->top,&c->top_count,k,h);
            ++row;pos=off[row];
        }
        if(c->status)break;
        pos=off[row];
    }
    c->scan_rank_ms=now_ms()-began;
    double finishing=now_ms();
    if(c->top_count>1)qsort(c->top,c->top_count,sizeof(EMHit),hit_compare);
    c->allocated_bytes=sizeof(*c)+k*sizeof(EMHit)+c->capacity*sizeof(uint32_t)+
        (c->bits?((size_t)end-start+63)/64*sizeof(uint64_t):0);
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
                            int materialized,const EMCancel *cancel) {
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
        const uint8_t *keys=f->keys;const uint32_t *off=f->offsets;
        const uint16_t *logical=f->logical_rows;
        uint32_t row=0;size_t pos=off[0];
        while(row<f->row_count) {
            if(em_cancelled(cancel)){c->status=1;break;}
            uint32_t block_end=f->row_count-row>4096?row+4096:f->row_count;
            size_t block_limit=off[block_end];
            while(row<block_end) {
                size_t match=0;
                if(kind>=0 || !m) {
                    uint32_t output=logical[row];
                    if(output==UINT16_MAX || output<start || output>=end ||
                       (kind>=0 && logical_kinds[output]!=(uint8_t)kind)){++row;continue;}
                    match=find_bytes(keys+off[row],off[row+1]-off[row],q,m,simd);
                    if(match==SIZE_MAX){++row;continue;}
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
                    if(m>off[row+1]-absolute){pos=absolute+1;continue;}
                    match=absolute-off[row];
                }
                uint32_t output=logical[row];
                if(output!=UINT16_MAX && output>=start && output<end) {
                    if(!record_match(c,output)){c->status=2;break;}
                    EMHit h={output,rank_name(keys+off[row],off[row+1]-off[row],q,m,match,simd)};
                    retain_hit(c->top,&c->top_count,k,h);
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
    c->allocated_bytes=sizeof(*c)+k*sizeof(EMHit)+c->capacity*sizeof(uint32_t)+
        (c->bits?((size_t)end-start+63)/64*sizeof(uint64_t):0);
    c->finalize_ms=now_ms()-finishing;
    return c;
}
void em_chunk_destroy(EMChunk *c){if(c){free(c->rows);free(c->bits);free(c->top);free(c);}}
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
