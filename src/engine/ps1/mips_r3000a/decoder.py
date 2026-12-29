#!/usr/bin/env python3
"""
decoder.py - decodificador MIPS R3000A (MIPS I little-endian + COP0 + COP2/GTE).

Decodifica instrucoes de 32 bits sem depender exclusivamente do Capstone,
preservando metadados essenciais para recompilacao estatica:
  - delayed branches / jumps (has_delay_slot)
  - delayed loads (is_load_delay)
  - alvos estaticos de branch/jump (branch_target)
  - fim de bloco incondicional (is_unconditional_end)
  - instrucoes GTE (COP2 / LWC2 / SWC2) e COP0
"""
from __future__ import annotations

from dataclasses import dataclass

GPR_NAMES = (
    "$zero", "$at", "$v0", "$v1", "$a0", "$a1", "$a2", "$a3",
    "$t0", "$t1", "$t2", "$t3", "$t4", "$t5", "$t6", "$t7",
    "$s0", "$s1", "$s2", "$s3", "$s4", "$s5", "$s6", "$s7",
    "$t8", "$t9", "$k0", "$k1", "$gp", "$sp", "$fp", "$ra",
)

_SPECIAL_R = {
    0x00: "sll", 0x02: "srl", 0x03: "sra",
    0x04: "sllv", 0x06: "srlv", 0x07: "srav",
    0x08: "jr", 0x09: "jalr",
    0x0C: "syscall", 0x0D: "break",
    0x10: "mfhi", 0x11: "mthi", 0x12: "mflo", 0x13: "mtlo",
    0x18: "mult", 0x19: "multu", 0x1A: "div", 0x1B: "divu",
    0x20: "add", 0x21: "addu", 0x22: "sub", 0x23: "subu",
    0x24: "and", 0x25: "or", 0x26: "xor", 0x27: "nor",
    0x2A: "slt", 0x2B: "sltu",
}

_REGIMM_BRANCHES = {
    0x00: "bltz", 0x01: "bgez",
    0x10: "bltzal", 0x11: "bgezal",
}

_I_BRANCHES = {
    0x04: "beq", 0x05: "bne", 0x06: "blez", 0x07: "bgtz",
}

_I_ALU = {
    0x08: "addi", 0x09: "addiu", 0x0A: "slti", 0x0B: "sltiu",
    0x0C: "andi", 0x0D: "ori", 0x0E: "xori", 0x0F: "lui",
}

_LOADS = {
    0x20: "lb", 0x21: "lh", 0x22: "lwl", 0x23: "lw",
    0x24: "lbu", 0x25: "lhu", 0x26: "lwr",
}

_STORES = {
    0x28: "sb", 0x29: "sh", 0x2A: "swl", 0x2B: "sw", 0x2E: "swr",
}

_GTE_CMDS = {
    0x01: "rtps", 0x06: "nclip", 0x0C: "op", 0x10: "dpcs",
    0x11: "intpl", 0x12: "mvmva", 0x13: "ncds", 0x14: "cdp",
    0x16: "ncdt", 0x1B: "nccs", 0x1C: "cc", 0x1E: "ncs",
    0x20: "nct", 0x28: "sqr", 0x29: "dcpl", 0x2A: "dpct",
    0x2D: "avsz3", 0x2E: "avsz4", 0x30: "rtpt", 0x3D: "gpf",
    0x3E: "gpl", 0x3F: "ncct",
}


def _sext16(val: int) -> int:
    return val - 0x10000 if (val & 0x8000) else val


@dataclass(frozen=True, slots=True)
class R3000AInsn:
    addr: int
    raw: int
    mnemonic: str
    op_str: str
    category: str
    rs: int = 0
    rt: int = 0
    rd: int = 0
    shamt: int = 0
    imm: int = 0
    has_delay_slot: bool = False
    is_load_delay: bool = False
    branch_target: int | None = None
    is_call: bool = False
    is_unconditional_end: bool = False
    supported: bool = True


def decode_word(word: int, addr: int) -> R3000AInsn:
    """Decodifica uma palavra de 32 bits R3000A no endereco `addr`."""
    op = (word >> 26) & 0x3F
    rs = (word >> 21) & 0x1F
    rt = (word >> 16) & 0x1F
    rd = (word >> 11) & 0x1F
    shamt = (word >> 6) & 0x1F
    funct = word & 0x3F
    imm_u = word & 0xFFFF
    imm_s = _sext16(imm_u)

    if word == 0:
        return R3000AInsn(addr, word, "nop", "", "nop")

    # SPECIAL (opcode 0x00)
    if op == 0x00:
        mnem = _SPECIAL_R.get(funct)
        if mnem is None:
            return R3000AInsn(addr, word, "unknown", f"0x{word:08x}", "unknown", supported=False)
        if funct in (0x00, 0x02, 0x03):  # sll, srl, sra
            return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rd]}, {GPR_NAMES[rt]}, {shamt}",
                              "alu", rs=rs, rt=rt, rd=rd, shamt=shamt)
        if funct in (0x04, 0x06, 0x07):  # sllv, srlv, srav
            return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rd]}, {GPR_NAMES[rt]}, {GPR_NAMES[rs]}",
                              "alu", rs=rs, rt=rt, rd=rd)
        if funct == 0x08:  # jr
            return R3000AInsn(addr, word, "jr", GPR_NAMES[rs], "jump", rs=rs,
                              has_delay_slot=True, is_unconditional_end=True)
        if funct == 0x09:  # jalr
            op_s = GPR_NAMES[rs] if rd == 31 else f"{GPR_NAMES[rd]}, {GPR_NAMES[rs]}"
            return R3000AInsn(addr, word, "jalr", op_s, "jump", rs=rs, rd=rd,
                              has_delay_slot=True, is_call=True)
        if funct in (0x0C, 0x0D):  # syscall, break
            code = (word >> 6) & 0xFFFFF
            return R3000AInsn(addr, word, mnem, f"0x{code:x}", "syscall", imm=code)
        if funct in (0x10, 0x12):  # mfhi, mflo
            return R3000AInsn(addr, word, mnem, GPR_NAMES[rd], "alu", rd=rd)
        if funct in (0x11, 0x13):  # mthi, mtlo
            return R3000AInsn(addr, word, mnem, GPR_NAMES[rs], "alu", rs=rs)
        if funct in (0x18, 0x19, 0x1A, 0x1B):  # mult/div
            return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rs]}, {GPR_NAMES[rt]}",
                              "alu", rs=rs, rt=rt)
        return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rd]}, {GPR_NAMES[rs]}, {GPR_NAMES[rt]}",
                          "alu", rs=rs, rt=rt, rd=rd)

    # REGIMM (opcode 0x01)
    if op == 0x01:
        mnem = _REGIMM_BRANCHES.get(rt)
        if mnem is None:
            return R3000AInsn(addr, word, "unknown", f"0x{word:08x}", "unknown", supported=False)
        target = (addr + 4 + (imm_s << 2)) & 0xFFFFFFFF
        return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rs]}, 0x{target:08x}", "branch",
                          rs=rs, rt=rt, imm=imm_s, has_delay_slot=True,
                          branch_target=target, is_call=(rt in (0x10, 0x11)))

    # J / JAL (opcodes 0x02, 0x03)
    if op in (0x02, 0x03):
        mnem = "j" if op == 0x02 else "jal"
        target = ((addr + 4) & 0xF0000000) | ((word & 0x03FFFFFF) << 2)
        return R3000AInsn(addr, word, mnem, f"0x{target:08x}", "jump",
                          has_delay_slot=True, branch_target=target,
                          is_call=(op == 0x03), is_unconditional_end=(op == 0x02))

    # I-type branches
    if op in _I_BRANCHES:
        mnem = _I_BRANCHES[op]
        target = (addr + 4 + (imm_s << 2)) & 0xFFFFFFFF
        ops = (f"{GPR_NAMES[rs]}, {GPR_NAMES[rt]}, 0x{target:08x}" if op in (0x04, 0x05)
               else f"{GPR_NAMES[rs]}, 0x{target:08x}")
        return R3000AInsn(addr, word, mnem, ops, "branch", rs=rs, rt=rt, imm=imm_s,
                          has_delay_slot=True, branch_target=target)

    # I-type ALU
    if op in _I_ALU:
        mnem = _I_ALU[op]
        if op == 0x0F:  # lui
            return R3000AInsn(addr, word, "lui", f"{GPR_NAMES[rt]}, 0x{imm_u:x}",
                              "alu", rt=rt, imm=imm_u)
        imm_val = imm_u if op in (0x0C, 0x0D, 0x0E) else imm_s
        imm_fmt = f"0x{imm_u:x}" if op in (0x0C, 0x0D, 0x0E) else str(imm_s)
        return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rt]}, {GPR_NAMES[rs]}, {imm_fmt}",
                          "alu", rs=rs, rt=rt, imm=imm_val)

    # Loads (todos tem 1 ciclo de load delay no R3000A)
    if op in _LOADS:
        mnem = _LOADS[op]
        return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rt]}, {imm_s}({GPR_NAMES[rs]})",
                          "load", rs=rs, rt=rt, imm=imm_s, is_load_delay=True)

    # Stores
    if op in _STORES:
        mnem = _STORES[op]
        return R3000AInsn(addr, word, mnem, f"{GPR_NAMES[rt]}, {imm_s}({GPR_NAMES[rs]})",
                          "store", rs=rs, rt=rt, imm=imm_s)

    # COP0 (opcode 0x10)
    if op == 0x10:
        if rs == 0x00:
            return R3000AInsn(addr, word, "mfc0", f"{GPR_NAMES[rt]}, $cop0_{rd}",
                              "cop0", rs=rs, rt=rt, rd=rd, is_load_delay=True)
        if rs == 0x04:
            return R3000AInsn(addr, word, "mtc0", f"{GPR_NAMES[rt]}, $cop0_{rd}",
                              "cop0", rs=rs, rt=rt, rd=rd)
        if rs >= 0x10 and funct == 0x10:
            return R3000AInsn(addr, word, "rfe", "", "cop0", is_unconditional_end=True)
        return R3000AInsn(addr, word, "cop0", f"0x{word:08x}", "cop0", supported=False)

    # COP2 / GTE (opcode 0x12) + LWC2 (0x32) + SWC2 (0x3A)
    if op == 0x12:
        if rs == 0x00:
            return R3000AInsn(addr, word, "mfc2", f"{GPR_NAMES[rt]}, $gte_d{rd}",
                              "gte", rs=rs, rt=rt, rd=rd, is_load_delay=True)
        if rs == 0x02:
            return R3000AInsn(addr, word, "cfc2", f"{GPR_NAMES[rt]}, $gte_c{rd}",
                              "gte", rs=rs, rt=rt, rd=rd, is_load_delay=True)
        if rs == 0x04:
            return R3000AInsn(addr, word, "mtc2", f"{GPR_NAMES[rt]}, $gte_d{rd}",
                              "gte", rs=rs, rt=rt, rd=rd)
        if rs == 0x06:
            return R3000AInsn(addr, word, "ctc2", f"{GPR_NAMES[rt]}, $gte_c{rd}",
                              "gte", rs=rs, rt=rt, rd=rd)
        if word & 0x02000000:
            cmd = word & 0x3F
            mnem = _GTE_CMDS.get(cmd, f"gte_0x{cmd:02x}")
            return R3000AInsn(addr, word, mnem, f"0x{word & 0x01FFFFFF:x}",
                              "gte", imm=word & 0x01FFFFFF, supported=(cmd in _GTE_CMDS))
        return R3000AInsn(addr, word, "cop2", f"0x{word:08x}", "gte", supported=False)

    if op == 0x32:
        return R3000AInsn(addr, word, "lwc2", f"$gte_d{rt}, {imm_s}({GPR_NAMES[rs]})",
                          "gte", rs=rs, rt=rt, imm=imm_s, is_load_delay=True)
    if op == 0x3A:
        return R3000AInsn(addr, word, "swc2", f"$gte_d{rt}, {imm_s}({GPR_NAMES[rs]})",
                          "gte", rs=rs, rt=rt, imm=imm_s)

    return R3000AInsn(addr, word, "unknown", f"0x{word:08x}", "unknown", supported=False)
