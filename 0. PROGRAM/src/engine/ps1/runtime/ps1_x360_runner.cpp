// ps1_x360_runner.cpp - Xbox 360 runner (xsdk) for recompiled PS1 executables.
// The PS-X EXE is embedded in the XEX via a header generated in output/<slug>/xex_build/
// (ps1_embedded_exe.h, outside the repository: it is derived from the user's game).
// Runs the recompiled boot, logs the diagnostics to the xsdk log and shows
// a simple screen with the result. It is not the playable game: PS1 GPU/CD/audio
// are not emulated in this runner yet.

#include <cstdint>
#include <cstring>

#include "xsdk/gpu.h"
#include "xsdk/kernel.h"
#include "xsdk/log.h"
#include "xsdk/present.h"
#include "xsdk/splash.h"
#include "xsdk/thread.h"

#include "ps1_bios.h"
#include "ps1_embedded_exe.h"
#include "ps1_recompiled.h"

namespace {

constexpr uint32_t PSX_HDR_SIZE = 0x800u;

uint32_t read_le32(const uint8_t* p) {
    return static_cast<uint32_t>(p[0])
         | (static_cast<uint32_t>(p[1]) << 8)
         | (static_cast<uint32_t>(p[2]) << 16)
         | (static_cast<uint32_t>(p[3]) << 24);
}

// Static: 2 MB of PS1 RAM does not fit on the stack.
PS1Memory g_mem{};
PS1BiosState g_bios{};
constexpr uint32_t MAX_BIOS_CALLS = 512;

bool runner_dispatch(PS1CpuState& cpu, PS1Memory& mem, uint32_t addr) {
    const uint32_t norm = 0x80000000u | (addr & 0x1FFFFFFFu);
    if (norm == 0x800000A0u || norm == 0x800000B0u || norm == 0x800000C0u) {
        ps1_handle_bios_call(g_bios, cpu, mem, norm);
        if (g_bios.calls_total >= MAX_BIOS_CALLS) {
            xsdk_log_write("[runner] limit of %u BIOS calls reached (clean stop)",
                           (unsigned)MAX_BIOS_CALLS);
            cpu.halted = true;
        }
        return true;
    }
    if (ps1_dispatch(cpu, mem, norm)) {
        return true;
    }
    xsdk_log_write("[runner] unresolved jump/call to 0x%08x (ra=0x%08x)",
                   (unsigned)norm, (unsigned)cpu.r[31]);
    return false;
}

// Keeps the title alive without a display (Xenia): log heartbeat every ~10 s.
void keep_alive_without_display() {
    for (uint32_t tick = 0;; ++tick) {
        INPUT_STATE input = { 0 };
        if (XamInputGetState(0, 0, &input) == ERROR_SUCCESS &&
            (input.gamepad.buttons & INPUT_GAMEPAD_BACK) &&
            (input.gamepad.buttons & INPUT_GAMEPAD_START)) {
            xsdk_log_write("recomp360: Back+Start, exiting");
            break;
        }
        xsdk_thread_sleep(16);
        if (tick % 625u == 0u) {
            xsdk_log_write("recomp360: alive without display, tick %u "
                           "(PS1 boot executed; PS1 GPU/CD pending)",
                           (unsigned)tick);
        }
    }
}

// Live diagnostic screen: the title does NOT return after boot (returning makes
// Xenia show "Title terminated"). Keeps a frame loop until Back+Start.
// Pulsing green = boot executed; red = error loading the EXE.
void show_result_screen(bool ok) {
    // Same as the xsdk hello: splash first (holds the display), present takes over.
    // On Xenia Canary splash/present fail (no display controller, xsdk docs
    // GETTING_STARTED section 9; observed 0xc00000b5 on 2026-12-29).
    const NTSTATUS splash = xsdk_splash_show(500);
    xsdk_log_write("recomp360: xsdk_splash_show=0x%08x", (unsigned)splash);
    if (!NT_SUCCESS(xsdk_gpu_open())) {
        xsdk_log_write("recomp360: xsdk_gpu_open failed; keeping title alive without a screen");
        keep_alive_without_display();
        return;
    }
    uint32_t width = 0, height = 0;
    const NTSTATUS present_status =
        xsdk_present_open(XSDK_DISPLAY_720P, 2, 1, &width, &height);
    if (!NT_SUCCESS(present_status)) {
        // On Xenia there is no display controller and present_open always fails
        // (xsdk docs): do not return, or the title ends immediately.
        xsdk_log_write("recomp360: xsdk_present_open failed: 0x%08x (expected on Xenia); "
                       "keeping title alive without a screen, Back+Start to exit",
                       (unsigned)present_status);
        xsdk_gpu_close();
        keep_alive_without_display();
        return;
    }
    xsdk_log_write("recomp360: display %ux%u; live diagnostic screen (Back+Start to exit)",
                   (unsigned)width, (unsigned)height);
    for (uint32_t frame = 0;; ++frame) {
        INPUT_STATE input = { 0 };
        if (XamInputGetState(0, 0, &input) == ERROR_SUCCESS &&
            (input.gamepad.buttons & INPUT_GAMEPAD_BACK) &&
            (input.gamepad.buttons & INPUT_GAMEPAD_START)) {
            xsdk_log_write("recomp360: Back+Start, exiting");
            break;
        }
        uint32_t address = 0;
        if (!NT_SUCCESS(xsdk_present_begin(&address, 5000))) {
            xsdk_log_write("recomp360: xsdk_present_begin failed on frame %u", (unsigned)frame);
            break;
        }
        // Slow pulse to show it is alive (not the game graphics yet).
        const uint32_t pulse = 0x40u + ((frame / 30u) % 2u) * 0x40u;
        const uint32_t argb = ok ? (0xFF000000u | (pulse << 8) | 0x20u)
                                 : (0xFF000000u | (pulse << 16) | 0x20u);
        xsdk_gpu_resolve(address, width, height, argb);
        xsdk_present_end();
        if (frame % 600u == 0u) {
            xsdk_log_write("recomp360: alive, frame %u (PS1 boot already executed; PS1 GPU/CD pending)",
                           (unsigned)frame);
        }
    }
    xsdk_present_close();
    xsdk_gpu_close();
}

} // namespace

int main() {
    xsdk_log_set_dbgprint(true); // lines also go to the Xenia log
    xsdk_log_write("=== Recomp360 PS1 Xbox 360 Runner ===");
    xsdk_log_write("Embedded EXE: %u bytes", (unsigned)PS1_EMBEDDED_EXE_SIZE);

    if (PS1_EMBEDDED_EXE_SIZE < PSX_HDR_SIZE ||
        std::memcmp(PS1_EMBEDDED_EXE, "PS-X EXE", 8) != 0) {
        xsdk_log_write("[error] invalid embedded PS-X EXE");
        show_result_screen(false);
        return 1;
    }
    const uint32_t pc0 = read_le32(&PS1_EMBEDDED_EXE[0x10]);
    const uint32_t gp0 = read_le32(&PS1_EMBEDDED_EXE[0x14]);
    const uint32_t t_addr = read_le32(&PS1_EMBEDDED_EXE[0x18]);
    const uint32_t t_size = read_le32(&PS1_EMBEDDED_EXE[0x1C]);
    const uint32_t s_addr = read_le32(&PS1_EMBEDDED_EXE[0x30]);

    const uint32_t phys = PS1Memory::to_phys(t_addr);
    const size_t avail = PS1_EMBEDDED_EXE_SIZE - PSX_HDR_SIZE;
    const size_t copy_len = t_size < avail ? t_size : avail;
    if (phys + copy_len > PS1Memory::RAM_SIZE) {
        xsdk_log_write("[error] payload exceeds 2 MB of PS1 RAM");
        show_result_screen(false);
        return 1;
    }
    std::memcpy(&g_mem.ram[phys], &PS1_EMBEDDED_EXE[PSX_HDR_SIZE], copy_len);

    const uint32_t entry = 0x80000000u | (pc0 & 0x1FFFFFFFu);
    PS1CpuState cpu{};
    cpu.pc = entry;
    cpu.r[28] = gp0;
    cpu.r[29] = s_addr ? s_addr : 0x801FFFF0u;
    cpu.r[30] = cpu.r[29];
    cpu.dispatch = runner_dispatch;
    cpu.budget_limit = 20000000ull;

    xsdk_log_write("Entry: 0x%08x Load: 0x%08x SP: 0x%08x",
                   (unsigned)entry, (unsigned)(0x80000000u | (t_addr & 0x1FFFFFFFu)),
                   (unsigned)cpu.r[29]);
    xsdk_log_write("Running recompiled code from ps1_fn_%08x...", (unsigned)entry);

    ps1_dispatch_call(cpu, g_mem, entry);

    xsdk_log_write("=== Execution diagnostics (XEX) ===");
    xsdk_log_write("BIOS calls observed: %u (unhandled: %u)",
                   (unsigned)g_bios.calls_total, (unsigned)g_bios.calls_unhandled);
    xsdk_log_write("Halted: %s", cpu.halted ? "yes" : "no");
    if (cpu.budget_exceeded) {
        xsdk_log_write("Execution budget exceeded at pc=0x%08x "
                       "(likely polling loop on unemulated hardware)",
                       (unsigned)cpu.pc);
    }
    if (cpu.unresolved_jump) {
        xsdk_log_write("Unresolved jump: 0x%08x", (unsigned)cpu.unresolved_jump);
    }
    if (cpu.unimplemented_pc) {
        xsdk_log_write("Unimpl. instruction: 0x%08x at pc=0x%08x",
                       (unsigned)cpu.unimplemented_op, (unsigned)cpu.unimplemented_pc);
    }
    xsdk_log_write("Final state: v0=0x%08x a0=0x%08x sp=0x%08x ra=0x%08x",
                   (unsigned)cpu.r[2], (unsigned)cpu.r[4],
                   (unsigned)cpu.r[29], (unsigned)cpu.r[31]);
    xsdk_log_write("recomp360: diagnostic boot finished inside the XEX");

    show_result_screen(true);
    xsdk_log_write("recomp360: end");
    return 0;
}
