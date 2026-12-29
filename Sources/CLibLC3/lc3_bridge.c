#include "lc3_bridge.h"
#include "lc3.h"
#include <stdlib.h>

struct DjiLc3State {
    lc3_decoder_t dec;
    void *mem;
};

DjiLc3State *dji_lc3_create(void) {
    unsigned sz = lc3_decoder_size(DJIMIC_LC3_DT_US, DJIMIC_LC3_SR_HZ);
    if (sz == 0) return NULL;
    DjiLc3State *s = (DjiLc3State *)calloc(1, sizeof(DjiLc3State));
    if (!s) return NULL;
    s->mem = malloc(sz);
    if (!s->mem) {
        free(s);
        return NULL;
    }
    s->dec = lc3_setup_decoder(DJIMIC_LC3_DT_US, DJIMIC_LC3_SR_HZ, 0, s->mem);
    if (!s->dec) {
        free(s->mem);
        free(s);
        return NULL;
    }
    return s;
}

void dji_lc3_destroy(DjiLc3State *state) {
    if (!state) return;
    free(state->mem);
    free(state);
}

void dji_lc3_reset(DjiLc3State *state) {
    if (!state || !state->mem) return;
    state->dec = lc3_setup_decoder(DJIMIC_LC3_DT_US, DJIMIC_LC3_SR_HZ, 0, state->mem);
}

int dji_lc3_decode_float(DjiLc3State *state, const uint8_t *in_bytes, int nbytes, float *out_pcm) {
    if (!state || !state->dec || !out_pcm) return -1;
    if (in_bytes == NULL || nbytes <= 0) {
        return lc3_decode(state->dec, NULL, 0, LC3_PCM_FORMAT_FLOAT, out_pcm, 1);
    }
    return lc3_decode(state->dec, in_bytes, nbytes, LC3_PCM_FORMAT_FLOAT, out_pcm, 1);
}
