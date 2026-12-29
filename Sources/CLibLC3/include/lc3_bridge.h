#ifndef DJIMIC_LC3_BRIDGE_H
#define DJIMIC_LC3_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define DJIMIC_LC3_DT_US      5000
#define DJIMIC_LC3_SR_HZ      48000
#define DJIMIC_LC3_SAMPLES    240
#define DJIMIC_LC3_FRAME_LEN  111

typedef struct DjiLc3State DjiLc3State;

DjiLc3State *dji_lc3_create(void);
void dji_lc3_destroy(DjiLc3State *state);
void dji_lc3_reset(DjiLc3State *state);

/// Decode one 111-byte 5ms LC3 frame (or pass NULL / 0 for PLC) into 240 Float32 samples.
/// Returns 0 on normal decode, 1 on PLC, < 0 on error.
int dji_lc3_decode_float(DjiLc3State *state, const uint8_t *in_bytes, int nbytes, float *out_pcm);

#ifdef __cplusplus
}
#endif

#endif
