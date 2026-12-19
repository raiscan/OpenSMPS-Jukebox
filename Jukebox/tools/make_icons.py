#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Writes Jukebox/icons.bin: the note view's 8x8 icons as 4bpp tiles, then
one AND mask per icon (0 where the icon draws, F where it is transparent).

The icons are original pixel art. Pixel keys: '.' transparent, 'o' outline
(colour 2), 'h' highlight (colour 1), 'f' the icon's fill colour.
Icon order is the exporter's: FM1-FM6, PSG1-PSG3, noise, kick, snare,
cymbal, tom, sharp. Fill colours index palette line 0 in jukebox.asm.
"""
import sys
from pathlib import Path

DISC = """
..oooo..
.ofhfff.
ofhffffo
offffffo
offffffo
offffffo
.offffo.
..oooo..
"""
DIAMOND = """
...oo...
..ohfo..
.ohfffo.
ofhffffo
offffffo
.offffo.
..offo..
...oo...
"""
STAR = """
...oo...
..offo..
oofhffoo
ofhffffo
.offffo.
.offffo.
offooffo
oo....oo
"""
HEART = """
.oo..oo.
ohfooffo
ofhffffo
offffffo
.offffo.
..offo..
...oo...
........
"""
SQUARE = """
oooooooo
ohhffffo
ohfffffo
offffffo
offffffo
offffffo
offffffo
oooooooo
"""
TRIANGLE = """
...oo...
...ofo..
..ohffo.
..offfo.
.ohffffo
.offfffo
offffffo
oooooooo
"""
RING = """
..oooo..
.offffo.
offoohfo
ofo..ofo
ofo..ofo
offoofo.
.offffo.
..oooo..
"""
SPARK = """
o..o...o
.ofo.of.
..offo..
.offfo..
..offfo.
..offo..
.fo.ofo.
o...o..o
"""
KICK = """
.oooooo.
offffffo
ofhhhffo
ofhffffo
offffffo
offffffo
offffffo
.oooooo.
"""
SNARE = """
oooooooo
ohhhhhho
offffffo
ofofofoo
offffffo
ofofofoo
offffffo
oooooooo
"""
CYMBAL = """
........
...oo...
.oofhoo.
offffffo
.oooooo.
...oo...
...oo...
........
"""
TOM = """
..oooo..
.ohhhho.
offffffo
offffffo
offffffo
offffffo
.offffo.
..oooo..
"""
SHARP = """
........
..h.h...
.hhhhh..
..h.h...
.hhhhh..
..h.h...
........
........
"""

# (art, fill colour)
ICONS = [
    (DISC, 4), (DIAMOND, 5), (STAR, 6), (HEART, 7), (SQUARE, 8), (TRIANGLE, 9),
    (RING, 10), (RING, 11), (RING, 12),
    (SPARK, 13), (KICK, 14), (SNARE, 15), (CYMBAL, 6), (TOM, 5),
    (SHARP, 1),
]


def rows(art):
    lines = [line for line in art.strip("\n").split("\n")]
    if len(lines) != 8:
        raise SystemExit(f"icon has {len(lines)} rows")
    if any(len(line) != 8 for line in lines):
        raise SystemExit(f"icon rows must be 8 pixels: {lines}")
    return lines


def pixels(art, fill):
    keys = {".": 0, "o": 2, "h": 1, "f": fill}
    return [[keys[c] for c in line] for line in rows(art)]


def tile(grid):
    out = bytearray()
    for row in grid:
        for x in range(0, 8, 2):
            out.append(row[x] << 4 | row[x + 1])
    return out


def mask(grid):
    return tile([[0 if p else 15 for p in row] for row in grid])


def main():
    target = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent / "icons.bin"
    grids = [pixels(art, fill) for art, fill in ICONS]
    data = b"".join(tile(g) for g in grids) + b"".join(mask(g) for g in grids)
    target.write_bytes(data)
    print(f"wrote {len(grids)} icons, {len(data)} bytes to {target}")


if __name__ == "__main__":
    main()
