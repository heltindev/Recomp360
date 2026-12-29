#pragma once
// ps1_bios.h - Handlers HLE minimos da BIOS do PS1 (vetores A0h, B0h, C0h).
// Implementa servicos basicos de memoria/eventos/stdio e registra chamadas nao tratadas.

#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <string>

#ifdef __XSDK__
#include "xsdk/log.h"
#endif

// Log portavel: stdout no PC, xsdk_log_write no Xbox 360/Xenia.
inline void ps1_log(const char* fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
#ifdef __XSDK__
    xsdk_log_write("%s", buf);
#else
    std::printf("%s\n", buf);
#endif
}

#include "ps1_recomp_runtime.h"

struct PS1BiosState {
    uint32_t heap_base = 0;
    uint32_t heap_size = 0;
    uint32_t next_event = 0xF1000000u;
    uint32_t calls_total = 0;
    uint32_t calls_unhandled = 0;
};

inline std::string ps1_read_cstr(PS1Memory& mem, uint32_t addr, size_t max_len = 128) {
    std::string s;
    for (size_t i = 0; i < max_len; ++i) {
        const uint8_t ch = mem.read8(addr + static_cast<uint32_t>(i));
        if (ch == 0) break;
        s.push_back((ch >= 32 && ch < 127) ? static_cast<char>(ch) : '.');
    }
    return s;
}

inline bool ps1_handle_bios_call(PS1BiosState& bios, PS1CpuState& cpu, PS1Memory& mem, uint32_t vec_addr) {
    const uint32_t fn = cpu.r[9] & 0xFFu; // $t1
    const uint32_t a0 = cpu.r[4], a1 = cpu.r[5], a2 = cpu.r[6], a3 = cpu.r[7];
    ++bios.calls_total;

    if (vec_addr == 0x800000A0u) {
        switch (fn) {
            case 0x19: { // strcpy(dst, src)
                uint32_t i = 0;
                while (i < 4096) {
                    const uint8_t c = mem.read8(a1 + i);
                    mem.write8(a0 + i, c);
                    if (c == 0) break;
                    ++i;
                }
                cpu.r[2] = a0;
                return true;
            }
            case 0x1A: { // strlen(s)
                uint32_t i = 0;
                while (i < 65536 && mem.read8(a0 + i) != 0) ++i;
                cpu.r[2] = i;
                return true;
            }
            case 0x28: { // bzero(ptr, len)
                for (uint32_t i = 0; i < a1; ++i) mem.write8(a0 + i, 0);
                cpu.r[2] = a0;
                return true;
            }
            case 0x2A: { // memcpy(dst, src, len)
                for (uint32_t i = 0; i < a2; ++i) mem.write8(a0 + i, mem.read8(a1 + i));
                cpu.r[2] = a0;
                return true;
            }
            case 0x2B: { // memset(dst, val, len)
                const uint8_t v = static_cast<uint8_t>(a1 & 0xFFu);
                for (uint32_t i = 0; i < a2; ++i) mem.write8(a0 + i, v);
                cpu.r[2] = a0;
                return true;
            }
            case 0x39: { // InitHeap(addr, size)
                bios.heap_base = a0;
                bios.heap_size = a1;
                ps1_log("[BIOS A0h:39 InitHeap] base=0x%x size=0x%x", a0, a1);
                cpu.r[2] = 0;
                return true;
            }
            case 0x46: // GPU_dw
            case 0x48: // SendGPU
            case 0x49: // GPU_cw
            case 0x4A: // GPU_cwp
            case 0x4B: // send_gpu_linked_list
            case 0x4C: // gpu_abort_dma
            case 0x4E: // gpu_sync
                ps1_log("[BIOS A0h:%02x GPU] a0=0x%x a1=0x%x (sem GPU emulada ainda)", fn, a0, a1);
                cpu.r[2] = 0;
                return true;
            case 0x4D: // GetGPUStatus: bit28 = pronto p/ receber comando
                cpu.r[2] = 0x10000000u;
                return true;
            case 0x44: // FlushCache
                cpu.r[2] = 0;
                return true;
            case 0x72: // _96_remove (remove driver CD-ROM _96)
            case 0x70: // _bu_init
            case 0x96: // AddCDROMDevice
            case 0x9F: // SetMem
                ps1_log("[BIOS A0h:%02x] a0=0x%x a1=0x%x", fn, a0, a1);
                cpu.r[2] = 1;
                return true;
            default:
                break;
        }
    } else if (vec_addr == 0x800000B0u) {
        switch (fn) {
            case 0x07: // DeliverEvent
            case 0x0C: // EnableEvent
            case 0x0D: // DisableEvent
            case 0x18: // SetDefaultExitFromException
                cpu.r[2] = 1;
                return true;
            case 0x08: // OpenEvent(class, spec, mode, func)
                cpu.r[2] = bios.next_event++;
                ps1_log("[BIOS B0h:08 OpenEvent] class=0x%x spec=0x%x mode=0x%x cb=0x%x -> handle=0x%x", a0, a1, a2, a3, cpu.r[2]);
                return true;
            case 0x09: // CloseEvent
                cpu.r[2] = 1;
                return true;
            case 0x0A: // WaitEvent
            case 0x0B: // TestEvent
                cpu.r[2] = 1;
                return true;
            case 0x12: // InitPad
            case 0x13: // StartPad
            case 0x14: // StopPad
                cpu.r[2] = 1;
                return true;
            case 0x19: // HookEntryInt(addr, size): registra handler de interrupcao
                ps1_log("[BIOS B0h:19 HookEntryInt] a0=0x%x a1=0x%x", a0, a1);
                cpu.r[2] = 1;
                return true;
            case 0x35: // write(fd, buf, len): stdout/stderr do jogo
                ps1_log("[PS1 write fd=%u] %s", a0, ps1_read_cstr(mem, a1, a2 < 256 ? a2 : 256).c_str());
                cpu.r[2] = a2;
                return true;
            case 0x4A: // _card_info: sem memory card
                cpu.r[2] = 0;
                return true;
            case 0x56: // GetC0Table
                cpu.r[2] = 0x800000C0u;
                return true;
            case 0x57: // GetB0Table
                cpu.r[2] = 0x800000B0u;
                return true;
            case 0x5B: // ChangeClearPad(clear): limpa/nao limpa buffer do pad no vblank
                cpu.r[2] = 0;
                return true;
            case 0x3D: // puts
            case 0x3F: // printf (mensagem base sem formatacao completa)
                ps1_log("[PS1 stdout] %s", ps1_read_cstr(mem, a0).c_str());
                cpu.r[2] = 0;
                return true;
            default:
                break;
        }
    } else if (vec_addr == 0x800000C0u) {
        switch (fn) {
            case 0x08: // SysInitMemory
            case 0x0A: // ChangeClearRCnt
                ps1_log("[BIOS C0h:%02x] a0=0x%x a1=0x%x", fn, a0, a1);
                cpu.r[2] = 1;
                return true;
            default:
                break;
        }
    }

    ++bios.calls_unhandled;
    ps1_log("[BIOS 0x%xh] fn=0x%02x (nao tratada) a0=0x%x a1=0x%x ra=0x%x", vec_addr & 0xFFu, fn, a0, a1, cpu.r[31]);
    cpu.r[2] = 0;
    return true;
}
