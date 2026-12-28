#pragma once
#include <cstdint>
#include <cstring>
#include <stdexcept>

// The extended shader uses a disjoint input range above all legacy trace
// records. Keep these word offsets in sync with solo_v2.comp.
struct SoloFormat {
    uint32_t depth = 8, chroma = 420;
    void set(uint32_t bits, uint32_t sampling) {
        depth = bits ? bits : 8;
        chroma = sampling ? sampling : 420;
        if ((depth != 8 && depth != 10) || (chroma != 420 && chroma != 422 && chroma != 444))
            throw std::runtime_error("expected bit depth 8/10 and chroma 420/422/444");
    }
    bool extended() const { return depth != 8 || chroma != 420; }
    uint32_t spec() const { return (depth == 10 ? 1u : 0u) | (chroma != 444 ? 2u : 0u) | (chroma == 420 ? 4u : 0u); }
    uint32_t source() const { return extended() ? 3000000u : 32768u; }
    uint32_t recon() const { return extended() ? 6200000u : 1500000u; }
    uint32_t bytes(uint32_t w, uint32_t h) const {
        return w * h * (chroma == 444 ? 6u : chroma == 422 ? 4u : 3u) / (depth == 10 ? 1u : 2u);
    }
    // AV1 uses an even number of 4x4 MI rows. Repeat the bottom scanline
    // in the coded surface and signal the exact visible height in the OBU.
    void pad(uint8_t *dst, uint32_t w, uint32_t h) const {
        if (!(h & 7)) return;
        const uint32_t full = (h + 7) & ~7u;
        const uint32_t y = w * (depth == 10 ? 2u : 1u);
        const uint32_t c = chroma == 444 ? y : y / 2;
        const uint32_t rows = chroma == 420 ? h / 2 : h;
        const uint32_t padded = chroma == 420 ? full / 2 : full;
        for (int pl = 2; pl >= 0; --pl) {
            const uint32_t stride = pl ? c : y, count = pl ? rows : h;
            uint8_t *to = dst + (pl ? full * y + (pl - 1) * padded * c : 0);
            uint8_t *from = dst + (pl ? h * y + (pl - 1) * rows * c : 0);
            std::memmove(to, from, count * stride);
            for (uint32_t j = count; j < (pl ? padded : full); ++j)
                std::memcpy(to + j * stride, to + (count - 1) * stride, stride);
        }
    }
    uint32_t inputMiB() const { return extended() ? 24u : 4u; }
    uint32_t transportMiB() const { return extended() ? 36u : 11u; }
    uint32_t commandOffset() const { return extended() ? 32768u * (192 + 1440 - 96 - 752) : 0u; }
};
