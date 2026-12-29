#pragma once
// ps1_bios.h - Handlers HLE minimos da BIOS do PS1 (vetores A0h, B0h, C0h).
// Implementa servicos basicos de memoria/eventos/stdio e registra chamadas nao tratadas.

#include <cstdint>
#include <iomanip>
#include <iostream>
#include <string>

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
                std::cout << "[BIOS A0h:39 InitHeap] base=0x" << std::hex << a0
                          << " size=0x" << a1 << std::dec << "\n";
                cpu.r[2] = 0;
                return true;
            }
            case 0x44: // FlushCache
                cpu.r[2] = 0;
                return true;
            case 0x70: // _bu_init
            case 0x96: // AddCDROMDevice
            case 0x9F: // SetMem
                std::cout << "[BIOS A0h:" << std::hex << std::setw(2) << std::setfill('0') << fn
                          << "] a0=0x" << a0 << " a1=0x" << a1 << std::dec << "\n";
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
                std::cout << "[BIOS B0h:08 OpenEvent] class=0x" << std::hex << a0
                          << " spec=0x" << a1 << " mode=0x" << a2
                          << " cb=0x" << a3 << " -> handle=0x" << cpu.r[2] << std::dec << "\n";
                return true;
            case 0x09: // CloseEvent
                cpu.r[2] = 1;
                return true;
            case 0x3D: // puts
            case 0x3F: // printf (mensagem base sem formatacao completa)
                std::cout << "[PS1 stdout] " << ps1_read_cstr(mem, a0) << "\n";
                cpu.r[2] = 0;
                return true;
            default:
                break;
        }
    } else if (vec_addr == 0x800000C0u) {
        switch (fn) {
            case 0x08: // SysInitMemory
            case 0x0A: // ChangeClearRCnt
                std::cout << "[BIOS C0h:" << std::hex << std::setw(2) << std::setfill('0') << fn
                          << "] a0=0x" << a0 << " a1=0x" << a1 << std::dec << "\n";
                cpu.r[2] = 1;
                return true;
            default:
                break;
        }
    }

    ++bios.calls_unhandled;
    std::cout << "[BIOS 0x" << std::hex << (vec_addr & 0xFFu) << "h] fn=0x"
              << std::setw(2) << std::setfill('0') << fn
              << " (nao tratada) a0=0x" << a0 << " a1=0x" << a1
              << " ra=0x" << cpu.r[31] << std::dec << "\n";
    cpu.r[2] = 0;
    return true;
}
