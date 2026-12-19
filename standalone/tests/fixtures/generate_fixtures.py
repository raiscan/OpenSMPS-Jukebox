#!/usr/bin/env python3
"""Generate the OpenSMPS Z80 player test songs in this directory.

Every byte comes from the numbers and formulas below: the FM patches, the
PSG envelopes, the notes and the two DAC drums (a swept sine kick and a
noise snare from a fixed linear congruential generator). Run it with any
Python 3.8+ and no packages:

    python3 generate_fixtures.py [OUTPUT_DIR]

The output is byte-for-byte stable, so a diff after running it shows any
hand edit to the JSON files.
"""
import base64
import json
import math
import os
import re
import sys

OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))

# ---------------------------------------------------------------- FM voices
# 25 native bytes: feedback/algorithm, then DT/MUL, RS/AR, AM/D1R, D2R,
# SL/RR and TL, four operators each. The arguments below list operators in
# YM register order (offsets 00, 04, 08, 0C: OP1, OP3, OP2, OP4); the stored
# order is offsets 00, 08, 04, 0C, so voice() swaps the middle two. With
# algorithm 4 the carriers are OP2 and OP4 (the last two arguments). Bit 7 of
# a TL byte marks a carrier that takes the track volume.

def voice(vid, name, fb, alg, *groups):
    raw = [(fb << 3) | alg]
    for g in groups:      # dtmul, rsar, amd1r, d2r, slrr, tl
        raw += [g[0], g[2], g[1], g[3]]
    assert len(raw) == 25 and all(0 <= b <= 255 for b in raw), vid
    return {"id": vid, "name": name, "bytes": raw}

# One sine carrier (op4); the three modulators are fully attenuated and are
# not carriers, so no volume arithmetic can reach them.
SINE = voice("voice-sine", "Sine probe", 0, 0,
             [0x01, 0x01, 0x01, 0x01], [0x1F] * 4, [0x00] * 4, [0x00] * 4,
             [0x0F] * 4, [0x7F, 0x7F, 0x7F, 0x80])
REED = voice("voice-reed", "Reed lead", 5, 4,
             [0x01, 0x02, 0x01, 0x31], [0x1F] * 4, [0x06, 0x08, 0x04, 0x04],
             [0x02, 0x02, 0x01, 0x01], [0x27, 0x27, 0x17, 0x17],
             [0x1E, 0x26, 0x84, 0x88])
BASS = voice("voice-bass", "Pluck bass", 6, 0,
             [0x00, 0x01, 0x01, 0x01], [0x1F] * 4, [0x0C, 0x0A, 0x08, 0x06],
             [0x02] * 4, [0x4F, 0x4F, 0x3F, 0x2F], [0x1C, 0x24, 0x1A, 0x80])
ORGAN = voice("voice-organ", "Organ stab", 0, 7,
              [0x01, 0x04, 0x02, 0x31], [0x1F] * 4, [0x0A, 0x0C, 0x0C, 0x08],
              [0x04] * 4, [0x3F, 0x5F, 0x5F, 0x3F], [0x92, 0xA4, 0x9C, 0x94])
BELL = voice("voice-bell", "Glass bell", 0, 4,
             [0x07, 0x05, 0x01, 0x02], [0x1F] * 4, [0x0E, 0x0E, 0x07, 0x09],
             [0x00, 0x00, 0x03, 0x04], [0x1F, 0x1F, 0x5A, 0x5A],
             [0x20, 0x2A, 0x8C, 0x90])
FLUTE = voice("voice-flute", "Soft flute", 3, 4,
              [0x01, 0x01, 0x01, 0x02], [0x1F, 0x1F, 0x16, 0x16],
              [0x04, 0x04, 0x02, 0x02], [0x00] * 4, [0x17, 0x17, 0x07, 0x07],
              [0x2C, 0x30, 0x86, 0x8A])
BRASS = voice("voice-brass", "Bright brass", 7, 4,
              [0x01, 0x01, 0x01, 0x01], [0x1F] * 4, [0x08, 0x0A, 0x05, 0x05],
              [0x02, 0x02, 0x01, 0x01], [0x27, 0x27, 0x17, 0x17],
              [0x18, 0x1E, 0x84, 0x86])

# ------------------------------------------------------------- DAC drums
def dac_rate_hz(rate):
    """Nominal S3K DAC playback rate for a native rate byte."""
    return 53693175.0 / 15.0 * 2.0 / (297 + 26 * ((rate or 256) - 1))

def to_pcm(values):
    out = bytearray()
    for v in values:
        out.append(max(1, min(255, int(round(128 + v)))))
    return bytes(out)

def kick_pcm(rate):
    hz, n = dac_rate_hz(rate), int(dac_rate_hz(rate) * 0.12)
    phase, vals = 0.0, []
    for i in range(n):
        t = i / hz
        phase += 2 * math.pi * (45 + 110 * math.exp(-t / 0.025)) / hz
        amp = 112 * math.exp(-t / 0.05) * min(1.0, (n - i) / 64.0)
        vals.append(amp * math.sin(phase))
    return to_pcm(vals)

def snare_pcm(rate):
    hz, n = dac_rate_hz(rate), int(dac_rate_hz(rate) * 0.10)
    seed, vals = 0x1234, []
    for i in range(n):
        t = i / hz
        seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
        noise = (seed >> 16) / 16384.0 - 1.0
        body = 0.55 * math.sin(2 * math.pi * 185 * t) * math.exp(-t / 0.03)
        hiss = 0.75 * noise * math.exp(-t / 0.04)
        vals.append(100 * (body + hiss) * min(1.0, (n - i) / 48.0))
    return to_pcm(vals)

def sample(sid, name, rate, pcm):
    return {"id": sid, "name": name, "rate": rate,
            "pcmBase64": base64.b64encode(pcm).decode("ascii")}

# ------------------------------------------------------------- builders
def seq(sid, name, typ, length, notes, *, voice_id=None, volume=100,
        commands=(), psg_env=None, mod_env=None, triggers=()):
    return {"id": sid, "name": name, "type": typ, "lengthTicks": length,
            "voiceId": voice_id, "volume": volume,
            "notes": [{"id": f"{sid}-n{i}", "tick": t, "duration": d, "pitch": p}
                      for i, (t, d, p) in enumerate(notes)],
            "commands": [cmd(f"{sid}-c{i}", *c) for i, c in enumerate(commands)],
            "repeatState": "RESET", "psgEnvelopeId": psg_env,
            "modulationEnvelopeId": mod_env,
            "triggers": [{"id": f"{sid}-h{i}", "tick": t, "sampleId": s}
                         for i, (t, s) in enumerate(triggers)]}

def cmd(cid, tick, command, args=(), asset=None):
    c = {"id": cid, "tick": tick, "command": command, "arguments": list(args)}
    if asset is not None:
        c["assetId"] = asset
    return c

def clip(cid, sequence, lane, start, length):
    return {"id": cid, "sequenceId": sequence, "lane": lane,
            "startTick": start, "lengthTicks": length}

def project(name, tempo, tpb, voices, sequences, clips, envelopes=(), samples=()):
    for s in sequences:   # sort for the strict source order
        s["commands"].sort(key=lambda c: c["tick"])
    return {"formatVersion": 4, "name": name, "mode": "S3K", "ticksPerBeat": tpb,
            "tempo": tempo, "voices": list(voices), "sequences": sequences,
            "clips": clips, "envelopes": list(envelopes), "samples": list(samples)}

def write(fname, data):
    path = os.path.join(OUT, fname)
    text = json.dumps(data, indent=2)
    # Keep byte and argument lists on one line.
    text = re.sub(r"\[\s+([-0-9,\s]+?)\s+\]",
                  lambda m: "[" + ", ".join(m.group(1).split(",")).replace("  ", "").replace("\n", "") + "]",
                  text)
    # Keep flat objects (notes, hits, clips, slots) on one line.
    text = re.sub(r"\{\n\s+((?:[^{}\[\]]|\[[^{}\[\]]*\])*?)\n\s+\}",
                  lambda m: "{" + re.sub(r",\n\s+", ", ", m.group(1)) + "}", text)
    with open(path, "w", newline="\n") as f:
        f.write(text + "\n")
    print(path)

A4 = 69

# ============================================== 1. A4 calibration, tempo 0
# Tempo 0 services every frame, so one tick is one frame. Each probe holds
# A4 for 60 ticks, then 30 ticks of silence. Probe k starts at 90*k.
PROBE_ON, PROBE_PERIOD = 60, 90
CAL_PROBES = [
    # (lane, label, volume, pan byte or None)
    ("FM1", "FM1 centre", 127, None), ("FM2", "FM2 centre", 127, None),
    ("FM3", "FM3 centre", 127, None), ("FM4", "FM4 centre", 127, None),
    ("FM5", "FM5 centre", 127, None), ("PSG1", "PSG1", 127, None),
    ("PSG2", "PSG2", 127, None), ("PSG3", "PSG3 tone", 127, None),
    ("FM1", "FM1 left", 127, 0x80), ("FM1", "FM1 right", 127, 0x40),
    ("FM1", "FM1 volume 96", 96, None), ("FM1", "FM1 volume 64", 64, None),
    ("PSG1", "PSG1 volume 96", 96, None), ("PSG1", "PSG1 volume 64", 64, None),
]

def calibration():
    seqs, clips = [], []
    for k, (lane, label, vol, pan) in enumerate(CAL_PROBES):
        typ = "FM" if lane.startswith("FM") else "PSG"
        sid = f"probe-{k:02d}"
        commands = [(0, "PAN", [pan])] if pan is not None else []
        seqs.append(seq(sid, label, typ, PROBE_PERIOD, [(0, PROBE_ON, A4)],
                        voice_id="voice-sine" if typ == "FM" else None,
                        volume=vol, commands=commands))
        clips.append(clip(f"clip-{k:02d}", sid, lane, PROBE_PERIOD * k, PROBE_PERIOD))
    return project("Calibration / A4 on each channel", 0, 60, [SINE], seqs, clips)

# ================================== 2. Groove loop: 4 bars, tempo 0x33
# 16th = 6 ticks, bar = 96 ticks. Tempo 51 delays 51 of every 256 frames,
# so a 16th lasts 7.49 frames: step onsets alternate 7 and 8 frames apart
# and one pass (384 ticks) is 479.53 frames, so passes alternate 479/480.
S = 6
BAR = 16 * S
CHORDS = [  # root (bass MIDI), stab notes FM3/FM4, arpeggio (PSG1), pad (PSG2), bell
    dict(root=45, stab=(60, 64), arp=(69, 72, 76, 81), pad=76, bell=(81, 88)),  # Am
    dict(root=41, stab=(57, 60), arp=(65, 69, 72, 77), pad=72, bell=(77, 84)),  # F
    dict(root=48, stab=(64, 67), arp=(72, 76, 79, 84), pad=79, bell=(84, 91)),  # C
    dict(root=43, stab=(59, 62), arp=(67, 71, 74, 79), pad=74, bell=(79, 86)),  # G
]
LEAD = [  # (16th step, length in 16ths, MIDI) per bar
    [(0, 2, 69), (2, 2, 72), (4, 3, 76), (8, 2, 74), (10, 2, 72), (12, 4, 76)],
    [(0, 3, 77), (4, 2, 76), (6, 2, 72), (8, 6, 69), (14, 2, 72)],
    [(0, 3, 79), (4, 2, 76), (6, 2, 79), (8, 4, 84), (12, 2, 83), (14, 2, 79)],
    [(0, 4, 83), (4, 2, 81), (6, 2, 79), (8, 4, 74), (12, 4, 76)],
]
BASS_PATTERN = [(0, 2, 0), (2, 1, 12), (3, 1, 0), (4, 2, 7), (6, 1, 12),
                (8, 2, 0), (10, 1, 12), (11, 1, 0), (12, 2, 7), (14, 2, 12)]
STAB_STEPS = [4, 7, 10, 12]
KICKS, SNARES = [0, 8, 11], [4, 12]
FILL_SNARES = [4, 12, 13, 14]   # last hit at step 14 so its tail ends by tick 384

def groove():
    seqs, clips = [], []
    def notes(spec):
        return [(st * S, ln * S - 1, p) for st, ln, p in spec]
    for b, ch in enumerate(CHORDS):
        seqs.append(seq(f"lead-{b}", f"Lead bar {b + 1}", "FM", BAR, notes(LEAD[b]),
                        voice_id="voice-reed", volume=120))
        seqs.append(seq(f"bass-{b}", f"Bass bar {b + 1}", "FM", BAR,
                        notes([(st, ln, ch["root"] + iv) for st, ln, iv in BASS_PATTERN]),
                        voice_id="voice-bass", volume=112))
        for i, lane in enumerate(("FM3", "FM4")):
            seqs.append(seq(f"stab{i}-{b}", f"Stab {lane} bar {b + 1}", "FM", BAR,
                            notes([(st, 1, ch["stab"][i]) for st in STAB_STEPS]),
                            voice_id="voice-organ", volume=114,
                            commands=[(0, "PAN", [0x80 if i == 0 else 0x40])]))
        seqs.append(seq(f"bell-{b}", f"Bell bar {b + 1}", "FM", BAR,
                        notes([(0, 6, ch["bell"][0]), (10, 6, ch["bell"][1])]),
                        voice_id="voice-bell", volume=114))
        seqs.append(seq(f"arp-{b}", f"Arpeggio bar {b + 1}", "PSG", BAR,
                        notes([(st, 1, ch["arp"][st % 4]) for st in range(16)]),
                        volume=96, psg_env="env-pluck"))
        seqs.append(seq(f"pad-{b}", f"Pad bar {b + 1}", "PSG", BAR,
                        [(0, BAR - 2, ch["pad"])], volume=104, psg_env="env-swell"))
        for lane, sid in (("FM1", "lead"), ("FM2", "bass"), ("FM3", "stab0"),
                          ("FM4", "stab1"), ("FM5", "bell"), ("PSG1", "arp"),
                          ("PSG2", "pad")):
            clips.append(clip(f"clip-{sid}-{b}", f"{sid}-{b}", lane, b * BAR, BAR))
    hat_steps = list(range(0, 16, 2)) + [15]
    seqs.append(seq("hats", "Noise hats", "PSG", BAR,
                    notes([(st, 1, 96) for st in sorted(hat_steps)]),
                    volume=110, psg_env="env-hat",
                    commands=[(0, "PSG_NOISE", [0xE7]),
                              (6 * S, "PSG_ENVELOPE", [], "env-open"),
                              (8 * S, "PSG_ENVELOPE", [], "env-hat")]))
    clips.append(clip("clip-hats", "hats", "PSG3", 0, 4 * BAR))
    seqs.append(seq("drums", "Kick and snare", "DAC", BAR, [], volume=127,
                    triggers=sorted([(st * S, "kick") for st in KICKS] +
                                    [(st * S, "snare") for st in SNARES])))
    seqs.append(seq("drums-fill", "Kick and snare fill", "DAC", BAR, [], volume=127,
                    triggers=sorted([(st * S, "kick") for st in KICKS] +
                                    [(st * S, "snare") for st in FILL_SNARES])))
    clips.append(clip("clip-drums", "drums", "DAC", 0, 3 * BAR))
    clips.append(clip("clip-drums-fill", "drums-fill", "DAC", 3 * BAR, BAR))
    envelopes = [
        {"id": "env-pluck", "name": "Arp pluck", "type": "PSG_VOLUME",
         "bytes": [0, 1, 2, 3, 4, 5, 6, 0x83]},
        {"id": "env-swell", "name": "Pad swell", "type": "PSG_VOLUME",
         "bytes": [6, 5, 5, 4, 4, 3, 3, 2, 2, 2, 1, 0x83]},
        {"id": "env-hat", "name": "Closed hat", "type": "PSG_VOLUME",
         "bytes": [0, 2, 5, 9, 15, 0x83]},
        {"id": "env-open", "name": "Open hat", "type": "PSG_VOLUME",
         "bytes": [0, 1, 1, 2, 3, 4, 5, 6, 8, 10, 15, 0x83]},
    ]
    samples = [sample("kick", "Swept sine kick", 0x0C, kick_pcm(0x0C)),
               sample("snare", "Noise snare", 0x0E, snare_pcm(0x0E))]
    return project("Groove / A minor", 0x33, 24,
                   [REED, BASS, ORGAN, BELL], seqs, clips, envelopes, samples)

# =========================== 3. Expressive lead: 8 bars, tempo 0x80, D major
# Tempo 128 services every second frame: frame = 2 * tick. Beat = 12 ticks.
B3 = 48

def expressive():
    n, c = [], []   # lead notes (tick, duration, MIDI) and commands
    # Bar 1: D5-E5-F#5 slurred under one attack (E7 before E5 and F#5), A5 attacked.
    n += [(0, 12, 74), (12, 12, 76), (24, 11, 78), (36, 12, 81)]
    c += [(12, "HOLD"), (24, "HOLD")]
    # Bar 2: long F#5 with F0 vibrato, switched off mid-note (no re-attack).
    n += [(48, 44, 78)]
    c += [(48, "MODULATION", [12, 1, 3, 6]), (78, "MODULATION_OFF")]
    # Bar 3: G5, then a detune scoop up into B5 (one attack, four E1 steps).
    n += [(96, 12, 79), (108, 12, 81), (120, 22, 83)]
    c += [(120, "DETUNE", [0xE8]), (122, "DETUNE", [0xF0]),
          (124, "DETUNE", [0xF8]), (126, "DETUNE", [0x00])]
    # Bar 4: switch to brass on the attack, octave leaps with changing volume.
    n += [(144, 10, 81), (156, 10, 69), (168, 6, 81), (174, 6, 57), (180, 10, 76)]
    c += [(144, "FM_VOICE", [], "voice-brass"), (144, "VOLUME", [124]),
          (156, "VOLUME", [96]), (168, "VOLUME", [120]), (174, "VOLUME", [110]),
          (180, "VOLUME", [116])]
    # Bar 5: quiet D5 swelling by nine E6 steps of -4 attenuation.
    n += [(192, 44, 74)]
    c += [(192, "VOLUME", [80])] + [(196 + 4 * i, "FM_VOLUME", [0xFC]) for i in range(9)]
    # Bar 6: back to the flute on the attack; B4-B5-F#5-D6 leaps.
    n += [(240, 10, 71), (252, 10, 83), (264, 10, 78), (276, 10, 86)]
    c += [(240, "FM_VOICE", [], "voice-flute"), (240, "VOLUME", [112])]
    # Bar 7: E5 then a slurred turn G5-F#5-E5 (one attack), C#5 attacked.
    n += [(288, 18, 76), (306, 6, 79), (312, 6, 78), (318, 5, 76), (324, 10, 73)]
    c += [(306, "HOLD"), (312, "HOLD"), (318, "HOLD")]
    # Bar 8: final D5 with a second, faster vibrato that stays on to the end.
    n += [(336, 44, 74)]
    c += [(336, "MODULATION", [6, 1, 2, 4])]
    commands = [(t, name, *rest) if rest else (t, name, [])
                for t, name, *rest in c]
    lead = seq("lead", "Expressive lead", "FM", 8 * B3, n, voice_id="voice-flute",
               volume=112, commands=commands)
    roots = [50, 47, 43, 45, 50, 47, 52, 45]
    thirds = [(66, 69), (62, 66), (59, 62), (61, 64), (66, 69), (62, 66), (67, 71), (61, 64)]
    bass = seq("bass", "Bass roots", "FM", 8 * B3,
               [(b * B3, B3 - 4, r) for b, r in enumerate(roots)],
               voice_id="voice-bass", volume=104)
    pads = [seq(f"pad{i}", f"PSG pad {i + 1}", "PSG", 8 * B3,
                [(b * B3, B3 - 2, th[i]) for b, th in enumerate(thirds)],
                volume=72, psg_env="env-soft") for i in range(2)]
    clips = [clip("clip-lead", "lead", "FM1", 0, 8 * B3),
             clip("clip-bass", "bass", "FM2", 0, 8 * B3),
             clip("clip-pad0", "pad0", "PSG1", 0, 8 * B3),
             clip("clip-pad1", "pad1", "PSG2", 0, 8 * B3)]
    envelopes = [{"id": "env-soft", "name": "Soft pad", "type": "PSG_VOLUME",
                  "bytes": [5, 4, 3, 2, 2, 1, 1, 0, 0x83]}]
    return project("Expressive lead / D major ballad", 0x80, 12,
                   [FLUTE, BRASS, BASS], [lead, bass] + pads, clips, envelopes)

if __name__ == "__main__":
    write("calibration-a4.smps.json", calibration())
    write("groove-loop.smps.json", groove())
    write("expressive-lead.smps.json", expressive())
