#ifndef SOLO_AV2_DEC_API_H
#define SOLO_AV2_DEC_API_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct SoloAV2Decoder SoloAV2Decoder;
typedef struct SoloAV2Image {
    const uint8_t *data[3];
    int stride[3], width, height, key;
} SoloAV2Image;
/* One complete Section 5 temporal unit per call. I420 planes are valid until
 * the next call or destruction. Pass a null image to advance GPU references
 * without copying pixels to the host. On error discard the context and replay
 * from the most recent closed key using the CPU decoder. */
SoloAV2Decoder *solo_av2_dec_create(unsigned gpu, int validate);
int solo_av2_dec_frame(SoloAV2Decoder *, const uint8_t *, size_t, SoloAV2Image *);
const char *solo_av2_dec_error(const SoloAV2Decoder *);
void solo_av2_dec_destroy(SoloAV2Decoder *);
#ifdef __cplusplus
}
#endif
#endif
