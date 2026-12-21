# SPDX-License-Identifier: MIT
"""Observe how the retail S3K driver plays Deck's DPCM samples.

Optional and only for the spec in spec/dpcm.md. Deck exports two synthetic
songs through the retail driver using a locally supplied game ROM. An
instrumented BlastEm core (see tests/README.md) records the DAC writes. We
compare them with the sample bytes Deck placed in the cartridge, found by
comparing two builds that differ only in the sample. No driver code or
game memory is read.

    python3 -m standalone.tests.dpcm_observe DECK_JAR GAME_ROM CORE WORKDIR
"""

import argparse
import base64
import collections
import json
import random
import subprocess
from pathlib import Path

from .stress import cases


def song(case_name, pcm_for, workdir, name):
    music = next(c for c in cases() if c.name == case_name).make()
    for sample in music["samples"]:
        sample["pcmBase64"] = base64.b64encode(pcm_for(sample)).decode()
    music["name"] = name
    path = workdir / f"{name}.smps.json"
    path.write_text(json.dumps(music))
    return path


def cart(deck, rom, project, out):
    subprocess.run(["java", "-jar", str(deck), "rom-jukebox", str(out), str(project),
                    "--rom", str(rom), "--driver", "s3k", "--autoplay", "1"],
                   check=True, capture_output=True)
    return out


def dac_writes(core, image):
    # One capture per process: ports.capture loads the core in this process.
    code = ("import sys,json;from pathlib import Path;"
            "from standalone.tests.ports import capture;"
            "print(json.dumps([v for _,_,r,v in capture(Path(sys.argv[1]),Path(sys.argv[2]),300,False) if r==0x2A]))")
    out = subprocess.run(["python3", "-c", code, str(core), str(image)],
                         check=True, capture_output=True, text=True).stdout
    return json.loads(out.strip().splitlines()[-1])


def walk(length, seed=7):
    """A random walk using steps of every power of two, kept away from the edges."""
    rng, value, out = random.Random(seed), 0x80, []
    steps = [0, 1, 2, 4, 8, 0x10, 0x20, 0x40, 0x80]
    for _ in range(length):
        value += rng.choice([s for s in steps if 8 <= value + s <= 0xF8]
                            + [-s for s in steps if s and 8 <= value - s <= 0xF8])
        out.append(value)
    return bytes(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    for arg in ("deck", "rom", "core", "workdir"):
        parser.add_argument(arg, type=Path)
    a = parser.parse_args()
    a.workdir.mkdir(parents=True, exist_ok=True)

    # 1. Table, nibble order and start value from one long sample.
    base = song("tone-steady", lambda s: base64.b64decode(s["pcmBase64"]), a.workdir, "tone")
    length = len(base64.b64decode(json.loads(base.read_text())["samples"][0]["pcmBase64"]))
    walked = song("tone-steady", lambda s: walk(length), a.workdir, "walk")
    one, two = (cart(a.deck, a.rom, p, a.workdir / f"{p.stem}.bin") for p in (base, walked))
    before, after = one.read_bytes(), two.read_bytes()
    changed = [i for i in range(len(after)) if before[i] != after[i]]
    writes = dac_writes(a.core, two)
    nbytes = len(writes) // 2
    # The sample is the longest run of changed bytes. A sample byte can
    # match by chance, so try a few starts just before the run.
    runs, first = [], changed[0]
    for prev, i in zip(changed, changed[1:] + [None]):
        if i is None or i - prev > 16:
            runs.append((first, prev))
            first = i
    run = max(runs, key=lambda r: r[1] - r[0])[0]
    best = None
    for start in range(run - 16, run + 1):
        codes = []
        for byte in after[start:start + nbytes]:
            codes += [byte >> 4, byte & 15]
        table = collections.defaultdict(collections.Counter)
        for i in range(1, len(writes)):
            table[codes[i]][(writes[i] - writes[i - 1]) & 0xFF] += 1
        purity = sum(c.most_common(1)[0][1] for c in table.values()) / (len(writes) - 1)
        if best is None or purity > best[0]:
            best = (purity, start, {k: c.most_common(1)[0][0] for k, c in table.items()}, codes)
        if purity == 1.0:
            break
    purity, start, table, codes = best
    deltas = [table.get(k) for k in range(16)]
    print(f"{len(writes)} writes from {nbytes} bytes, high nibble first, purity {purity:.6f}")
    print("table", " ".join(f"{d:02X}" if d is not None else "--" for d in deltas))
    print(f"first write {writes[0]:02X} = 80 + {deltas[codes[0]]:02X}")

    # 2. Does a new hit restart the running value? Hold each drum at B0h.
    held = song("voices-0", lambda s: bytes([0x90, 0xB0] + [0xB0] * 20000), a.workdir, "hold")
    writes = dac_writes(a.core, cart(a.deck, a.rom, held, a.workdir / "hold.bin"))
    restarts = collections.Counter(f"{x:02X}>{y:02X}" for x, y in zip(writes, writes[1:]) if x != y)
    print("level changes in the held test:", dict(restarts))


if __name__ == "__main__":
    main()
