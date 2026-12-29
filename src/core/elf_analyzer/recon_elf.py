#!/usr/bin/env python3
"""Parte 1: reconhecimento do ELF principal de PS2 (SCUS_971.77).
Uso: python recon_elf.py <caminho do ELF>
"""
import struct
import sys
import re
from collections import Counter

def main(path):
    data = open(path, "rb").read()
    print(f"arquivo: {path}  ({len(data):,} bytes)")
    assert data[:4] == b"\x7fELF", "nao e ELF"
    ei_class, ei_data, ei_version = data[4], data[5], data[6]
    print(f"ELF class={ei_class} (1=32bit) data={ei_data} (1=LE) version={ei_version}")
    e_type, e_machine, e_version, e_entry, e_phoff, e_shoff, e_flags, e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHIIIIIHHHHHH", data, 16)
    print(f"type={e_type} machine=0x{e_machine:04x} entry=0x{e_entry:08x} flags=0x{e_flags:08x}")
    print(f"phoff=0x{e_phoff:x} phnum={e_phnum} shoff=0x{e_shoff:x} shnum={e_shnum} shstrndx={e_shstrndx}")

    # section headers
    sections = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        if off + e_shentsize > len(data):
            break
        name, stype, flags, addr, offset, size, link, info, align, entsize = struct.unpack_from("<IIIIIIIIII", data, off)
        sections.append(dict(name_off=name, type=stype, flags=flags, addr=addr, offset=offset, size=size, link=link, info=info, align=align, entsize=entsize))
    shstr = sections[e_shstrndx] if e_shstrndx < len(sections) else None
    def get_cstr(blob, off):
        end = blob.find(b"\0", off)
        return blob[off:end].decode("latin-1", "replace")
    for s in sections:
        if shstr:
            s["name"] = get_cstr(data[shstr["offset"]:shstr["offset"] + shstr["size"]], s["name_off"])
        else:
            s["name"] = f"sec{s['name_off']}"
    print("\n== sections ==")
    for s in sections:
        print(f"  {s['name']:<18} type={s['type']:<3} addr=0x{s['addr']:08x} off=0x{s['offset']:08x} size=0x{s['size']:x} ({s['size']})")

    # program headers
    print("\n== program headers ==")
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        p_type, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_flags, p_align = struct.unpack_from("<IIIIIIII", data, off)
        print(f"  type=0x{p_type:x} off=0x{p_offset:08x} vaddr=0x{p_vaddr:08x} filesz=0x{p_filesz:x} memsz=0x{p_memsz:x} flags=0x{p_flags:x}")

    # symbol tables
    print("\n== symbols ==")
    funcs = []
    for s in sections:
        if s["type"] in (2, 11):  # SYMTAB / DYNSYM
            strs = sections[s["link"]]
            strtab = data[strs["offset"]:strs["offset"] + strs["size"]]
            n = s["size"] // 16 if s["entsize"] == 0 else s["size"] // s["entsize"]
            for j in range(n):
                o = s["offset"] + j * 16
                st_name, st_value, st_size, st_info, st_other, st_shndx = struct.unpack_from("<IIIBBH", data, o)
                nm = get_cstr(strtab, st_name) if st_name else ""
                typ = st_info & 0xf
                if typ == 2 and nm:  # STT_FUNC
                    funcs.append((st_value, st_size, nm))
    funcs.sort()
    print(f"funcoes com simbolo: {len(funcs)}")
    for v, sz, nm in funcs[:40]:
        print(f"  0x{v:08x} size={sz:<6} {nm}")
    if len(funcs) > 40:
        print(f"  ... (+{len(funcs)-40})")

    # strings
    print("\n== strings: palavras-chave ==")
    kw = [b"renderware", b"criterion", b"incog", b"kinetica", b"sony", b"scea", b"sony computer", b"psy-q", b"prospero", b"ee-gcc", b"gcc", b"c++", b"adpcm", b"mpeg", b"vif", b"gif", b"vu0", b"vu1", b"mpeg", b"utilities", b"copyright", b"version", b"build", b"dev", b"rel", b"bank", b"stream", b"skx", b"ngp", b"nga", b"rtx", b"tex", b"ptr"]
    found = Counter()
    for m in re.finditer(rb"[\x20-\x7e]{5,}", data):
        s = m.group(0)
        low = s.lower()
        for k in kw:
            if k in low:
                found[k.decode()] += 1
    for k, c in found.most_common():
        print(f"  {k}: {c}")

    print("\n== strings interessantes (amostra) ==")
    shown = 0
    seen = set()
    pat = re.compile(rb"(?i)(renderware|criterion|incog|kinetica|psy-?q|ee-gcc|gcc version|slus|scus|sony computer|downhill|mountain|bike|biker|copyright|version|build|region|ntsc|pal)")
    for m in re.finditer(rb"[\x20-\x7e]{6,}", data):
        s = m.group(0)
        if pat.search(s) and s not in seen:
            seen.add(s)
            print(f"  @0x{m.start():08x} {s.decode('latin-1')[:140]}")
            shown += 1
            if shown >= 60:
                break

if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else r"C:\Users\hhhel.DESKTOP-3QIFGGI\Documents\Downhill Domination\Downhill Domination (USA)\Downhill Domination (USA)\SCUS_971.77")
