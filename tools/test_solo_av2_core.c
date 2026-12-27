#include "solo_av2_api.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
    SoloAv2Config c;
    SoloAv2Encoder *enc;
    FILE *in, *out;
    int w, h, frames, nv12, i, status = 1;
    char err[512] = {0};
    const uint8_t *extra = NULL;
    size_t size, area;
    uint8_t *buf;
    if (argc < 7) {
        fprintf(stderr, "input.i420 output.obu width height frames i420|nv12 [preset] [gpu]\n");
        return 2;
    }
    solo_av2_config_default(&c);
    w = atoi(argv[3]);
    h = atoi(argv[4]);
    frames = atoi(argv[5]);
    nv12 = !strcmp(argv[6], "nv12");
    c.width = (uint32_t)w;
    c.height = (uint32_t)h;
    if (argc > 7) c.preset = argv[7];
    if (argc > 8) c.device_index = (uint32_t)atoi(argv[8]);
    enc = solo_av2_create(&c, err, sizeof(err));
    if (!enc) { fprintf(stderr, "%s\n", err); return 1; }
    area = (size_t)w * h;
    buf = malloc(area * 2);
    in = fopen(argv[1], "rb");
    out = fopen(argv[2], "wb");
    if (!buf || !in || !out || !solo_av2_get_extradata(enc, &extra, &size) || size < 4) goto done;
    for (i = 0; i < frames; ++i) {
        SoloAv2Packet pkt;
        int rc;
        if (fread(buf, 1, area * 3 / 2, in) != area * 3 / 2) goto done;
        if (nv12) {
            size_t j;
            uint8_t *uv = buf + area * 3 / 2;
            for (j = 0; j < area / 4; ++j) {
                uv[2*j] = buf[area+j];
                uv[2*j+1] = buf[area+area/4+j];
            }
            rc = solo_av2_encode_nv12(enc, buf, w, uv, w, 0, &pkt, err, sizeof(err));
        } else {
            rc = solo_av2_encode_i420(enc, buf, w, buf+area, w/2, buf+area+area/4, w/2,
                                     0, &pkt, err, sizeof(err));
        }
        if (rc || pkt.frame_index != (uint32_t)i ||
            (!i && (!pkt.is_keyframe || pkt.size < size || memcmp(pkt.data+2, extra+2, size-2))) ||
            fwrite(pkt.data, 1, pkt.size, out) != pkt.size) goto done;
    }
    status = 0;
done:
    if (status) fprintf(stderr, "AV2 ABI test failed: %s\n", err);
    free(buf);
    if (in) fclose(in);
    if (out && fclose(out)) status = 1;
    solo_av2_destroy(enc);
    return status;
}
