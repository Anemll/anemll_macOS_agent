#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct G4 G4;
typedef struct {
    int32_t handoffs, capacity;
    double prefill_ms, decode_ms, target_ms, drafter_ms, scan_ms, commit_ms, sample_ms;
    int32_t generated, target_calls, draft_calls, accepted, branches, lookup, lookup_accepted;
} G4Stats;

enum { G4_GREEDY, G4_CHAIN4, G4_TREE8, G4_LOOKUP };
/* Single owner, synchronous. One call resets state and generates a new sequence.
   Input uses Gemma token IDs including BOS and the prompt template. Output omits EOS.
   Provide a writable error buffer of at least 4096 bytes and output[limit]. */
G4 *g4_open_long(const char *bundle, char *error);
G4 *g4_open(const char *bundle, char *error);
void g4_close(G4 *);
typedef int (*G4Stream)(void *context, int prefilled, const int32_t *tokens, int count,
                        const G4Stats *stats);
int g4_stream(G4 *, const int32_t *ids, int n, int limit, int mode, int32_t *output,
              G4Stats *stats, char *error, G4Stream callback, void *context);

// RGBA input must be a multiple of 48 per axis. Caller provides
// (width/48 * height/48 + 1) rows of 1536 floats, including the EOI row.
int g4_vision(const char *path, const uint8_t *rgba, int width, int height, float *out);
int g4_stream_vision(G4 *, const int32_t *ids, int n, int limit, int mode, int32_t *output,
                     G4Stats *stats, char *error, G4Stream callback, void *context,
                     const float *visual, int rows);

void *g4_tokenizer(const char *model);
void g4_tokenizer_free(void *);
int g4_encode(void *, const char *text, int length, int32_t *dest, int capacity);
char *g4_decode(void *, const int32_t *ids, int count, int *bytes);
int g4_generate(G4 *, const int32_t *ids, int n, int limit, int mode, int32_t *output,
                G4Stats *stats, char *error);

#ifdef __cplusplus
}
#endif
