#pragma once
// ps1_gte.h - Coprocessador Geometrico (GTE / COP2) do PlayStation 1.
// Referencia arquitetural: especificacao R3000A/GTE (ponto fixo, sem FPU).

#include <algorithm>
#include <cstdint>

struct PS1GteState {
    uint32_t data[32]{};
    uint32_t ctrl[32]{};

    static inline int16_t s16_lo(uint32_t v) { return static_cast<int16_t>(v & 0xFFFFu); }
    static inline int16_t s16_hi(uint32_t v) { return static_cast<int16_t>((v >> 16) & 0xFFFFu); }
    static inline int32_t s32(uint32_t v) { return static_cast<int32_t>(v); }

    inline int32_t clamp_ir(int64_t val, bool lm, int bit_flag) {
        const int32_t lo = lm ? 0 : -0x8000;
        const int32_t hi = 0x7FFF;
        if (val < lo) { ctrl[31] |= (1u << bit_flag); return lo; }
        if (val > hi) { ctrl[31] |= (1u << bit_flag); return hi; }
        return static_cast<int32_t>(val);
    }

    inline uint8_t clamp_rgb(int64_t val, int bit_flag) {
        if (val < 0) { ctrl[31] |= (1u << bit_flag); return 0; }
        if (val > 255) { ctrl[31] |= (1u << bit_flag); return 255; }
        return static_cast<uint8_t>(val);
    }

    inline void push_sxy(int32_t sx, int32_t sy) {
        data[12] = data[13];
        data[13] = data[14];
        const int32_t csx = std::clamp(sx, -1024, 1023);
        const int32_t csy = std::clamp(sy, -1024, 1023);
        if (csx != sx) ctrl[31] |= (1u << 14);
        if (csy != sy) ctrl[31] |= (1u << 13);
        data[14] = (static_cast<uint32_t>(static_cast<uint16_t>(csx)))
                 | (static_cast<uint32_t>(static_cast<uint16_t>(csy)) << 16);
    }

    inline void push_sz(int32_t sz) {
        data[16] = data[17];
        data[17] = data[18];
        const int32_t csz = std::clamp(sz, 0, 0xFFFF);
        if (csz != sz) ctrl[31] |= (1u << 18);
        data[18] = data[19];
        data[19] = static_cast<uint32_t>(csz);
    }

    inline void push_rgb(uint8_t r, uint8_t g, uint8_t b, uint8_t c) {
        data[20] = data[21];
        data[21] = data[22];
        data[22] = static_cast<uint32_t>(r) | (static_cast<uint32_t>(g) << 8)
                 | (static_cast<uint32_t>(b) << 16) | (static_cast<uint32_t>(c) << 24);
    }

    inline uint32_t read_data(uint32_t reg) const {
        if (reg == 29) { // ORGB
            const uint32_t r = static_cast<uint32_t>(std::clamp<int32_t>(s16_lo(data[9]) >> 7, 0, 31));
            const uint32_t g = static_cast<uint32_t>(std::clamp<int32_t>(s16_lo(data[10]) >> 7, 0, 31));
            const uint32_t b = static_cast<uint32_t>(std::clamp<int32_t>(s16_lo(data[11]) >> 7, 0, 31));
            return r | (g << 5) | (b << 10);
        }
        return data[reg & 31u];
    }

    inline void write_data(uint32_t reg, uint32_t val) {
        reg &= 31u;
        if (reg == 15) { // SXYP escreve na FIFO
            push_sxy(s16_lo(val), s16_hi(val));
            return;
        }
        if (reg == 28) { // IRGB
            data[28] = val;
            data[9] = static_cast<uint32_t>((val & 0x1Fu) << 7);
            data[10] = static_cast<uint32_t>(((val >> 5) & 0x1Fu) << 7);
            data[11] = static_cast<uint32_t>(((val >> 10) & 0x1Fu) << 7);
            return;
        }
        if (reg == 30) { // LZCS -> calcula LZCR
            data[30] = val;
            const uint32_t mask = (val & 0x80000000u) ? ~val : val;
            uint32_t cnt = 0;
            for (int bit = 31; bit >= 0; --bit) {
                if ((mask >> bit) & 1u) break;
                ++cnt;
            }
            data[31] = cnt;
            return;
        }
        data[reg] = val;
    }

    inline uint32_t read_ctrl(uint32_t reg) const { return ctrl[reg & 31u]; }
    inline void write_ctrl(uint32_t reg, uint32_t val) { ctrl[reg & 31u] = val; }

    inline void exec_nclip() {
        ctrl[31] = 0;
        const int64_t sx0 = s16_lo(data[12]), sy0 = s16_hi(data[12]);
        const int64_t sx1 = s16_lo(data[13]), sy1 = s16_hi(data[13]);
        const int64_t sx2 = s16_lo(data[14]), sy2 = s16_hi(data[14]);
        const int64_t mac0 = sx0 * sy1 + sx1 * sy2 + sx2 * sy0 - sx0 * sy2 - sx1 * sy0 - sx2 * sy1;
        data[24] = static_cast<uint32_t>(static_cast<int32_t>(mac0));
    }

    inline void exec_avsz3() {
        ctrl[31] = 0;
        const int64_t zsf3 = s16_lo(ctrl[29]);
        const int64_t sum = static_cast<int64_t>(data[17] & 0xFFFFu)
                          + static_cast<int64_t>(data[18] & 0xFFFFu)
                          + static_cast<int64_t>(data[19] & 0xFFFFu);
        const int64_t mac0 = zsf3 * sum;
        data[24] = static_cast<uint32_t>(static_cast<int32_t>(mac0));
        data[7] = static_cast<uint32_t>(std::clamp<int64_t>(mac0 >> 12, 0, 0xFFFF));
    }

    inline void exec_avsz4() {
        ctrl[31] = 0;
        const int64_t zsf4 = s16_lo(ctrl[30]);
        const int64_t sum = static_cast<int64_t>(data[16] & 0xFFFFu)
                          + static_cast<int64_t>(data[17] & 0xFFFFu)
                          + static_cast<int64_t>(data[18] & 0xFFFFu)
                          + static_cast<int64_t>(data[19] & 0xFFFFu);
        const int64_t mac0 = zsf4 * sum;
        data[24] = static_cast<uint32_t>(static_cast<int32_t>(mac0));
        data[7] = static_cast<uint32_t>(std::clamp<int64_t>(mac0 >> 12, 0, 0xFFFF));
    }

    inline void exec_sqr(uint32_t cmd) {
        ctrl[31] = 0;
        const int shift = (cmd & (1u << 19)) ? 12 : 0;
        const bool lm = (cmd & (1u << 10)) != 0;
        for (int i = 0; i < 3; ++i) {
            const int64_t ir = s16_lo(data[9 + i]);
            const int64_t mac = (ir * ir) >> shift;
            data[25 + i] = static_cast<uint32_t>(static_cast<int32_t>(mac));
            data[9 + i] = static_cast<uint32_t>(clamp_ir(mac, lm, 24 - i));
        }
    }

    inline void exec_gpf(uint32_t cmd, bool plus_mac = false) {
        ctrl[31] = 0;
        const int shift = (cmd & (1u << 19)) ? 12 : 0;
        const bool lm = (cmd & (1u << 10)) != 0;
        const int64_t ir0 = s16_lo(data[8]);
        for (int i = 0; i < 3; ++i) {
            const int64_t base = plus_mac ? (static_cast<int64_t>(s32(data[25 + i])) << shift) : 0;
            const int64_t mac = (base + ir0 * s16_lo(data[9 + i])) >> shift;
            data[25 + i] = static_cast<uint32_t>(static_cast<int32_t>(mac));
            data[9 + i] = static_cast<uint32_t>(clamp_ir(mac, lm, 24 - i));
        }
        const uint8_t r = clamp_rgb(s32(data[25]) >> 4, 21);
        const uint8_t g = clamp_rgb(s32(data[26]) >> 4, 20);
        const uint8_t b = clamp_rgb(s32(data[27]) >> 4, 19);
        const uint8_t c = static_cast<uint8_t>((data[6] >> 24) & 0xFFu);
        push_rgb(r, g, b, c);
    }

    inline void exec_mvmva(uint32_t cmd) {
        ctrl[31] = 0;
        const int shift = (cmd & (1u << 19)) ? 12 : 0;
        const bool lm = (cmd & (1u << 10)) != 0;
        const uint32_t mx = (cmd >> 17) & 3u;
        const uint32_t vx = (cmd >> 15) & 3u;
        const uint32_t cv = (cmd >> 13) & 3u;

        int32_t m[3][3]{};
        if (mx < 3) {
            const uint32_t mb = mx * 8u;
            m[0][0] = s16_lo(ctrl[mb + 0]); m[0][1] = s16_hi(ctrl[mb + 0]); m[0][2] = s16_lo(ctrl[mb + 1]);
            m[1][0] = s16_hi(ctrl[mb + 1]); m[1][1] = s16_lo(ctrl[mb + 2]); m[1][2] = s16_hi(ctrl[mb + 2]);
            m[2][0] = s16_lo(ctrl[mb + 3]); m[2][1] = s16_hi(ctrl[mb + 3]); m[2][2] = s16_lo(ctrl[mb + 4]);
        }
        int32_t v[3]{};
        if (vx < 3) {
            v[0] = s16_lo(data[vx * 2]); v[1] = s16_hi(data[vx * 2]); v[2] = s16_lo(data[vx * 2 + 1]);
        } else {
            v[0] = s16_lo(data[9]); v[1] = s16_lo(data[10]); v[2] = s16_lo(data[11]);
        }
        int64_t t[3]{};
        if (cv == 0) { t[0] = s32(ctrl[5]); t[1] = s32(ctrl[6]); t[2] = s32(ctrl[7]); }
        else if (cv == 1) { t[0] = s32(ctrl[13]); t[1] = s32(ctrl[14]); t[2] = s32(ctrl[15]); }
        else if (cv == 2) { t[0] = s32(ctrl[21]); t[1] = s32(ctrl[22]); t[2] = s32(ctrl[23]); }

        for (int i = 0; i < 3; ++i) {
            const int64_t mac = ((t[i] << 12) + static_cast<int64_t>(m[i][0]) * v[0]
                               + static_cast<int64_t>(m[i][1]) * v[1]
                               + static_cast<int64_t>(m[i][2]) * v[2]) >> shift;
            data[25 + i] = static_cast<uint32_t>(static_cast<int32_t>(mac));
            data[9 + i] = static_cast<uint32_t>(clamp_ir(mac, lm, 24 - i));
        }
    }

    inline void rtp_single(int v_idx, uint32_t cmd, bool set_mac0) {
        const int shift = (cmd & (1u << 19)) ? 12 : 0;
        const bool lm = (cmd & (1u << 10)) != 0;
        const int32_t vx = s16_lo(data[v_idx * 2]);
        const int32_t vy = s16_hi(data[v_idx * 2]);
        const int32_t vz = s16_lo(data[v_idx * 2 + 1]);
        int64_t mac[3]{};
        for (int i = 0; i < 3; ++i) {
            const int64_t tx = s32(ctrl[5 + i]);
            const int32_t r0 = (i == 0) ? s16_lo(ctrl[0]) : (i == 1 ? s16_hi(ctrl[1]) : s16_lo(ctrl[3]));
            const int32_t r1 = (i == 0) ? s16_hi(ctrl[0]) : (i == 1 ? s16_lo(ctrl[2]) : s16_hi(ctrl[3]));
            const int32_t r2 = (i == 0) ? s16_lo(ctrl[1]) : (i == 1 ? s16_hi(ctrl[2]) : s16_lo(ctrl[4]));
            mac[i] = ((tx << 12) + static_cast<int64_t>(r0) * vx + static_cast<int64_t>(r1) * vy + static_cast<int64_t>(r2) * vz) >> shift;
            data[25 + i] = static_cast<uint32_t>(static_cast<int32_t>(mac[i]));
            data[9 + i] = static_cast<uint32_t>(clamp_ir(mac[i], lm, 24 - i));
        }
        const int32_t sz3 = static_cast<int32_t>(std::clamp<int64_t>(mac[2] >> (12 - shift), 0, 0xFFFF));
        push_sz(sz3);
        const uint32_t div = (sz3 > static_cast<int32_t>(ctrl[26] & 0xFFFFu)) ? static_cast<uint32_t>(sz3) : 0xFFFFu;
        const int64_t h_div = (div != 0) ? ((static_cast<int64_t>(ctrl[26] & 0xFFFFu) << 17) / div) : 0x1FFFF;
        const int64_t sx = (h_div * s16_lo(data[9]) + s32(ctrl[24])) >> 16;
        const int64_t sy = (h_div * s16_lo(data[10]) + s32(ctrl[25])) >> 16;
        push_sxy(static_cast<int32_t>(sx), static_cast<int32_t>(sy));
        if (set_mac0) {
            const int64_t dq = h_div * s16_lo(ctrl[27]) + s32(ctrl[28]);
            data[24] = static_cast<uint32_t>(static_cast<int32_t>(dq));
            data[8] = static_cast<uint32_t>(std::clamp<int64_t>(dq >> 12, 0, 0x1000));
        }
    }

    inline void exec_rtps(uint32_t cmd) { ctrl[31] = 0; rtp_single(0, cmd, true); }
    inline void exec_rtpt(uint32_t cmd) { ctrl[31] = 0; rtp_single(0, cmd, false); rtp_single(1, cmd, false); rtp_single(2, cmd, true); }

    inline void exec_ncds(uint32_t cmd, bool color_only = false) {
        ctrl[31] = 0;
        const int shift = (cmd & (1u << 19)) ? 12 : 0;
        const bool lm = (cmd & (1u << 10)) != 0;
        const uint8_t r = static_cast<uint8_t>(data[6] & 0xFFu);
        const uint8_t g = static_cast<uint8_t>((data[6] >> 8) & 0xFFu);
        const uint8_t b = static_cast<uint8_t>((data[6] >> 16) & 0xFFu);
        const uint8_t c = static_cast<uint8_t>((data[6] >> 24) & 0xFFu);
        const int64_t ir0 = color_only ? 0 : s16_lo(data[8]);
        const int32_t rgb[3] = {r, g, b};
        for (int i = 0; i < 3; ++i) {
            const int64_t mac = (static_cast<int64_t>(rgb[i]) * s16_lo(data[9 + i]) << 4) >> shift;
            data[25 + i] = static_cast<uint32_t>(static_cast<int32_t>(mac));
            data[9 + i] = static_cast<uint32_t>(clamp_ir(mac, lm, 24 - i));
            (void)ir0;
        }
        push_rgb(clamp_rgb(s32(data[25]) >> 4, 21),
                 clamp_rgb(s32(data[26]) >> 4, 20),
                 clamp_rgb(s32(data[27]) >> 4, 19), c);
    }
};
