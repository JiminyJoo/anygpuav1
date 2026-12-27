// Real libobs process, no UI, profiles, devices or network.
#include <obs.h>
#include <media-io/video-frame.h>
#include <util/platform.h>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <thread>
#include <vector>

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "failed: %s\n", #x); return 1; } } while (0)

int main(int argc, char **argv) {
    CHECK(argc == 4); // module, 1080p I420, new .obu
    constexpr int w = 1920, h = 1080, count = 180;
    CHECK(obs_startup("en-US", nullptr, nullptr));
    obs_module_t *module = nullptr;
    CHECK(obs_open_module(&module, argv[1], ".") == MODULE_SUCCESS && obs_init_module(module));
    video_output_info vi{};
    vi.name = "AV2 verification";
    vi.width = w; vi.height = h;
    vi.fps_num = 60; vi.fps_den = 1;
    vi.format = VIDEO_FORMAT_I420;
    vi.cache_size = 32;
    vi.colorspace = VIDEO_CS_709;
    vi.range = VIDEO_RANGE_PARTIAL;
    video_t *video = nullptr;
    CHECK(video_output_open(&video, &vi) == VIDEO_OUTPUT_SUCCESS);
    auto *settings = obs_data_create();
    obs_data_set_string(settings, "path", argv[3]);
    auto *enc = obs_video_encoder_create("anygpuav2_solo", "AV2", nullptr, nullptr);
    auto *out = obs_output_create("anygpuav2_file_output", "AV2 test", settings, nullptr);
    obs_data_release(settings);
    CHECK(enc && out);
    obs_encoder_set_video(enc, video);
    obs_output_set_video_encoder(out, enc);
    CHECK(obs_output_start(out));
    uint8_t *extra = nullptr;
    size_t size = 0;
    CHECK(obs_encoder_get_extra_data(enc, &extra, &size) && size > 3 && extra[3] == 4);
    auto *f = std::fopen(argv[2], "rb");
    CHECK(f);
    std::vector<uint8_t> pixels(w * h * 3 / 2);
    uint64_t start = os_gettime_ns();
    for (int i = 0; i < count; ++i) {
        CHECK(std::fread(pixels.data(), 1, pixels.size(), f) == pixels.size());
        uint64_t ts = start + uint64_t(i) * 1000000000 / 60;
        os_sleepto_ns(ts);
        video_frame frame{};
        CHECK(video_output_lock_frame(video, &frame, 1, ts));
        auto *src = pixels.data();
        for (int c = 0; c < 3; ++c) {
            int width = c ? w / 2 : w;
            for (int j = 0; j < (c ? h / 2 : h); ++j) {
                std::memcpy(frame.data[c] + j * frame.linesize[c], src, width);
                src += width;
            }
        }
        video_output_unlock_frame(video);
    }
    std::fclose(f);
    for (int i = 0; i < 500 && obs_output_get_total_frames(out) < count; ++i)
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    int total = obs_output_get_total_frames(out);
    obs_output_stop(out);
    for (int i = 0; i < 500 && obs_output_active(out); ++i)
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    CHECK(!obs_output_active(out));
    obs_output_release(out);
    obs_encoder_release(enc);
    obs_wait_for_destroy_queue();
    video_output_close(video);
    std::printf("libobs %s: %d frames, %zu bytes extradata\n", obs_get_version_string(), total, size);
    obs_shutdown();
    CHECK(total == count);
    return 0;
}
