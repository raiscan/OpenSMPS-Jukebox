#!/usr/bin/env python3
"""Turn a finite Deck S3K export into a looping v5 native project.

    python3 make_native_loop.py SONG.smps.zip ARRANGEMENT.smps.json OUT.smps.json

SONG.smps.zip comes from `compile-package ARRANGEMENT.smps.json SONG.smps.zip`.
This applies the rule Deck's ROM export uses for `--loop`: every channel's
final F2 becomes F6 back to that channel's first byte, and every pointer is
moved by the two bytes inserted before its target. It refuses a song whose
channels do not all last the same number of ticks.

It only knows the flags Deck's arrangement compiler emits. Operand lengths
follow the public S3K flag table: E0 E1 E4 E6 E8 EC ED EF F3 F4 F5 FB take one
byte, F0 four, F6 F8 a pointer, F7 a counter, a count and a pointer, FF 05
four and FF 06 two. E7 F2 F9 FA take none.
"""
import base64
import json
import re
import sys
import zipfile

ONE = {0xE0, 0xE1, 0xE4, 0xE6, 0xE8, 0xEC, 0xED, 0xEF, 0xF3, 0xF4, 0xF5, 0xFB}
NONE = {0xE7, 0xF2, 0xF9, 0xFA}

def u16(b, at):
    return b[at] | b[at + 1] << 8

def walk(song, start, divider):
    """Follow one channel. Returns (ticks, offset of its final F2, pointer operand offsets)."""
    pc, ticks, stack, counters, pointers = start, 0, [], {}, set()
    last_duration = None
    for _ in range(1_000_000):
        op = song[pc]
        if op < 0x80:                       # bare duration: repeat the last note
            ticks += op * divider; last_duration = op; pc += 1; continue
        if op < 0xE0:                       # note or rest, optional duration
            pc += 1
            if song[pc] < 0x80:
                last_duration = song[pc]; pc += 1
            if last_duration is None:
                raise ValueError("note without a duration at %04X" % (pc - 1))
            ticks += last_duration * divider
            continue
        if op == 0xF2:
            if stack:
                raise ValueError("F2 inside a call at %04X" % pc)
            return ticks, pc, pointers
        if op in NONE:
            if op == 0xF9:
                pc = stack.pop(); continue
            pc += 1; continue
        if op in ONE:
            pc += 2; continue
        if op == 0xF0:
            pc += 5; continue
        if op == 0xFF:
            sub = song[pc + 1]
            pc += {0x05: 6, 0x06: 4}[sub]; continue
        if op == 0xF6:
            pointers.add(pc + 1); pc = u16(song, pc + 1); continue
        if op == 0xF8:
            pointers.add(pc + 1); stack.append(pc + 3); pc = u16(song, pc + 1); continue
        if op == 0xF7:
            pointers.add(pc + 3)
            index, count = song[pc + 1], song[pc + 2]
            left = counters.get((pc, index), count) - 1
            if left > 0:
                counters[(pc, index)] = left; pc = u16(song, pc + 3)
            else:
                counters.pop((pc, index), None); pc += 5
            continue
        raise ValueError("flag %02X at %04X is outside the compiler's set" % (op, pc))
    raise ValueError("channel at %04X does not end" % start)

def loop(song):
    fm, psg, divider = song[2], song[3], song[4]
    entries = [6 + 4 * i for i in range(fm)] + [6 + 4 * fm + 6 * i for i in range(psg)]
    header_ptrs = [0] + entries                  # voice pointer, then each channel
    exits, pointers, lengths = {}, set(), set()
    for at in entries:
        start = u16(song, at)
        ticks, end, ptrs = walk(song, start, divider)
        if end in exits:
            raise ValueError("two channels share the F2 at %04X" % end)
        exits[end] = start; pointers |= ptrs; lengths.add(ticks)
    if len(lengths) != 1:
        raise ValueError("channel lengths differ: %s ticks" % sorted(lengths))
    def moved(offset):
        return offset + 2 * sum(1 for e in exits if e < offset)
    out = bytearray()
    for i, b in enumerate(song):
        if i in exits:
            target = moved(exits[i])
            out += bytes([0xF6, target & 0xFF, target >> 8])
        else:
            out.append(b)
    voice_ptr = u16(song, 0)
    for at in header_ptrs + sorted(pointers):
        if at == 0 and voice_ptr == 0:
            continue
        new_at, target = moved(at), moved(u16(song, at))
        out[new_at], out[new_at + 1] = target & 0xFF, target >> 8
    return bytes(out), lengths.pop()

def main(package, arrangement, output):
    with zipfile.ZipFile(package) as z:
        song = z.read("track.bin")
    source = json.load(open(arrangement))
    looped, ticks = loop(song)
    dac = [s for s in source["samples"]]
    psg_envs = [e for e in source["envelopes"] if e["type"] == "PSG_VOLUME"]
    mod_envs = [e for e in source["envelopes"] if e["type"] == "MODULATION"]
    # The arrangement compiler numbers PSG and modulation envelopes from 1 in
    # source order, and DAC samples from note 81 in source order.
    slots = [{"assetId": e["id"], "slot": i + 1} for i, e in enumerate(psg_envs)]
    slots += [{"assetId": e["id"], "slot": i + 1} for i, e in enumerate(mod_envs)]
    native = {
        "formatVersion": 5,
        "name": source["name"] + " (native loop)",
        "mode": "S3K",
        "ticksPerBeat": source["ticksPerBeat"],
        "voices": [],
        "envelopes": source["envelopes"],
        "samples": source["samples"],
        "nativeProgram": {
            "bankBase": 0,
            "headerOffset": 0,
            "localVoiceCount": len(source["voices"]),
            "previewFrames": 0,
            "bankBase64": base64.b64encode(looped).decode("ascii"),
            "envelopeSlots": slots,
            "dacSlots": [{"note": 0x81 + i, "sampleId": s["id"], "rate": s["rate"]}
                         for i, s in enumerate(dac)],
        },
    }
    tempo = song[5]
    frames_per_pass = ticks * 256 / (256 - tempo)
    native["nativeProgram"]["previewFrames"] = int(frames_per_pass * 2) + 60
    text = json.dumps(native, indent=2)
    text = re.sub(r"\[\s+([-0-9,\s]+?)\s+\]",
                  lambda m: "[" + ", ".join(x.strip() for x in m.group(1).split(",")) + "]", text)
    text = re.sub(r"\{\n\s+((?:[^{}\[\]]|\[[^{}\[\]]*\])*?)\n\s+\}",
                  lambda m: "{" + re.sub(r",\n\s+", ", ", m.group(1)) + "}", text)
    with open(output, "w", newline="\n") as f:
        f.write(text + "\n")
    print("%s: %d -> %d bytes, %d ticks per pass (%.2f frames at tempo %d)"
          % (output, len(song), len(looped), ticks, frames_per_pass, tempo))

if __name__ == "__main__":
    main(*sys.argv[1:4])
