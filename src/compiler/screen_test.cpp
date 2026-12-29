// screen_test.cpp - Teste minimo de apresentacao xsdk (splash -> gpu -> present).
// Pinta a tela de verde pulsante por ~20 s e registra cada etapa no log.
// Serve para provar o caminho de tela no Xenia/console sem o jogo no meio.
#include <cstdint>
#include "xsdk/gpu.h"
#include "xsdk/kernel.h"
#include "xsdk/log.h"
#include "xsdk/present.h"
#include "xsdk/splash.h"
#include "xsdk/thread.h"

int main() {
    xsdk_log_set_dbgprint(true);
    xsdk_log_write("screen_test: inicio");
    const NTSTATUS splash = xsdk_splash_show(500);
    xsdk_log_write("screen_test: splash_show=0x%08x", (unsigned)splash);
    NTSTATUS st = xsdk_gpu_open();
    xsdk_log_write("screen_test: gpu_open=0x%08x", (unsigned)st);
    if (!NT_SUCCESS(st)) return 1;
    uint32_t w = 0, h = 0;
    st = xsdk_present_open(XSDK_DISPLAY_720P, 2, 1, &w, &h);
    xsdk_log_write("screen_test: present_open=0x%08x %ux%u", (unsigned)st, (unsigned)w, (unsigned)h);
    if (!NT_SUCCESS(st)) { xsdk_gpu_close(); return 1; }
    for (uint32_t frame = 0; frame < 1200; ++frame) {
        uint32_t addr = 0;
        st = xsdk_present_begin(&addr, 5000);
        if (!NT_SUCCESS(st)) {
            xsdk_log_write("screen_test: present_begin falhou frame=%u st=0x%08x", (unsigned)frame, (unsigned)st);
            break;
        }
        const uint32_t pulse = 0x40u + ((frame / 30u) % 2u) * 0x80u;
        xsdk_gpu_resolve(addr, w, h, 0xFF000000u | (pulse << 8));
        xsdk_present_end();
        if (frame % 300u == 0u) xsdk_log_write("screen_test: frame %u", (unsigned)frame);
    }
    XsdkPresentStats stats{};
    xsdk_present_stats(&stats);
    xsdk_log_write("screen_test: vblanks=%u flips=%u missed=%u", (unsigned)stats.vblanks,
                   (unsigned)stats.flips, (unsigned)stats.missed);
    xsdk_present_close();
    xsdk_gpu_close();
    xsdk_log_write("screen_test: fim");
    return 0;
}
