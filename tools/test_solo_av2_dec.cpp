// Decode a Section 5 file, optionally skipping picture downloads. Entropy
// payloads remain opaque here, including in the device-only timing run.
#include "solo_av2_dec_api.h"
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <vector>

int main(int argc, char** argv) {
    const bool queued = argc == 5 && !std::strcmp(argv[4], "--async");
    if (argc != 4 && !queued) {
        std::fprintf(stderr, "usage: test_solo_av2_dec INPUT.obu GPU OUTPUT.yuv|--discard|--download [--async]\n");
        return 2;
    }
    std::ifstream in(argv[1], std::ios::binary | std::ios::ate);
    if (!in || in.tellg() <= 0) return 1;
    std::vector<uint8_t> data(static_cast<size_t>(in.tellg()));
    in.seekg(0);
    if (!in.read(reinterpret_cast<char*>(data.data()), static_cast<std::streamsize>(data.size()))) return 1;
    const bool discard = !std::strcmp(argv[3], "--discard");
    if (queued && discard) return 2; // queued submissions always request readback
    const bool write = !discard && std::strcmp(argv[3], "--download");
    std::ofstream file;
    if (write) {
        file.open(argv[3], std::ios::binary);
        if (!file) return 1;
    }
    std::unique_ptr<SoloAV2Decoder, decltype(&solo_av2_dec_destroy)> dec(
        solo_av2_dec_create(unsigned(std::atoi(argv[2])), 0), solo_av2_dec_destroy);
    size_t start = 0, at = 0;
    unsigned count = 0;
    using Clock = std::chrono::steady_clock;
    auto begin = Clock::now(), ready = begin;
    auto output = [&](const SoloAV2Image& im) {
        if (write) {
            for (int pl = 0; pl < 3; ++pl)
                for (int y = 0; y < (im.height >> (pl ? 1 : 0)); ++y)
                    file.write(reinterpret_cast<const char*>(im.data[pl] + y * im.stride[pl]), im.width >> (pl ? 1 : 0));
            if (!file) return false;
        }
        if (++count == 1) ready = Clock::now();
        return true;
    };
    unsigned submitted = 0;
    while (at < data.size()) {
        size_t len = 0;
        for (unsigned shift = 0;; shift += 7) {
            if (at == data.size() || shift >= 35) return 1;
            uint8_t b = data[at++];
            len |= size_t(b & 127) << shift;
            if (b < 128) break;
        }
        if (!len || len > data.size() - at) return 1;
        uint8_t type = data[at];
        at += len;
        if (type != 16 && type != 28) continue;
        SoloAV2Image im{};
        if (queued) {
            int rc;
            while ((rc = solo_av2_dec_submit(dec.get(), data.data() + start, at - start)) == 1) {
                if (solo_av2_dec_receive(dec.get(), &im) || !output(im)) return 1;
            }
            if (rc < 0) return 1;
            ++submitted;
        } else if (solo_av2_dec_frame(dec.get(), data.data() + start, at - start, discard ? nullptr : &im)) {
            std::fprintf(stderr, "frame %u: %s\n", count, solo_av2_dec_error(dec.get()));
            return 1;
        } else if (!output(im)) return 1;
        start = at;
    }
    if (queued) {
        SoloAV2Image im{};
        while (count < submitted)
            if (solo_av2_dec_receive(dec.get(), &im) || !output(im)) return 1;
        if (solo_av2_dec_receive(dec.get(), &im) != 1) return 1;
    }
    if (at != start || !count) return 1;
    auto end = Clock::now();
    std::printf("%u frames, first %.3f s, subsequent %.3f s\n", count,
                std::chrono::duration<double>(ready - begin).count(), std::chrono::duration<double>(end - ready).count());
    return 0;
}
