# SPDX-License-Identifier: GPL-3.0-or-later
"""Baseline JPEG decoder in plain Python (ITU-T T.81, sequential Huffman, 8 bit).

The add-on publisher runs on Linux with the standard library only (test_salvage_fixes), and STK's `mask=` textures are
JPEGs whose pixels have to be read there. Slow (about 10 s per megapixel), which a handful of masks can afford; Windows
uses System.Drawing (splat_baker.decode_image_rgba). Progressive files are refused.
"""

from __future__ import annotations

import math
from typing import Sequence

ZIGZAG = (
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55,
    62, 63,
)
COS = [[(math.sqrt(0.125) if u == 0 else 0.5) * math.cos((2 * x + 1) * u * math.pi / 16) for u in range(8)] for x in range(8)]


class _Bits:
    """Entropy-coded bytes of one restart interval, most significant bit first."""

    def __init__(self, data: bytes) -> None:
        self.data, self.pos, self.acc, self.count = data.replace(b"\xff\x00", b"\xff"), 0, 0, 0

    def fill(self, need: int) -> None:
        while self.count < need:
            byte = self.data[self.pos] if self.pos < len(self.data) else 0
            self.pos += 1
            self.acc = ((self.acc << 8) | byte) & 0xFFFFFFFF
            self.count += 8

    def read(self, n: int) -> int:
        if n == 0:
            return 0
        self.fill(n)
        self.count -= n
        return (self.acc >> self.count) & ((1 << n) - 1)

    def symbol(self, table: dict[int, tuple[int, int]]) -> int:
        self.fill(16)
        length, value = table[(self.acc >> (self.count - 16)) & 0xFFFF]
        self.count -= length
        return value


def _huffman(counts: Sequence[int], values: bytes) -> dict[int, tuple[int, int]]:
    """Every 16-bit window -> (code length, symbol)."""
    table: dict[int, tuple[int, int]] = {}
    code = index = 0
    for length, count in enumerate(counts, 1):
        for _ in range(count):
            first = code << (16 - length)
            entry = (length, values[index])
            for window in range(first, first + (1 << (16 - length))):
                table[window] = entry
            code += 1
            index += 1
        code <<= 1
    return table


def _signed(value: int, bits: int) -> int:
    return value if bits == 0 or value >= 1 << (bits - 1) else value - (1 << bits) + 1


def _idct(block: list[float]) -> list[float]:
    if not any(block[1:]):
        return [block[0] * 0.125] * 64
    rows = []
    for v in range(8):
        r = block[8 * v : 8 * v + 8]
        rows.append([sum(map(float.__mul__, c, r)) for c in COS] if any(r) else None)
    out = [0.0] * 64
    for y in range(8):
        c = COS[y]
        for x in range(8):
            out[8 * y + x] = sum(c[v] * row[x] for v, row in enumerate(rows) if row is not None)
    return out


def decode_jpeg_rgba(raw: bytes) -> tuple[int, int, bytearray]:
    if raw[:2] != b"\xff\xd8":
        raise ValueError("not a JPEG")
    quant: dict[int, list[int]] = {}
    dc_tables: dict[int, dict[int, tuple[int, int]]] = {}
    ac_tables: dict[int, dict[int, tuple[int, int]]] = {}
    comps: list[dict] = []
    width = height = restart = 0
    pos = 2
    while pos + 4 <= len(raw):
        if raw[pos] != 0xFF:
            raise ValueError("damaged JPEG")
        marker = raw[pos + 1]
        if marker == 0xFF:
            pos += 1
            continue
        length = int.from_bytes(raw[pos + 2 : pos + 4], "big")
        seg = raw[pos + 4 : pos + 2 + length]
        pos += 2 + length
        if marker == 0xDB:
            i = 0
            while i < len(seg):
                wide, tid = seg[i] >> 4, seg[i] & 15
                i += 1
                size = 2 if wide else 1
                quant[tid] = [int.from_bytes(seg[i + k * size : i + (k + 1) * size], "big") for k in range(64)]
                i += 64 * size
        elif marker == 0xC4:
            i = 0
            while i < len(seg):
                kind, tid = seg[i] >> 4, seg[i] & 15
                counts = seg[i + 1 : i + 17]
                total = sum(counts)
                (ac_tables if kind else dc_tables)[tid] = _huffman(counts, seg[i + 17 : i + 17 + total])
                i += 17 + total
        elif marker in (0xC0, 0xC1):
            if seg[0] != 8:
                raise ValueError("only 8-bit JPEGs are supported")
            height, width = int.from_bytes(seg[1:3], "big"), int.from_bytes(seg[3:5], "big")
            for k in range(seg[5]):
                cid, hv, tq = seg[6 + 3 * k : 9 + 3 * k]
                comps.append({"id": cid, "h": hv >> 4, "v": hv & 15, "q": tq})
        elif 0xC2 <= marker <= 0xCF and marker != 0xC8 and marker != 0xCC:
            raise ValueError("progressive and arithmetic JPEGs are not supported")
        elif marker == 0xDD:
            restart = int.from_bytes(seg[:2], "big")
        elif marker == 0xDA:
            if seg[0] != len(comps) or len(comps) not in (1, 3):
                raise ValueError("only single-scan grey or colour JPEGs are supported")
            for k in range(seg[0]):
                for c in comps:
                    if c["id"] == seg[1 + 2 * k]:
                        c["dc"], c["ac"] = dc_tables[seg[2 + 2 * k] >> 4], ac_tables[seg[2 + 2 * k] & 15]
            break
    if not comps or width == 0:
        raise ValueError("no image in this JPEG")

    # entropy-coded data up to the end marker, cut at the restart markers
    pieces, start, i = [], pos, pos
    while True:
        i = raw.find(b"\xff", i)
        if i < 0 or i + 1 >= len(raw):
            pieces.append(raw[start:])
            break
        nxt = raw[i + 1]
        if nxt == 0:
            i += 2
        elif 0xD0 <= nxt <= 0xD7:
            pieces.append(raw[start:i])
            i += 2
            start = i
        else:
            pieces.append(raw[start:i])
            break

    hmax, vmax = max(c["h"] for c in comps), max(c["v"] for c in comps)
    if len(comps) == 1:
        comps[0]["h"] = comps[0]["v"] = hmax = vmax = 1
    mcux, mcuy = -(-width // (8 * hmax)), -(-height // (8 * vmax))
    for c in comps:
        c["stride"] = mcux * c["h"] * 8
        c["plane"] = bytearray(c["stride"] * mcuy * c["v"] * 8)
        c["pred"] = 0
    bits = _Bits(pieces[0])
    piece = 0
    for mcu in range(mcux * mcuy):
        if restart and mcu and mcu % restart == 0:
            piece += 1
            bits = _Bits(pieces[piece] if piece < len(pieces) else b"")
            for c in comps:
                c["pred"] = 0
        mx, my = mcu % mcux, mcu // mcux
        for c in comps:
            q, dc, ac, stride, plane = quant[c["q"]], c["dc"], c["ac"], c["stride"], c["plane"]
            for by in range(c["v"]):
                for bx in range(c["h"]):
                    n = bits.symbol(dc)
                    c["pred"] += _signed(bits.read(n), n)
                    block = [0.0] * 64
                    block[0] = float(c["pred"] * q[0])
                    k = 1
                    while k < 64:
                        rs = bits.symbol(ac)
                        run, size = rs >> 4, rs & 15
                        if size == 0:
                            if run != 15:
                                break
                            k += 16
                            continue
                        k += run
                        if k > 63:
                            break
                        block[ZIGZAG[k]] = float(_signed(bits.read(size), size) * q[k])
                        k += 1
                    px = _idct(block)
                    base = (my * c["v"] + by) * 8 * stride + (mx * c["h"] + bx) * 8
                    for y in range(8):
                        plane[base + y * stride : base + y * stride + 8] = bytes(
                            0 if v < -128 else 255 if v > 127 else int(v + 128.5) for v in px[8 * y : 8 * y + 8]
                        )
    out = bytearray(b"\xff" * (4 * width * height))
    for y in range(height):
        rows = []
        for c in comps:
            r = (y * c["v"] // vmax) * c["stride"]
            line = c["plane"][r : r + c["stride"]]
            rows.append(line[:width] if c["h"] == hmax else bytes(line[x * c["h"] // hmax] for x in range(width)))
        o = 4 * y * width
        if len(comps) == 1:
            for ch in range(3):
                out[o + ch : o + 4 * width : 4] = rows[0]
            continue
        r_, g_, b_ = bytearray(width), bytearray(width), bytearray(width)
        for x in range(width):
            yy, cb, cr = rows[0][x], rows[1][x] - 128, rows[2][x] - 128
            r_[x] = max(0, min(255, int(yy + 1.402 * cr + 0.5)))
            g_[x] = max(0, min(255, int(yy - 0.344136 * cb - 0.714136 * cr + 0.5)))
            b_[x] = max(0, min(255, int(yy + 1.772 * cb + 0.5)))
        out[o : o + 4 * width : 4], out[o + 1 : o + 4 * width : 4], out[o + 2 : o + 4 * width : 4] = r_, g_, b_
    return width, height, out
