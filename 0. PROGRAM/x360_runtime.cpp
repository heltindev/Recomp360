// DIAGNOSTIC runtime for the Xbox 360: loads the ELF, runs the recompiled code and
// logs what is missing. No GS/VU/IOP/threads: not playable.
#include <cstring>
#include <cstdio>
#include <bit>
#include "ps2_runtime_macros.h"
#include "ps2_runtime.h"
extern "C" {
#include "xsdk/log.h"
#include "xsdk/kernel.h"
#include "xsdk/gpu.h"
#include "xsdk/present.h"
#include "xsdk/text.h"
#include "xsdk/audio.h"
}

extern const uint32_t g_ps2RecompiledFunctionTableBase, g_ps2RecompiledFunctionTableEnd;
extern PS2Runtime::RecompiledFunction g_ps2RecompiledFunctionTable[];
extern "C" const uint8_t game_elf[];

static uint8_t rdram[PS2_RAM_SIZE] __attribute__((aligned(16)));
static uint8_t scratch[0x4000] __attribute__((aligned(16)));
static bool halted;
static uint32_t checkpoints, lastTarget, logged, discReads, stubCount, steps;
static uint32_t haltArg;
static char haltWhy[96];
static char discState[32] = "not open";
static char gameMsgs[8][96];
static unsigned gameMsgCount;
static char lastStubs[8][64];
static unsigned lastStubCount;
uint32_t g_cdStLbn;

// Minimal DMAC state (VIF1/ch1 and GIF/ch2) and initial GIFtag parser.
static struct {
    uint32_t chcr, madr, qwc, tadr;
} dmaCh[10];
static uint32_t dStat, intcStat, intcMask;
static uint32_t dmaVif1Kicks, dmaGifKicks, gifTagsParsed, gsRegWrites, gsSpritesDrawn;
static uint32_t mpegVideoPkts, mpegAudioPkts, mpegPackCount;
static char mpegMeta[96] = "waiting for PSS header...";
static char mpegAudioMeta[96] = "";
static bool audioOpened, audioActive;
static uint32_t audioDataLeft, audioFramesQueued, audioFramesDropped;
static uint32_t mpegHandle;
static bool mpegEndSignalled;
static uint8_t audioBuf[8192];
static uint32_t audioBufLen;

static void audioDrain(void)
{
    if (!audioOpened) return;
    while (audioBufLen >= 1024u) {
        float *frame = nullptr;
        // Real-time pacing: waits up to 25 ms for a free XAudio slot
        // (each frame lasts 5.33 ms at 48 kHz), avoiding dropping samples in the demuxer.
        const NTSTATUS st = xsdk_audio_next_frame(25, &frame);
        if (st != 0 || !frame) {
            audioFramesDropped++;
            break;
        }
        std::memset(frame, 0, XSDK_AUDIO_FRAME_FLOATS * sizeof(float));
        // PowerPC is big-endian: PCM16BE in audioBuf can be read directly as int16_t.
        float *dstL = frame + XSDK_AUDIO_FRONT_LEFT * XSDK_AUDIO_FRAME_SAMPLES;
        float *dstR = frame + XSDK_AUDIO_FRONT_RIGHT * XSDK_AUDIO_FRAME_SAMPLES;
        const uint8_t *srcL = audioBuf;
        const uint8_t *srcR = audioBuf + 512;
        constexpr float kScale = 1.0f / 32768.0f;
        for (uint32_t i = 0; i < XSDK_AUDIO_FRAME_SAMPLES; i++) {
            const int16_t sl = (int16_t)((uint16_t(srcL[i * 2]) << 8) | srcL[i * 2 + 1]);
            const int16_t sr = (int16_t)((uint16_t(srcR[i * 2]) << 8) | srcR[i * 2 + 1]);
            dstL[i] = float(sl) * kScale;
            dstR[i] = float(sr) * kScale;
        }
        xsdk_audio_queue_frame();
        audioFramesQueued++;
        if (audioFramesQueued == 16 || (audioFramesQueued % 150) == 0) {
            XsdkAudioStats ast = {};
            xsdk_audio_stats(&ast);
            xsdk_log_write("R360: audio stats queued=%u played=%u silent=%u drop=%u left=%u",
                           (unsigned)audioFramesQueued, (unsigned)ast.played,
                           (unsigned)ast.silent, (unsigned)audioFramesDropped,
                           (unsigned)audioDataLeft);
        }
        audioBufLen -= 1024u;
        if (audioBufLen) std::memmove(audioBuf, audioBuf + 1024u, audioBufLen);
    }
    if (audioActive && audioDataLeft == 0 && audioBufLen < 1024u) {
        audioActive = false;
        XsdkAudioStats ast = {};
        xsdk_audio_stats(&ast);
        xsdk_log_write("R360: audio EOF queued=%u played=%u silent=%u drop=%u",
                       (unsigned)audioFramesQueued, (unsigned)ast.played,
                       (unsigned)ast.silent, (unsigned)audioFramesDropped);
    }
    if (mpegHandle && audioFramesQueued >= 750 && !mpegEndSignalled) {
        mpegEndSignalled = true;
        // Explicit diagnostic workaround (no MPEG-2/IPU decoder):
        // signals EOF at mp+0x08 and *(mp+0x40) after the opening audio plays.
        const uint32_t mp = mpegHandle & PS2_RAM_MASK;
        if (mp + 0x44 <= PS2_RAM_SIZE) {
            const uint32_t one = std::byteswap(uint32_t(1));
            std::memcpy(rdram + mp + 8, &one, 4);
            std::memcpy(rdram + mp + 0x3C, &one, 4);
            xsdk_log_write("R360: simulated MPEG EOF after audio (mp=%08X queued=%u)",
                           (unsigned)mp, (unsigned)audioFramesQueued);
        }
    }
}

static void audioPush(const uint8_t *src, uint32_t n)
{
    while (n > 0 && audioOpened) {
        const uint32_t space = (uint32_t)sizeof(audioBuf) - audioBufLen;
        if (space == 0) {
            audioDrain();
            if (audioBufLen >= sizeof(audioBuf)) break;
            continue;
        }
        const uint32_t take = n < space ? n : space;
        std::memcpy(audioBuf + audioBufLen, src, take);
        audioBufLen += take;
        src += take;
        n -= take;
        audioDrain();
    }
}
static uint64_t gsRegs[256];
static uint32_t gsLastArgb;
static struct { int32_t x, y; } gsVtx[2];
static unsigned gsVtxCount;
static char lastGifInfo[96] = "(no GIF packet yet)";
static char lastGsInfo[96] = "(no GS reg yet)";

static void gsWriteReg(uint8_t reg, uint64_t val)
{
    gsRegs[reg] = val;
    gsRegWrites++;
    if (reg == 0x00) {
        gsVtxCount = 0;  // new PRIM resets the vertex queue
    } else if (reg == 0x04 || reg == 0x05) {
        const int32_t ox = (int32_t)(gsRegs[0x18] & 0xFFFFu);
        const int32_t oy = (int32_t)((gsRegs[0x18] >> 32) & 0xFFFFu);
        const int32_t x = ((int32_t)(val & 0xFFFFu) - ox) >> 4;
        const int32_t y = ((int32_t)((val >> 16) & 0xFFFFu) - oy) >> 4;
        if (gsVtxCount < 2) {
            gsVtx[gsVtxCount].x = x;
            gsVtx[gsVtxCount].y = y;
            gsVtxCount++;
        }
        const uint32_t prim = (uint32_t)(gsRegs[0x00] & 7u);
        if (prim == 6 && gsVtxCount == 2) {
            const uint64_t c = gsRegs[0x01];
            const uint32_t r = (uint32_t)(c & 0xFFu);
            const uint32_t g = (uint32_t)((c >> 8) & 0xFFu);
            const uint32_t b = (uint32_t)((c >> 16) & 0xFFu);
            const uint32_t a = (uint32_t)((c >> 24) & 0xFFu);
            gsLastArgb = (a << 24) | (r << 16) | (g << 8) | b;
            gsSpritesDrawn++;
            static unsigned sprLogged;
            if (sprLogged++ < 8)
                xsdk_log_write("R360: GS SPRITE (%d,%d)-(%d,%d) argb=%08X",
                               (int)gsVtx[0].x, (int)gsVtx[0].y,
                               (int)gsVtx[1].x, (int)gsVtx[1].y,
                               (unsigned)gsLastArgb);
            gsVtxCount = 0;
        }
    }
}

static const char *gsRegName(uint8_t r)
{
    switch (r) {
    case 0x00: return "PRIM";
    case 0x01: return "RGBAQ";
    case 0x04: return "XYZF2";
    case 0x05: return "XYZ2";
    case 0x06: return "TEX0_1";
    case 0x07: return "TEX0_2";
    case 0x18: return "XYOFFSET_1";
    case 0x19: return "XYOFFSET_2";
    case 0x1A: return "PRMODECONT";
    case 0x40: return "SCISSOR_1";
    case 0x41: return "SCISSOR_2";
    case 0x42: return "ALPHA_1";
    case 0x45: return "DTHE";
    case 0x46: return "COLCLAMP";
    case 0x47: return "TEST_1";
    case 0x4C: return "FRAME_1";
    case 0x4D: return "FRAME_2";
    case 0x4E: return "ZBUF_1";
    case 0x4F: return "ZBUF_2";
    case 0x50: return "BITBLTBUF";
    case 0x51: return "TRXPOS";
    case 0x52: return "TRXREG";
    case 0x53: return "TRXDIR";
    default:   return "REG";
    }
}

static uint32_t rd32le_ram(uint32_t a)
{
    a &= PS2_RAM_MASK;
    if (a + 4 > PS2_RAM_SIZE) return 0;
    uint32_t v;
    std::memcpy(&v, rdram + a, 4);
    return std::byteswap(v);
}

static uint64_t rd64le_ram(uint32_t a)
{
    a &= PS2_RAM_MASK;
    if (a + 8 > PS2_RAM_SIZE) return 0;
    uint64_t v;
    std::memcpy(&v, rdram + a, 8);
    return std::byteswap(v);
}

static void parseGifPacket(uint32_t addr, uint32_t qwc)
{
    static unsigned gifLogged;
    uint32_t p = addr & PS2_RAM_MASK;
    uint32_t left = qwc;
    while (left > 0 && p + 16 <= PS2_RAM_SIZE) {
        const uint64_t lo = rd64le_ram(p);
        const uint64_t hi = rd64le_ram(p + 8);
        const uint32_t nloop = (uint32_t)(lo & 0x7FFFu);
        const uint32_t eop = (uint32_t)((lo >> 15) & 1u);
        const uint32_t flg = (uint32_t)((lo >> 58) & 3u);
        uint32_t nreg = (uint32_t)((lo >> 60) & 0xFu);
        if (nreg == 0) nreg = 16;
        gifTagsParsed++;
        std::snprintf(lastGifInfo, sizeof lastGifInfo,
                      "addr=%08X nloop=%u eop=%u flg=%u nreg=%u r0=%X",
                      (unsigned)p, (unsigned)nloop, (unsigned)eop, (unsigned)flg,
                      (unsigned)nreg, (unsigned)(hi & 0xFu));
        if (gifLogged++ < 24)
            xsdk_log_write("R360: GIFtag %s", lastGifInfo);
        // Decodes PACKED A+D writes (flg==0, nreg==1, r0==0xE).
        if (flg == 0 && nreg == 1 && (hi & 0xFu) == 0xEu) {
            static unsigned gsLogged;
            for (uint32_t i = 0; i < nloop && (i + 1u) < left; i++) {
                const uint32_t qp = (p + 16u + i * 16u) & PS2_RAM_MASK;
                if (qp + 16 > PS2_RAM_SIZE) break;
                const uint64_t val = rd64le_ram(qp);
                const uint8_t reg = (uint8_t)(rd64le_ram(qp + 8) & 0xFFu);
                gsWriteReg(reg, val);
                if (gsLogged < 32) {
                    gsLogged++;
                    xsdk_log_write("R360: GS %s (0x%02X) = %08X%08X",
                                   gsRegName(reg), (unsigned)reg,
                                   (unsigned)(val >> 32), (unsigned)val);
                }
            }
            const uint64_t f1 = gsRegs[0x4C];
            const uint64_t sc = gsRegs[0x40];
            std::snprintf(lastGsInfo, sizeof lastGsInfo,
                          "w=%u spr=%u col=%08X fbw=%u SC=(%u,%u)-(%u,%u)",
                          (unsigned)gsRegWrites, (unsigned)gsSpritesDrawn, (unsigned)gsLastArgb,
                          (unsigned)((f1 >> 16) & 0x3Fu),
                          (unsigned)(sc & 0x7FFu), (unsigned)((sc >> 32) & 0x7FFu),
                          (unsigned)((sc >> 16) & 0x7FFu), (unsigned)((sc >> 48) & 0x7FFu));
        }
        uint32_t dataQwc = 0;
        if (flg == 0) dataQwc = nloop * nreg;
        else if (flg == 1) dataQwc = (nloop * nreg + 1) / 2;
        else dataQwc = nloop;
        const uint32_t step = 1u + dataQwc;
        if (step >= left) break;
        p += step * 16u;
        left -= step;
        if (eop) break;
    }
}

static void kickDma(unsigned ch)
{
    auto &c = dmaCh[ch];
    if (ch == 1) dmaVif1Kicks++;
    else if (ch == 2) dmaGifKicks++;
    const bool chain = ((c.chcr >> 2) & 3u) == 1u;
    static unsigned dmaLogged;
    if (dmaLogged++ < 24)
        xsdk_log_write("R360: DMA ch%u kick mode=%u madr=%08X qwc=%u tadr=%08X",
                       ch, chain ? 1u : 0u, (unsigned)c.madr, (unsigned)c.qwc, (unsigned)c.tadr);
    if (!chain) {
        if (ch == 2 && c.qwc) parseGifPacket(c.madr, c.qwc);
    } else {
        uint32_t tagAddr = c.tadr & PS2_RAM_MASK;
        for (unsigned iter = 0; iter < 64 && tagAddr + 16 <= PS2_RAM_SIZE; iter++) {
            const uint32_t t0 = rd32le_ram(tagAddr);
            const uint32_t t1 = rd32le_ram(tagAddr + 4);
            const uint32_t qwc = t0 & 0xFFFFu;
            const uint32_t id = (t0 >> 28) & 7u;
            const uint32_t nextAddr = t1 & 0x01FFFFF0u;
            if (ch == 2 && qwc) {
                uint32_t dataAddr = (id == 3 || id == 4) ? nextAddr : (tagAddr + 16u);
                parseGifPacket(dataAddr, qwc);
            }
            if (id == 0 || id == 7) break;  // REFE / END
            if (id == 1) tagAddr = (tagAddr + 16u + qwc * 16u) & PS2_RAM_MASK;  // CNT
            else if (id == 2 || id == 5) tagAddr = nextAddr;  // NEXT / CALL
            else if (id == 3 || id == 4) tagAddr = (tagAddr + 16u) & PS2_RAM_MASK;  // REF / REFS
            else break;
        }
    }
    c.chcr &= ~0x100u;  // clears STR (transfer complete)
    dStat |= (1u << ch);
}

// Real diagnostic screen via xsdk (no GS/VU1 yet: not game video).
// When xsdk_present_open fails (e.g. Xenia does not emulate DC_LUT_AUTOFILL 0x1928),
// uses a direct swap via xsdk_gpu_swap (VdSwap) without touching LUT registers.
struct R360GpuSurface { uint32_t address, width, height, pitch; };
extern "C" bool xsdk_gpu_swap(volatile const uint32_t *front_buffer, uint32_t width, uint32_t height, R360GpuSurface *shown);

static bool uiOpen, uiUsePresent;
static uint32_t fbW, fbH, fbIndex;
static volatile uint32_t *fbPtr[2];
static uint32_t fbAddr[2];

static void recordGameMsg(const char *s, unsigned n)
{
    char *dst = gameMsgs[gameMsgCount % 8];
    unsigned k = 0;
    for (unsigned i = 0; i < n && k < 95; i++) {
        char c = s[i];
        if (c == '\r' || c == '\n') continue;
        dst[k++] = (c >= 32 && c < 127) ? c : '.';
    }
    dst[k] = 0;
    if (k) gameMsgCount++;
}

static void recordStub(const char *name, uint32_t a0, uint32_t ra)
{
    std::snprintf(lastStubs[lastStubCount % 8], sizeof lastStubs[0], "%s (a0=%08X ra=%08X)",
                  name, (unsigned)a0, (unsigned)ra);
    lastStubCount++;
}

static void uiInit()
{
    const NTSTATUS sg = xsdk_gpu_open();
    const NTSTATUS st = NT_SUCCESS(sg) ? xsdk_text_open() : STATUS_UNSUCCESSFUL;
    if (!NT_SUCCESS(sg) || !NT_SUCCESS(st)) {
        xsdk_log_write("R360: display unavailable gpu=%08X text=%08X", (unsigned)sg, (unsigned)st);
        return;
    }
    const NTSTATUS sp = xsdk_present_open(XSDK_DISPLAY_720P, 2, 1, &fbW, &fbH);
    if (NT_SUCCESS(sp)) {
        uiUsePresent = true;
        uiOpen = true;
        xsdk_log_write("R360: display ok via present (%ux%u)", (unsigned)fbW, (unsigned)fbH);
        return;
    }
    // Xenia fallback: allocates 2 1280x720 buffers and presents via xsdk_gpu_swap (VdSwap).
    fbW = 1280;
    fbH = 720;
    const uint32_t bytes = xsdk_gpu_resolve_bytes(fbW, fbH);
    fbPtr[0] = (volatile uint32_t *)xsdk_gpu_alloc(bytes);
    fbPtr[1] = (volatile uint32_t *)xsdk_gpu_alloc(bytes);
    if (fbPtr[0] && fbPtr[1]) {
        fbAddr[0] = xsdk_gpu_address(fbPtr[0]);
        fbAddr[1] = xsdk_gpu_address(fbPtr[1]);
        uiUsePresent = false;
        uiOpen = true;
        xsdk_log_write("R360: display ok via VdSwap fallback (%ux%u, present=%08X)",
                       (unsigned)fbW, (unsigned)fbH, (unsigned)sp);
    } else {
        if (fbPtr[0]) xsdk_gpu_free(fbPtr[0]);
        if (fbPtr[1]) xsdk_gpu_free(fbPtr[1]);
        fbPtr[0] = fbPtr[1] = nullptr;
        xsdk_log_write("R360: display unavailable (present=%08X, no GPU memory)", (unsigned)sp);
    }
}

static void uiDraw(uint32_t pc)
{
    if (!uiOpen) return;
    uint32_t addr = 0;
    uint32_t idx = fbIndex & 1u;
    if (uiUsePresent) {
        if (!NT_SUCCESS(xsdk_present_begin(&addr, 5000))) return;
    } else {
        addr = fbAddr[idx];
    }
    xsdk_gpu_set_target(fbW, fbH);
    char buf[160];
    int32_t y = 36;
    xsdk_text_draw(48, y, 2, 0xFF66D9FFu, "RECOMP360 - DOWNHILL DOMINATION (PS2)");
    y += 46;
    xsdk_text_draw(48, y, 1, 0xFFFFD166u, "DIAGNOSTIC: no GS/VU1 rasterizer yet (not game video)");
    y += 32;
    if (halted) {
        std::snprintf(buf, sizeof buf, "STATUS: STOPPED - %s (0x%08X)", haltWhy, (unsigned)haltArg);
        xsdk_text_draw(48, y, 1, 0xFFFF6B6Bu, buf);
    } else {
        xsdk_text_draw(48, y, 1, 0xFF6BCB77u, "STATUS: RUNNING RECOMPILED CODE");
    }
    y += 26;
    std::snprintf(buf, sizeof buf, "PC: 0x%08X   Last target: 0x%08X   Steps: %u   Checkpoints: %u",
                  (unsigned)pc, (unsigned)lastTarget, (unsigned)steps, (unsigned)checkpoints);
    xsdk_text_draw(48, y, 1, 0xFFEAEAEAu, buf);
    y += 24;
    std::snprintf(buf, sizeof buf, "ISO: %s   Reads: %u   Stubs: %u   DMA VIF1:%u GIF:%u Tags:%u",
                  discState, (unsigned)discReads, (unsigned)stubCount,
                  (unsigned)dmaVif1Kicks, (unsigned)dmaGifKicks, (unsigned)gifTagsParsed);
    xsdk_text_draw(48, y, 1, 0xFFEAEAEAu, buf);
    y += 22;
    std::snprintf(buf, sizeof buf, "Last GIFtag: %s", lastGifInfo);
    xsdk_text_draw(48, y, 1, 0xFFA8DADC, buf);
    y += 22;
    std::snprintf(buf, sizeof buf, "GS A+D: %s", lastGsInfo);
    xsdk_text_draw(48, y, 1, 0xFF90BE6D, buf);
    y += 22;
    std::snprintf(buf, sizeof buf, "MPEG-2 PSS: packs=%u video(E0)=%u audio(BD)=%u  %s %s",
                  (unsigned)mpegPackCount, (unsigned)mpegVideoPkts, (unsigned)mpegAudioPkts,
                  mpegMeta, mpegAudioMeta);
    xsdk_text_draw(48, y, 1, 0xFFF9C74F, buf);
    y += 22;
    XsdkAudioStats ast = {};
    if (audioOpened) xsdk_audio_stats(&ast);
    std::snprintf(buf, sizeof buf, "XSDK Audio: open=%d queued=%u played=%u silent=%u drop=%u",
                  audioOpened ? 1 : 0, (unsigned)audioFramesQueued,
                  (unsigned)ast.played, (unsigned)ast.silent, (unsigned)audioFramesDropped);
    xsdk_text_draw(48, y, 1, 0xFF72EFDDu, buf);
    y += 28;
    xsdk_text_draw(48, y, 1, 0xFF66D9FFu, "Game messages (write):");
    y += 24;
    const unsigned gShow = gameMsgCount < 8 ? gameMsgCount : 8;
    const unsigned gStart = gameMsgCount > 8 ? gameMsgCount - 8 : 0;
    for (unsigned i = 0; i < gShow; i++) {
        xsdk_text_draw(64, y, 1, 0xFFFFFFFFu, gameMsgs[(gStart + i) % 8]);
        y += 22;
    }
    if (!gShow) {
        xsdk_text_draw(64, y, 1, 0xFF888888u, "(none yet)");
        y += 22;
    }
    y += 14;
    xsdk_text_draw(48, y, 1, 0xFF66D9FFu, "Last stubs called:");
    y += 24;
    const unsigned sShow = lastStubCount < 8 ? lastStubCount : 8;
    const unsigned sStart = lastStubCount > 8 ? lastStubCount - 8 : 0;
    for (unsigned i = 0; i < sShow; i++) {
        xsdk_text_draw(64, y, 1, 0xFFCCCCCCu, lastStubs[(sStart + i) % 8]);
        y += 22;
    }
    xsdk_text_draw(48, (int32_t)(fbH - 46), 1, 0xFF99AABB, "Press BACK to exit");
    xsdk_gpu_resolve(addr, fbW, fbH, 0xFF0E1420u);
    if (uiUsePresent) {
        xsdk_present_end();
    } else {
        R360GpuSurface shown = {};
        xsdk_gpu_swap(fbPtr[idx], fbW, fbH, &shown);
        xsdk_gpu_wait(xsdk_gpu_fence(), 1000);
        fbIndex++;
    }
}

static void uiClose()
{
    if (!uiOpen) return;
    if (uiUsePresent) {
        xsdk_present_close();
    } else {
        if (fbPtr[0]) xsdk_gpu_free(fbPtr[0]);
        if (fbPtr[1]) xsdk_gpu_free(fbPtr[1]);
        fbPtr[0] = fbPtr[1] = nullptr;
    }
    xsdk_text_close();
    xsdk_gpu_close();
    uiOpen = false;
}

static void halt(const char *why, uint32_t a)
{
    if (!halted) {
        std::snprintf(haltWhy, sizeof haltWhy, "%s", why);
        haltArg = a;
        xsdk_log_write("R360: STOPPED: %s 0x%08X (last target 0x%08X)", why, (unsigned)a, (unsigned)lastTarget);
    }
    halted = true;
}
static void setV0(R5900Context *ctx, uint32_t v) { SET_GPR_S32(ctx, 2, (int32_t)v); }

// Reads 2048-byte sectors from game:\disc.iso (next to the .xex) into RDRAM.
static bool readDisc(uint32_t lbn, uint32_t sectors, uint32_t dest, void *buf = nullptr)
{
    static HANDLE file;
    static bool tried, ok;
    IO_STATUS_BLOCK io = {};
    if (!tried) {
        tried = true;
        static const char path[] = "game:\\disc.iso";
        ANSI_STRING s = {sizeof path - 1, sizeof path, path};
        OBJECT_ATTRIBUTES oa = {(HANDLE)0xFFFFFFFDu, &s, 0x40};
        ok = NtCreateFile(&file, 0x80000000u | SYNCHRONIZE, &oa, &io, nullptr, FILE_ATTRIBUTE_NORMAL,
                          FILE_SHARE_READ, FILE_OPEN,
                          FILE_SYNCHRONOUS_IO_NONALERT | FILE_NON_DIRECTORY_FILE) >= 0;
        std::snprintf(discState, sizeof discState, "%s", ok ? "open" : "did NOT open");
        xsdk_log_write("R360: disc.iso %s", discState);
    }
    const uint32_t d = dest & PS2_RAM_MASK;
    if (!ok || (!buf && sectors > (PS2_RAM_SIZE - d) / 2048)) return false;
    const uint64_t offset = uint64_t(lbn) * 2048;
    const NTSTATUS st = NtReadFile(file, 0, nullptr, nullptr, &io, buf ? buf : rdram + d, sectors * 2048, &offset);
    if (st >= 0) discReads++;
    static unsigned lines;
    if (lines++ < 60)
        xsdk_log_write("R360: read sector %u x%u -> %08X status %08X", (unsigned)lbn, (unsigned)sectors,
                       (unsigned)dest, (unsigned)st);
    return st >= 0;
}

// sceCdSearchFile: looks up "\DIR\FILE.EXT;1" in the ISO9660 and fills lsn, size and name.
static bool searchDisc(uint8_t *out, uint32_t path)
{
    static uint8_t sec[2048];
    path &= PS2_RAM_MASK;
    if (path + 256 > PS2_RAM_SIZE) return false;
    if (!readDisc(16, 1, 0x1000u, sec)) return false;
    uint8_t rec[34];
    std::memcpy(rec, sec + 156, 34);  // root directory record
    const char *p = (const char *)(rdram + path);
    const char *end = p + 255;
    for (;;) {
        while (p < end && (*p == '\\' || *p == '/')) p++;
        unsigned n = 0;
        while (p + n < end && p[n] && p[n] != '\\' && p[n] != '/' && p[n] != ';') n++;
        if (!n) return false;
        uint32_t lbn, size;
        std::memcpy(&lbn, rec + 2, 4);  // ISO little-endian fields
        std::memcpy(&size, rec + 10, 4);
        lbn = std::byteswap(lbn);
        size = std::byteswap(size);
        bool found = false;
        for (uint32_t s = 0; !found && s < (size + 2047) / 2048; s++) {
            if (!readDisc(lbn + s, 1, 0x1000u, sec)) return false;
            for (unsigned o = 0; o + 34 <= 2048 && sec[o] >= 34 && o + sec[o] <= 2048; o += sec[o]) {
                const uint8_t *name = sec + o + 33;
                unsigned len = sec[o + 32];
                if (o + 33 + len > 2048) break;
                unsigned base = 0;
                while (base < len && name[base] != ';') base++;
                if (base != n) continue;
                unsigned i = 0;
                while (i < n && (name[i] | 0x20) == ((uint8_t)p[i] | 0x20)) i++;
                if (i != n) continue;
                std::memcpy(rec, sec + o, 34);
                found = true;
                const char *next = p + n;
                while (next < end && *next && *next != '\\' && *next != '/') next++;
                if (!*next) {  // last component: it is the file
                    std::memcpy(out, rec + 2, 4);
                    std::memcpy(out + 4, rec + 10, 4);
                    std::memset(out + 8, 0, 16);
                    std::memcpy(out + 8, name, len < 15 ? len : 15);
                    return true;
                }
                p = next;
                break;
            }
        }
        if (!found) return false;
    }
}

// Disc files opened by the game (sceOpen/sceLseek/sceRead/sceClose).
static struct { bool used; uint32_t lbn, size, pos; } fds[16];

static int32_t discFile(const char *name, R5900Context *ctx)
{
    const uint32_t a0 = GPR_U32(ctx, 4), a1 = GPR_U32(ctx, 5), a2 = GPR_U32(ctx, 6);
    if (std::strcmp(name, "sceOpen") == 0) {
        uint32_t path = a0 & PS2_RAM_MASK;
        for (unsigned i = 0; i < 16 && path + i < PS2_RAM_SIZE && rdram[path + i]; i++)
            if (rdram[path + i] == ':') { path += i + 1; break; }
        uint8_t info[32];
        if (!searchDisc(info, path)) return -1;
        for (int i = 0; i < 16; i++)
            if (!fds[i].used) {
                uint32_t lbn, size;
                std::memcpy(&lbn, info, 4);
                std::memcpy(&size, info + 4, 4);
                fds[i] = {true, std::byteswap(lbn), std::byteswap(size), 0};
                return i + 3;
            }
        return -1;
    }
    if (a0 < 3 || a0 >= 19 || !fds[a0 - 3].used) return -1;
    auto &f = fds[a0 - 3];
    if (std::strcmp(name, "sceClose") == 0) { f.used = false; return 0; }
    if (std::strcmp(name, "sceLseek") == 0) {
        const uint32_t base = a2 == 1 ? f.pos : a2 == 2 ? f.size : 0;
        f.pos = base + a1;
        return (int32_t)f.pos;
    }
    static uint8_t sec[2048];
    const uint32_t d = a1 & PS2_RAM_MASK;
    uint32_t n = f.pos < f.size ? f.size - f.pos : 0;
    if (a2 < n) n = a2;
    if (n > PS2_RAM_SIZE - d) return -1;
    for (uint32_t done = 0; done < n;) {
        const uint32_t off = f.pos % 2048;
        uint32_t chunk = 2048 - off;
        if (chunk > n - done) chunk = n - done;
        if (!readDisc(f.lbn + f.pos / 2048, 1, 0, sec)) return -1;
        std::memcpy(rdram + d + done, sec + off, chunk);
        done += chunk;
        f.pos += chunk;
    }
    return (int32_t)n;
}

void r360_stub(const char *name, R5900Context *ctx)
{
    static const char *seen[512];  // each stub appears once in the log
    static unsigned count;
    unsigned i = 0;
    while (i < count && seen[i] != name) i++;
    if (i == count && count < 512 && (seen[count++] = name)) {
        stubCount = count;
        recordStub(name, GPR_U32(ctx, 4), GPR_U32(ctx, 31));
        xsdk_log_write("R360: stub %s a0=%08X a1=%08X ra=%08X", name, (unsigned)GPR_U32(ctx, 4),
                       (unsigned)GPR_U32(ctx, 5), (unsigned)GPR_U32(ctx, 31));
    }
    uint32_t ret = 0;
    if (std::strcmp(name, "sceSifRebootIop") == 0 || std::strcmp(name, "sceSifSyncIop") == 0 ||
        std::strcmp(name, "sceSifIsAliveIop") == 0)
        ret = 1;
    else if (std::strcmp(name, "sceCdDiskReady") == 0)
        ret = 2;  // SCECdComplete
    else if (std::strcmp(name, "sceSifBindRpc") == 0) {
        // Simulated (no IOP): marks client->server (offset 36) as connected.
        const uint32_t server = std::byteswap(uint32_t(1));
        const uint32_t cd = GPR_U32(ctx, 4) & PS2_RAM_MASK;
        if (cd + 40 <= PS2_RAM_SIZE) std::memcpy(rdram + cd + 36, &server, 4);
    }
    else if (std::strcmp(name, "sceCdRead") == 0) {  // a0=sector a1=count a2=destination
        ret = readDisc(GPR_U32(ctx, 4), GPR_U32(ctx, 5), GPR_U32(ctx, 6)) ? 1 : 0;
    }
    else if (std::strcmp(name, "sceCdSearchFile") == 0 || std::strcmp(name, "sceCdLayerSearchFile") == 0) {
        const uint32_t fp = GPR_U32(ctx, 4) & PS2_RAM_MASK;
        ret = fp + 32 <= PS2_RAM_SIZE && searchDisc(rdram + fp, GPR_U32(ctx, 5)) ? 1 : 0;
    }
    else if (std::strcmp(name, "sceOpen") == 0 || std::strcmp(name, "sceClose") == 0 ||
             std::strcmp(name, "sceLseek") == 0 || std::strcmp(name, "sceRead") == 0) {
        ret = (uint32_t)discFile(name, ctx);
    }
    else if (std::strcmp(name, "sceCdStStart") == 0) {
        // Real CD/DVD streaming from game:\disc.iso.
        extern uint32_t g_cdStLbn;
        g_cdStLbn = GPR_U32(ctx, 4);
        ret = 1;
    }
    else if (std::strcmp(name, "sceCdStRead") == 0) {
        extern uint32_t g_cdStLbn;
        const uint32_t sectors = GPR_U32(ctx, 4), buf = GPR_U32(ctx, 5);
        const uint32_t errPtr = GPR_U32(ctx, 7) & PS2_RAM_MASK;
        if (errPtr && errPtr + 4 <= PS2_RAM_SIZE) std::memset(rdram + errPtr, 0, 4);
        if (sectors && readDisc(g_cdStLbn, sectors, buf)) {
            g_cdStLbn += sectors;
            ret = sectors;
        }
    }
    else if (std::strcmp(name, "sceCdStStop") == 0 || std::strcmp(name, "sceCdStSeek") == 0 ||
             std::strcmp(name, "scePadPortOpen") == 0 || std::strcmp(name, "scePadSetMainMode") == 0 ||
             std::strcmp(name, "scePadSetActDirect") == 0 || std::strcmp(name, "scePadInfoPressMode") == 0 ||
             std::strcmp(name, "scePadEnterPressMode") == 0) {
        if (std::strcmp(name, "sceCdStSeek") == 0) {
            extern uint32_t g_cdStLbn;
            g_cdStLbn = GPR_U32(ctx, 4);
        }
        ret = 1;
    }
    else if (std::strcmp(name, "scePadGetState") == 0) {
        // 6 = scePadStateStable on controller 0; 0 = disconnected on the others.
        ret = (GPR_U32(ctx, 4) == 0 && GPR_U32(ctx, 5) == 0) ? 6u : 0u;
    }
    else if (std::strcmp(name, "scePadInfoMode") == 0) {
        // infoMode 1 (curMode/id): 7 = DualShock 2; 2 (count): 2 modes; 3 (curExId): 0.
        const uint32_t infoMode = GPR_U32(ctx, 6);
        ret = (GPR_U32(ctx, 4) == 0 && GPR_U32(ctx, 5) == 0) ? (infoMode == 2 ? 2u : 7u) : 0u;
    }
    else if (std::strcmp(name, "scePadRead") == 0) {
        const uint32_t port = GPR_U32(ctx, 4), slot = GPR_U32(ctx, 5), rdata = GPR_U32(ctx, 6) & PS2_RAM_MASK;
        if (port == 0 && slot == 0 && rdata + 32 <= PS2_RAM_SIZE) {
            uint8_t pad[32] = {};
            pad[0] = 0x00;
            pad[1] = 0x73;  // analog DualShock 2
            uint16_t btns = 0xFFFFu;  // active low
            INPUT_STATE in = {};
            if (XamInputGetState(0, 0, &in) == ERROR_SUCCESS) {
                const uint16_t b = in.gamepad.buttons;
                if (b & INPUT_GAMEPAD_BACK)           btns &= ~(1u << 0);   // Select
                if (b & INPUT_GAMEPAD_LEFT_THUMB)     btns &= ~(1u << 1);   // L3
                if (b & INPUT_GAMEPAD_RIGHT_THUMB)    btns &= ~(1u << 2);   // R3
                if (b & INPUT_GAMEPAD_START)          btns &= ~(1u << 3);   // Start
                if (b & INPUT_GAMEPAD_DPAD_UP)        btns &= ~(1u << 4);
                if (b & INPUT_GAMEPAD_DPAD_RIGHT)     btns &= ~(1u << 5);
                if (b & INPUT_GAMEPAD_DPAD_DOWN)      btns &= ~(1u << 6);
                if (b & INPUT_GAMEPAD_DPAD_LEFT)      btns &= ~(1u << 7);
                if (in.gamepad.left_trigger > 64)     btns &= ~(1u << 8);   // L2
                if (in.gamepad.right_trigger > 64)    btns &= ~(1u << 9);   // R2
                if (b & INPUT_GAMEPAD_LEFT_SHOULDER)  btns &= ~(1u << 10);  // L1
                if (b & INPUT_GAMEPAD_RIGHT_SHOULDER) btns &= ~(1u << 11);  // R1
                if (b & INPUT_GAMEPAD_Y)              btns &= ~(1u << 12);  // Triangle
                if (b & INPUT_GAMEPAD_B)              btns &= ~(1u << 13);  // Circle
                if (b & INPUT_GAMEPAD_A)              btns &= ~(1u << 14);  // Cross
                if (b & INPUT_GAMEPAD_X)              btns &= ~(1u << 15);  // Square
                pad[4] = (uint8_t)((in.gamepad.thumb_rx >> 8) + 128);
                pad[5] = (uint8_t)(127 - (in.gamepad.thumb_ry >> 8));
                pad[6] = (uint8_t)((in.gamepad.thumb_lx >> 8) + 128);
                pad[7] = (uint8_t)(127 - (in.gamepad.thumb_ly >> 8));
            } else {
                pad[4] = pad[5] = pad[6] = pad[7] = 0x80;
            }
            pad[2] = (uint8_t)(btns & 0xFFu);
            pad[3] = (uint8_t)((btns >> 8) & 0xFFu);
            std::memcpy(rdram + rdata, pad, 32);
            ret = 1;
        }
    }
    else if (std::strcmp(name, "sceGsSetDefDrawEnv") == 0 || std::strcmp(name, "sceGsSetDefDrawEnv2") == 0) {
        const bool ctx2 = std::strcmp(name, "sceGsSetDefDrawEnv2") == 0;
        const uint32_t env = GPR_U32(ctx, 4) & PS2_RAM_MASK;
        const uint32_t psm = GPR_U32(ctx, 5);
        const uint32_t w = GPR_U32(ctx, 6) ? GPR_U32(ctx, 6) : 640u;
        const uint32_t h = GPR_U32(ctx, 7) ? GPR_U32(ctx, 7) : 224u;
        const uint32_t ztest = GPR_U32(ctx, 8);
        const uint32_t zpsm = GPR_U32(ctx, 9);
        const uint32_t fbw = (w + 63u) / 64u;
        auto wrAD = [&](uint32_t off, uint64_t val, uint64_t reg) {
            const uint32_t a = env + off;
            if (a + 16 > PS2_RAM_SIZE) return;
            uint64_t lo = std::byteswap(val), hi = std::byteswap(reg);
            std::memcpy(rdram + a, &lo, 8);
            std::memcpy(rdram + a + 8, &hi, 8);
        };
        const uint64_t ox = (uint64_t)((2048u - w / 2u) << 4);
        const uint64_t oy = (uint64_t)((2048u - h / 2u) << 4);
        wrAD(0x00, ((uint64_t)(fbw & 0x3Fu) << 16) | ((uint64_t)(psm & 0x3Fu) << 24), ctx2 ? 0x4Du : 0x4Cu);
        wrAD(0x10, ((uint64_t)(zpsm & 0xFu) << 24) | ((uint64_t)(ztest ? 0u : 1u) << 32), ctx2 ? 0x4Fu : 0x4Eu);
        wrAD(0x20, ox | (oy << 32), ctx2 ? 0x19u : 0x18u);
        wrAD(0x30, ((uint64_t)(w - 1u) << 16) | ((uint64_t)(h - 1u) << 48), ctx2 ? 0x41u : 0x40u);
        wrAD(0x40, 1u, 0x1Au);   // PRMODECONT
        wrAD(0x50, 1u, 0x46u);   // COLCLAMP
        wrAD(0x60, 0u, 0x45u);   // DTHE
        wrAD(0x70, 0x30000u, ctx2 ? 0x48u : 0x47u);  // TEST_1 / TEST_2
        ret = 0;
    }
    else if (std::strcmp(name, "sceGsSetDefClear") == 0) {
        // sceGsSetDefClear(p, ztest, x, y, w, h, ...)
        const uint32_t clr = GPR_U32(ctx, 4) & PS2_RAM_MASK;
        const uint32_t x = GPR_U32(ctx, 6);
        const uint32_t y = GPR_U32(ctx, 7);
        const uint32_t w = GPR_U32(ctx, 8) ? GPR_U32(ctx, 8) : 640u;
        const uint32_t h = GPR_U32(ctx, 9) ? GPR_U32(ctx, 9) : 224u;
        auto wrAD = [&](uint32_t off, uint64_t val, uint64_t reg) {
            const uint32_t a = clr + off;
            if (a + 16 > PS2_RAM_SIZE) return;
            uint64_t lo = std::byteswap(val), hi = std::byteswap(reg);
            std::memcpy(rdram + a, &lo, 8);
            std::memcpy(rdram + a + 8, &hi, 8);
        };
        const uint64_t x0 = (uint64_t)((x << 4) & 0xFFFFu);
        const uint64_t y0 = (uint64_t)((y << 4) & 0xFFFFu);
        const uint64_t x1 = (uint64_t)(((x + w) << 4) & 0xFFFFu);
        const uint64_t y1 = (uint64_t)(((y + h) << 4) & 0xFFFFu);
        wrAD(0x00, 0x30000u, 0x47u);               // TEST_1
        wrAD(0x10, 0x06u, 0x00u);                  // PRIM (SPRITE)
        wrAD(0x20, 0x3F80000000000000ULL, 0x01u);  // RGBAQ
        wrAD(0x30, x0 | (y0 << 16), 0x04u);        // XYZF2
        wrAD(0x40, 0x3F80000000000000ULL, 0x01u);  // RGBAQ
        wrAD(0x50, x1 | (y1 << 16), 0x04u);        // XYZF2
        ret = 0;
    }
    else if (std::strcmp(name, "sceMpegCreate") == 0) {
        const uint32_t mp = GPR_U32(ctx, 4) & PS2_RAM_MASK;
        mpegHandle = mp;
        mpegEndSignalled = false;
        if (mp + 0x44 <= PS2_RAM_SIZE) {
            // Initializes mp+0x40 pointing to mp+0x3C (flag used by sceMpegIsEnd).
            const uint32_t zero = 0, ptr = std::byteswap(mp + 0x3Cu);
            std::memcpy(rdram + mp + 0x3C, &zero, 4);
            std::memcpy(rdram + mp + 0x40, &ptr, 4);
        }
        xsdk_log_write("R360: sceMpegCreate mp=%08X (ptr40=%08X)", (unsigned)mp, (unsigned)(mp + 0x3Cu));
        ret = mp;
    }
    else if (std::strcmp(name, "sceMpegAddCallback") == 0 ||
             std::strcmp(name, "sceMpegAddStrCallback") == 0) {
        xsdk_log_write("R360: %s type=%u func=%08X data=%08X",
                       name, (unsigned)GPR_U32(ctx, 5),
                       (unsigned)GPR_U32(ctx, 6), (unsigned)GPR_U32(ctx, 7));
        ret = 0;
    }
    else if (std::strcmp(name, "sceMpegGetPicture") == 0) {
        // Still no MPEG-2/IPU decoder: fills the real resolution (640x368) and signals
        // the end of the opening video after the audio finishes (explicit diagnostic
        // workaround to reveal what comes after the opening in the boot).
        const uint32_t mp = GPR_U32(ctx, 4) & PS2_RAM_MASK;
        auto wr32 = [&](uint32_t a, uint32_t v) {
            a &= PS2_RAM_MASK;
            if (a + 4 <= PS2_RAM_SIZE) { uint32_t le = std::byteswap(v); std::memcpy(rdram + a, &le, 4); }
        };
        auto rd32 = [&](uint32_t a) -> uint32_t {
            a &= PS2_RAM_MASK;
            if (a + 4 > PS2_RAM_SIZE) return 0;
            uint32_t le; std::memcpy(&le, rdram + a, 4); return std::byteswap(le);
        };
        static bool loggedPic, signalledEnd;
        if (mp + 0x44 <= PS2_RAM_SIZE) {
            const uint32_t ptr40 = rd32(mp + 0x40);
            if (!loggedPic) {
                loggedPic = true;
                xsdk_log_write("R360: sceMpegGetPicture mp=%08X w=%u h=%u end=%u ptr40=%08X",
                               (unsigned)mp, (unsigned)rd32(mp), (unsigned)rd32(mp + 4),
                               (unsigned)rd32(mp + 8), (unsigned)ptr40);
            }
            if (rd32(mp) == 0) wr32(mp, 640u);
            if (rd32(mp + 4) == 0) wr32(mp + 4, 368u);
            if (audioFramesQueued >= 750 && !signalledEnd) {
                signalledEnd = true;
                wr32(mp + 8, 1u);
                if (ptr40 && (ptr40 & PS2_RAM_MASK) + 4 <= PS2_RAM_SIZE) wr32(ptr40, 1u);
                xsdk_log_write("R360: simulated MPEG EOF after audio (queued=%u) to reveal post-opening",
                               (unsigned)audioFramesQueued);
            }
        }
        ret = 0;
    }
    else if (std::strcmp(name, "sceMpegDemuxPssRing") == 0) {
        // Real MPEG-2 PSS packet scanner (00 00 01 BA/E0/BD/B9).
        // Diagnostic workaround: still no MPEG-2/IPU decoder; returns `size`
        // to advance the 320 KB ring buffer and measure the real disc packets.
        const uint32_t data = GPR_U32(ctx, 5) & PS2_RAM_MASK;
        const uint32_t size = GPR_U32(ctx, 6);
        static unsigned postAudLogs;
        if (audioFramesQueued >= 740 && postAudLogs < 6) {
            postAudLogs++;
            xsdk_log_write("R360: demux post-740 data=%08X size=%u left=%u",
                           (unsigned)data, (unsigned)size, (unsigned)audioDataLeft);
        }
        if (size <= PS2_RAM_SIZE - data) {
            uint32_t p = 0;
            while (p + 6 <= size) {
                const uint8_t *b = rdram + data + p;
                if (b[0] == 0 && b[1] == 0 && b[2] == 1) {
                    const uint8_t sc = b[3];
                    if (sc == 0xBA) { mpegPackCount++; p += 14; continue; }
                    if (sc == 0xE0) {
                        const uint32_t len = ((uint32_t)b[4] << 8) | b[5];
                        mpegVideoPkts++;
                        static bool seqFound;
                        if (!seqFound && p + 6 + len <= size) {
                            const uint32_t hlen = (len >= 3) ? (3u + b[8]) : len;
                            for (uint32_t j = hlen; j + 8 <= len; j++) {
                                const uint8_t *v = b + 6 + j;
                                if (v[0] == 0 && v[1] == 0 && v[2] == 1 && v[3] == 0xB3) {
                                    const uint32_t w = ((uint32_t)v[4] << 4) | (v[5] >> 4);
                                    const uint32_t h = (((uint32_t)v[5] & 0xFu) << 8) | v[6];
                                    const uint32_t frc = v[7] & 0xFu;
                                    static const char *const fpsTab[9] = {
                                        "?", "23.976", "24", "25", "29.97", "30", "50", "59.94", "60"
                                    };
                                    seqFound = true;
                                    std::snprintf(mpegMeta, sizeof mpegMeta, "[%ux%u %sfps]",
                                                  (unsigned)w, (unsigned)h,
                                                  frc < 9 ? fpsTab[frc] : "?");
                                    xsdk_log_write("R360: PSS seq_header %ux%u fps=%s",
                                                   (unsigned)w, (unsigned)h,
                                                   frc < 9 ? fpsTab[frc] : "?");
                                    break;
                                }
                            }
                        }
                        p += 6 + len;
                        continue;
                    }
                    if (sc == 0xBD) {
                        const uint32_t len = ((uint32_t)b[4] << 8) | b[5];
                        mpegAudioPkts++;
                        const uint32_t hlen = 3u + b[8];
                        if (p + 6 + len <= size && hlen < len) {
                            const uint32_t avail = len - hlen;
                            const uint8_t *a = b + 6 + hlen;
                            static bool audLogged;
                            if (!audLogged && len >= 16) {
                                audLogged = true;
                                xsdk_log_write("R360: PSS audio hdr=%02X %02X %02X %02X %02X %02X %02X %02X",
                                               a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]);
                                auto le32 = [](const uint8_t *q) -> uint32_t {
                                    return uint32_t(q[0]) | (uint32_t(q[1]) << 8) |
                                           (uint32_t(q[2]) << 16) | (uint32_t(q[3]) << 24);
                                };
                                for (uint32_t j = 0; j + 32 <= avail; j++) {
                                    if (a[j] == 'S' && a[j + 1] == 'S' && a[j + 2] == 'h' && a[j + 3] == 'd') {
                                        const uint8_t *sh = a + j;
                                        const uint32_t hdrSize = le32(sh + 4);
                                        const uint32_t fmt = le32(sh + 8);
                                        const uint32_t rate = le32(sh + 12);
                                        const uint32_t ch = le32(sh + 16);
                                        const uint32_t interleave = le32(sh + 20);
                                        const uint32_t loopStart = le32(sh + 24);
                                        const uint32_t loopEnd = le32(sh + 28);
                                        const char *fmtName = (fmt == 1) ? "PCM16BE" :
                                                              (fmt == 2) ? "PCM16LE" :
                                                              (fmt == 0x10) ? "ADPCM" : "?";
                                        uint32_t bdSize = 0;
                                        bool hasBd = false;
                                        const uint32_t bdOff = j + 8 + hdrSize;
                                        if (bdOff + 8 <= avail &&
                                            a[bdOff] == 'S' && a[bdOff + 1] == 'S' &&
                                            a[bdOff + 2] == 'b' && a[bdOff + 3] == 'd') {
                                            hasBd = true;
                                            bdSize = le32(a + bdOff + 4);
                                        }
                                        std::snprintf(mpegAudioMeta, sizeof mpegAudioMeta,
                                                      "SShd %s %uHz %uch", fmtName,
                                                      (unsigned)rate, (unsigned)ch);
                                        xsdk_log_write("R360: SShd sz=%u fmt=0x%X(%s) rate=%u ch=%u ilv=0x%X loop=%u..%u",
                                                       (unsigned)hdrSize, (unsigned)fmt, fmtName,
                                                       (unsigned)rate, (unsigned)ch, (unsigned)interleave,
                                                       (unsigned)loopStart, (unsigned)loopEnd);
                                        if (hasBd) {
                                            xsdk_log_write("R360: SSbd dataSize=%u", (unsigned)bdSize);
                                        }
                                        if (fmt == 1 && rate == 48000 && ch == 2 && interleave == 0x200 && hasBd) {
                                            const NTSTATUS st = xsdk_audio_open(XSDK_AUDIO_FRAMES_AHEAD_MAX);
                                            xsdk_log_write("R360: audio open st=%08X", (unsigned)st);
                                            if (st == 0) {
                                                audioOpened = true;
                                                audioActive = true;
                                                audioDataLeft = bdSize;
                                                const uint32_t pcmOff = bdOff + 8;
                                                if (pcmOff < avail) {
                                                    const uint32_t n = (avail - pcmOff) < audioDataLeft
                                                                       ? (avail - pcmOff) : audioDataLeft;
                                                    audioPush(a + pcmOff, n);
                                                    audioDataLeft -= n;
                                                }
                                            }
                                        }
                                        break;
                                    }
                                }
                            } else if (audioActive && audioDataLeft > 0 && avail > 4) {
                                // Skips the 4-byte header of private substream 0xA0.
                                const uint32_t n = (avail - 4) < audioDataLeft
                                                   ? (avail - 4) : audioDataLeft;
                                audioPush(a + 4, n);
                                audioDataLeft -= n;
                            }
                        }
                        p += 6 + len;
                        continue;
                    }
                    if (sc == 0xB9) {
                        xsdk_log_write("R360: PSS END (B9) off=%u", (unsigned)p);
                        break;
                    }
                }
                p++;
            }
        }
        ret = size;
    }
    else if (std::strcmp(name, "sceGsSyncV") == 0) {
        static uint32_t field;
        field ^= 1u;
        ret = field;
    }
    else if (std::strcmp(name, "sceSifCallRpc") == 0) {
        // Simulated (no IOP), specific to this game (989snd):
        // - client 0x75C7E0, function 1 -> version 3.0 (0x300).
        // - client 0x4CAAC0, function 3 -> simulated sound bank handle (sub_001FF050 expects != -1).
        const uint32_t cli = GPR_U32(ctx, 4), fno = GPR_U32(ctx, 5);
        const uint32_t recv = GPR_U32(ctx, 9) & PS2_RAM_MASK;
        const uint32_t rsize = GPR_U32(ctx, 10);
        if (cli == 0x0075C7E0u && fno == 1 && recv + 4 <= PS2_RAM_SIZE) {
            const uint32_t version = std::byteswap(uint32_t(0x300));
            std::memcpy(rdram + recv, &version, 4);
        } else if (cli == 0x004CAAC0u && fno == 3 && recv + 4 <= PS2_RAM_SIZE) {
            const uint32_t handle = std::byteswap(uint32_t(0x00100000u));
            std::memcpy(rdram + recv, &handle, 4);
        } else {
            static unsigned rpcLines;
            if (rpcLines++ < 20)
                xsdk_log_write("R360: sceSifCallRpc not simulated cli=%08X fno=%u recv=%08X rsize=%u",
                               (unsigned)cli, (unsigned)fno, (unsigned)GPR_U32(ctx, 9), (unsigned)rsize);
        }
    }
    else if (std::strcmp(name, "sceSifCheckStatRpc") == 0) {
        // Simulated: the IOP would mark the start and end of the return buffer with -1
        // (pointer at 0x276BF8, count at 0x276BFC; see sub_001FEF78).
        uint32_t buf, count;
        std::memcpy(&buf, rdram + 0x276BF8, 4);
        std::memcpy(&count, rdram + 0x276BFC, 4);
        buf = std::byteswap(buf) & PS2_RAM_MASK;
        count = std::byteswap(count);
        if (buf && count < 1024 && buf + (count + 2) * 4 <= PS2_RAM_SIZE) {
            std::memset(rdram + buf, 0xFF, 4);
            std::memset(rdram + buf + (count + 1) * 4, 0xFF, 4);
        }
    }
    else if (std::strcmp(name, "write") == 0 || std::strcmp(name, "memset") == 0 ||
             std::strcmp(name, "memcpy") == 0 || std::strcmp(name, "memmove") == 0) {
        const uint32_t a0 = GPR_U32(ctx, 4), a1 = GPR_U32(ctx, 5), n = GPR_U32(ctx, 6);
        const uint32_t d = a0 & PS2_RAM_MASK, s = a1 & PS2_RAM_MASK;
        const bool dok = a0 < 0x70000000u && n <= PS2_RAM_SIZE - d;
        const bool sok = a1 < 0x70000000u && n <= PS2_RAM_SIZE - s;
        if (name[0] == 'w') {  // return the total, otherwise the game retries forever
            static unsigned lines;
            if (sok && lines++ < 100) {
                recordGameMsg((const char *)(rdram + s), n < 200 ? n : 200);
                xsdk_log_write("R360: game: %.*s", (int)(n < 200 ? n : 200), (const char *)(rdram + s));
            }
            static bool dumped;
            if (sok && !dumped && n > 9 && std::memcmp(rdram + s, "assertion", 9) == 0) {
                dumped = true;  // first assert: code addresses on the game stack
                const uint32_t sp = GPR_U32(ctx, 29) & PS2_RAM_MASK;
                unsigned found = 0;
                for (uint32_t p = sp; p + 4 <= PS2_RAM_SIZE && p < sp + 0x2000 && found < 24; p += 4) {
                    uint32_t v;
                    std::memcpy(&v, rdram + p, 4);
                    v = std::byteswap(v);
                    if (v >= 0x100008u && v < 0x290000u && !(v & 3) && ++found)
                        xsdk_log_write("R360: stack +%04X = %08X", (unsigned)(p - sp), (unsigned)v);
                }
            }
            ret = n;
        } else {
            if (name[3] == 's' && dok) std::memset(rdram + d, (int)(a1 & 0xFF), n);
            else if (name[3] != 's' && dok && sok) std::memmove(rdram + d, rdram + s, n);
            else xsdk_log_write("R360: %s outside RDRAM %08X %08X %u", name, (unsigned)a0, (unsigned)a1, (unsigned)n);
            ret = a0;
        }
    }
    setV0(ctx, ret);
}

static PS2Runtime::RecompiledFunction find(uint32_t pc)
{
    if (pc < g_ps2RecompiledFunctionTableBase || pc >= g_ps2RecompiledFunctionTableEnd || (pc & 3)) return nullptr;
    return g_ps2RecompiledFunctionTable[(pc - g_ps2RecompiledFunctionTableBase) / 4];
}

// Cooperative EE kernel scheduler: only one thread runs at a time
// (passing the baton via SynchronizationEvent), no race condition on rdram.
struct EeThread {
    bool used, alive;
    uint32_t func, stack, stackSize, gp, prio, arg;
    HANDLE ev, hThr;
    R5900Context ctx;
    PS2Runtime *rt;
};
static EeThread eeThr[16];
static int eeCurrentTid = 0;

static void eeYield(void)
{
    if (halted) return;
    int next = -1;
    for (int k = 1; k < 16; k++) {
        const int j = (eeCurrentTid + k) % 16;
        if (eeThr[j].alive && eeThr[j].ev) { next = j; break; }
    }
    if (next < 0) return;
    const int cur = eeCurrentTid;
    eeCurrentTid = next;
    NtSetEvent(eeThr[next].ev, nullptr);
    NtWaitForSingleObjectEx(eeThr[cur].ev, 0, 0, nullptr);
}

static uint32_t eeThreadProc(void *param)
{
    const int id = (int)(uintptr_t)param;
    EeThread &t = eeThr[id];
    NtWaitForSingleObjectEx(t.ev, 0, 0, nullptr);
    if (!halted) {
        if (auto fn = find(t.func)) {
            xsdk_log_write("R360: Thread id=%d running func=%08X arg=%08X",
                           id, (unsigned)t.func, (unsigned)t.arg);
            fn(rdram, &t.ctx, t.rt);
        } else {
            xsdk_log_write("R360: Thread id=%d func=%08X not found", id, (unsigned)t.func);
        }
    }
    xsdk_log_write("R360: Thread id=%d end", id);
    t.alive = false;
    // Hands the baton to the next live thread before finishing.
    for (int k = 1; k < 16; k++) {
        const int j = (id + k) % 16;
        if (eeThr[j].alive && eeThr[j].ev) {
            eeCurrentTid = j;
            NtSetEvent(eeThr[j].ev, nullptr);
            break;
        }
    }
    ExTerminateThread(0);
    return 0;
}

bool PS2Runtime::eeCheckpointDue(uint32_t) noexcept
{
    if (++checkpoints > 20000000u) halt("loop too long (budget)", checkpoints);
    else if (uiOpen && (checkpoints % 250000u) == 0) uiDraw(lastTarget);
    return halted;
}

bool PS2Runtime::dispatchGuestBranch(uint8_t *ram, R5900Context *ctx, uint32_t target, uint32_t,
                                     uint32_t fallthrough, GuestBranchKind kind, const char *)
{
    ctx->pc = target;
    lastTarget = target;
    if (eeCheckpointDue(1)) return false;
    if (kind != GuestBranchKind::DirectCall && kind != GuestBranchKind::IndirectCall) return false;
    RecompiledFunction fn = find(target);
    static unsigned asserts;
    if (target == 0x252778u && asserts < 3) {  // game assert: who called it?
        asserts++;
        xsdk_log_write("R360: assert called ra=%08X a0=%08X a1=%08X s0=%08X", (unsigned)GPR_U32(ctx, 31),
                       (unsigned)GPR_U32(ctx, 4), (unsigned)GPR_U32(ctx, 5), (unsigned)GPR_U32(ctx, 16));
    }
    if (!fn) { halt("function not recompiled", target); return false; }
    static int depth;
    if (depth > 200) { halt("call stack too deep", target); return false; }
    depth++;
    fn(ram, ctx, this);
    depth--;
    if (halted || ctx->pc == 0u) return false;
    if (ctx->pc == target) ctx->pc = fallthrough;
    return ctx->pc == fallthrough;
}

// EE kernel syscall table: Sony's crt installs routines and then
// looks up its own table in memory, so it must exist in RDRAM.
static uint32_t overrides[256];
static void poke32le(uint32_t addr, uint32_t v)
{
    v = std::byteswap(v);
    std::memcpy(rdram + addr, &v, 4);
}

void PS2Runtime::handleSyscall(uint8_t *ram, R5900Context *ctx, uint32_t id)
{
    uint32_t n = id ? id : GPR_U32(ctx, 3);
    const uint32_t a0 = GPR_U32(ctx, 4), a1 = GPR_U32(ctx, 5), a2 = GPR_U32(ctx, 6);
    if (logged++ < 400) xsdk_log_write("R360: syscall 0x%X a0=%08X a1=%08X", (unsigned)n, (unsigned)a0, (unsigned)a1);
    if (n == 0x74) {  // SetSyscall
        if (a0 < 256) { overrides[a0] = a1; poke32le(0x11F80u + a0 * 4, a1); }
        setV0(ctx, 0);
        return;
    }
    // Cooperative EE kernel threads (0x20 CreateThread / 0x22 StartThread / 0x2B RotateThreadReadyQueue).
    auto rdU32 = [](uint32_t addr) -> uint32_t {
        addr &= PS2_RAM_MASK;
        if (addr + 4 > PS2_RAM_SIZE) return 0;
        uint32_t v; std::memcpy(&v, rdram + addr, 4);
        return std::byteswap(v);
    };
    if (n == 0x20) {  // CreateThread(ThreadParam*)
        int32_t id = -1;
        for (int i = 1; i < 16; i++) {
            if (!eeThr[i].used) {
                eeThr[i] = {};
                eeThr[i].used = true;
                // ThreadParam: status(+0), func(+4), stack(+8), stackSize(+12), gp(+16), initPrio(+20)
                eeThr[i].func = rdU32(a0 + 4);
                eeThr[i].stack = rdU32(a0 + 8);
                eeThr[i].stackSize = rdU32(a0 + 12);
                eeThr[i].gp = rdU32(a0 + 16);
                eeThr[i].prio = rdU32(a0 + 20);
                id = i;
                xsdk_log_write("R360: CreateThread id=%d func=%08X sp=%08X sz=0x%X gp=%08X prio=%u",
                               id, (unsigned)eeThr[i].func, (unsigned)eeThr[i].stack,
                               (unsigned)eeThr[i].stackSize, (unsigned)eeThr[i].gp,
                               (unsigned)eeThr[i].prio);
                break;
            }
        }
        setV0(ctx, (uint32_t)id);
        return;
    }
    if (n == 0x22) {  // StartThread(id, arg)
        if (a0 > 0 && a0 < 16 && eeThr[a0].used && !eeThr[a0].alive) {
            if (!eeThr[0].ev) {
                eeThr[0].used = true;
                eeThr[0].alive = true;
                NtCreateEvent(&eeThr[0].ev, nullptr, 1, 0);
            }
            EeThread &t = eeThr[a0];
            t.arg = a1;
            t.rt = this;
            std::memset(&t.ctx, 0, sizeof t.ctx);
            t.ctx.pc = t.func;
            SET_GPR_U32(&t.ctx, 4, a1);
            SET_GPR_U32(&t.ctx, 28, t.gp);
            SET_GPR_U32(&t.ctx, 29, (t.stack + t.stackSize - 16u) & ~15u);
            SET_GPR_U32(&t.ctx, 31, 0u);
            const NTSTATUS es = NtCreateEvent(&t.ev, nullptr, 1, 0);
            uint32_t tid = 0;
            const NTSTATUS ts = (es == 0) ? ExCreateThread(&t.hThr, 0x20000, &tid, nullptr,
                                                           (void *)eeThreadProc,
                                                           (void *)(uintptr_t)a0, 0) : es;
            if (ts == 0) {
                t.alive = true;
                xsdk_log_write("R360: StartThread id=%u func=%08X arg=%08X ok",
                               (unsigned)a0, (unsigned)t.func, (unsigned)a1);
                setV0(ctx, a0);
            } else {
                xsdk_log_write("R360: StartThread id=%u failed st=%08X", (unsigned)a0, (unsigned)ts);
                setV0(ctx, (uint32_t)-1);
            }
        } else {
            setV0(ctx, (uint32_t)-1);
        }
        return;
    }
    if (n == 0x2B) {  // RotateThreadReadyQueue(prio)
        eeYield();
        setV0(ctx, 0);
        return;
    }
    if (n == 0x2F) {  // GetThreadId
        setV0(ctx, (uint32_t)eeCurrentTid);
        return;
    }
    // Basic EE kernel semaphores (0x40..0x45), before the 0x8000xxxx stubs.
    static struct { bool used; int32_t count, maxCount; } eeSema[64];
    auto rdS32 = [](uint32_t addr) -> int32_t {
        addr &= PS2_RAM_MASK;
        if (addr + 4 > PS2_RAM_SIZE) return 0;
        uint32_t v; std::memcpy(&v, rdram + addr, 4);
        return (int32_t)std::byteswap(v);
    };
    if (n == 0x40) {  // CreateSema(SemaParam*)
        int32_t id = -1;
        for (int i = 1; i < 64; i++) {
            if (!eeSema[i].used) {
                eeSema[i].used = true;
                eeSema[i].maxCount = rdS32(a0 + 4);
                eeSema[i].count = rdS32(a0 + 8);
                if (eeSema[i].maxCount <= 0) eeSema[i].maxCount = 1;
                id = i;
                xsdk_log_write("R360: CreateSema id=%d init=%d max=%d",
                               id, (int)eeSema[i].count, (int)eeSema[i].maxCount);
                break;
            }
        }
        setV0(ctx, (uint32_t)id);
        return;
    }
    if (n == 0x41) {  // DeleteSema(id)
        if (a0 > 0 && a0 < 64 && eeSema[a0].used) { eeSema[a0].used = false; setV0(ctx, a0); }
        else setV0(ctx, (uint32_t)-1);
        return;
    }
    if (n == 0x42 || n == 0x43) {  // SignalSema / iSignalSema
        if (a0 > 0 && a0 < 64 && eeSema[a0].used) {
            if (eeSema[a0].count < eeSema[a0].maxCount) eeSema[a0].count++;
            setV0(ctx, a0);
        } else setV0(ctx, (uint32_t)-1);
        return;
    }
    if (n == 0x44) {  // WaitSema (single-thread: does not block when count==0)
        if (a0 > 0 && a0 < 64 && eeSema[a0].used) {
            if (eeSema[a0].count > 0) eeSema[a0].count--;
            setV0(ctx, a0);
        } else setV0(ctx, (uint32_t)-1);
        return;
    }
    if (n == 0x45) {  // PollSema
        if (a0 > 0 && a0 < 64 && eeSema[a0].used && eeSema[a0].count > 0) {
            eeSema[a0].count--;
            setV0(ctx, a0);
        } else setV0(ctx, (uint32_t)-1);
        return;
    }
    if (n < 256 && overrides[n]) {  // routine installed by the game itself
        if (auto fn = find(overrides[n])) {
            const uint32_t pc = ctx->pc;
            ctx->pc = overrides[n];
            fn(ram, ctx, this);
            ctx->pc = pc;
            return;
        }
        if (overrides[n] & 0x80000000u) {  // code copied to the kernel: not recompiled
            if (logged++ < 400) xsdk_log_write("R360: kernel stub 0x%X at %08X", (unsigned)n, (unsigned)overrides[n]);
            setV0(ctx, 0);
            return;
        }
        halt("installed syscall without a function", overrides[n]);
        return;
    }
    static uint32_t heapEnd = PS2_RAM_SIZE - 0x10000;  // below the stack
    if (n == 0x3D) {  // SetupHeap(start, size); size -1 = up to the stack
        if (a1 != 0xFFFFFFFFu) heapEnd = a0 + a1;
        xsdk_log_write("R360: heap %08X..%08X", (unsigned)a0, (unsigned)heapEnd);
        setV0(ctx, heapEnd);
    } else if (n == 0x3E) setV0(ctx, heapEnd);  // EndOfHeap: 0 made malloc fail
    else if (n == 0x3C) setV0(ctx, a1 == 0xFFFFFFFFu ? PS2_RAM_SIZE - 16 : a1 + a2);  // SetupThread
    else setV0(ctx, 0);
}
void PS2Runtime::handleBreak(uint8_t *, R5900Context *ctx) { halt("BREAK", ctx->pc); }
void PS2Runtime::SignalException(R5900Context *ctx, PS2Exception) { halt("exception", ctx->pc); }
void PS2Runtime::executeVU0Microprogram(uint8_t *, R5900Context *, uint32_t a) { halt("VU0 microprogram", a); }
void PS2Runtime::clearLLBit(R5900Context *) {}

// Special addresses: only the scratchpad works; the rest (I/O) reads 0.
static uint8_t *special(uint32_t a, uint32_t size)
{
    if ((a >> 28) == 7 && (a & 0x3FFF) + size <= sizeof scratch) return scratch + (a & 0x3FFF);
    if (logged++ < 400) xsdk_log_write("R360: unemulated I/O at %08X", (unsigned)a);
    return nullptr;
}
template <class T> static T load(uint32_t a)
{
    T v = 0;
    if (uint8_t *p = special(a, sizeof v)) std::memcpy(&v, p, sizeof v);
    return std::byteswap(v);
}
template <class T> static void store(uint32_t a, T v)
{
    v = std::byteswap(v);
    if (uint8_t *p = special(a, sizeof v)) std::memcpy(p, &v, sizeof v);
}
uint8_t PS2Runtime::Load8(uint8_t *, R5900Context *, uint32_t a) { return load<uint8_t>(a); }
uint16_t PS2Runtime::Load16(uint8_t *, R5900Context *, uint32_t a)
{
    if (a == 0x10000000u || a == 0x10000800u || a == 0x10001000u || a == 0x10001800u)
        return (uint16_t)((checkpoints >> 1) & 0xFFFFu);
    return load<uint16_t>(a);
}
uint32_t PS2Runtime::Load32(uint8_t *, R5900Context *, uint32_t a)
{
    if (a == 0x10000000u || a == 0x10000800u || a == 0x10001000u || a == 0x10001800u)
        return (checkpoints >> 1) & 0xFFFFu;
    if (a == 0x10003020u || a == 0x10003C00u) return 0u;  // GIF_STAT / VIF1_STAT: idle
    if (a == 0x1000E010u) return dStat;
    if (a == 0x1000F000u) return intcStat;
    if (a == 0x1000F010u) return intcMask;
    if (a >= 0x10009000u && a <= 0x10009030u) {
        auto &c = dmaCh[1];
        if (a == 0x10009000u) return c.chcr;
        if (a == 0x10009010u) return c.madr;
        if (a == 0x10009020u) return c.qwc;
        if (a == 0x10009030u) return c.tadr;
    }
    if (a >= 0x1000A000u && a <= 0x1000A030u) {
        auto &c = dmaCh[2];
        if (a == 0x1000A000u) return c.chcr;
        if (a == 0x1000A010u) return c.madr;
        if (a == 0x1000A020u) return c.qwc;
        if (a == 0x1000A030u) return c.tadr;
    }
    return load<uint32_t>(a);
}
uint64_t PS2Runtime::Load64(uint8_t *, R5900Context *, uint32_t a) { return load<uint64_t>(a); }
__m128i PS2Runtime::Load128(uint8_t *, R5900Context *, uint32_t a)
{
    // As little-endian 64-bit halves: a raw memcpy would invert the lanes on BE.
    uint64_t lo = 0, hi = 0;
    if (uint8_t *p = special(a & ~15u, 16)) { std::memcpy(&lo, p, 8); std::memcpy(&hi, p + 8, 8); }
    return _mm_set_epi64x((int64_t)std::byteswap(hi), (int64_t)std::byteswap(lo));
}
void PS2Runtime::Store8(uint8_t *, R5900Context *, uint32_t a, uint8_t v) { store(a, v); }
void PS2Runtime::Store16(uint8_t *, R5900Context *, uint32_t a, uint16_t v) { store(a, v); }
void PS2Runtime::Store32(uint8_t *, R5900Context *, uint32_t a, uint32_t v)
{
    if (a == 0x10000000u || a == 0x10000800u || a == 0x10001000u || a == 0x10001800u) return;  // Timer count reset
    if (a == 0x1000E010u) { dStat &= ~(v & 0xFFFFu); dStat ^= (v & 0xFFFF0000u); return; }
    if (a == 0x1000F000u) { intcStat &= ~v; return; }
    if (a == 0x1000F010u) { intcMask ^= v; return; }
    if (a >= 0x10009000u && a <= 0x10009030u) {
        auto &c = dmaCh[1];
        if (a == 0x10009000u) { c.chcr = v; if (v & 0x100u) kickDma(1); }
        else if (a == 0x10009010u) c.madr = v;
        else if (a == 0x10009020u) c.qwc = v;
        else if (a == 0x10009030u) c.tadr = v;
        return;
    }
    if (a >= 0x1000A000u && a <= 0x1000A030u) {
        auto &c = dmaCh[2];
        if (a == 0x1000A000u) { c.chcr = v; if (v & 0x100u) kickDma(2); }
        else if (a == 0x1000A010u) c.madr = v;
        else if (a == 0x1000A020u) c.qwc = v;
        else if (a == 0x1000A030u) c.tadr = v;
        return;
    }
    store(a, v);
}
void PS2Runtime::Store64(uint8_t *, R5900Context *, uint32_t a, uint64_t v) { store(a, v); }
void PS2Runtime::Store128(uint8_t *, R5900Context *, uint32_t a, __m128i v)
{
    uint64_t lo = std::byteswap((uint64_t)_mm_extract_epi64(v, 0));
    uint64_t hi = std::byteswap((uint64_t)_mm_extract_epi64(v, 1));
    if (uint8_t *p = special(a & ~15u, 16)) { std::memcpy(p, &lo, 8); std::memcpy(p + 8, &hi, 8); }
}

static uint32_t le32(const uint8_t *p) { uint32_t v; std::memcpy(&v, p, 4); return std::byteswap(v); }

int main()
{
    xsdk_log_set_dbgprint(true);  // without this the log does not show in Xenia
    xsdk_log_write("R360: start (Downhill diagnostics)");
    uiInit();
    uiDraw(0);
    poke32le(0x2F0u, 0x8001u);  // where the real kernel stores the table address
    poke32le(0x2F8u, 0x1F80u);
    const uint32_t entry = le32(game_elf + 24), phoff = le32(game_elf + 28);
    const unsigned phnum = game_elf[44] | game_elf[45] << 8;
    for (unsigned i = 0; i < phnum; i++) {
        const uint8_t *ph = game_elf + phoff + i * 32;
        const uint32_t off = le32(ph + 4), addr = le32(ph + 8) & PS2_RAM_MASK, size = le32(ph + 16);
        if (le32(ph) == 1 && addr + size <= PS2_RAM_SIZE) std::memcpy(rdram + addr, game_elf + off, size);
    }
    alignas(PS2Runtime) static unsigned char self[sizeof(PS2Runtime)];
    PS2Runtime *rt = reinterpret_cast<PS2Runtime *>(self);
    static R5900Context ctx;
    std::memset(&ctx, 0, sizeof ctx);
    ctx.pc = entry;
    xsdk_log_write("R360: entry 0x%08X, function %s", (unsigned)entry, find(entry) ? "found" : "MISSING");
    steps = 0;
    while (!halted && ctx.pc) {
        auto fn = find(ctx.pc);
        if (!fn) { halt("no function for the PC", ctx.pc); break; }
        lastTarget = ctx.pc;
        fn(rdram, &ctx, rt);
        if (++steps > 5000000u) halt("too many returns to the main loop", ctx.pc);
    }
    xsdk_log_write("R360: end, pc=0x%08X steps=%u; Back exits", (unsigned)ctx.pc, (unsigned)steps);
    for (;;) {
        uiDraw(ctx.pc);
        INPUT_STATE in = {};
        if (XamInputGetState(0, 0, &in) == ERROR_SUCCESS && (in.gamepad.buttons & INPUT_GAMEPAD_BACK)) break;
    }
    uiClose();
    return 0;
}
