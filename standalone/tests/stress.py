# SPDX-License-Identifier: MIT
"""Build a reproducible load sweep from the original groove, and measure it."""

from argparse import ArgumentParser
from collections import defaultdict
from contextlib import redirect_stdout
from dataclasses import dataclass
from io import StringIO
import json
from math import pi, sin
from pathlib import Path
from statistics import median
from subprocess import check_output
import sys
from tempfile import TemporaryDirectory

from ..assemble import assemble
from ..image import cartridge, sample_banks
from ..package import read_native
from .conformance import build_trace, check
from .patch_changes import chord_project


def sine(rate=12, seconds=1.0):
    """A centred 220 Hz sample with an odd length to exercise the tail path."""
    hz = 2 * 3579545 / (271 + 26 * (rate or 256))
    n = round(hz * seconds) | 1
    return bytes(round(128 + 72 * sin(2 * pi * 220 * i / hz)) for i in range(n)), rate


@dataclass(frozen=True)
class Case:
    name: str
    changes: int
    ticks: int = 12
    chords: int = 12
    extra: int = 0
    drums: bool = True
    tone: bool = False

    def make(self):
        music = chord_project(self.changes, self.ticks, self.chords, self.extra,
                              self.drums, sine() if self.tone else None)
        music["name"] = self.name
        return music


def cases():
    for patches in range(6):
        yield Case(f"voices-{patches}", patches)
    yield Case("no-drums", 5, drums=False)
    for interval in (6, 3, 2, 1):
        yield Case(f"spacing-{interval}", 5, interval, 24)
    for flags in (1, 2, 4, 8, 16):
        yield Case(f"commands-{flags}", 5, extra=flags)
    yield Case("tone-steady", 0, 90, 2, tone=True)
    yield Case("tone-chords", 5, 6, 16, tone=True)


def measure(case, events, pal):
    """Time the first and last FM1 attacks, independent of the boot delay."""
    keys = defaultdict(list)
    dac = []
    clocks = 3420 * (313 if pal else 262)
    last_cycle = -1
    for _, cycle, reg, value in events:
        # A core can rebase its clock over a long capture. Never report a
        # negative gap as an improvement. PSG has its own timebase.
        if reg in (0x28, 0x2a):
            if cycle < last_cycle:
                raise ValueError("YM clock moved backwards. Shorten the capture.")
            last_cycle = cycle
        if reg == 0x28 and value & 0xf0:
            keys[value & 7].append(cycle)
        elif reg == 0x2a:
            dac.append(cycle)
    channels = (0, 1, 2, 4, 5)
    channel = keys[0]
    total = sum(map(len, keys.values()))
    complete = total == len(channels) * case.chords and all(
        len(keys[n]) == case.chords for n in channels)
    target = (case.chords - 1) * case.ticks
    if pal:
        target -= target // 6
    row = dict(name=case.name, region="PAL" if pal else "NTSC", attacks=total,
               expected=5 * case.chords, fm1_target=target, dac_writes=len(dac))
    if complete:
        start = channel[0]
        spread = [(max(chord) - min(chord)) / clocks
                  for chord in zip(*(keys[n] for n in channels))]
        offsets = []
        for i, time in enumerate(channel):
            tick = i * case.ticks
            goal = tick - tick // 6 if pal else tick
            offsets.append((time - start) / clocks - goal)
        row.update(fm1_drift=round(offsets[-1], 3),
                   peak_abs_drift=round(max(map(abs, offsets)), 3),
                   worst_chord_span=round(max(spread), 3))
    if case.tone and len(dac) >= len(sine()[0]):
        gaps = [b-a for a, b in zip(dac, dac[1:])]
        row.update(tone_median_t=round(median(gaps) / 15, 1),
                   tone_max_t=round(max(gaps) / 15, 1),
                   tone_duration=round((dac[-1] - dac[0]) / (15 * 291.5 * (len(sine()[0]) - 1)), 4))
    return row


def sweep(chips):
    """Run each load separately. A failed deadline is a result of the experiment."""
    with TemporaryDirectory(prefix="opensmps-sweep-") as directory:
        scratch = Path(directory)
        trace = build_trace(chips, scratch)
        front, driver = assemble(False), assemble()
        project, rom = scratch / "probe.smps.json", scratch / "probe.bin"
        for case in cases():
            project.write_text(json.dumps(case.make()), encoding="utf-8")
            song = read_native(project)
            rom.write_bytes(cartridge(front, driver, [song], autoplay=0))
            locations, _ = sample_banks([song])
            for pal in (False, True):
                row = dict(name=case.name, region="PAL" if pal else "NTSC")
                output = StringIO()
                try:
                    with redirect_stdout(output):
                        count = check(song, 1, locations, trace, rom, pal, passes=2)
                    row["matched"] = count == 0
                except AssertionError as exc:
                    row.update(matched=False, error=str(exc))
                row["trace"] = output.getvalue().splitlines()
                yield row


def benchmark(core, images):
    """Keep emulation outside the process so no chip state crosses between runs."""
    for case in cases():
        rom = images / (case.name + ".bin")
        for pal in (False, True):
            command = [sys.executable, "-m", "standalone.tests.ports", core, rom, "--frames", "420"]
            if pal:
                command.append("--pal")
            lines = check_output(command).splitlines()
            yield measure(case, (map(int, line.split()) for line in lines), pal)


def main():
    parser = ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--generate", type=Path, help="Create a fresh directory of native projects")
    action.add_argument("--measure", choices=[case.name for case in cases()],
                        help="Read the output of tests.ports on stdin")
    action.add_argument("--sweep", type=Path, metavar="CHIPS",
                        help="Run both regions against the oracle using this directory with z80.h")
    action.add_argument("--benchmark", nargs=2, type=Path, metavar=("CORE", "IMAGES"),
                        help="Measure both regions with a trusted instrumented core and a folder of ROMs")
    parser.add_argument("--pal", action="store_true")
    args = parser.parse_args()
    if args.pal and not args.measure:
        parser.error("--pal only applies to --measure")
    if args.generate:
        args.generate.mkdir()
        for case in cases():
            path = args.generate / (case.name + ".smps.json")
            path.write_text(json.dumps(case.make(), indent=2) + "\n", encoding="utf-8")
    elif args.measure:
        case = next(case for case in cases() if case.name == args.measure)
        print(json.dumps(measure(case, (map(int, line.split()) for line in sys.stdin), args.pal)))
    else:
        for row in sweep(args.sweep) if args.sweep else benchmark(*args.benchmark):
            print(json.dumps(row), flush=True)


if __name__ == "__main__":
    main()
