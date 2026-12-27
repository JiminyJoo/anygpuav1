/* Native AV2 decoder using the dav2d send/get/drain API. */
#include <dav2d/dav2d.h>
#include "libavutil/imgutils.h"
#include "avcodec.h"
#include "codec_internal.h"
#include "decode.h"
#include "internal.h"

typedef struct Dav2Context {
    Dav2dContext *decoder;
    AVPacket *packet;
} Dav2Context;

static int dav2_init(AVCodecContext *avctx)
{
    Dav2Context *s = avctx->priv_data;
    Dav2dSettings cfg;
    dav2d_default_settings(&cfg);
    cfg.n_threads = avctx->thread_count;
    cfg.strict_std_compliance = 1;
    s->packet = av_packet_alloc();
    if (!s->packet)
        return AVERROR(ENOMEM);
    return dav2d_open(&s->decoder, &cfg);
}

static void dav2_flush(AVCodecContext *avctx)
{
    Dav2Context *s = avctx->priv_data;
    av_packet_unref(s->packet);
    dav2d_flush(s->decoder);
}

static int dav2_close(AVCodecContext *avctx)
{
    Dav2Context *s = avctx->priv_data;
    av_packet_free(&s->packet);
    if (s->decoder)
        dav2d_close(&s->decoder);
    return 0;
}

static int dav2_receive(AVCodecContext *avctx, AVFrame *frame)
{
    Dav2Context *s = avctx->priv_data;
    Dav2dPicture p = { 0 };
    int ret;
    for (;;) {
        Dav2dData data = { 0 };
        uint8_t *dst;
        ret = dav2d_get_picture(s->decoder, &p);
        if (ret == DAV2D_EOF)
            return AVERROR_EOF;
        if (ret != DAV2D_ERR(EAGAIN))
            break;
        ret = ff_decode_get_packet(avctx, s->packet);
        if (ret == AVERROR_EOF) {
            ret = dav2d_send_data(s->decoder, NULL);
        } else if (ret < 0) {
            return ret;
        } else {
            dst = dav2d_data_create(&data, s->packet->size);
            if (!dst) {
                av_packet_unref(s->packet);
                return AVERROR(ENOMEM);
            }
            memcpy(dst, s->packet->data, s->packet->size);
            data.m.timestamp = s->packet->pts;
            data.m.duration = s->packet->duration;
            av_packet_unref(s->packet);
            ret = dav2d_send_data(s->decoder, &data);
            dav2d_data_unref(&data);
        }
        if (ret < 0)
            return AVERROR_INVALIDDATA;
    }
    if (ret < 0)
        return AVERROR_INVALIDDATA;
    if (p.p.layout != DAV2D_PIXEL_LAYOUT_I420 || (p.p.bpc != 8 && p.p.bpc != 10)) {
        ret = AVERROR_PATCHWELCOME;
        goto done;
    }
    avctx->pix_fmt = p.p.bpc == 8 ? AV_PIX_FMT_YUV420P : AV_PIX_FMT_YUV420P10;
    if ((ret = ff_set_dimensions(avctx, p.p.w, p.p.h)) < 0 ||
        (ret = ff_get_buffer(avctx, frame, 0)) < 0)
        goto done;
    for (int i = 0; i < 3; i++)
        av_image_copy_plane(frame->data[i], frame->linesize[i], p.data[i], p.stride[!!i],
                            ((p.p.w + !!i) >> !!i) * (p.p.bpc == 8 ? 1 : 2),
                            (p.p.h + !!i) >> !!i);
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
