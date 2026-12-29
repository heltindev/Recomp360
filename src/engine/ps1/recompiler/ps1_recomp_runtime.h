#pragma once
// ps1_recomp_runtime.h - Estado minimo de CPU R3000A e memoria PS1 para recompilacao estatica.
// Portavel (C++20, sem dependencias de SO/x86).

#include <array>
#include <cstdint>
#include <cstring>

#include "ps1_gte.h"

struct PS1CpuState;
struct PS1Memory;
using PS1Func = void (*)(PS1CpuState&, PS1Memory&);
using PS1DispatchFn = bool (*)(PS1CpuState&, PS1Memory&, uint32_t);

struct PS1CpuState {
    uint32_t r[32]{};
    uint32_t hi = 0;
    uint32_t lo = 0;
    uint32_t pc = 0;
    uint32_t cop0[32]{0,0,0,0, 0,0,0,0, 0,0,0,0, 0,0,0,0x00000002u};
    PS1GteState gte{};

    // Delayed load (1 ciclo no R3000A)
    uint32_t delay_reg = 0;
    uint32_t delay_val = 0;

    bool halted = false;
    uint64_t budget = 0;        // blocos executados (labels visitados)
    uint64_t budget_limit = 0;  // 0 = sem limite; runner define p/ nao travar em polling
    bool budget_exceeded = false;
    uint32_t last_syscall = 0;
    uint32_t last_break = 0;
    uint32_t unimplemented_pc = 0;
    uint32_t unimplemented_op = 0;
    uint32_t unresolved_jump = 0;
    PS1DispatchFn dispatch = nullptr;
};

struct PS1Memory {
    static constexpr uint32_t RAM_SIZE = 2u * 1024u * 1024u;
    static constexpr uint32_t SCRATCH_SIZE = 1024u;

    std::array<uint8_t, RAM_SIZE> ram{};
    std::array<uint8_t, SCRATCH_SIZE> scratchpad{};

    static inline uint32_t to_phys(uint32_t addr) {
        return addr & 0x1FFFFFFFu;
    }

    inline uint8_t* ptr_for(uint32_t addr) {
        const uint32_t p = to_phys(addr);
        if (p < RAM_SIZE) {
            return &ram[p];
        }
        if (p >= 0x1F800000u && p < 0x1F800000u + SCRATCH_SIZE) {
            return &scratchpad[p - 0x1F800000u];
        }
        return nullptr;
    }

    inline uint8_t read8(uint32_t addr) {
        const uint8_t* p = ptr_for(addr);
        return p ? *p : 0;
    }

    inline uint16_t read16(uint32_t addr) {
        const uint8_t* p = ptr_for(addr);
        if (!p) return 0;
        return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
    }

    inline uint32_t read32(uint32_t addr) {
        const uint8_t* p = ptr_for(addr);
        if (!p) return 0;
        return static_cast<uint32_t>(p[0])
             | (static_cast<uint32_t>(p[1]) << 8)
             | (static_cast<uint32_t>(p[2]) << 16)
             | (static_cast<uint32_t>(p[3]) << 24);
    }

    inline void write8(uint32_t addr, uint8_t v) {
        uint8_t* p = ptr_for(addr);
        if (p) *p = v;
    }

    inline void write16(uint32_t addr, uint16_t v) {
        uint8_t* p = ptr_for(addr);
        if (!p) return;
        p[0] = static_cast<uint8_t>(v & 0xFFu);
        p[1] = static_cast<uint8_t>((v >> 8) & 0xFFu);
    }

    inline void write32(uint32_t addr, uint32_t v) {
        uint8_t* p = ptr_for(addr);
        if (!p) return;
        p[0] = static_cast<uint8_t>(v & 0xFFu);
        p[1] = static_cast<uint8_t>((v >> 8) & 0xFFu);
        p[2] = static_cast<uint8_t>((v >> 16) & 0xFFu);
        p[3] = static_cast<uint8_t>((v >> 24) & 0xFFu);
    }
};

inline void ps1_commit_load_delay(PS1CpuState& cpu) {
    if (cpu.delay_reg != 0) {
        cpu.r[cpu.delay_reg] = cpu.delay_val;
        cpu.delay_reg = 0;
        cpu.delay_val = 0;
    }
    cpu.r[0] = 0;
}

inline void ps1_schedule_load_delay(PS1CpuState& cpu, uint32_t reg, uint32_t val) {
    if (reg != 0) {
        cpu.delay_reg = reg;
        cpu.delay_val = val;
    }
}

inline void ps1_unimplemented(PS1CpuState& cpu, uint32_t pc, uint32_t raw) {
    cpu.halted = true;
    cpu.unimplemented_pc = pc;
    cpu.unimplemented_op = raw;
}

inline void ps1_dispatch_call(PS1CpuState& cpu, PS1Memory& mem, uint32_t target) {
    const uint32_t norm = 0x80000000u | (target & 0x1FFFFFFFu);
    if (cpu.dispatch && cpu.dispatch(cpu, mem, norm)) {
        return;
    }
    cpu.halted = true;
    cpu.unresolved_jump = target;
}

// SYS functions (instrucao syscall, numero em $a0): psx-spx Kernel/BIOS.
// 1=EnterCriticalSection, 2=ExitCriticalSection, 3=ChangeThreadSubFunction.
inline void ps1_syscall(PS1CpuState& cpu, PS1Memory& /*mem*/, uint32_t pc) {
    cpu.last_syscall = cpu.r[4];
    cpu.pc = pc;
    switch (cpu.r[4]) {
        case 1: { // EnterCriticalSection: desliga IRQ (SR.IEc), retorna estado anterior
            const uint32_t sr = cpu.cop0[12];
            cpu.r[2] = (sr & 1u) ? 1u : 0u;
            cpu.cop0[12] = sr & ~1u;
            break;
        }
        case 2: // ExitCriticalSection: religa IRQ
            cpu.cop0[12] |= 1u;
            cpu.r[2] = 1;
            break;
        case 3: // ChangeThreadSubFunction(addr em $a1): apenas registra
            cpu.r[2] = 1;
            break;
        default:
            cpu.halted = true;
            break;
    }
}

inline void ps1_rfe(PS1CpuState& cpu) {
    const uint32_t sr = cpu.cop0[12];
    cpu.cop0[12] = (sr & ~0xFu) | ((sr >> 2) & 0xFu);
}

inline uint32_t ps1_lwl(PS1Memory& mem, uint32_t addr, uint32_t cur) {
    const uint32_t aligned = mem.read32(addr & ~3u);
    const uint32_t shift = (addr & 3u) * 8u;
    const uint32_t mask = 0x00FFFFFFu >> shift;
    return (cur & mask) | (aligned << (24u - shift));
}

inline uint32_t ps1_lwr(PS1Memory& mem, uint32_t addr, uint32_t cur) {
    const uint32_t aligned = mem.read32(addr & ~3u);
    const uint32_t shift = (addr & 3u) * 8u;
    const uint32_t mask = 0xFFFFFF00u << (24u - shift);
    return (cur & mask) | (aligned >> shift);
}

inline void ps1_swl(PS1Memory& mem, uint32_t addr, uint32_t val) {
    const uint32_t a = addr & ~3u;
    const uint32_t shift = (addr & 3u) * 8u;
    const uint32_t cur = mem.read32(a);
    const uint32_t mask = 0xFFFFFF00u << shift;
    mem.write32(a, (cur & mask) | (val >> (24u - shift)));
}

inline void ps1_swr(PS1Memory& mem, uint32_t addr, uint32_t val) {
    const uint32_t a = addr & ~3u;
    const uint32_t shift = (addr & 3u) * 8u;
    const uint32_t cur = mem.read32(a);
    const uint32_t mask = 0x00FFFFFFu >> (24u - shift);
    mem.write32(a, (cur & mask) | (val << shift));
}
