#include "solo_av2_api.h"
#include "solo_av2_host.hpp"
#include <memory>

namespace {
using U = uint32_t;
void writeErr(char *buf, size_t cap, const char *msg) {
    if (buf && cap) std::snprintf(buf, cap, "%s", msg);
}
uint8_t clampU8(int n) { return static_cast<uint8_t>(std::clamp(n, 0, 255)); }

Options options(const SoloAv2Config &c) {
    Options o;
    o.w = c.width;
    o.h = c.height;
    o.device = c.device_index;
    o.kbps = c.kbps;
    o.q = c.qindex;
    o.gop = c.gop;
    if (!c.fps_num || !c.fps_den || !o.gop || o.gop > 1000000 || o.kbps > 1000000 || !o.q || o.q > 255)
        fail("invalid frame rate, GOP, bitrate or quantizer");
    o.fps = U((uint64_t(c.fps_num) + c.fps_den / 2) / c.fps_den);
    if (!o.fps || o.fps > 1000) fail("frame rate outside 1..1000");
    if (c.asset_dir) o.assetDir = c.asset_dir;
    const std::string preset = c.preset ? c.preset : "quality";
    if (preset == "balanced" || preset == "quality-16x8") {
        o.tileCols = 16;
        o.tileRows = 8;
    } else if (preset == "fast") {
        o.tools = 199;
        o.autoFast = true;
    } else if (preset != "quality") fail("unknown preset");
    return o;
}
} // namespace

struct SoloAv2Encoder {
    U width, height, frame = 0;
    Encoder gpu;
    std::vector<uint8_t> extra;
    explicit SoloAv2Encoder(const SoloAv2Config &cfg)
        : width(cfg.width), height(cfg.height), gpu(options(cfg)) {
        gpu.open();
        // Obtain the actual sequence OBU before muxers open. Submitting
        // frame zero again clears all arena state, including rate control.
        std::memset(inputBytes(), 128, gpu.pictureBytes());
        gpu.submit(0);
        size_t bytes;
        const uint8_t *p = gpu.finish(0, bytes);
        if (bytes < 5 || p[0] != 1 || p[1] != 8) fail("missing AV2 delimiter");
        size_t i = 2, n = 0;
        for (U shift = 0;; shift += 7) {
            if (i >= bytes || shift > 28) fail("invalid AV2 sequence length");
            const uint8_t b = p[i++];
            n |= size_t(b & 127) << shift;
            if (!(b & 128)) break;
        }
        if (!n || n > bytes - i || p[i] != 4) fail("missing AV2 sequence header");
        extra = {0, 0};
        extra.insert(extra.end(), p + 2, p + i + n);
    }
    uint8_t *inputBytes() { return gpu.picture(frame); }
    int finishFrame(int force, SoloAv2Packet *out, char *err, size_t cap) {
        try {
            if (!out) fail("missing output packet");
            if (force) gpu.forceKey(frame);
            gpu.submit(frame);
            size_t n;
            const auto *data = gpu.finish(frame, n);
            *out = {data, U(n), int(gpu.lastKey), frame++};
            return 0;
        } catch (const std::exception &e) {
            writeErr(err, cap, e.what());
            return -1;
        }
    }
};

extern "C" {
void solo_av2_config_default(SoloAv2Config *cfg) {
    if (cfg) *cfg = {0, 0, 0, 60, 1, 8000, 110, 120, "quality", nullptr};
}
SoloAv2Encoder *solo_av2_create(const SoloAv2Config *cfg, char *err, size_t cap) {
    try {
        if (!cfg) fail("missing configuration");
        return new SoloAv2Encoder(*cfg);
    } catch (const std::exception &e) {
        writeErr(err, cap, e.what());
        return nullptr;
    }
}
void solo_av2_destroy(SoloAv2Encoder *enc) { delete enc; }
int solo_av2_update_bitrate(SoloAv2Encoder *enc, U kbps) {
    if (!enc || kbps > 1000000) return -1;
    enc->gpu.setRate(kbps);
    return 0;
}
int solo_av2_get_extradata(const SoloAv2Encoder *enc, const uint8_t **data, size_t *size) {
    if (!enc || !data || !size) return 0;
    *data = enc->extra.data();
    *size = enc->extra.size();
    return 1;
}
int solo_av2_encode_i420(SoloAv2Encoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *u, int u_stride,
                     const uint8_t *v, int v_stride,
                     int force_key,
                     SoloAv2Packet *out,
                     char *err_buf, size_t err_cap) {
    if (!enc || !y || !u || !v) {
        writeErr(err_buf, err_cap, "null argument");
        return -1;
    }
    const U w = enc->width;
    const U h = enc->height;
    const U cw = w / 2u;
    const U ch = h / 2u;
    if (y_stride < int(w) || u_stride < int(cw) || v_stride < int(cw)) {
        writeErr(err_buf, err_cap, "invalid I420 plane stride");
        return -1;
    }
    uint8_t *dstY = enc->inputBytes();
    uint8_t *dstU = dstY + size_t(w) * h;
    uint8_t *dstV = dstU + size_t(cw) * ch;

    if (y_stride == int(w)) {
        std::memcpy(dstY, y, size_t(w) * h);
    } else {
        for (U row = 0; row < h; row++)
            std::memcpy(dstY + size_t(row) * w, y + size_t(row) * y_stride, w);
    }
    if (u_stride == int(cw)) {
        std::memcpy(dstU, u, size_t(cw) * ch);
    } else {
        for (U row = 0; row < ch; row++)
            std::memcpy(dstU + size_t(row) * cw, u + size_t(row) * u_stride, cw);
    }
    if (v_stride == int(cw)) {
        std::memcpy(dstV, v, size_t(cw) * ch);
    } else {
        for (U row = 0; row < ch; row++)
            std::memcpy(dstV + size_t(row) * cw, v + size_t(row) * v_stride, cw);
    }
    return enc->finishFrame(force_key, out, err_buf, err_cap);
}

int solo_av2_encode_nv12(SoloAv2Encoder *enc,
                     const uint8_t *y, int y_stride,
                     const uint8_t *uv, int uv_stride,
                     int force_key,
                     SoloAv2Packet *out,
                     char *err_buf, size_t err_cap) {
    if (!enc || !y || !uv) {
        writeErr(err_buf, err_cap, "null argument");
        return -1;
    }
    const U w = enc->width;
    const U h = enc->height;
    const U cw = w / 2u;
    const U ch = h / 2u;
    if (y_stride < int(w) || uv_stride < int(w)) {
        writeErr(err_buf, err_cap, "invalid NV12 plane stride");
        return -1;
    }
    uint8_t *dstY = enc->inputBytes();
    uint8_t *dstU = dstY + size_t(w) * h;
    uint8_t *dstV = dstU + size_t(cw) * ch;

    if (y_stride == int(w)) {
        std::memcpy(dstY, y, size_t(w) * h);
    } else {
        for (U row = 0; row < h; row++)
            std::memcpy(dstY + size_t(row) * w, y + size_t(row) * y_stride, w);
    }
    for (U row = 0; row < ch; row++) {
        const uint8_t *src = uv + size_t(row) * uv_stride;
        uint8_t *du = dstU + size_t(row) * cw;
        uint8_t *dv = dstV + size_t(row) * cw;
        for (U x = 0; x < cw; x++) {
            du[x] = src[2u * x];
            dv[x] = src[2u * x + 1u];
        }
    }
    return enc->finishFrame(force_key, out, err_buf, err_cap);
}

int solo_av2_encode_yuy2(SoloAv2Encoder *enc,
                     const uint8_t *yuy2, int stride,
                     int force_key,
                     SoloAv2Packet *out,
                     char *err_buf, size_t err_cap) {
    if (!enc || !yuy2) {
        writeErr(err_buf, err_cap, "null argument");
        return -1;
    }
    const U w = enc->width;
    const U h = enc->height;
    const U cw = w / 2u;
    const U ch = h / 2u;
    if (stride < int(w * 2u)) {
        writeErr(err_buf, err_cap, "invalid YUY2 stride");
        return -1;
    }
    uint8_t *dstY = enc->inputBytes();
    uint8_t *dstU = dstY + size_t(w) * h;
    uint8_t *dstV = dstU + size_t(cw) * ch;

    for (U cy = 0; cy < ch; cy++) {
        const uint8_t *r0 = yuy2 + size_t(2u * cy) * stride;
        const uint8_t *r1 = yuy2 + size_t(2u * cy + 1u) * stride;
        uint8_t *dy0 = dstY + size_t(2u * cy) * w;
        uint8_t *dy1 = dstY + size_t(2u * cy + 1u) * w;
        uint8_t *du = dstU + size_t(cy) * cw;
        uint8_t *dv = dstV + size_t(cy) * cw;
        for (U cx = 0; cx < cw; cx++) {
            const U off = cx * 4u;
            dy0[2u * cx]      = r0[off + 0u];
            dy0[2u * cx + 1u] = r0[off + 2u];
            dy1[2u * cx]      = r1[off + 0u];
            dy1[2u * cx + 1u] = r1[off + 2u];
            du[cx] = static_cast<uint8_t>((unsigned(r0[off + 1u]) + unsigned(r1[off + 1u]) + 1u) >> 1);
            dv[cx] = static_cast<uint8_t>((unsigned(r0[off + 3u]) + unsigned(r1[off + 3u]) + 1u) >> 1);
        }
    }
    return enc->finishFrame(force_key, out, err_buf, err_cap);
}

int solo_av2_encode_bgr24(SoloAv2Encoder *enc,
                      const uint8_t *bgr, int stride, int bottom_up,
                      int force_key,
                      SoloAv2Packet *out,
                      char *err_buf, size_t err_cap) {
    if (!enc || !bgr) {
        writeErr(err_buf, err_cap, "null argument");
        return -1;
    }
    const U w = enc->width;
    const U h = enc->height;
    const U cw = w / 2u;
    const U ch = h / 2u;
    if (stride < int(w * 3u)) {
        writeErr(err_buf, err_cap, "invalid BGR24 stride");
        return -1;
    }
    uint8_t *dstY = enc->inputBytes();
    uint8_t *dstU = dstY + size_t(w) * h;
    uint8_t *dstV = dstU + size_t(cw) * ch;

    // BT.709 limited-range integer matrix (8-bit, scaled by 256):
    // Y  =  16 + ( 47*R + 157*G +  16*B + 128) >> 8
    // Cb = 128 + (-26*R -  87*G + 112*B + 128) >> 8
    // Cr = 128 + (112*R - 102*G -  10*B + 128) >> 8
    for (U cy = 0; cy < ch; cy++) {
        U y0 = 2u * cy;
        U y1 = y0 + 1u;
        const uint8_t *r0 = bgr + size_t(bottom_up ? (h - 1u - y0) : y0) * stride;
        const uint8_t *r1 = bgr + size_t(bottom_up ? (h - 1u - y1) : y1) * stride;
        uint8_t *dy0 = dstY + size_t(y0) * w;
        uint8_t *dy1 = dstY + size_t(y1) * w;
        uint8_t *du = dstU + size_t(cy) * cw;
        uint8_t *dv = dstV + size_t(cy) * cw;
        for (U cx = 0; cx < cw; cx++) {
            const U o0 = (2u * cx) * 3u;
            const U o1 = o0 + 3u;
            int b00 = r0[o0 + 0], g00 = r0[o0 + 1], rr00 = r0[o0 + 2];
            int b01 = r0[o1 + 0], g01 = r0[o1 + 1], rr01 = r0[o1 + 2];
            int b10 = r1[o0 + 0], g10 = r1[o0 + 1], rr10 = r1[o0 + 2];
            int b11 = r1[o1 + 0], g11 = r1[o1 + 1], rr11 = r1[o1 + 2];
            dy0[2u * cx]      = clampU8(16 + ((47 * rr00 + 157 * g00 + 16 * b00 + 128) >> 8));
            dy0[2u * cx + 1u] = clampU8(16 + ((47 * rr01 + 157 * g01 + 16 * b01 + 128) >> 8));
            dy1[2u * cx]      = clampU8(16 + ((47 * rr10 + 157 * g10 + 16 * b10 + 128) >> 8));
            dy1[2u * cx + 1u] = clampU8(16 + ((47 * rr11 + 157 * g11 + 16 * b11 + 128) >> 8));
            int rAvg = (rr00 + rr01 + rr10 + rr11 + 2) >> 2;
            int gAvg = (g00 + g01 + g10 + g11 + 2) >> 2;
            int bAvg = (b00 + b01 + b10 + b11 + 2) >> 2;
            du[cx] = clampU8(128 + ((-26 * rAvg - 87 * gAvg + 112 * bAvg + 128) >> 8));
            dv[cx] = clampU8(128 + ((112 * rAvg - 102 * gAvg - 10 * bAvg + 128) >> 8));
        }
    }
    return enc->finishFrame(force_key, out, err_buf, err_cap);
}

} // extern "C"
