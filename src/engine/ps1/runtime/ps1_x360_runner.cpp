// ps1_x360_runner.cpp - Runner Xbox 360 (xsdk) para executaveis PS1 recompilados.
// O PS-X EXE vem embutido no XEX via header gerado em output/<slug>/xex_build/
// (ps1_embedded_exe.h, fora do repositorio: e derivado do jogo do usuario).
// Executa o boot recompilado, registra o diagnostico no log do xsdk e mostra
// uma tela simples com o resultado. Nao e o jogo jogavel: GPU/CD/audio do PS1
// ainda nao sao emulados neste runner.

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

// Estatico: 2 MB de RAM PS1 nao cabem na pilha.
PS1Memory g_mem{};
PS1BiosState g_bios{};
constexpr uint32_t MAX_BIOS_CALLS = 512;

bool runner_dispatch(PS1CpuState& cpu, PS1Memory& mem, uint32_t addr) {
    const uint32_t norm = 0x80000000u | (addr & 0x1FFFFFFFu);
    if (norm == 0x800000A0u || norm == 0x800000B0u || norm == 0x800000C0u) {
        ps1_handle_bios_call(g_bios, cpu, mem, norm);
        if (g_bios.calls_total >= MAX_BIOS_CALLS) {
            xsdk_log_write("[runner] limite de %u chamadas BIOS atingido (parada limpa)",
                           (unsigned)MAX_BIOS_CALLS);
            cpu.halted = true;
        }
        return true;
    }
    if (ps1_dispatch(cpu, mem, norm)) {
        return true;
    }
    xsdk_log_write("[runner] salto/chamada nao resolvida para 0x%08x (ra=0x%08x)",
                   (unsigned)norm, (unsigned)cpu.r[31]);
    return false;
}

// Mantem o titulo vivo sem display (Xenia): heartbeat no log a cada ~10 s.
void keep_alive_without_display() {
    for (uint32_t tick = 0;; ++tick) {
        INPUT_STATE input = { 0 };
        if (XamInputGetState(0, 0, &input) == ERROR_SUCCESS &&
            (input.gamepad.buttons & INPUT_GAMEPAD_BACK) &&
            (input.gamepad.buttons & INPUT_GAMEPAD_START)) {
            xsdk_log_write("recomp360: Back+Start, saindo");
            break;
        }
        xsdk_thread_sleep(16);
        if (tick % 625u == 0u) {
            xsdk_log_write("recomp360: vivo sem display, tick %u "
                           "(boot PS1 executado; GPU/CD do PS1 pendentes)",
                           (unsigned)tick);
        }
    }
}

// Tela de diagnostico viva: o titulo NAO retorna apos o boot (retornar faz o
// Xenia mostrar "Title terminated"). Mantem loop de frames ate Back+Start.
// Verde pulsante = boot executou; vermelho = erro ao carregar o EXE.
void show_result_screen(bool ok) {
    // Igual ao hello do xsdk: splash primeiro (segura o display), present assume.
    // No Xenia Canary splash/present falham (sem display controller, docs do
    // xsdk GETTING_STARTED secao 9; observado 0xc00000b5 em 29/12/2026).
    const NTSTATUS splash = xsdk_splash_show(500);
    xsdk_log_write("recomp360: xsdk_splash_show=0x%08x", (unsigned)splash);
    if (!NT_SUCCESS(xsdk_gpu_open())) {
        xsdk_log_write("recomp360: xsdk_gpu_open falhou; mantendo titulo vivo sem tela");
        keep_alive_without_display();
        return;
    }
    uint32_t width = 0, height = 0;
    const NTSTATUS present_status =
        xsdk_present_open(XSDK_DISPLAY_720P, 2, 1, &width, &height);
    if (!NT_SUCCESS(present_status)) {
        // No Xenia nao ha display controller e present_open falha sempre
        // (docs do xsdk): nao retornar, senao o titulo encerra na hora.
        xsdk_log_write("recomp360: xsdk_present_open falhou: 0x%08x (esperado no Xenia); "
                       "mantendo titulo vivo sem tela, Back+Start para sair",
                       (unsigned)present_status);
        xsdk_gpu_close();
        keep_alive_without_display();
        return;
    }
    xsdk_log_write("recomp360: display %ux%u; tela de diagnostico viva (Back+Start para sair)",
                   (unsigned)width, (unsigned)height);
    for (uint32_t frame = 0;; ++frame) {
        INPUT_STATE input = { 0 };
        if (XamInputGetState(0, 0, &input) == ERROR_SUCCESS &&
            (input.gamepad.buttons & INPUT_GAMEPAD_BACK) &&
            (input.gamepad.buttons & INPUT_GAMEPAD_START)) {
            xsdk_log_write("recomp360: Back+Start, saindo");
            break;
        }
        uint32_t address = 0;
        if (!NT_SUCCESS(xsdk_present_begin(&address, 5000))) {
            xsdk_log_write("recomp360: xsdk_present_begin falhou no frame %u", (unsigned)frame);
            break;
        }
        // Pulso lento p/ mostrar que esta vivo (nao e o grafico do jogo ainda).
        const uint32_t pulse = 0x40u + ((frame / 30u) % 2u) * 0x40u;
        const uint32_t argb = ok ? (0xFF000000u | (pulse << 8) | 0x20u)
                                 : (0xFF000000u | (pulse << 16) | 0x20u);
        xsdk_gpu_resolve(address, width, height, argb);
        xsdk_present_end();
        if (frame % 600u == 0u) {
            xsdk_log_write("recomp360: vivo, frame %u (boot PS1 ja executado; GPU/CD do PS1 pendentes)",
                           (unsigned)frame);
        }
    }
    xsdk_present_close();
    xsdk_gpu_close();
}

} // namespace

int main() {
    xsdk_log_set_dbgprint(true); // linhas tambem no log do Xenia
    xsdk_log_write("=== Recomp360 PS1 Xbox 360 Runner ===");
    xsdk_log_write("EXE embutido: %u bytes", (unsigned)PS1_EMBEDDED_EXE_SIZE);

    if (PS1_EMBEDDED_EXE_SIZE < PSX_HDR_SIZE ||
        std::memcmp(PS1_EMBEDDED_EXE, "PS-X EXE", 8) != 0) {
        xsdk_log_write("[erro] PS-X EXE embutido invalido");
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
        xsdk_log_write("[erro] payload excede 2 MB de RAM PS1");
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

    xsdk_log_write("Entry: 0x%08x Carga: 0x%08x SP: 0x%08x",
                   (unsigned)entry, (unsigned)(0x80000000u | (t_addr & 0x1FFFFFFFu)),
                   (unsigned)cpu.r[29]);
    xsdk_log_write("Executando codigo recompilado a partir de ps1_fn_%08x...", (unsigned)entry);

    ps1_dispatch_call(cpu, g_mem, entry);

    xsdk_log_write("=== Diagnostico de execucao (XEX) ===");
    xsdk_log_write("Chamadas BIOS observadas: %u (nao tratadas: %u)",
                   (unsigned)g_bios.calls_total, (unsigned)g_bios.calls_unhandled);
    xsdk_log_write("Halted: %s", cpu.halted ? "sim" : "nao");
    if (cpu.budget_exceeded) {
        xsdk_log_write("Orcamento de execucao excedido em pc=0x%08x "
                       "(provavel loop de polling de hardware nao emulado)",
                       (unsigned)cpu.pc);
    }
    if (cpu.unresolved_jump) {
        xsdk_log_write("Salto nao resolvido: 0x%08x", (unsigned)cpu.unresolved_jump);
    }
    if (cpu.unimplemented_pc) {
        xsdk_log_write("Instrucao nao impl.: 0x%08x em pc=0x%08x",
                       (unsigned)cpu.unimplemented_op, (unsigned)cpu.unimplemented_pc);
    }
    xsdk_log_write("Estado final: v0=0x%08x a0=0x%08x sp=0x%08x ra=0x%08x",
                   (unsigned)cpu.r[2], (unsigned)cpu.r[4],
                   (unsigned)cpu.r[29], (unsigned)cpu.r[31]);
    xsdk_log_write("recomp360: boot diagnostico concluido dentro do XEX");

    show_result_screen(true);
    xsdk_log_write("recomp360: fim");
    return 0;
}
