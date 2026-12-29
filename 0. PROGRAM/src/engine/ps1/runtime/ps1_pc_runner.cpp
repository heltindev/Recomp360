// ps1_pc_runner.cpp - PC diagnostic runner for recompiled PS1 executables.
// Loads the PS-X EXE into PS1 RAM, initializes the R3000A and runs from pc0,
// logging BIOS calls (A0h/B0h/C0h), syscalls and unresolved jumps.

#include <cstdint>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <string>
#include <vector>

#include "ps1_bios.h"
#include "ps1_recompiled.h"

namespace {

constexpr uint32_t PSX_HDR_SIZE = 0x800u;

struct PsxExeHeader {
    uint32_t pc0 = 0;
    uint32_t gp0 = 0;
    uint32_t t_addr = 0;
    uint32_t t_size = 0;
    uint32_t s_addr = 0;
    std::string marker;
};

uint32_t read_le32(const uint8_t* p) {
    return static_cast<uint32_t>(p[0])
         | (static_cast<uint32_t>(p[1]) << 8)
         | (static_cast<uint32_t>(p[2]) << 16)
         | (static_cast<uint32_t>(p[3]) << 24);
}

bool load_psx_exe(const std::string& path, PS1Memory& mem, PsxExeHeader& hdr) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) {
        std::cerr << "[error] could not open: " << path << "\n";
        return false;
    }
    const auto sz = static_cast<size_t>(f.tellg());
    if (sz < PSX_HDR_SIZE) {
        std::cerr << "[error] file smaller than the PS-X EXE header (" << sz << " bytes)\n";
        return false;
    }
    f.seekg(0);
    std::vector<uint8_t> buf(sz);
    f.read(reinterpret_cast<char*>(buf.data()), static_cast<std::streamsize>(sz));

    if (std::memcmp(buf.data(), "PS-X EXE", 8) != 0) {
        std::cerr << "[error] PS-X EXE magic missing\n";
        return false;
    }

    hdr.pc0 = read_le32(&buf[0x10]);
    hdr.gp0 = read_le32(&buf[0x14]);
    hdr.t_addr = read_le32(&buf[0x18]);
    hdr.t_size = read_le32(&buf[0x1C]);
    hdr.s_addr = read_le32(&buf[0x30]);

    const char* m = reinterpret_cast<const char*>(&buf[0x4C]);
    hdr.marker = std::string(m, strnlen(m, 128));

    const uint32_t phys = PS1Memory::to_phys(hdr.t_addr);
    const size_t avail = sz - PSX_HDR_SIZE;
    const size_t copy_len = std::min<size_t>(hdr.t_size, avail);
    if (phys + copy_len > PS1Memory::RAM_SIZE) {
        std::cerr << "[error] payload exceeds 2 MB of PS1 RAM\n";
        return false;
    }
    std::memcpy(&mem.ram[phys], &buf[PSX_HDR_SIZE], copy_len);
    return true;
}

PS1BiosState g_bios{};
constexpr uint32_t MAX_BIOS_CALLS = 128;

const char* bios_vec_name(uint32_t norm_addr) {
    if (norm_addr == 0x800000A0u) return "A0h";
    if (norm_addr == 0x800000B0u) return "B0h";
    if (norm_addr == 0x800000C0u) return "C0h";
    return nullptr;
}

bool runner_dispatch(PS1CpuState& cpu, PS1Memory& mem, uint32_t addr) {
    const uint32_t norm = 0x80000000u | (addr & 0x1FFFFFFFu);
    if (bios_vec_name(norm) != nullptr) {
        ps1_handle_bios_call(g_bios, cpu, mem, norm);
        if (g_bios.calls_total >= MAX_BIOS_CALLS) {
            std::cout << "[runner] limit of " << MAX_BIOS_CALLS << " BIOS calls reached (clean stop)\n";
            cpu.halted = true;
        }
        return true;
    }
    if (ps1_dispatch(cpu, mem, norm)) {
        return true;
    }
    std::cout << "[runner] unresolved jump/call to 0x"
              << std::hex << std::setw(8) << std::setfill('0') << norm
              << " (ra=0x" << cpu.r[31] << ")" << std::dec << "\n";
    return false;
}

} // namespace

int main(int argc, char* argv[]) {
    if (argc < 2) {
        std::cerr << "usage: ps1_pc_runner <path_to_PSX_EXE>\n";
        return 2;
    }

    PS1Memory mem{};
    PsxExeHeader hdr{};
    if (!load_psx_exe(argv[1], mem, hdr)) {
        return 1;
    }

    const uint32_t entry_kseg0 = 0x80000000u | (hdr.pc0 & 0x1FFFFFFFu);
    PS1CpuState cpu{};
    cpu.pc = entry_kseg0;
    cpu.r[28] = hdr.gp0;
    cpu.r[29] = hdr.s_addr ? hdr.s_addr : 0x801FFFF0u;
    cpu.r[30] = cpu.r[29];
    cpu.dispatch = runner_dispatch;
    cpu.budget_limit = 20000000ull; // clean stop in a polling loop (e.g. waiting for VBlank/GPU)

    std::cout << "=== Recomp360 PS1 PC Diagnostic Runner ===\n";
    std::cout << "EXE      : " << argv[1] << "\n";
    std::cout << "Marker   : " << hdr.marker << "\n";
    std::cout << std::hex << std::setfill('0');
    std::cout << "Entry    : 0x" << std::setw(8) << entry_kseg0
              << "  Load: 0x" << std::setw(8) << (0x80000000u | (hdr.t_addr & 0x1FFFFFFFu))
              << "  SP: 0x" << std::setw(8) << cpu.r[29] << std::dec << "\n";
    std::cout << "Running recompiled code from ps1_fn_"
              << std::hex << std::setw(8) << entry_kseg0 << std::dec << "...\n";

    ps1_dispatch_call(cpu, mem, entry_kseg0);

    std::cout << "\n=== Execution diagnostics ===\n";
    std::cout << "BIOS calls observed      : " << g_bios.calls_total
              << " (unhandled: " << g_bios.calls_unhandled << ")\n";
    std::cout << "Halted                   : " << (cpu.halted ? "yes" : "no") << "\n";
    if (cpu.budget_exceeded) {
        std::cout << "Execution budget         : exceeded at pc=0x" << std::hex << cpu.pc << std::dec
                  << " (likely polling loop on unemulated hardware)\n";
    }
    if (cpu.last_syscall) {
        std::cout << "Last syscall             : 0x" << std::hex << cpu.last_syscall
                  << " at pc=0x" << cpu.pc << std::dec << "\n";
    }
    if (cpu.last_break) {
        std::cout << "Last break               : 0x" << std::hex << cpu.last_break
                  << " at pc=0x" << cpu.pc << std::dec << "\n";
    }
    if (cpu.unimplemented_pc) {
        std::cout << "Unimpl. instruction      : 0x" << std::hex << cpu.unimplemented_op
                  << " at pc=0x" << cpu.unimplemented_pc << std::dec << "\n";
    }
    if (cpu.unresolved_jump) {
        std::cout << "Unresolved jump          : 0x" << std::hex << cpu.unresolved_jump << std::dec << "\n";
    }
    std::cout << "MMIO accesses (outside RAM/scratchpad):\n";
    for (const auto& e : mem.mmio_log) {
        if (!e.used) continue;
        std::cout << "  " << (e.write ? "W" : "R") << (int)e.size
                  << " 0x" << std::hex << std::setw(8) << e.addr
                  << " x" << std::dec << e.count
                  << " last=0x" << std::hex << e.last_value << std::dec << "\n";
    }
    if (mem.mmio_log_dropped) {
        std::cout << "  (+" << mem.mmio_log_dropped << " accesses with no room in the log)\n";
    }
    std::cout << "Final state: v0=0x" << std::hex << cpu.r[2]
              << " a0=0x" << cpu.r[4] << " sp=0x" << cpu.r[29]
              << " ra=0x" << cpu.r[31] << std::dec << "\n";
    return 0;
}
