/*
 * AnyGPU Solo AV2 (pure Vulkan Compute) native FFmpeg encoder.
 * Zero CPU codec, zero NVENC/AMF/QSV/SVT-AV2 dependency.
 */

#include <inttypes.h>
#include <string.h>

#include "libavutil/mem.h"
#include "libavutil/opt.h"
#include "libavutil/pixfmt.h"

#include "avcodec.h"
#include "codec_internal.h"
#include "encode.h"

#include "solo_av2_api.h"

typedef struct AnyGpuSoloContext {
    const AVClass *class;
    SoloAv2Encoder   *enc;

    int      gpu;
    char    *preset;
    int      qindex;
    char    *asset_dir;
} AnyGpuSoloContext;

static av_cold int anygpu_solo_init(AVCodecContext *avctx)
{
    AnyGpuSoloContext *ctx = avctx->priv_data;
    SoloAv2Config cfg;
    char err[256] = { 0 };

    solo_av2_config_default(&cfg);
    cfg.device_index = (uint32_t)ctx->gpu;
    cfg.width  = (uint32_t)avctx->width;
    cfg.height = (uint32_t)avctx->height;

    if (avctx->framerate.num > 0 && avctx->framerate.den > 0) {
        cfg.fps_num = (uint32_t)avctx->framerate.num;
        cfg.fps_den = (uint32_t)avctx->framerate.den;
    } else if (avctx->time_base.num > 0 && avctx->time_base.den > 0) {
        cfg.fps_num = (uint32_t)avctx->time_base.den;
        cfg.fps_den = (uint32_t)avctx->time_base.num;
    }

    cfg.preset = ctx->preset;
    if (avctx->bit_rate < 0 || avctx->bit_rate > 1000000000)
        return AVERROR(EINVAL);
    cfg.kbps = avctx->bit_rate ? FFMAX(1, (avctx->bit_rate + 500) / 1000) : 0;
    cfg.qindex = ctx->qindex;
    cfg.gop = avctx->gop_size > 0 ? (uint32_t)avctx->gop_size : 120u;
    cfg.asset_dir = ctx->asset_dir;

    ctx->enc = solo_av2_create(&cfg, err, sizeof(err));
    if (!ctx->enc) {
        av_log(avctx, AV_LOG_ERROR, "solo_av2_create failed: %s\n", err);
        return AVERROR_EXTERNAL;
    }

    if (avctx->flags & AV_CODEC_FLAG_GLOBAL_HEADER) {
        const uint8_t *sh = NULL;
        size_t sh_len = 0;
        if (!solo_av2_get_extradata(ctx->enc, &sh, &sh_len) || !sh || !sh_len) {
            av_log(avctx, AV_LOG_ERROR, "Failed to extract AV2 sequence header OBU\n");
            return AVERROR_EXTERNAL;
        }
        avctx->extradata = av_mallocz(sh_len + AV_INPUT_BUFFER_PADDING_SIZE);
        if (!avctx->extradata)
            return AVERROR(ENOMEM);
        memcpy(avctx->extradata, sh, sh_len);
        avctx->extradata_size = (int)sh_len;
    }

    return 0;
}

static int anygpu_solo_encode(AVCodecContext *avctx, AVPacket *avpkt,
                              const AVFrame *frame, int *got_packet)
{
    AnyGpuSoloContext *ctx = avctx->priv_data;
    SoloAv2Packet pkt;
    char err[256] = { 0 };
    int force_key;
    int ret;

    *got_packet = 0;
    if (!frame)
        return 0;

    force_key = (frame->pict_type == AV_PICTURE_TYPE_I);

    if (frame->format == AV_PIX_FMT_NV12) {
        ret = solo_av2_encode_nv12(ctx->enc,
                               frame->data[0], frame->linesize[0],
                               frame->data[1], frame->linesize[1],
                               force_key, &pkt, err, sizeof(err));
    } else {
        ret = solo_av2_encode_i420(ctx->enc,
                               frame->data[0], frame->linesize[0],
                               frame->data[1], frame->linesize[1],
                               frame->data[2], frame->linesize[2],
                               force_key, &pkt, err, sizeof(err));
    }
    if (ret != 0) {
        av_log(avctx, AV_LOG_ERROR, "AnyGPU Solo encode failed: %s\n", err);
        return AVERROR_EXTERNAL;
    }

    ret = ff_alloc_packet(avctx, avpkt, pkt.size);
    if (ret < 0)
        return ret;

    memcpy(avpkt->data, pkt.data, pkt.size);
    avpkt->pts = frame->pts;
    avpkt->dts = frame->pts;
    avpkt->duration = frame->duration;
    if (pkt.is_keyframe)
        avpkt->flags |= AV_PKT_FLAG_KEY;

    *got_packet = 1;
    return 0;
}

static av_cold int anygpu_solo_close(AVCodecContext *avctx)
{
    AnyGpuSoloContext *ctx = avctx->priv_data;
    solo_av2_destroy(ctx->enc);
    ctx->enc = NULL;
    return 0;
}

#define OFFSET(x) offsetof(AnyGpuSoloContext, x)
#define VE (AV_OPT_FLAG_VIDEO_PARAM | AV_OPT_FLAG_ENCODING_PARAM)

static const AVOption anygpu_solo_options[] = {
    { "gpu",        "Vulkan GPU device index",                          OFFSET(gpu),        AV_OPT_TYPE_INT,    { .i64 = 0 },          0, 64,   VE },
    { "preset", "quality, balanced (quality-16x8) or fast", OFFSET(preset), AV_OPT_TYPE_STRING, { .str = "quality" }, 0, 0, VE },
    { "qindex", "Quantizer (fixed with -b:v 0)", OFFSET(qindex), AV_OPT_TYPE_INT, { .i64 = 110 }, 1, 255, VE },
    { "asset_dir", "Directory containing solo_av2.spv and av2_tables.bin", OFFSET(asset_dir), AV_OPT_TYPE_STRING, { .str = NULL }, 0, 0, VE },
    { NULL }
};

static const AVClass anygpu_solo_class = {
    .class_name = "anygpu_solo_av2",
    .item_name  = av_default_item_name,
    .option     = anygpu_solo_options,
    .version    = LIBAVUTIL_VERSION_INT,
};

static const FFCodecDefault anygpu_solo_defaults[] = {
    { "b", "8M"  },
    { "g", "120" },
    { NULL }
};

const FFCodec ff_anygpu_solo_av2_encoder = {
    .p.name         = "anygpu_solo_av2",
    CODEC_LONG_NAME("AnyGPU Solo AV2 (Vulkan Compute)"),
    .p.type         = AVMEDIA_TYPE_VIDEO,
    .p.id           = AV_CODEC_ID_AV2,
    .priv_data_size = sizeof(AnyGpuSoloContext),
    .init           = anygpu_solo_init,
    FF_CODEC_ENCODE_CB(anygpu_solo_encode),
    .close          = anygpu_solo_close,
    .p.capabilities = AV_CODEC_CAP_DR1,
    .caps_internal  = FF_CODEC_CAP_INIT_CLEANUP,
    CODEC_PIXFMTS(AV_PIX_FMT_YUV420P, AV_PIX_FMT_NV12),
    .color_ranges   = AVCOL_RANGE_MPEG,
    .p.priv_class   = &anygpu_solo_class,
    .defaults       = anygpu_solo_defaults,
};
