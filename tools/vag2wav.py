#!/usr/bin/env python3
"""Converte arquivos .vag (PS2 VAG / PS-ADPCM) para .wav.
Uso: python vag2wav.py <entrada.vag> <saida.wav>
"""
import struct, sys, wave

K0 = [0, 60, 115, 98, 122]
K1 = [0, 0, -52, -55, -60]

def decode_psadpcm(data, start, step=16):
    """Decodifica frames de 16 bytes (PS-ADPCM) a partir de start."""
    out = []
    h1 = h2 = 0
    n = len(data)
    for off in range(start, n - 15, 16):
        frame = data[off:off + 16]
        pred = frame[0] & 0x0F
        shift = frame[0] >> 4
        flags = frame[1]
        if flags == 7:  # fim da stream
            break
        if pred > 4:
            pred = 4
        f0, f1 = K0[pred], K1[pred]
        for i in range(2, 16):
            b = frame[i]
            for nib in (b & 0x0F, b >> 4):
                if nib >= 8:
                    nib -= 16
                sample = nib << 12
                if shift <= 12:
                    sample >>= shift
                else:
                    sample <<= (shift - 12)
                s = sample + ((h1 * f0 + h2 * f1 + 32) >> 6)
                if s > 32767:
                    s = 32767
                elif s < -32768:
                    s = -32768
                h2 = h1
                h1 = s
                out.append(s)
    return out

def convert(src, dst, verbose=True):
    data = open(src, "rb").read()
    if data[:4] != b"VAGp":
        raise SystemExit(f"{src}: nao e VAG (magic={data[:4]!r})")
    version = struct.unpack_from("<I", data, 4)[0]
    data_size = struct.unpack_from("<I", data, 12)[0]
    sample_rate = struct.unpack_from("<I", data, 16)[0]
    # header tipico: 0x30 (PS2) ou 0x40 (PS1). Se data_size + hdr == len, usa.
    hdr = 0x30
    if 0x40 + data_size == len(data) and 0x30 + data_size != len(data):
        hdr = 0x40
    elif 0x30 + data_size != len(data) and 0x40 + data_size != len(data):
        # heuristica: procura primeira frame plausivel
        hdr = 0x30
    pcm = decode_psadpcm(data, hdr)
    if sample_rate <= 0 or sample_rate > 192000:
        sample_rate = 44100
    with wave.open(dst, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sample_rate)
        w.writeframes(struct.pack(f"<{len(pcm)}h", *pcm))
    if verbose:
        print(f"ok: {src} -> {dst}  version={version} rate={sample_rate} hdr=0x{hdr:x} samples={len(pcm)} ({len(pcm)/sample_rate:.2f}s)")
    return sample_rate, len(pcm)

if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(__doc__); sys.exit(1)
    convert(sys.argv[1], sys.argv[2])
