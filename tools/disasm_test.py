#!/usr/bin/env python3
"""Parte 2 (inicio): desmonta o entry point do ELF com capstone."""
import sys
from capstone import Cs, CS_ARCH_MIPS, CS_MODE_MIPS32, CS_MODE_LITTLE_ENDIAN

ELF = r"C:\Users\hhhel.DESKTOP-3QIFGGI\Documents\Downhill Domination\Downhill Domination (USA)\Downhill Domination (USA)\SCUS_971.77"
# .text: addr 0x10a000, file off 0x1000, size 0x159bc0 ; entry 0x10a008
TEXT_VA, TEXT_OFF, TEXT_SIZE = 0x10a000, 0x1000, 0x159bc0
ENTRY = 0x10a008

def main(n=90):
    data = open(ELF, "rb").read()
    md = Cs(CS_ARCH_MIPS, CS_MODE_MIPS32 | CS_MODE_LITTLE_ENDIAN)
    md.detail = False
    off = TEXT_OFF + (ENTRY - TEXT_VA)
    for i, insn in enumerate(md.disasm(data[off:off + n * 4], ENTRY)):
        print(f"0x{insn.address:08x}:  {insn.mnemonic:<8} {insn.op_str}")
        if i >= n - 1:
            break

if __name__ == "__main__":
    main(int(sys.argv[1]) if len(sys.argv) > 1 else 90)
