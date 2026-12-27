#ifndef ANYGPU_SOLO_AV2_API_H
#define ANYGPU_SOLO_AV2_API_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct SoloAv2Encoder SoloAv2Encoder;
typedef struct SoloAv2Config {
    uint32_t width, height, device_index, fps_num, fps_den;
    uint32_t kbps, qindex, gop; /* zero kbps selects fixed Q */
    const char *preset;        /* quality, balanced (quality-16x8), fast */
    const char *asset_dir;     /* optional shader/table directory */
} SoloAv2Config;

typedef struct SoloAv2Packet {
    const uint8_t *data; /* Section 5 temporal unit, valid until next encode or destroy */
    uint32_t size;
    int32_t is_keyframe;
    uint32_t frame_index;
} SoloAv2Packet;

void solo_av2_config_default(SoloAv2Config *cfg);
SoloAv2Encoder *solo_av2_create(const SoloAv2Config *cfg, char *error, size_t capacity);
void solo_av2_destroy(SoloAv2Encoder *enc);
int solo_av2_update_bitrate(SoloAv2Encoder *enc, uint32_t kbps);
/* Returns 1 on success. av2C payload (version 0, count minus one 0,
 * then one length-prefixed sequence header). Valid until destroy. */
int solo_av2_get_extradata(const SoloAv2Encoder *enc, const uint8_t **data, size_t *size);

/* Encode one I420 8-bit (BT.709 limited) frame. Returns 0 on success, -1 on error. */
int solo_av2_encode_i420(SoloAv2Encoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *u, int u_stride,
                     const uint8_t *v, int v_stride,
                     int force_key,
                     SoloAv2Packet *out,
                     char *err_buf, size_t err_cap);

/* Encode one NV12 8-bit (BT.709 limited) frame. Returns 0 on success, -1 on error. */
int solo_av2_encode_nv12(SoloAv2Encoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *uv, int uv_stride,
                     int force_key,
                     SoloAv2Packet *out,
                     char *err_buf, size_t err_cap);

/* Encode one YUY2 4:2:2 8-bit (BT.709 limited) frame (e.g. AviUtl2). Returns 0 on success, -1 on error. */
int solo_av2_encode_yuy2(SoloAv2Encoder *enc,
                     const uint8_t *yuy2, int stride,
                     int force_key,
                     SoloAv2Packet *out,
                     char *err_buf, size_t err_cap);

/* Encode one BGR24 frame (top-down if bottom_up==0, Windows DIB bottom-up if bottom_up!=0) -> BT.709 limited I420. */
int solo_av2_encode_bgr24(SoloAv2Encoder *enc,
                      const uint8_t *bgr, int stride, int bottom_up,
                      int force_key,
                      SoloAv2Packet *out,
                      char *err_buf, size_t err_cap);

#ifdef __cplusplus
}
#endif
#endif
