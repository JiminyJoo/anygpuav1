/* Length-delimited Section 5 temporal units. No seeking or start-code scan. */
#include "libavutil/opt.h"
#include "av2config.h"
#include "demux.h"
#include "internal.h"
#include "mux.h"

typedef struct AV2Raw {
    const AVClass *class;
    AVRational rate;
    int64_t index;
    int pending_td;
} AV2Raw;

static int probe(const AVProbeData *p)
{
    return p->buf_size >= 4 && p->buf[0] == 1 && p->buf[1] == 8 ?
           AVPROBE_SCORE_EXTENSION + 1 : 0;
}

static int header(AVFormatContext *s)
{
    AV2Raw *raw = s->priv_data;
    AVStream *st = avformat_new_stream(s, NULL);
    if (!st)
        return AVERROR(ENOMEM);
    st->codecpar->codec_type = AVMEDIA_TYPE_VIDEO;
    st->codecpar->codec_id = AV_CODEC_ID_AV2;
    st->avg_frame_rate = st->r_frame_rate = raw->rate;
    avpriv_set_pts_info(st, 64, raw->rate.den, raw->rate.num);
    return 0;
}

static int read_tu(AVFormatContext *s, AVPacket *pkt)
{
    AV2Raw *raw = s->priv_data;
    int ret;
    if (raw->pending_td) {
        if ((ret = av_new_packet(pkt, 2)) < 0)
            return ret;
        pkt->data[0] = 1;
        pkt->data[1] = 8;
        raw->pending_td = 0;
    }
    for (;;) {
        uint8_t h[6];
        unsigned len = 0;
        int i = 0, start = pkt->size;
        ret = avio_read(s->pb, h, 1);
        if (ret == AVERROR_EOF && start > 2)
            break;
        if (ret < 0)
            return ret;
        for (;;) {
            len |= (h[i] & 127U) << (7*i);
            if (!(h[i++] & 128))
                break;
            if (i >= 4 || avio_read(s->pb, h+i, 1) != 1)
                return AVERROR_INVALIDDATA;
        }
        if (!len || len > 128U * 1024 * 1024 || avio_read(s->pb, h+i, 1) != 1)
            return AVERROR_INVALIDDATA;
        if (i == 1 && len == 1 && h[i] == 8 && start) {
            raw->pending_td = 1;
            break;
        }
        if (start > 256 * 1024 * 1024 - (int)len)
            return AVERROR_INVALIDDATA;
        if ((ret = av_grow_packet(pkt, i + 1)) < 0)
            return ret;
        memcpy(pkt->data + start, h, i + 1);
        if (len > 1 && av_append_packet(s->pb, pkt, len - 1) != (int)len - 1)
            return AVERROR_INVALIDDATA;
    }
    pkt->pts = pkt->dts = raw->index++;
    pkt->duration = 1;
    pkt->stream_index = 0;
    ff_av2_packet(s->streams[0], pkt);
    return 0;
}

static const AVOption options[] = {
    { "framerate", "raw AV2 frame rate", offsetof(AV2Raw, rate), AV_OPT_TYPE_VIDEO_RATE,
      { .str = "60" }, 0, INT_MAX, AV_OPT_FLAG_DECODING_PARAM },
    { NULL }
};
static const AVClass raw_class = {
    .class_name = "AV2 demuxer", .item_name = av_default_item_name,
    .option = options, .version = LIBAVUTIL_VERSION_INT,
};
const FFInputFormat ff_av2_demuxer = {
    .p.name = "av2", .p.long_name = NULL_IF_CONFIG_SMALL("AV2 Section 5"),
    .p.extensions = "obu,av2", .p.priv_class = &raw_class,
    .priv_data_size = sizeof(AV2Raw), .read_probe = probe,
    .read_header = header, .read_packet = read_tu,
};
static int write_tu(AVFormatContext *s, AVPacket *pkt)
{
    avio_write(s->pb, pkt->data, pkt->size);
    return 0;
}
const FFOutputFormat ff_av2_muxer = {
    .p.name = "av2", .p.long_name = NULL_IF_CONFIG_SMALL("AV2 Section 5"),
    .p.extensions = "obu,av2", .p.video_codec = AV_CODEC_ID_AV2,
    .p.audio_codec = AV_CODEC_ID_NONE, .p.subtitle_codec = AV_CODEC_ID_NONE,
    .flags_internal = FF_OFMT_FLAG_MAX_ONE_OF_EACH | FF_OFMT_FLAG_ONLY_DEFAULT_CODECS,
    .p.flags = AVFMT_NOTIMESTAMPS, .write_packet = write_tu,
};
