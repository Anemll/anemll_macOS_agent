/* Gemma 4 E2B multimodal inference. The inference loop calls Forge's Swift Core AI C ABI directly. */
#include "gemma4_native.h"
#include <arm_neon.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

typedef void *Handle;
typedef _Float16 Half;
extern int cai_abi_version(void);
extern void cai_release(Handle);
extern Handle cai_model_load(const char *, int, int, char *, int);
extern Handle cai_function_load(Handle, const char *, char *, int);
extern Handle cai_buffer_create(int, int, const int64_t *, const int64_t *, char *, int);
extern void *cai_buffer_address(Handle);
extern int64_t cai_buffer_nbytes(Handle);
extern Handle cai_binding_create(Handle, int, const char **, Handle *, int, const char **, Handle *,
                                 int, const char **, Handle *, char *, int);
extern int cai_run(int, Handle *, double *, char *, int);

enum { DEC, V4, V8, PF, DR, NFUNC };
enum { TOK, PLE, SCALE, GCOS, GSIN, LCOS, LSIN, SID, SSCALE, SW, NMAP };
enum { VOC = 262144, ERR = 4096, CTX = 32768, MAX_BIND = 16 };
static const int widths[] = {1, 4, 8, 128, 0};
static const char *entries[] = {"decode", "verify", "verify8", "prefill_128", "mtp_drafter"};
static const char *ropes[] = {"pos_emb_cos", "pos_emb_sin", "pos_emb_local_cos",
                              "pos_emb_local_sin"};
static const char *caches[] = {"kv_cache_k_0", "kv_cache_k_1", "kv_cache_v_0", "kv_cache_v_1"};
static const char *slices[] = {"kv_slice_k_0", "kv_slice_k_1", "kv_slice_v_0", "kv_slice_v_1"};
static const int layers[] = {12, 3}, dims[] = {256, 512};
static const struct {
    const char *name;
    size_t bytes;
} files[NMAP] = {{"tokens", VOC * 384},
                 {"layers", VOC * 35 * 128},
                 {"scales", VOC * 36 * 4},
                 {"pos_emb_cos", 4097 * 512 * 4},
                 {"pos_emb_sin", 4097 * 512 * 4},
                 {"pos_emb_local_cos", 4097 * 256 * 4},
                 {"pos_emb_local_sin", 4097 * 256 * 4},
                 {"scan_ids", VOC * 4},
                 {"scan_scales", VOC * 4},
                 {"scan_weights", VOC * 256}};
typedef struct {
    Handle fn, binding;
    Handle in[MAX_BIND], out[MAX_BIND];
    const char *ik[MAX_BIND], *ok[MAX_BIND];
    int ni, no;
    float *x, *ple, *rope[4], *mask[2];
    int32_t *pos;
    Half *patch[4], *hidden, *scores, *proj;
} Entry;

struct G4 {
    Handle target, drafter, kv[4], allocated[128];
    int nalloc, history[2], long_model;
    size_t map_size[NMAP];
    char target_path[PATH_MAX], draft_path[PATH_MAX];
    Half *cache[4], hidden[1536];
    void *map[NMAP];
    const unsigned char *data[NMAP];
    Entry entry[NFUNC];
    int pos;
    float lut2[256][4], lut4[256][2];
};

static double now_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-6; }
static int stop(int t) { return t == 1 || t == 50 || t == 106; }
static int fail(char *e, const char *s) {
    snprintf(e, ERR, "%s", s);
    return -1;
}

static void release_state(G4 *m) {
    if (!m)
        return;
    for (int i = NFUNC - 1; i >= 0; --i) {
        if (m->entry[i].binding)
            cai_release(m->entry[i].binding);
        if (m->entry[i].fn)
            cai_release(m->entry[i].fn);
    }
    while (m->nalloc)
        cai_release(m->allocated[--m->nalloc]);
}

void g4_close(G4 *m) {
    if (!m) return;
    release_state(m);
    if (m->target)
        cai_release(m->target);
    if (m->drafter)
        cai_release(m->drafter);
    for (int i = 0; i < NMAP; ++i)
        if (m->map[i])
            munmap(m->map[i], m->map_size[i]);
    free(m);
}

static Handle alloc_buf(G4 *m, int type, int rank, const int64_t *shape, char *err) {
    if (m->nalloc >= 128) {
        fail(err, "Buffer limit");
        return NULL;
    }
    Handle h = cai_buffer_create(type, rank, shape, NULL, err, ERR);
    if (!h)
        return NULL;
    m->allocated[m->nalloc++] = h;
    int64_t bytes = type == 0 ? 2 : 4;
    for (int i = 0; i < rank; ++i)
        bytes *= shape[i];
    if (!cai_buffer_address(h) || cai_buffer_nbytes(h) < bytes) {
        fail(err, "Invalid Core AI buffer");
        return NULL;
    }
    return h;
}

static void *port(G4 *m, Entry *f, int out, const char *key, int dtype, int rank,
                  const int64_t *shape, char *err) {
    Handle h = alloc_buf(m, dtype, rank, shape, err);
    if (!h)
        return NULL;
    if (out) {
        f->ok[f->no] = key;
        f->out[f->no++] = h;
    } else {
        f->ik[f->ni] = key;
        f->in[f->ni++] = h;
    }
    return cai_buffer_address(h);
}

// Match Forge's per-asset cache recovery. Never remove source weights or other
// specializations. Core AI can report MPSGraph cache lookup failures as nilError.
extern int forge_rebuild_gemma_cache(const char *path);
extern void forge_log_gemma_coreai(const char *msg);

static const char *base_name(const char *path) {
    const char *s = strrchr(path, '/');
    return s ? s + 1 : path;
}

static void g4_logf(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    forge_log_gemma_coreai(buf);
}

static Handle load_asset(const char *path, char *err) {
    static const useconds_t delays[3] = { 250000, 600000, 1200000 };
    const char *name = base_name(path);
    double t0 = now_ms();
    Handle h = cai_model_load(path, 0, 1, err, ERR);
    if (h) {
        g4_logf("load_asset OK %s attempt=0 elapsed=%.0fms", name, now_ms() - t0);
        return h;
    }
    g4_logf("load_asset FAIL %s attempt=0 elapsed=%.0fms err=%.240s", name, now_ms() - t0, err);
    for (int i = 0; i < 3 && !h && strstr(err, "nilError"); ++i) {
        g4_logf("load_asset RETRY %s attempt=%d sleep=%ums", name, i + 1, (unsigned)(delays[i] / 1000));
        usleep(delays[i]);
        err[0] = 0;
        double tr = now_ms();
        h = cai_model_load(path, 0, 1, err, ERR);
        if (h) {
            g4_logf("load_asset OK %s attempt=%d elapsed=%.0fms", name, i + 1, now_ms() - tr);
            return h;
        }
        g4_logf("load_asset FAIL %s attempt=%d elapsed=%.0fms err=%.240s", name, i + 1, now_ms() - tr, err);
    }
    if (h || !strstr(err, "nilError")) return h;
    g4_logf("load_asset PURGE_AND_RECOMPILE %s path=%s", name, path);
    if (!forge_rebuild_gemma_cache(path)) {
        g4_logf("load_asset PURGE_FAILED %s", name);
        return NULL;
    }
    usleep(250000);
    err[0] = 0;
    double tb = now_ms();
    h = cai_model_load(path, 0, 1, err, ERR);
    g4_logf("load_asset POST_REBUILD_%s %s elapsed=%.0fms err=%.240s", h ? "OK" : "FAIL", name, now_ms() - tb, h ? "" : err);
    return h;
}

// A valid AIModel may still fail when MPSGraph opens a cached function.
// Keep KV and any already-bound functions alive during targeted backoff retries
// before deleting a cached asset.
static Handle load_function(G4 *m, int k, const char *name, char *err) {
    static const useconds_t delays[3] = { 250000, 600000, 1200000 };
    Handle *owner = k == DR ? &m->drafter : &m->target;
    const char *path = k == DR ? m->draft_path : m->target_path;
    const char *asset = base_name(path);
    double t0 = now_ms();
    Handle fn = cai_function_load(*owner, name, err, ERR);
    if (fn) {
        g4_logf("load_function OK %s:%s attempt=0 elapsed=%.0fms", asset, name, now_ms() - t0);
        return fn;
    }
    g4_logf("load_function FAIL %s:%s attempt=0 elapsed=%.0fms err=%.240s", asset, name, now_ms() - t0, err);
    for (int i = 0; i < 3 && !fn && strstr(err, "nilError"); ++i) {
        g4_logf("load_function RETRY %s:%s attempt=%d sleep=%ums", asset, name, i + 1, (unsigned)(delays[i] / 1000));
        usleep(delays[i]);
        err[0] = 0;
        double tr = now_ms();
        fn = cai_function_load(*owner, name, err, ERR);
        if (fn) {
            g4_logf("load_function OK %s:%s attempt=%d elapsed=%.0fms", asset, name, i + 1, now_ms() - tr);
            return fn;
        }
        g4_logf("load_function FAIL %s:%s attempt=%d elapsed=%.0fms err=%.240s", asset, name, i + 1, now_ms() - tr, err);
    }
    if (fn || !strstr(err, "nilError")) return fn;
    g4_logf("load_function PURGE_AND_RECOMPILE %s:%s err=%.240s", asset, name, err);
    fprintf(stderr, "Reopening Core AI function %s after %s\n", name, err);
    cai_release(*owner);
    *owner = NULL;
    if (!forge_rebuild_gemma_cache(path)) {
        g4_logf("load_function PURGE_FAILED %s:%s", asset, name);
        return NULL;
    }
    usleep(250000);
    err[0] = 0;
    double tb = now_ms();
    *owner = cai_model_load(path, 0, 1, err, ERR);
    fn = *owner ? cai_function_load(*owner, name, err, ERR) : NULL;
    g4_logf("load_function POST_REBUILD_%s %s:%s elapsed=%.0fms err=%.240s", fn ? "OK" : "FAIL", asset, name, now_ms() - tb, fn ? "" : err);
    return fn;
}

static int bind_entry(G4 *m, int k, char *err) {
    Entry *f = &m->entry[k];
    if (f->binding) return 0;
    char name[96];
    snprintf(name, sizeof name, "%s_cache_%d", entries[k], m->history[1]);
    f->fn = load_function(m, k, m->long_model ? name : entries[k], err);
    if (!f->fn)
        return -1;
    const int n = widths[k], t = n ? n : 1;
    for (int j = 0; j < 4; ++j) {
        f->ik[f->ni] = caches[j];
        f->in[f->ni++] = m->kv[j];
    }
#define PORT(ptr, io, name, dt, r, ...)                                                            \
    do {                                                                                           \
        (ptr) = port(m, f, io, name, dt, r, (int64_t[]){__VA_ARGS__}, err);                        \
        if (!(ptr))                                                                                \
            return -1;                                                                             \
    } while (0)
    for (int j = 0; j < 4; j++)
        PORT(f->rope[j], 0, ropes[j], 1, 4, 1, t, 1, j < 2 ? 512 : 256);
    PORT(f->mask[0], 0, "mask_local", 1, 4, 1, 1, t, 544 + n);
    PORT(f->mask[1], 0, "mask_global", 1, 4, 1, 1, t, m->history[1] + n);
    if (k == DR) {
        PORT(f->x, 0, "activations", 1, 3, 1, 1, 3072);
        PORT(f->pos, 0, "input_pos", 2, 1, 1);
        PORT(f->scores, 1, "centroid_logits", 0, 3, 1, 1, 2048);
        PORT(f->hidden, 1, "last_hidden", 0, 3, 1, 1, 256);
        PORT(f->proj, 1, "projected_activations", 0, 3, 1, 1, 1536);
    } else {
        PORT(f->x, 0, "embeddings", 1, 3, 1, t, 1536);
        PORT(f->ple, 0, "per_layer_embeddings", 1, 4, 1, t, 35, 256);
        for (int j = 0; j < 4; j++) {
            int g = j % 2, d = dims[g];
            PORT(f->patch[j], 1, slices[j], 0, 4, layers[g], 1, j < 2 ? t : d, j < 2 ? d : t);
        }
        if (k != PF) {
            PORT(f->scores, 1, "logits", 0, 3, 1, t, VOC);
            PORT(f->hidden, 1, "activations", 0, 3, 1, t, 1536);
        }
    }
#undef PORT
    f->binding = cai_binding_create(f->fn, f->ni, f->ik, f->in, f->no, f->ok, f->out, 0, NULL, NULL,
                                    err, ERR);
    return f->binding ? 0 : -1;
}

static int allocate_kv(G4 *m, int capacity, char *err) {
    m->history[0] = 544;
    m->history[1] = capacity;
    for (int j = 0; j < 4; ++j) {
        int g = j % 2, h = m->history[g], d = dims[g];
        int64_t shape[] = {layers[g], 1, j < 2 ? h : d, j < 2 ? d : h};
        m->kv[j] = alloc_buf(m, 0, 4, shape, err);
        if (!m->kv[j])
            return -1;
        m->cache[j] = cai_buffer_address(m->kv[j]);
    }
    return 0;
}

// Retain one set of graph weights. Only the two KV allocations overlap during growth.
// K is [layer, 1, token, dim], V is [layer, 1, dim, token]. The local ring does not grow.
static int move_kv(G4 *m, int capacity, G4Stats *stats, char *err) {
    if (m->history[1] == capacity) return 0;
    if (!m->long_model || m->pos > capacity) return fail(err, "Invalid KV handoff");
    G4 next = {0};
    if (allocate_kv(&next, capacity, err)) {
        release_state(&next);
        return -1;
    }
    if (m->pos) {
        const int old = m->history[1];
        for (int j = 0; j < 4; j += 2)
            memcpy(next.cache[j], m->cache[j], 12 * 544 * 256 * sizeof(Half));
        for (int l = 0; l < 3; l++) {
            memcpy(next.cache[1] + l * capacity * 512, m->cache[1] + l * old * 512,
                   m->pos * 512 * sizeof(Half));
            for (int d = l * 512; d < (l + 1) * 512; d++)
                memcpy(next.cache[3] + d * capacity, m->cache[3] + d * old, m->pos * sizeof(Half));
        }
        stats->handoffs++;
    }
    release_state(m);
    memset(m->entry, 0, sizeof m->entry);
    memcpy(m->allocated, next.allocated, sizeof m->allocated);
    m->nalloc = next.nalloc;
    memcpy(m->kv, next.kv, sizeof m->kv);
    memcpy(m->cache, next.cache, sizeof m->cache);
    m->history[1] = capacity;
    stats->capacity = capacity;
    return 0;
}

static int grow_if_needed(G4 *m, G4Stats *stats, char *err) {
    if (m->pos < m->history[1]) return 0;
    return move_kv(m, m->pos < 16384 ? m->pos + 4096 : 32768, stats, err);
}

static G4 *open_model(const char *bundle, int long_model, char *err) {
    if (!err || !bundle)
        return NULL;
    err[0] = 0;
    double t_open = now_ms();
    G4 *m = calloc(1, sizeof(G4));
    if (!m) {
        fail(err, "Allocation failed");
        return NULL;
    }
    m->long_model = long_model;
    char path[PATH_MAX];
    if (cai_abi_version() != 1 || strlen(bundle) > PATH_MAX - 80) {
        fail(err, "Bridge ABI or path mismatch");
        goto bad;
    }
    for (int j = 0; j < NMAP; j++) {
        snprintf(path, sizeof path, "%s/%s.npy", bundle, files[j].name);
        int fd = open(path, O_RDONLY);
        if (fd < 0 && long_model && !(j >= GCOS && j <= LSIN)) {
            snprintf(path, sizeof path, "%s/../bundle/%s.npy", bundle, files[j].name);
            fd = open(path, O_RDONLY);
        }
        struct stat st;
        size_t size = files[j].bytes + 128;
        if (long_model && j >= GCOS && j <= LSIN)
            size = 128 + 32769 * (j <= GSIN ? 512 : 256) * sizeof(float);
        m->map_size[j] = size;
        if (fd < 0 || fstat(fd, &st) || st.st_size != (off_t)size) {
            if (fd >= 0)
                close(fd);
            snprintf(err, ERR, "Missing or incorrect array %.250s", path);
            goto bad;
        }
        void *p = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
        close(fd);
        if (p == MAP_FAILED) {
            fail(err, "Array mmap failed");
            goto bad;
        }
        m->map[j] = p;
        unsigned char *a = p;
        if (memcmp(a, "\x93NUMPY\x01\x00", 8) || a[8] != 118 || a[9] != 0) {
            fail(err, "Expected pinned NPY header");
            goto bad;
        }
        m->data[j] = a + 128;
    }
    for (int v = 0; v < 256; ++v) {
        for (int k = 0; k < 4; ++k)
            m->lut2[v][k] = (((v >> (2 * k)) & 3) ^ 2) - 2;
        for (int k = 0; k < 2; ++k)
            m->lut4[v][k] = (((v >> (4 * k)) & 15) ^ 8) - 8;
    }
    const char *bonded = getenv("MPSGRAPH_ANE_BONDED_COMPILE_MODE");
    g4_logf("open_model START mode=%s bonded=%s bundle=%s", long_model ? "32K" : "4K", bonded ? bonded : "(unset)", bundle);
    snprintf(path, sizeof path, "%s/%s.aimodel", bundle, long_model ? "decoder" : "tree8");
    strlcpy(m->target_path, path, PATH_MAX);
    m->target = load_asset(path, err);
    if (!m->target)
        goto bad;
    snprintf(path, sizeof path, "%s/drafter.aimodel", bundle);
    strlcpy(m->draft_path, path, PATH_MAX);
    m->drafter = load_asset(path, err);
    if (!m->drafter)
        goto bad;
    if (allocate_kv(m, 4096, err)) goto bad;
    // Pre-bind the initial 4K bucket functions during open so prompt #1 starts immediately
    // with zero lazy-bind stall. Long-model bundles have no V8 (Tree8) entry; higher KV buckets
    // (8K..32K) still bind lazily on handoff.
    for (int k = 0; k < NFUNC; ++k) {
        if (long_model && k == V8) continue;
        if (bind_entry(m, k, err))
            goto bad;
    }
    g4_logf("open_model OK mode=%s total=%.0fms", long_model ? "32K" : "4K", now_ms() - t_open);
    return m;
bad:
    g4_logf("open_model FAIL mode=%s total=%.0fms err=%.240s", long_model ? "32K" : "4K", now_ms() - t_open, err);
    g4_close(m);
    return NULL;
}

G4 *g4_open(const char *bundle, char *err) { return open_model(bundle, 0, err); }
G4 *g4_open_long(const char *bundle, char *err) { return open_model(bundle, 1, err); }


static void embedding(const G4 *m, int token, float *x, float *ple) {
    const uint8_t *tok = m->data[TOK] + (size_t)token * 384;
    const float *sc = (const float *)m->data[SCALE] + token * 36;
    for (int j = 0; j < 384; ++j) {
        float32x4_t w = vld1q_f32(m->lut2[tok[j]]);
        vst1q_f32(x + 4 * j, vmulq_n_f32(vmulq_n_f32(w, sc[0]), 39.191837310791016f));
    }
    if (!ple)
        return;
    const uint8_t *p = m->data[PLE] + (size_t)token * 35 * 128;
    for (int l = 0; l < 35; ++l) {
        float scale = sc[1 + l];
        for (int i = 0; i < 128; ++i) {
            const float *w = m->lut4[*p++];
            *ple++ = w[0] * scale;
            *ple++ = w[1] * scale;
        }
    }
}

/* A live node sees only itself, its ancestors, and committed history at its depth.
   The drafter has no live rows and the pinned auxiliary uses input_pos - 1 for RoPE. */
static void prepare(G4 *m, int k, const int *ids, const int *parents, int valid, const float *visual) {
    Entry *f = &m->entry[k];
    int n = widths[k], p = m->pos - (k == DR);
    if (k == DR)
        *f->pos = p;
    for (int i = 0; i < (n ? n : 1); i++) {
        int depth = i;
        if (parents) {
            depth = 0;
            for (int a = parents[i]; a >= 0; a = parents[a])
                depth++;
        }
        if (n) {
            // Soft tokens and the EOI row use token zero for the per-layer table.
            int id = i < valid ? ids[i] : 0;
            embedding(m, id < 0 ? 0 : id, f->x + i * 1536, f->ple + i * 8960);
            if (id < 0)
                memcpy(f->x + i * 1536, visual + (size_t)(-1-id) * 1536, 1536 * sizeof(float));
        }
        int idx = k == DR ? p : (i < valid ? p + depth + 1 : 1);
        for (int j = 0; j < 4; j++) {
            int d = j < 2 ? 512 : 256;
            memcpy(f->rope[j] + i * d, (const float *)m->data[GCOS + j] + idx * d,
                   d * sizeof(float));
        }
        for (int g = 0; g < 2; g++) {
            int h = m->history[g];
            float *mask = f->mask[g] + i * (h + n);
            for (int j = 0; j < h + n; ++j)
                mask[j] = -100.f;
            if (i >= valid)
                continue;
            int start = g ? 0 : p + depth - 512 + (n > 0);
            if (start < 0)
                start = 0;
            if (start < p) {
                int a = start % h, first = (p - start < h - a) ? p - start : h - a;
                memset(mask + a, 0, first * sizeof(float));
                if (start + first < p)
                    memset(mask, 0, (p - start - first) * sizeof(float));
            }
            if (parents) {
                for (int a = i; a >= 0; a = parents[a])
                    mask[h + a] = 0;
            } else if (n)
                memset(mask + h, 0, (i + 1) * sizeof(float));
        }
    }
}

static void commit(G4 *m, int k, const int *path, int count) {
    Entry *e = &m->entry[k];
    int n = widths[k];
    for (int g = 0; g < 2; ++g) {
        int h = m->history[g], d = dims[g];
        for (int l = 0; l < layers[g]; ++l) {
            for (int t = 0; t < count; t++) {
                int row = path ? path[t] : t;
                memcpy(m->cache[g] + (l * h + (m->pos + t) % h) * d,
                       e->patch[g] + (l * n + row) * d, d * sizeof(Half));
            }
            for (int a = l * d; a < (l + 1) * d; a++) {
                Half *dst = m->cache[g + 2] + a * h;
                const Half *src = e->patch[g + 2] + a * n;
                if (path) {
                    for (int t = 0; t < count; t++)
                        dst[(m->pos + t) % h] = src[path[t]];
                } else {
                    int b = m->pos % h, first = count < h - b ? count : h - b;
                    memcpy(dst + b, src, first * sizeof(Half));
                    if (first < count)
                        memcpy(dst, src + first, (count - first) * sizeof(Half));
                }
            }
        }
    }
    if (k != PF)
        memcpy(m->hidden, e->hidden + 1536 * (path ? path[count - 1] : count - 1),
               sizeof m->hidden);
    m->pos += count;
}

static int winner(const Half *row) {
    const float16_t *a = (const float16_t *)row;
    float16x8_t mx = vdupq_n_f16(-INFINITY);
    for (int i = 0; i < VOC; i += 8)
        mx = vmaxq_f16(mx, vld1q_f16(a + i));
    float16_t peak = vmaxvq_f16(mx);
    if (!isfinite(peak))
        return -1;
    for (int i = 0; i < VOC; i += 8) {
        if (vmaxvq_u16(vceqq_f16(vld1q_f16(a + i), vdupq_n_f16(peak)))) {
            for (int j = 0; j < 8; j++)
                if (a[i + j] == peak)
                    return i + j;
        }
    }
    return -1;
}

typedef struct {
    float score;
    int token, parent;
} Pick;
static inline void keep(Pick *top, int n, float score, int token, int parent) {
    if (score <= top[n - 1].score)
        return;
    int j = n - 1;
    for (; j > 0 && score > top[j - 1].score; --j)
        top[j] = top[j - 1];
    top[j] = (Pick){score, token, parent};
}

static inline float dot256(const int8_t *w, const float *h) {
    float32x4_t a = vdupq_n_f32(0), b = a, c = a, d = a;
    for (int j = 0; j < 256; j += 16) {
        int8x16_t q = vld1q_s8(w + j);
        int16x8_t lo = vmovl_s8(vget_low_s8(q)), hi = vmovl_high_s8(q);
        a = vfmaq_f32(a, vcvtq_f32_s32(vmovl_s16(vget_low_s16(lo))), vld1q_f32(h + j));
        b = vfmaq_f32(b, vcvtq_f32_s32(vmovl_high_s16(lo)), vld1q_f32(h + j + 4));
        c = vfmaq_f32(c, vcvtq_f32_s32(vmovl_s16(vget_low_s16(hi))), vld1q_f32(h + j + 8));
        d = vfmaq_f32(d, vcvtq_f32_s32(vmovl_high_s16(hi)), vld1q_f32(h + j + 12));
    }
    return vaddvq_f32(vaddq_f32(vaddq_f32(a, b), vaddq_f32(c, d)));
}

/* Score the top 32 * 128 candidates directly from INT8, without expanding a 4 MiB matrix. */
static int scan(G4 *m, Pick *side, int level, float *base) {
    Entry *e = &m->entry[DR];
    Pick clusters[32], best[5];
    for (int i = 0; i < 32; i++)
        clusters[i] = (Pick){-INFINITY, -1, -1};
    for (int i = 0; i < 5; i++)
        best[i] = (Pick){-INFINITY, -1, -1};
    for (int i = 0; i < 2048; i++)
        keep(clusters, 32, e->scores[i], i, 0);
    float h[256], scores[4096];
    for (int i = 0; i < 256; i++)
        h[i] = e->hidden[i];
    const int32_t *tokens = (const int32_t *)m->data[SID];
    const float *sc = (const float *)m->data[SSCALE];
    for (int c = 0; c < 32; ++c) {
        if (clusters[c].token < 0)
            return -1;
        for (int j = 0; j < 128; ++j) {
            int ix = clusters[c].token * 128 + j;
            float val = dot256((const int8_t *)m->data[SW] + 256 * ix, h) * sc[ix];
            scores[128 * c + j] = val;
            keep(best, side ? 5 : 1, val, tokens[ix], level);
        }
    }
    if (side) {
        float sum = 0;
        for (int i = 0; i < 4096; i++)
            sum += expf(scores[i] - best[0].score);
        *base -= logf(sum);
        for (int i = 1; i < 5; ++i)
            keep(side, 4, *base + best[i].score - best[0].score, best[i].token, level);
    }
    return best[0].token;
}

/* Last longest previous occurrence, including overlaps, with seven continuation tokens. */
static int lookup(const int *seq, int len, int need, int *out) {
    int best = need - 1, end = -1;
    for (int i = len - 8; i >= need - 1; --i) {
        int n = 0;
        while (n < 64 && i >= n && seq[i - n] == seq[len - 1 - n])
            ++n;
        if (n > best) {
            best = n;
            end = i;
        }
    }
    if (end < 0)
        return 0;
    memcpy(out, seq + end + 1, 7 * sizeof(int));
    return 1;
}

static int run(G4 *m, int k, char *err) { return cai_run(1, &m->entry[k].binding, NULL, err, ERR); }

int g4_generate(G4 *m, const int32_t *ids, int n, int limit, int mode, int32_t *output, G4Stats *s,
                char *err) {
    return g4_stream(m, ids, n, limit, mode, output, s, err, NULL, NULL);
}

int g4_stream(G4 *m, const int32_t *ids, int n, int limit, int mode, int32_t *output, G4Stats *s,
              char *err, G4Stream callback, void *context) {
    return g4_stream_vision(m,ids,n,limit,mode,output,s,err,callback,context,NULL,0);
}

int g4_stream_vision(G4 *m, const int32_t *ids, int n, int limit, int mode, int32_t *output,
                     G4Stats *s, char *err, G4Stream callback, void *context,
                     const float *visual, int rows) {
    if (!err)
        return -1;
    err[0] = 0;
    if (!m || !s || !ids || !output || n < 1 || n > CTX || limit < 1 || limit > CTX || mode < 0 ||
        mode > 3)
        return fail(err, "Invalid input, limit, or strategy");
    if (rows < 0 || rows > n || (rows && !visual) || ids[n-1] < 0)
        return fail(err, "Invalid image embedding range");
    for (int i = 0; i < n; i++)
        if (ids[i] < -rows || ids[i] >= VOC)
            return fail(err, "Invalid token");
    const int max_ctx = m->long_model ? CTX : 4096;
    if (n > max_ctx || limit > max_ctx - n)
        return fail(err, "Prompt and response exceed context");
    // Stock long-context functions have a four-row verifier. Tree8 belongs to the LUT bundle.
    if (m->long_model && mode >= G4_TREE8) mode = G4_CHAIN4;
    memset(s, 0, sizeof *s);
    s->capacity = 4096;
    int seq[CTX + 1], written = 0, need = 6;
    memcpy(seq, ids, n * sizeof(int));
    m->pos = 0;
    if (move_kv(m, 4096, s, err)) return -1;
    for (int i = 0; i < 4; i++)
        memset(m->cache[i], 0, layers[i % 2] * m->history[i % 2] * dims[i % 2] * sizeof(Half));
    double t0 = now_ms();
    while (m->pos < n - 1) {
        if (grow_if_needed(m, s, err) || bind_entry(m, PF, err)) return -1;
        int live = n - 1 - m->pos;
        if (live > 128)
            live = 128;
        prepare(m, PF, ids + m->pos, NULL, live, visual);
        if (run(m, PF, err))
            return -1;
        commit(m, PF, NULL, live);
        if (callback) {
            s->prefill_ms = now_ms() - t0;
            if (callback(context, m->pos, NULL, 0, s))
                return 0;
        }
    }
    double decode = now_ms();
    s->prefill_ms = decode - t0;
    while (s->generated < limit && m->pos < max_ctx) {
        if (grow_if_needed(m, s, err)) return -1;
        int budget = limit - s->generated;
        if (budget > m->history[1] - m->pos)
            budget = m->history[1] - m->pos;
        int k = DEC;
        if (mode && s->generated && budget >= 4)
            k = (mode >= G4_TREE8 && budget >= 8) ? V8 : V4;
        int tok[8] = {seq[m->pos]}, par[8] = {-1, 0, 1, 2, 3, 4, 5, 6};
        int hit = mode == G4_LOOKUP && k == V8 && lookup(seq, m->pos + 1, need, tok + 1);
        if (k != DEC && !hit) {
            float base = 0;
            Pick side[4];
            for (int i = 0; i < 4; i++)
                side[i] = (Pick){-INFINITY, -1, -1};
            if (bind_entry(m, DR, err)) return -1;
            Entry *d = &m->entry[DR];
            prepare(m, DR, NULL, NULL, 1, NULL);
            for (int l = 0; l < 3; l++) {
                embedding(m, tok[l], d->x, NULL);
                const Half *act = l == 0 ? m->hidden : d->proj;
                for (int j = 0; j < 1536; j++)
                    d->x[1536 + j] = act[j];
                double start = now_ms();
                if (run(m, DR, err))
                    return -1;
                s->drafter_ms += now_ms() - start;
                s->draft_calls++;
                start = now_ms();
                int draft = scan(m, k == V8 ? side : NULL, l, &base);
                s->scan_ms += now_ms() - start;
                if ((unsigned)draft >= VOC)
                    return fail(err, "Invalid draft");
                tok[l + 1] = draft;
            }
            if (k == V8)
                for (int i = 0; i < 4; i++) {
                    if ((unsigned)side[i].token >= VOC || (unsigned)side[i].parent > 2)
                        return fail(err, "Invalid alternative");
                    tok[i + 4] = side[i].token;
                    par[i + 4] = side[i].parent;
                }
        }
        if (bind_entry(m, k, err)) return -1;
        prepare(m, k, tok, par, widths[k], NULL);
        double start = now_ms();
        if (run(m, k, err))
            return -1;
        s->target_ms += now_ms() - start;
        s->target_calls++;
        start = now_ms();
        int path[8], count = 0, row = 0, done = 0;
        for (;;) {
            path[count++] = row;
            int token = winner(m->entry[k].scores + VOC * row);
            if (token < 0)
                return fail(err, "Non-finite logits");
            s->generated++;
            if (stop(token)) {
                done = 1;
                break;
            }
            output[written++] = token;
            seq[m->pos + count] = token;
            int child = -1;
            for (int j = row + 1; j < widths[k]; j++)
                if (par[j] == row && tok[j] == token) {
                    child = j;
                    break;
                }
            if (child < 0)
                break;
            row = child;
        }
        s->sample_ms += now_ms() - start;
        if (hit) {
            s->lookup++;
            s->lookup_accepted += count - 1;
            if (count < 3)
                need = need < 24 ? need * 2 : 48;
            else if (count == 8)
                need = need > 12 ? need / 2 : 6;
        } else {
            s->accepted += count - 1;
            if (row >= 4)
                s->branches++;
        }
        start = now_ms();
        commit(m, k, path, count);
        s->commit_ms += now_ms() - start;
        s->decode_ms = now_ms() - decode;
        if ((callback && callback(context, n - 1, output, written, s)) || done)
            break;
    }
    s->decode_ms = now_ms() - decode;
    return written;
}
