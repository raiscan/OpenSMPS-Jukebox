#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Convert the public-domain X11 misc-fixed 5x8 font to Mega Drive 4bpp tiles.

Writes 95 tiles (ASCII 0x20-0x7E), 32 bytes each. Ink uses colour 1 and
shadow uses colour 2, so the palette can tint text without changing tiles.
"""
import gzip, io, sys
from PIL import ImageFont, Image, ImageDraw
from PIL.PcfFontFile import PcfFontFile

src = sys.argv[1] if len(sys.argv) > 1 else "/usr/share/fonts/misc/5x8.pcf.gz"
out = sys.argv[2] if len(sys.argv) > 2 else "font.bin"
with gzip.open(src) as handle:
    pcf = PcfFontFile(io.BytesIO(handle.read()))
data = bytearray()
for code in range(0x20, 0x7F):
    glyph = pcf.glyph[code]
    pixels = [[0] * 8 for _ in range(8)]
    if glyph:
        bitmap = glyph[3]
        width, height = bitmap.size
        for y in range(min(height, 8)):
            for x in range(min(width, 7)):
                if bitmap.getpixel((x, y)):
                    pixels[y][1 + x] = 1
        for y in range(7, -1, -1):
            for x in range(7, -1, -1):
                if pixels[y][x] == 1 and y + 1 < 8 and x + 1 < 8 and pixels[y + 1][x + 1] == 0:
                    pixels[y + 1][x + 1] = 2
    for row in pixels:
        for x in range(0, 8, 2):
            data.append(row[x] << 4 | row[x + 1])
open(out, "wb").write(data)
print(f"{len(data) // 32} tiles -> {out}")
