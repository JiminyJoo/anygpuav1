/* Native AV2 decoder using the dav2d send/get/drain API. */
#include <dav2d/dav2d.h>
#include "solo_av2_dec_api.h"
#include "libavutil/mem.h"
#include "libavutil/imgutils.h"
#include "avcodec.h"
#include "codec_internal.h"
#include "decode.h"
#include "internal.h"

typedef struct Dav2Context {
    Dav2dContext *decoder;
    AVPacket *packet;
    SoloAV2Decoder *gpu;
    AVPacket **history;
    size_t history_bytes;
    int count, replay, discard, strict_gpu, force_after, frames, pending;
} Dav2Context;

static int open_cpu(AVCodecContext *avctx)
{
    Dav2Context *s = avctx->priv_data;
    Dav2dSettings cfg;
    dav2d_default_settings(&cfg);
    cfg.n_threads = avctx->thread_count;
    cfg.strict_std_compliance = 1;
    return dav2d_open(&s->decoder, &cfg);
}

static void clear_history(Dav2Context *s)
{
    for (int i = 0; i < s->count; i++)
        av_packet_free(&s->history[i]);
    av_freep(&s->history);
    s->count = s->replay = s->discard = 0;
    s->history_bytes = 0;
}

static int dav2_init(AVCodecContext *avctx)
{
    Dav2Context *s = avctx->priv_data;
    s->packet = av_packet_alloc();
    if (!s->packet)
        return AVERROR(ENOMEM);
    if (!strcmp(avctx->codec->name, "anygpu_solo_av2_dec")) {
        const char *device = getenv("SOLO_AV2_GPU");
        const char *force = getenv("SOLO_AV2_FORCE_FALLBACK");
        s->strict_gpu = !!getenv("SOLO_AV2_REQUIRE_GPU");
        s->force_after = force ? atoi(force) : -1;
        s->gpu = solo_av2_dec_create(device ? atoi(device) : 0, !!getenv("SOLO_AV2_VALIDATE"));
        if (s->gpu)
            return 0;
        if (s->strict_gpu)
            return AVERROR(ENOMEM);
    }
    return open_cpu(avctx);
}

static void set_color(AVFrame *frame)
{
    // SDL can present IYUV directly when the color matrix is known.
    if (frame->colorspace == AVCOL_SPC_UNSPECIFIED)
        frame->colorspace = frame->height >= 720 ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M;
    if (frame->color_range == AVCOL_RANGE_UNSPECIFIED)
        frame->color_range = AVCOL_RANGE_MPEG;
}

static int gpu_receive(AVCodecContext *avctx, AVFrame *frame)
{
    Dav2Context *s = avctx->priv_data;
    SoloAV2Image im;
    AVPacket *pkt = s->packet;
    AVPacket *output;
    int ret;
    // Hold one submitted frame across EAGAIN. This lets the caller supply
    // another packet before we wait, and leaves its timestamps in the FIFO.
    while (s->pending < 2) {
        ret = pkt->size ? 0 : ff_decode_get_packet(avctx, pkt);
        if (ret == AVERROR_EOF && s->pending)
            break;
        if (ret < 0)
            return ret;
        if (s->frames == s->force_after || s->count >= 4096 ||
            s->history_bytes + pkt->size > 128 * 1024 * 1024)
            goto fallback;
        ret = solo_av2_dec_submit(s->gpu, pkt->data, pkt->size);
        if (ret < 0)
            goto fallback;
        if (ret > 0)
            break; // drain before a closed key, retaining pkt for next time
        {
            AVPacket **history = av_realloc_array(s->history, s->count + 1, sizeof(*s->history));
            if (!history)
                return AVERROR(ENOMEM);
            s->history = history;
        }
        s->history[s->count] = av_packet_alloc();
        if (!s->history[s->count])
            return AVERROR(ENOMEM);
        s->history_bytes += pkt->size;
        av_packet_move_ref(s->history[s->count++], pkt);
        s->pending++;
        s->frames++;
    }
    if (solo_av2_dec_receive(s->gpu, &im))
        goto fallback;
    output = s->history[s->count - s->pending];
    if (im.key) {
        // Drop history only after validating the new key on the GPU.
        int old = s->count - s->pending;
        for (int i = 0; i < old; ++i) {
            s->history_bytes -= s->history[i]->size;
            av_packet_free(&s->history[i]);
        }
        memmove(s->history, s->history + old, s->pending * sizeof(*s->history));
        s->count = s->pending;
    }
    s->pending--;
    avctx->pix_fmt = AV_PIX_FMT_YUV420P;
    if ((ret = ff_set_dimensions(avctx, im.width, im.height)) < 0 ||
        (ret = ff_get_buffer(avctx, frame, 0)) < 0)
        return ret;
    for (int i = 0; i < 3; i++)
        av_image_copy_plane(frame->data[i], frame->linesize[i], im.data[i], im.stride[i],
                            im.width >> !!i, im.height >> !!i);
    frame->pts = output->pts;
    frame->duration = output->duration;
    frame->pict_type = im.key ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_P;
    if (im.key)
        frame->flags |= AV_FRAME_FLAG_KEY;
    set_color(frame);
    return 0;
fallback:
    av_log(avctx, s->strict_gpu ? AV_LOG_ERROR : AV_LOG_WARNING,
           "AV2 GPU rejected frame %d (%s), %s\n", s->frames,
           s->frames == s->force_after ? "forced" : solo_av2_dec_error(s->gpu),
           s->strict_gpu ? "GPU required" : "falling back to libdav2d");
    if (s->strict_gpu)
        return AVERROR_INVALIDDATA;
    solo_av2_dec_destroy(s->gpu);
    s->gpu = NULL;
    s->discard = s->count - s->pending;
    s->pending = 0;
    if ((ret = open_cpu(avctx)) < 0)
        return ret;
    return 1;
}

static void dav2_flush(AVCodecContext *avctx)
{
    Dav2Context *s = avctx->priv_data;
    if (s->packet)
        av_packet_unref(s->packet);
    clear_history(s);
    if (s->decoder)
        dav2d_flush(s->decoder);
    if (s->gpu) {
        solo_av2_dec_destroy(s->gpu);
        s->gpu = NULL;
        s->frames = s->pending = 0;
        av_packet_free(&s->packet);
        if (dav2_init(avctx) < 0)
            av_log(avctx, AV_LOG_ERROR, "AV2 decoder reset failed\n");
    }
}

static int dav2_close(AVCodecContext *avctx)
{
    Dav2Context *s = avctx->priv_data;
    av_packet_free(&s->packet);
    clear_history(s);
    solo_av2_dec_destroy(s->gpu);
    if (s->decoder)
        dav2d_close(&s->decoder);
    return 0;
}

static int dav2_receive(AVCodecContext *avctx, AVFrame *frame)
{
    Dav2Context *s = avctx->priv_data;
    Dav2dPicture p = { 0 };
    int ret;
    if (s->gpu) {
        ret = gpu_receive(avctx, frame);
        if (ret <= 0)
            return ret;
    }
    if (!s->decoder || !s->packet)
        return AVERROR(ENOMEM);
    for (;;) {
        AVPacket *pkt = s->packet;
        Dav2dData data = { 0 };
        uint8_t *dst;
        ret = dav2d_get_picture(s->decoder, &p);
        if (ret == DAV2D_EOF)
            return AVERROR_EOF;
        if (!ret && s->discard) {
            dav2d_picture_unref(&p);
            --s->discard;
            continue;
        }
        if (ret != DAV2D_ERR(EAGAIN))
            break;
        if (s->replay < s->count) {
            pkt = s->history[s->replay++];
            ret = 0;
        } else {
            ret = pkt->size ? 0 : ff_decode_get_packet(avctx, pkt);
        }
        if (ret == AVERROR_EOF) {
            ret = dav2d_send_data(s->decoder, NULL);
        } else if (ret < 0) {
            return ret;
        } else {
            dst = dav2d_data_create(&data, pkt->size);
            if (!dst) {
                av_packet_unref(pkt);
                return AVERROR(ENOMEM);
            }
            memcpy(dst, pkt->data, pkt->size);
            data.m.timestamp = pkt->pts;
            data.m.duration = pkt->duration;
            av_packet_unref(pkt);
            ret = dav2d_send_data(s->decoder, &data);
            dav2d_data_unref(&data);
        }
        if (ret < 0)
            return AVERROR_INVALIDDATA;
    }
    if (ret < 0)
        return AVERROR_INVALIDDATA;
    {
        static const enum AVPixelFormat formats[][2] = {
            [DAV2D_PIXEL_LAYOUT_I400] = { AV_PIX_FMT_GRAY8,   AV_PIX_FMT_GRAY10 },
            [DAV2D_PIXEL_LAYOUT_I420] = { AV_PIX_FMT_YUV420P, AV_PIX_FMT_YUV420P10 },
            [DAV2D_PIXEL_LAYOUT_I422] = { AV_PIX_FMT_YUV422P, AV_PIX_FMT_YUV422P10 },
            [DAV2D_PIXEL_LAYOUT_I444] = { AV_PIX_FMT_YUV444P, AV_PIX_FMT_YUV444P10 },
        };
        if ((unsigned)p.p.layout >= FF_ARRAY_ELEMS(formats) || (p.p.bpc != 8 && p.p.bpc != 10)) {
            ret = AVERROR_PATCHWELCOME;
            goto done;
        }
        avctx->pix_fmt = formats[p.p.layout][p.p.bpc == 10];
    }
    if ((ret = ff_set_dimensions(avctx, p.p.w, p.p.h)) < 0 ||
        (ret = ff_get_buffer(avctx, frame, 0)) < 0)
        goto done;
    for (int i = 0; i < (p.p.layout == DAV2D_PIXEL_LAYOUT_I400 ? 1 : 3); i++) {
        int sx = i && p.p.layout != DAV2D_PIXEL_LAYOUT_I444;
        int sy = i && p.p.layout == DAV2D_PIXEL_LAYOUT_I420;
        av_image_copy_plane(frame->data[i], frame->linesize[i], p.data[i], p.stride[!!i],
                            ((p.p.w + sx) >> sx) * (p.p.bpc == 8 ? 1 : 2), (p.p.h + sy) >> sy);
    }
    if (p.ci && p.ci->color_description_present) {
        frame->colorspace = p.ci->color.mtrx;
        frame->color_range = p.ci->color.range ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG;
        frame->color_primaries = p.ci->color.pri;
        frame->color_trc = p.ci->color.trc;
    }
    set_color(frame);
    frame->pts = p.m.timestamp;
    frame->duration = p.m.duration;
    frame->pict_type = AV_PICTURE_TYPE_P;
    if (p.frame_hdr->frame_type == DAV2D_FRAME_TYPE_KEY) {
        frame->flags |= AV_FRAME_FLAG_KEY;
        frame->pict_type = AV_PICTURE_TYPE_I;
    }
done:
    dav2d_picture_unref(&p);
    return ret;
}

const FFCodec ff_libdav2d_decoder = {
    .p.name = "libdav2d",
    CODEC_LONG_NAME("dav2d AV2 decoder"),
    .p.type = AVMEDIA_TYPE_VIDEO,
    .p.id = AV_CODEC_ID_AV2,
    .priv_data_size = sizeof(Dav2Context),
    .init = dav2_init, .close = dav2_close, .flush = dav2_flush,
    FF_CODEC_RECEIVE_FRAME_CB(dav2_receive),
    .p.capabilities = AV_CODEC_CAP_DELAY | AV_CODEC_CAP_OTHER_THREADS,
    .caps_internal = FF_CODEC_CAP_INIT_CLEANUP | FF_CODEC_CAP_SETS_FRAME_PROPS |
                     FF_CODEC_CAP_AUTO_THREADS,
    .p.wrapper_name = "libdav2d",
};

const FFCodec ff_anygpu_solo_av2_dec_decoder = {
    .p.name = "anygpu_solo_av2_dec",
    CODEC_LONG_NAME("Solo Vulkan AV2 decoder with dav2d fallback"),
    .p.type = AVMEDIA_TYPE_VIDEO,
    .p.id = AV_CODEC_ID_AV2,
    .priv_data_size = sizeof(Dav2Context),
    .init = dav2_init, .close = dav2_close, .flush = dav2_flush,
    FF_CODEC_RECEIVE_FRAME_CB(dav2_receive),
    .p.capabilities = AV_CODEC_CAP_DELAY | AV_CODEC_CAP_OTHER_THREADS,
    .caps_internal = FF_CODEC_CAP_INIT_CLEANUP | FF_CODEC_CAP_SETS_FRAME_PROPS |
                     FF_CODEC_CAP_AUTO_THREADS,
    .p.wrapper_name = "anygpu_solo_av2_dec",
};
