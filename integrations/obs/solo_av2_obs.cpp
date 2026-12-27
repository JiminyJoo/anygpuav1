// OBS Studio 30-33+ Pure-Vulkan-Compute Solo AV2 Encoder Plugin (Windows x64 & Linux x86-64).
// Zero CPU codec, zero NVENC/AMF/QSV/FFmpeg/SVT-AV2 dependency.
#include <obs-module.h>
#include "solo_av2_api.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <mutex>
#include <filesystem>
#include <new>

OBS_DECLARE_MODULE()

MODULE_EXPORT const char *obs_module_description(void) {
    return "AnyGPU Solo AV2 pure Vulkan Compute encoder";
}

namespace {

struct SoloObsInstance {
    obs_encoder_t *obs = nullptr;
    SoloAv2Encoder   *enc = nullptr;
    video_format   fmt = VIDEO_FORMAT_I420;
    uint32_t       fps_num = 60;
    uint32_t       fps_den = 1;
    bool           cbr = true;
    long long      request = 0;
    bool           force = false;
    std::vector<uint8_t> header;
    std::vector<uint8_t> pkt_buf;

    ~SoloObsInstance() {
        solo_av2_destroy(enc);
    }
};

const char *solo_obs_get_name(void *) {
    return "AnyGPU Solo AV2 (Vulkan Compute)";
}

void solo_obs_get_defaults(obs_data_t *s) {
    obs_data_set_default_int(s, "gpu", 0);
    obs_data_set_default_string(s, "preset", "quality");
    obs_data_set_default_string(s, "rate_control", "CBR");
    obs_data_set_default_int(s, "bitrate", 8000);
    obs_data_set_default_int(s, "qindex", 110);
    obs_data_set_default_int(s, "keyint_sec", 2);
    obs_data_set_default_int(s, "keyframe_request", 0);
}

bool solo_obs_rc_modified(obs_properties_t *props, obs_property_t *, obs_data_t *s) {
    const char *rc = obs_data_get_string(s, "rate_control");
    bool is_cqp = (rc && std::strcmp(rc, "CQP") == 0);
    obs_property_t *p_br = obs_properties_get(props, "bitrate");
    obs_property_t *p_qi = obs_properties_get(props, "qindex");
    if (p_br) obs_property_set_visible(p_br, !is_cqp);
    if (p_qi) obs_property_set_visible(p_qi, is_cqp);
    return true;
}

obs_properties_t *solo_obs_get_properties(void *) {
    obs_properties_t *p = obs_properties_create();

    obs_properties_add_int(p, "gpu", "Vulkan GPU index", 0, 64, 1);

    obs_property_t *preset = obs_properties_add_list(
        p, "preset", "Preset", OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    obs_property_list_add_string(preset, "Quality", "quality");
    obs_property_list_add_string(preset, "Quality 16x8", "balanced");
    obs_property_list_add_string(preset, "Fast", "fast");

    obs_property_t *rc = obs_properties_add_list(
        p, "rate_control", "Rate Control", OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    obs_property_list_add_string(rc, "CBR (Constant Bitrate)", "CBR");
    obs_property_list_add_string(rc, "CQP (Fixed Quantizer)", "CQP");
    obs_property_set_modified_callback(rc, solo_obs_rc_modified);

    obs_properties_add_int(p, "bitrate", "Bitrate (kbps)", 500, 100000, 250);
    obs_properties_add_int(p, "qindex", "Fixed Quantizer (qindex, lower = higher quality)", 1, 255, 1);
    obs_properties_add_int(p, "keyint_sec", "Keyframe Interval (seconds, 0 = auto 2s)", 0, 10, 1);
    return p;
}

void solo_obs_get_video_info(void *, struct video_scale_info *info) {
    if (!info)
        return;
    if (info->format != VIDEO_FORMAT_NV12 && info->format != VIDEO_FORMAT_I420)
        info->format = VIDEO_FORMAT_I420;
    info->colorspace = VIDEO_CS_709;
    info->range = VIDEO_RANGE_PARTIAL;
}

void *solo_obs_create(obs_data_t *s, obs_encoder_t *e) {
    video_t *video = obs_encoder_video(e);
    const struct video_output_info *voi = video ? video_output_get_info(video) : nullptr;
    uint32_t w = obs_encoder_get_width(e);
    uint32_t h = obs_encoder_get_height(e);
    uint32_t fps_num = (voi && voi->fps_num) ? voi->fps_num : 60u;
    uint32_t fps_den = (voi && voi->fps_den) ? voi->fps_den : 1u;

    SoloAv2Config cfg;
    solo_av2_config_default(&cfg);
    cfg.device_index = static_cast<uint32_t>(obs_data_get_int(s, "gpu"));
    cfg.width = w;
    cfg.height = h;
    cfg.fps_num = fps_num;
    cfg.fps_den = fps_den;

    const char *preset_str = obs_data_get_string(s, "preset");
    cfg.preset = preset_str;

    const char *rc = obs_data_get_string(s, "rate_control");
    bool cbr = !(rc && std::strcmp(rc, "CQP") == 0);
    if (cbr) {
        long long br = obs_data_get_int(s, "bitrate");
        if (br < 100) br = 100;
        if (br > 100000) br = 100000;
        cfg.kbps = static_cast<uint32_t>(br);
        cfg.qindex = 110;
    } else {
        long long qi = obs_data_get_int(s, "qindex");
        if (qi < 1) qi = 1;
        if (qi > 255) qi = 255;
        cfg.kbps = 0;
        cfg.qindex = static_cast<uint32_t>(qi);
    }

    long long keyint_sec = obs_data_get_int(s, "keyint_sec");
    if (keyint_sec <= 0) keyint_sec = 2;
    uint32_t gop = static_cast<uint32_t>((double(keyint_sec) * double(fps_num) / double(fps_den)) + 0.5);
    cfg.gop = gop ? gop : 120u;

    char err[256]{};
    SoloAv2Encoder *enc = solo_av2_create(&cfg, err, sizeof(err));
    if (!enc) {
        obs_encoder_set_last_error(e, err);
        blog(LOG_ERROR, "[anygpuav2_solo] init failed: %s", err);
        return nullptr;
    }

    auto *inst = new SoloObsInstance();
    inst->obs = e;
    inst->enc = enc;
    inst->fmt = (voi && voi->format == VIDEO_FORMAT_NV12) ? VIDEO_FORMAT_NV12 : VIDEO_FORMAT_I420;
    inst->fps_num = fps_num;
    inst->fps_den = fps_den;
    inst->cbr = cbr;

    const uint8_t *sh = nullptr;
    size_t sh_len = 0;
    if (solo_av2_get_extradata(enc, &sh, &sh_len) && sh && sh_len)
        inst->header.assign(sh, sh + sh_len);

    inst->request = obs_data_get_int(s, "keyframe_request");
    blog(LOG_INFO, "[anygpuav2_solo] %ux%u %u/%u fps, preset=%s", w, h, fps_num, fps_den, cfg.preset);
    return inst;
}

void solo_obs_destroy(void *data) {
    delete static_cast<SoloObsInstance *>(data);
}

bool solo_obs_update(void *data, obs_data_t *s) {
    auto *inst = static_cast<SoloObsInstance *>(data);
    if (!inst || !inst->enc) return false;
    const long long request = obs_data_get_int(s, "keyframe_request");
    if (request != inst->request) {
        inst->request = request;
        inst->force = true;
    }
    if (!inst->cbr)
        return true;
    long long br = obs_data_get_int(s, "bitrate");
    if (br < 100) br = 100;
    if (br > 100000) br = 100000;
    if (solo_av2_update_bitrate(inst->enc, static_cast<uint32_t>(br)) != 0)
        return false;
    blog(LOG_INFO, "[anygpuav2_solo] dynamic bitrate updated to %lld kbps", br);
    return true;
}

bool solo_obs_get_extra_data(void *data, uint8_t **extra_data, size_t *size) {
    auto *inst = static_cast<SoloObsInstance *>(data);
    if (!inst || inst->header.empty())
        return false;
    *extra_data = inst->header.data();
    *size = inst->header.size();
    return true;
}

bool solo_obs_encode(void *data, struct encoder_frame *f, struct encoder_packet *out, bool *received) {
    *received = false;
    if (!f)
        return true; // Zero-latency encoder: no buffered frames to flush.
    auto *inst = static_cast<SoloObsInstance *>(data);
    if (!inst || !inst->enc)
        return false;

    SoloAv2Packet pkt{};
    char err[256]{};
    int rc = -1;
    if (inst->fmt == VIDEO_FORMAT_NV12) {
        rc = solo_av2_encode_nv12(inst->enc,
                              f->data[0], static_cast<int>(f->linesize[0]),
                              f->data[1], static_cast<int>(f->linesize[1]),
                              inst->force, &pkt, err, sizeof(err));
    } else {
        rc = solo_av2_encode_i420(inst->enc,
                              f->data[0], static_cast<int>(f->linesize[0]),
                              f->data[1], static_cast<int>(f->linesize[1]),
                              f->data[2], static_cast<int>(f->linesize[2]),
                              inst->force, &pkt, err, sizeof(err));
    }
    if (rc != 0) {
        blog(LOG_ERROR, "[anygpuav2_solo] encode failed: %s", err);
        return false;
    }

    inst->force = false;
    inst->pkt_buf.assign(pkt.data, pkt.data + pkt.size);
    out->data = inst->pkt_buf.data();
    out->size = inst->pkt_buf.size();
    out->keyframe = (pkt.is_keyframe != 0);
    out->type = OBS_ENCODER_VIDEO;
    out->pts = f->pts;
    out->dts = f->pts;
    out->timebase_num = static_cast<int32_t>(inst->fps_den);
    out->timebase_den = static_cast<int32_t>(inst->fps_num);
    out->priority = out->keyframe ? 3 : 2;
    *received = true;
    return true;
}

// Dedicated output for one AV2 stream. Stock OBS muxers cannot handle AV2.
struct FileOutput {
    obs_output_t *output;
    std::mutex lock;
    FILE *file = nullptr;
    explicit FileOutput(obs_output_t *o) : output(o) {}
    ~FileOutput() { close(); }
    bool close() {
        std::lock_guard<std::mutex> guard(lock);
        bool ok = !file || std::fclose(file) == 0;
        file = nullptr;
        return ok;
    }
};

bool startFile(void *data) {
    auto *s = static_cast<FileOutput *>(data);
    auto *enc = obs_output_get_video_encoder(s->output);
    if (!enc || std::strcmp(obs_encoder_get_codec(enc), "av2") ||
        !obs_output_can_begin_data_capture(s->output, 0) ||
        !obs_output_initialize_encoders(s->output, 0)) return false;
    obs_data_t *settings = obs_output_get_settings(s->output);
    const char *path = obs_data_get_string(settings, "path");
    try {
        if (path && std::filesystem::u8path(path).extension() == ".obu") {
#ifdef _WIN32
            s->file = _wfopen(std::filesystem::u8path(path).c_str(), L"wbx");
#else
            s->file = std::fopen(path, "wbx");
#endif
        }
    } catch (...) { s->file = nullptr; }
    obs_data_release(settings);
    if (!s->file) {
        obs_output_set_last_error(s->output, "AV2 output requires a new writable .obu file");
        return false;
    }
    if (obs_output_begin_data_capture(s->output, 0)) return true;
    s->close();
    return false;
}

void stopFile(void *data, uint64_t) {
    auto *s = static_cast<FileOutput *>(data);
    obs_output_end_data_capture(s->output);
    if (!s->close()) obs_output_set_last_error(s->output, "AV2 file close failed");
}

void writeFile(void *data, encoder_packet *pkt) {
    auto *s = static_cast<FileOutput *>(data);
    {
        std::lock_guard<std::mutex> guard(s->lock);
        if (!s->file) return;
        if (pkt && std::fwrite(pkt->data, 1, pkt->size, s->file) == pkt->size) return;
        std::fclose(s->file);
        s->file = nullptr;
    }
    obs_output_signal_stop(s->output, pkt ? OBS_OUTPUT_ERROR : OBS_OUTPUT_ENCODE_ERROR);
}
} // namespace

bool obs_module_load(void) {
    obs_encoder_info info{};
    info.id = "anygpuav2_solo";
    info.type = OBS_ENCODER_VIDEO;
    info.codec = "av2";
    info.get_name = solo_obs_get_name;
    info.create = solo_obs_create;
    info.destroy = solo_obs_destroy;
    info.encode = solo_obs_encode;
    info.get_defaults = solo_obs_get_defaults;
    info.get_properties = solo_obs_get_properties;
    info.update = solo_obs_update;
    info.get_extra_data = solo_obs_get_extra_data;
    info.get_video_info = solo_obs_get_video_info;
    info.caps = OBS_ENCODER_CAP_DYN_BITRATE;
    obs_register_encoder(&info);
    obs_output_info file{};
    file.id = "anygpuav2_file_output";
    file.flags = OBS_OUTPUT_ENCODED | OBS_OUTPUT_VIDEO;
    file.encoded_video_codecs = "av2";
    file.get_name = [](void *) { return "AnyGPU AV2 Raw OBU"; };
    file.create = [](obs_data_t *, obs_output_t *o) -> void * { return new (std::nothrow) FileOutput(o); };
    file.destroy = [](void *s) { delete static_cast<FileOutput *>(s); };
    file.start = startFile;
    file.stop = stopFile;
    file.encoded_packet = writeFile;
    obs_register_output(&file);
    return true;
}

void obs_module_unload(void) {}
