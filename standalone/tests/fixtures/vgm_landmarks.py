#!/usr/bin/env python3
"""Print timing and register landmarks from a VGM log as JSON.

    python3 vgm_landmarks.py SONG.vgm [--frames N] > landmarks.json

Use it on Deck's reference (`export SONG.smps.json SONG.vgm --format vgm`) and
on a VGM logged from the ROM in an emulator, then compare the two outputs.
Times are 60 Hz frames (735 VGM samples), relative to the first FM key-on
or PSG attack, so the host's start delay drops out. `--frames N` ignores
events N or more frames after that point (use it to cut a looping log).
"""
import json
import struct
import sys

FM_CHANNEL = {0: 1, 1: 2, 2: 3, 4: 4, 5: 5, 6: 6}

def events(path):
    d = open(path, "rb").read()
    if d[:4] != b"Vgm ":
        raise SystemExit("not a VGM file")
    version = struct.unpack_from("<I", d, 8)[0]
    i = 0x34 + struct.unpack_from("<I", d, 0x34)[0] if version >= 0x150 else 0x40
    t, out = 0, []
    while i < len(d):
        c = d[i]
        if c == 0x66: break
        if c == 0x67: i += 7 + struct.unpack_from("<I", d, i + 3)[0]
        elif c in (0x52, 0x53): out.append((t, "ym", c - 0x52, d[i + 1], d[i + 2])); i += 3
        elif c == 0x50: out.append((t, "psg", d[i + 1])); i += 2
        elif c == 0x61: t += struct.unpack_from("<H", d, i + 1)[0]; i += 3
        elif c == 0x62: t += 735; i += 1
        elif c == 0x63: t += 882; i += 1
        elif 0x70 <= c <= 0x7F: t += (c & 15) + 1; i += 1
        elif 0x80 <= c <= 0x8F: t += c & 15; i += 1
        elif c == 0xE0: i += 5
        elif c in (0x4F, 0x51, 0x54): i += 2 if c == 0x4F else 3
        else: raise SystemExit("unsupported VGM command %02X at %X" % (c, i))
    return out

def landmarks(path, limit=None):
    ev = events(path)
    fm_on = {ch: [] for ch in range(1, 7)}
    fm_freq = {ch: [] for ch in range(1, 7)}
    fm_reg = {}                                   # (port, addr) -> value
    psg_on = {ch: [] for ch in range(4)}
    psg_tone = {ch: [] for ch in range(3)}
    noise, psg_vol, tone = [], [15] * 4, [0] * 3
    latch = None
    for t, kind, *r in ev:
        if kind == "ym":
            port, a, v = r
            fm_reg[(port, a)] = v
            if port == 0 and a == 0x28 and (v & 0xF0):
                ch = FM_CHANNEL.get(v & 7)
                c, p = (ch - 1, 0) if ch <= 3 else (ch - 4, 1)
                word = ((fm_reg.get((p, 0xA4 + c), 0) & 0x3F) << 8) | fm_reg.get((p, 0xA0 + c), 0)
                fm_on[ch].append(t); fm_freq[ch].append(word)
        else:
            v = r[0]
            if v & 0x80:
                ch, is_vol = (v >> 5) & 3, (v >> 4) & 1
                latch = (ch, is_vol)
                if is_vol:
                    if psg_vol[ch] == 15 and (v & 15) < 15:
                        psg_on[ch].append(t)
                        if ch < 3: psg_tone[ch].append(tone[ch])
                    psg_vol[ch] = v & 15
                elif ch == 3:
                    noise.append((t, 0xE0 | (v & 7)))
                else:
                    tone[ch] = (tone[ch] & 0x3F0) | (v & 15)
            elif latch and not latch[1] and latch[0] < 3:
                tone[latch[0]] = (tone[latch[0]] & 15) | ((v & 0x3F) << 4)
    starts = [x[0] for x in fm_on.values() if x] + [x[0] for x in psg_on.values() if x]
    zero = min(starts) if starts else 0
    def frames(ts):
        out = [round((x - zero) / 735.0, 2) for x in ts]
        return [f for f in out if limit is None or f < limit]
    result = {"fm": {}, "psg": {}}
    for ch in range(1, 7):
        f = frames(fm_on[ch])
        if f:
            result["fm"]["FM%d" % ch] = {"keyOns": len(f), "frames": f,
                                         "freq": ["%04X" % w for w in fm_freq[ch][:len(f)]]}
    for ch in range(4):
        f = frames(psg_on[ch])
        if f:
            entry = {"attacks": len(f), "frames": f}
            if ch < 3: entry["tone"] = psg_tone[ch][:len(f)]
            result["psg"]["PSG%d" % (ch + 1) if ch < 3 else "NOISE"] = entry
    n = [(f, "%02X" % b) for f, b in zip(frames([x[0] for x in noise]), [x[1] for x in noise])]
    if n: result["noiseControl"] = n
    return result

if __name__ == "__main__":
    args = sys.argv[1:]
    limit = None
    if "--frames" in args:
        k = args.index("--frames"); limit = float(args[k + 1]); del args[k:k + 2]
    json.dump(landmarks(args[0], limit), sys.stdout, indent=1)
    print()
