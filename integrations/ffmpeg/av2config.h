/* Single-layer Solo AV2: TD, sequence header, closed-loop key. */
#ifndef AVFORMAT_AV2CONFIG_H
#define AVFORMAT_AV2CONFIG_H
#include "avformat.h"
#include "internal.h"
#include "libavutil/mem.h"

static inline int ff_av2_config(AVCodecParameters *par, const AVPacket *pkt)
{
    unsigned size = 0;
    int i = 2, shift = 0;
    if (pkt->size < 5 || pkt->data[0] != 1 || pkt->data[1] != 8)
        return AVERROR_INVALIDDATA;
    do {
        if (i >= pkt->size || shift > 21)
            return AVERROR_INVALIDDATA;
        size |= (pkt->data[i] & 127U) << shift;
        shift += 7;
    } while (pkt->data[i++] & 128);
    if (!size || size > pkt->size - i || pkt->data[i] != 4)
        return AVERROR_INVALIDDATA;
    if (!par->extradata_size) {
        par->extradata = av_mallocz(i + size + AV_INPUT_BUFFER_PADDING_SIZE);
        if (!par->extradata)
            return AVERROR(ENOMEM);
        par->extradata_size = i + size;
        memcpy(par->extradata + 2, pkt->data + 2, i + size - 2);
    }
    return 0;
}
/* Make libavformat copy newly discovered sequence data to the probe decoder.
 * Otherwise find_stream_info can replace it with empty codec parameters. */
static inline void ff_av2_packet(AVStream *st, AVPacket *pkt)
{
    int had_config = st->codecpar->extradata_size;
    if (ff_av2_config(st->codecpar, pkt) >= 0) {
        pkt->flags |= AV_PKT_FLAG_KEY;
        if (!had_config)
            ffstream(st)->need_context_update = 1;
    }
}
#endif
