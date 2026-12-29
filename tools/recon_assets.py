#!/usr/bin/env python3
"""Parte 1: reconhecimento dos assets de Downhill Domination (USA).
Lista extensoes, exemplos, magic bytes mais comuns e tamanhos.
"""
import os, collections, binascii, sys

ROOT = r"C:\Users\hhhel.DESKTOP-3QIFGGI\Documents\Downhill Domination\Downhill Domination (USA)\Downhill Domination (USA)"

def main():
    by = collections.defaultdict(list)
    for dp, dn, fn in os.walk(ROOT):
        for f in fn:
            p = os.path.join(dp, f)
            ext = os.path.splitext(f)[1].lower() or "(none)"
            by[ext].append(p)

    for ext in sorted(by, key=lambda e: -len(by[e])):
        fs = by[ext]
        sizes = sorted(os.path.getsize(p) for p in fs)
        print(f"\n=== {ext}  n={len(fs)}  total={sum(sizes)/1048576:.1f} MB  min={sizes[0]}  max={sizes[-1]}")
        print("   ex:", "; ".join(os.path.relpath(p, ROOT) for p in fs[:4]))
        c = collections.Counter()
        for p in fs:
            try:
                with open(p, "rb") as fh:
                    b = fh.read(24)
                c[b[:16]] += 1
            except Exception:
                pass
        for b, n in c.most_common(4):
            asc = "".join(chr(x) if 32 <= x < 127 else "." for x in b)
            print(f"   {n:5d}x {binascii.hexlify(b).decode()}  |{asc}|")

if __name__ == "__main__":
    main()
