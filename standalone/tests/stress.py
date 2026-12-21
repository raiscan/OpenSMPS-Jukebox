# SPDX-License-Identifier: MIT
"""Build a reproducible load sweep from the original groove, and measure it."""

from argparse import ArgumentParser
from collections import defaultdict
from contextlib import redirect_stdout
from dataclasses import dataclass, replace
from io import StringIO
import json
from math import pi, sin
from pathlib import Path
from statistics import median
from struct import unpack_from
from subprocess import check_output
import sys
from tempfile import TemporaryDirectory

from ..assemble import assemble
from ..dpcm import decode as dpcm_decode
from ..image import MANIFEST, PAGE, cartridge, encode_samples, sample_banks
from ..music import prepare
from ..package import read_native
from .conformance import build_trace, check, check_pcm, differences, period, reference, simulate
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
    moving_psg: bool = False
    vary_attack: bool = False
    fast_snare: bool = False
    dpcm: bool = False
    voice_offset: int = 0

    def make(self):
        music = chord_project(self.changes, self.ticks, self.chords, self.extra,
                              self.drums, sine() if self.tone else None,
                              moving_psg=self.moving_psg, vary_attack=self.vary_attack,
                              fast_snare=self.fast_snare, voice_offset=self.voice_offset)
        music["name"] = self.name
        return music


def cases(variants=False):
    for patches in range(6):
        yield Case(f"voices-{patches}", patches)
    yield Case("no-drums", 5, drums=False)
    for interval in (6, 3, 2, 1):
        yield Case(f"spacing-{interval}", 5, interval, 24)
    for flags in (1, 2, 4, 8, 16):
        yield Case(f"commands-{flags}", 5, extra=flags)
    yield Case("tone-steady", 0, 90, 2, tone=True)
    yield Case("tone-chords", 5, 6, 16, tone=True)
    if variants:
        # Keep the original 18 in their original order for comparing
        # builds. Probe what happens when the busiest song changes.
        yield Case("moving-psg", 5, 1, 24, moving_psg=True)
        yield Case("vary-attack", 5, 1, 24, vary_attack=True)
        yield Case("fast-snare", 5, 1, 24, fast_snare=True)
        yield Case("combined", 5, 1, 24, moving_psg=True, vary_attack=True, fast_snare=True)
        # 4-bit DPCM variants of the busiest drum and tone cases.
        yield Case("dpcm-spacing-1", 5, 1, 24, dpcm=True)
        yield Case("dpcm-moving-psg", 5, 1, 24, moving_psg=True, dpcm=True)
        yield Case("dpcm-vary-attack", 5, 1, 24, vary_attack=True, dpcm=True)
        yield Case("dpcm-fast-snare", 5, 1, 24, fast_snare=True, dpcm=True)
        yield Case("dpcm-combined", 5, 1, 24, moving_psg=True, vary_attack=True, fast_snare=True, dpcm=True)
        yield Case("dpcm-tone-steady", 0, 90, 2, tone=True, dpcm=True)
        yield Case("dpcm-tone-chords", 5, 6, 16, tone=True, dpcm=True)
        # Uncached high-voice-ID equivalents (voices 120..123, near the 127 S3K limit).
        yield Case("combined-hi-voices", 5, 1, 24, moving_psg=True, vary_attack=True,
                   fast_snare=True, voice_offset=120)
        yield Case("dpcm-combined-hi-voices", 5, 1, 24, moving_psg=True, vary_attack=True,
                   fast_snare=True, dpcm=True, voice_offset=120)


def measure(case, events, pal):
    """Time the first and last FM1 attacks, independent of the boot delay."""
    keys = defaultdict(list)
    key_frames = defaultdict(list)
    dac = []
    clocks = 3420 * (313 if pal else 262)
    last_cycle = -1
    for frame, cycle, reg, value in events:
        # A core can rebase its clock over a long capture. Never report a
        # negative gap as an improvement. PSG has its own timebase.
        if reg in (0x28, 0x2a):
            if cycle < last_cycle:
                raise ValueError("YM clock moved backwards. Shorten the capture.")
            last_cycle = cycle
        if reg == 0x28 and value & 0xf0:
            keys[value & 7].append(cycle)
            key_frames[value & 7].append(frame)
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
        misses = 0
        for i, time in enumerate(channel):
            tick = i * case.ticks
            goal = tick - tick // 6 if pal else tick
            misses += sum(key_frames[n][i] - key_frames[0][0] != goal for n in channels)
            offsets.append((time - start) / clocks - goal)
        row.update(fm_frame_misses=misses, fm1_drift=round(offsets[-1], 3),
                   peak_abs_drift=round(max(map(abs, offsets)), 3),
                   worst_chord_span=round(max(spread), 3))
    tone_len = len(sine()[0]) + (1 if case.dpcm else 0)
    if case.tone and len(dac) >= tone_len:
        gaps = [b-a for a, b in zip(dac, dac[1:])]
        row.update(tone_median_t=round(median(gaps) / 15, 1),
                   tone_max_t=round(max(gaps) / 15, 1),
                   tone_duration=round((dac[-1] - dac[0]) / (15 * 291.5 * (tone_len - 1)), 4))
    return row


def sweep(chips, variants=False, rom_wait=None):
    """Run each load separately. A failed deadline is a result of the experiment."""
    with TemporaryDirectory(prefix="opensmps-sweep-") as directory:
        scratch = Path(directory)
        trace = build_trace(chips, scratch, rom_wait=rom_wait)
        front, driver = assemble(False), assemble()
        project, rom = scratch / "probe.smps.json", scratch / "probe.bin"
        for case in cases(variants):
            project.write_text(json.dumps(case.make()), encoding="utf-8")
            song = read_native(project)
            dpcm_mode = "all" if case.dpcm else "off"
            encoded = encode_samples([song], dpcm_mode)
            rom.write_bytes(cartridge(front, driver, [song], autoplay=0, dpcm=dpcm_mode, encoded=encoded))
            locations, _ = sample_banks([song], dpcm=dpcm_mode, encoded=encoded)
            for pal in (False, True):
                row = dict(name=case.name, region="PAL" if pal else "NTSC")
                if rom_wait is not None:
                    row["rom_wait"] = rom_wait
                output = StringIO()
                try:
                    with redirect_stdout(output):
                        count = check(song, 1, locations, trace, rom, pal, passes=2)
                    row["matched"] = count == 0
                except AssertionError as exc:
                    row.update(matched=False, error=str(exc))
                row["trace"] = output.getvalue().splitlines()
                yield row


def _dac_dir_base(rom):
    """Return the ROM byte offset of song 0's DAC directory (or None)."""
    magic, _, count, _ = unpack_from(">4sHHH", rom, MANIFEST)
    if magic != b"OSDJ" or count < 1:
        raise AssertionError("Missing OSDJ manifest")
    _, _, writes, length, _ = unpack_from(">32sB3xIH2xI", rom, MANIFEST + 16)
    mailbox = {}
    for i in range(length):
        addr, val = unpack_from(">HH", rom, writes + 4 * i)
        mailbox[addr] = val
    music_bank = mailbox.get(0x1FF2)
    dac_dir = mailbox.get(0x1FF9, 0) | (mailbox.get(0x1FFA, 0) << 8)
    if music_bank is None or dac_dir < PAGE:
        return None
    return music_bank * PAGE + (dac_dir - PAGE)


def verify_rom_dpcm(rom_path, case):
    """Assert that every DAC directory record in song 0 matches case.dpcm."""
    expected_notes = (0x81,) if case.tone else ((0x81, 0x82) if case.drums else ())
    if not expected_notes:
        return
    rom = Path(rom_path).read_bytes()
    base = _dac_dir_base(rom)
    if base is None:
        raise AssertionError(f"{rom_path}: missing DAC directory for {case.name}")
    for note in expected_notes:
        _, addr, slen, _ = unpack_from("<BHHB", rom, base + 6 * (note - 0x81))
        is_dpcm = addr < PAGE
        if slen == 0 or is_dpcm != case.dpcm:
            want = "DPCM" if case.dpcm else "PCM"
            got = "DPCM" if is_dpcm else "PCM"
            flag = "all" if case.dpcm else "off"
            raise AssertionError(
                f"{rom_path}: sample 0x{note:02X} is {got} (addr 0x{addr:04X}, len {slen}), "
                f"expected {want} for {case.name} (build with --dpcm {flag})"
            )


def rate_sweep(chips, rom_wait=None):
    """Sweep all 256 kick and snare rates on combined and dpcm-combined."""
    with TemporaryDirectory(prefix="opensmps-ratesweep-") as directory:
        scratch = Path(directory)
        trace = build_trace(chips, scratch, rom_wait=rom_wait)
        front, driver = assemble(False), assemble()
        project, rom_path = scratch / "probe.smps.json", scratch / "probe.bin"
        targets = [c for c in cases(True) if c.name in (
            "combined", "dpcm-combined", "combined-hi-voices", "dpcm-combined-hi-voices")]
        for case in targets:
            project.write_text(json.dumps(case.make()), encoding="utf-8")
            base_song = read_native(project)
            dpcm_mode = "all" if case.dpcm else "off"
            encoded = encode_samples([base_song], dpcm_mode)
            decoded = {raw: dpcm_decode(item.data) for raw, item in encoded.items() if item.dpcm}
            locations, _ = sample_banks([base_song], dpcm=dpcm_mode, encoded=encoded)
            base_rom = bytearray(
                cartridge(front, driver, [base_song], autoplay=0,
                          dpcm=dpcm_mode, encoded=encoded)
            )
            dir_base = _dac_dir_base(base_rom)
            music = prepare(base_song, passes=2)
            frames = min(65535, unpack_from(">H", music.score, 6)[0] + 5)
            for pal in (False, True):
                budget = period(pal)
                expected, psg_ref, fm_ref, drums, resets = reference(
                    base_song, music, frames + int(pal)
                )
                count = frames - (frames - 1) // 6 if pal else frames
                if pal:
                    psg_exp = [psg_ref[f + f // 5] for f in range(count)]
                    fm_exp = [fm_ref[f + f // 5] for f in range(count)]
                else:
                    psg_exp, fm_exp = psg_ref[:count], fm_ref[:count]
                hits = defaultdict(list)
                for (f, ch), state in expected.items():
                    frame = f - f // 6 if pal else f
                    if frame < count:
                        hits[frame, ch].append(state)
                noise = [(f - f // 6 if pal else f, value) for f, value in resets]
                noise = [(f, value) for f, value in noise if f < count]
                for drum_name, note in (("kick", 0x81), ("snare", 0x82)):
                    rate_off = dir_base + 6 * (note - 0x81) + 5
                    saved_byte = base_rom[rate_off]
                    failures = []
                    worst_clock = -1
                    worst_rate = -1
                    for rate in range(256):
                        base_rom[rate_off] = rate
                        rom_path.write_bytes(base_rom)
                        song = replace(
                            base_song,
                            samples={
                                **base_song.samples,
                                note: replace(base_song.samples[note], rate=rate),
                            },
                        )
                        output = StringIO()
                        try:
                            with redirect_stdout(output):
                                chips_out, psg, fm = simulate(trace, rom_path, 1, frames, pal)
                                errs = differences("FM attacks", hits, chips_out.keys)
                                errs += differences("FM state", fm_exp, fm)
                                errs += differences("PSG state", psg_exp, psg)
                                errs += differences("PSG noise", noise, chips_out.psg.resets)
                                errs += check_pcm(song, locations, chips_out, drums, pal, len(psg),
                                                  decoded=decoded)
                            text = output.getvalue()
                            for line in text.splitlines():
                                if "Latest DAC start:" in line:
                                    clk = int(line.split("clock ")[1].split(" of")[0])
                                    if clk > worst_clock:
                                        worst_clock = clk
                                        worst_rate = rate
                            if errs != 0:
                                failures.append(dict(rate=rate, errors=errs))
                        except AssertionError as exc:
                            failures.append(dict(rate=rate, error=str(exc)))
                    base_rom[rate_off] = saved_byte
                    row = dict(
                        name=case.name,
                        region="PAL" if pal else "NTSC",
                        swept=drum_name,
                        rates_checked=256,
                        matched=len(failures) == 0,
                        failed_rates=len(failures),
                        worst_clock=worst_clock,
                        budget=budget,
                        worst_rate=worst_rate,
                    )
                    if rom_wait is not None:
                        row["rom_wait"] = rom_wait
                    if failures:
                        row["failures"] = failures[:10]
                    yield row


def benchmark(core, images, variants=False):
    """Keep emulation outside the process so no chip state crosses between runs."""
    for case in cases(variants):
        rom = images / (case.name + ".bin")
        verify_rom_dpcm(rom, case)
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
    action.add_argument("--measure", choices=[case.name for case in cases(True)],
                        help="Read the output of tests.ports on stdin")
    action.add_argument("--sweep", type=Path, metavar="CHIPS",
                        help="Run both regions against the oracle using this directory with z80.h")
    action.add_argument("--rate-sweep", type=Path, metavar="CHIPS",
                        help="Sweep all 256 kick and snare rates on combined and dpcm-combined")
    action.add_argument("--benchmark", nargs=2, type=Path, metavar=("CORE", "IMAGES"),
                        help="Measure both regions with a trusted instrumented core and a folder of ROMs")
    parser.add_argument("--pal", action="store_true")
    parser.add_argument("--variants", action="store_true",
                        help="Append four variations of spacing-1 with different patches, pitches and drum rates")
    parser.add_argument("--rom-wait", type=int, metavar="CLOCKS",
                        help="Use a fixed number of extra clocks per ROM read instead of repeating 3, 3, 4")
    parser.add_argument("--require-match", action="store_true",
                        help="Fail after the sweep if any song missed its deadline or differed from the oracle")
    args = parser.parse_args()
    if args.require_match and not (args.sweep or args.rate_sweep):
        parser.error("--require-match only applies to --sweep or --rate-sweep")
    if args.rom_wait is not None and (not (args.sweep or args.rate_sweep) or not 0 <= args.rom_wait <= 255):
        parser.error("--rom-wait needs --sweep or --rate-sweep and a clock count in 0..255")
    if args.pal and not args.measure:
        parser.error("--pal only applies to --measure")
    if args.variants and args.measure:
        parser.error("--measure takes a single case name, including any variation")
    if args.generate:
        args.generate.mkdir()
        for case in cases(args.variants):
            path = args.generate / (case.name + ".smps.json")
            path.write_text(json.dumps(case.make(), indent=2) + "\n", encoding="utf-8")
    elif args.measure:
        case = next(case for case in cases(True) if case.name == args.measure)
        print(json.dumps(measure(case, (map(int, line.split()) for line in sys.stdin), args.pal)))
    else:
        failed = []
        if args.sweep:
            results = sweep(args.sweep, args.variants, args.rom_wait)
        elif args.rate_sweep:
            results = rate_sweep(args.rate_sweep, args.rom_wait)
        else:
            results = benchmark(*args.benchmark, variants=args.variants)
        for row in results:
            print(json.dumps(row), flush=True)
            if args.require_match and not row["matched"]:
                label = f'{row["name"]} ({row["region"]}'
                if "swept" in row:
                    label += f', {row["swept"]}'
                failed.append(label + ")")
        if failed:
            raise SystemExit("Mismatched runs: " + ", ".join(failed))


if __name__ == "__main__":
    main()
