# SPDX-License-Identifier: MIT
"""Exercise complete PCM hits at the queue, page and sample clock boundaries."""

from argparse import ArgumentParser
from dataclasses import replace
import json
from math import fsum, sqrt
from pathlib import Path
from tempfile import TemporaryDirectory

from ..assemble import assemble
from ..dpcm import decode as dpcm_decode, encode_dpcm
from ..driver.tools.smpsbuild import Song as Bank, header
from ..image import PAGE, cartridge, encode_samples, sample_banks
from ..package import Sample, Song, read_native
from .conformance import build_trace, check_pcm, period, simulate
from .stress import Case, cases, sine


def probe(pcm, rate):
    bank = Bank()
    header(bank, None, [("drum", 0, 0)], [], 1, 0)
    bank.label("drum")
    # Leave enough room for even the full 32 KiB test to play to the end.
    bank.db(0x81, 127, 0x80, 127, 0xf2)
    return Song(f"Rate {rate:02X}, {len(pcm)} bytes", bank.resolve(),
                samples={0x81: Sample(pcm, rate)})


def probes(all_rates=False, dpcm="exact"):
    # Exhaust the short final-fetch paths, wrap the queue indices and
    # finish on the very last byte of a page. Non-periodic test values
    # and the ROM address trace independently identify bad ring reads.
    # By 1023 bytes both refill paths have had time to fill the ring.
    # Try every possible remainder when it switches to a final short read.
    data = bytes((i * 31 ^ i >> 3) & 255 for i in range(PAGE))
    for rate in (9, 10, 12):
        for n in (*range(1, 9), 95, 96, 97, *range(249, 261), *range(1023, 1031), PAGE):
            yield probe(data[:n], rate), False
    if dpcm == "all":
        # Two distinct 32 KiB PCM samples encode to two 16 KiB DPCM blobs that
        # share one 32 KiB bank, so the second finishes on the last byte (FFFFh).
        yield probe(bytes((i * 29 ^ i >> 2 ^ 0x55) & 255 for i in range(PAGE)), 12), False
    rates = range(256) if all_rates else (1, 2, 6, 9, 10, 12, 14, 26, 27, 56, 57, 60, 96, 255, 0)
    for rate in rates:
        yield probe(*sine(rate)), True


def check(chips, sample, location, expected_dpcm=None):
    bank, offset = location
    if offset < PAGE:
        expected = expected_dpcm if expected_dpcm is not None else dpcm_decode(encode_dpcm(sample.pcm))
        start = bank * PAGE + offset
        if chips.dac != expected:
            raise AssertionError(f"DPCM differs, got {len(chips.dac)} / {len(expected)} bytes")
        if len(chips.addresses) != len(expected) or any(
                address != start + (i >> 1) for i, address in enumerate(chips.addresses)):
            raise AssertionError("DPCM source skipped, repeated, or crossed a sample boundary")
        return
    start = (bank - 1) * PAGE + offset
    if chips.dac != sample.pcm:
        raise AssertionError(f"PCM differs, got {len(chips.dac)} / {len(sample.pcm)} bytes")
    if len(chips.addresses) != len(sample.pcm) or any(
            address != start + i for i, address in enumerate(chips.addresses)):
        raise AssertionError("PCM source skipped, repeated, or crossed a sample boundary")


def timing(times, rate):
    if len(times) < 2 or any(t1 <= t0 for t0, t1 in zip(times, times[1:])):
        raise AssertionError("Expected at least two DAC writes in increasing cycle order")
    nominal = (271 + 26 * (rate or 256)) / 2
    measured = (times[-1] - times[0]) / (len(times) - 1)
    # Remove constant pitch error to expose wobble hidden by a good mean.
    residual = sqrt(fsum(((t - times[0]) - i * measured) ** 2
                         for i, t in enumerate(times)) / len(times))
    return measured / nominal, residual


def window_error(times, rate, pal):
    """Worst duration error over sliding windows of roughly 20 ms."""
    step = (271 + 26 * (rate or 256)) / 2
    clock = (53203424 if pal else 53693175) / 15
    width = round(clock / (50 * step))
    target = width * step
    return max(abs((t1 - t0) / target - 1)
               for t0, t1 in zip(times, times[width:]))


def run_batch(tests, trace, rom, front, driver, *, pressure=False, dpcm="exact"):
    songs = [song for song, _ in tests]
    encoded = encode_samples(songs, dpcm)
    locations, _ = sample_banks(songs, dpcm=dpcm, encoded=encoded)
    rom.write_bytes(cartridge(front, driver, songs, dpcm=dpcm, encoded=encoded))
    decoded = {raw: dpcm_decode(item.data) for raw, item in encoded.items() if item.dpcm}
    for pal in (False, True):
        tv = "PAL" if pal else "NTSC"
        for entry, (song, tone) in enumerate(tests, 1):
            sample = song.samples[0x81]
            frames = 180 if len(sample.pcm) == PAGE else 80 if tone else 12
            try:
                chips, _, _ = simulate(trace, rom, entry, frames, pal)
                check(chips, sample, locations[sample.pcm], decoded.get(sample.pcm))
                if tone:
                    ratio, jitter = timing(chips.times, sample.rate)
                    print(f"{tv} {song.name}: {ratio:.4f}x nominal duration, "
                          f"RMS timing error {jitter:.0f} Z80 clocks after removing drift")
                    if pressure:
                        # At high rates a burst of five patch uploads can
                        # consume the read-ahead queue. Test for stalls and
                        # drift separately from the normal pitch budget.
                        gap = max(t1 - t0 for t0, t1 in zip(chips.times, chips.times[1:]))
                        worst = window_error(chips.times, sample.rate, pal)
                        print(f"  Longest gap {gap} clocks, worst 20 ms duration error {worst:.2%}")
                        if gap > 2000 or abs(1 - ratio) > .02:
                            raise AssertionError("Fast stream stalled or drifted by more than 2%")
                        continue
                    if jitter > 700:
                        raise AssertionError("RMS timing error above 700 clocks")
                    if sample.rate == 12:
                        worst = window_error(chips.times, sample.rate, pal)
                        print(f"  Worst 20 ms duration error: {worst:.2%}")
                        if worst > .035:
                            raise AssertionError("Short-term drift above 3.5% at rate 0C")
                    if abs(1 - ratio) > .01:
                        raise AssertionError("Duration more than 1% off nominal")
            except AssertionError as exc:
                yield f"{tv} {song.name}: {exc}"


# Each case has a limit for RMS interval error (clocks), maximum gap
# (clocks) and worst 20 ms error. Five changes at this rate deliberately
# go beyond the ordinary 3.5% pitch budget.
CADENCE_CASES = (
    (Case("Held", 0, ticks=90, chords=2, tone=True), 90, 1050, .035),
    (Case("Three", 3, ticks=6, chords=16, tone=True), 145, 1800, .035),
    (Case("Five", 5, ticks=6, chords=16, tone=True), 180, 5000, .07),
)


def cadence(trace, rom, front, driver, project, *, dpcm="exact"):
    """A short gap followed by a long one can hide in the whole-note figures."""
    rate = 0x0a
    step = (271 + 26 * rate) / 2
    tone = Sample(*sine(rate))
    songs = []
    for case, *_ in CADENCE_CASES:
        project.write_text(json.dumps(case.make()), encoding="utf-8")
        songs.append(replace(read_native(project), samples={0x81: tone}))
    encoded = encode_samples(songs, dpcm)
    locations, _ = sample_banks(songs, dpcm=dpcm, encoded=encoded)
    rom.write_bytes(cartridge(front, driver, songs, dpcm=dpcm, encoded=encoded))
    decoded = {raw: dpcm_decode(item.data) for raw, item in encoded.items() if item.dpcm}
    for pal in (False, True):
        tv = "PAL" if pal else "NTSC"
        for entry, (case, rms_max, gap_max, limit) in enumerate(CADENCE_CASES, 1):
            chips, _, _ = simulate(trace, rom, entry, 80, pal)
            name = f"{tv} rate {rate:02X}, {case.changes} patch changes"
            try:
                check(chips, tone, locations[tone.pcm], decoded.get(tone.pcm))
                ratio, jitter = timing(chips.times, rate)
                gaps = [b - a for a, b in zip(chips.times, chips.times[1:])]
                rms = sqrt(fsum((gap - step) ** 2 for gap in gaps) / len(gaps))
                worst = window_error(chips.times, rate, pal)
                print(f"{name}: RMS interval error {rms:.1f} clocks, "
                      f"longest gap {max(gaps)}, worst 20 ms error {worst:.2%}")
                if abs(1 - ratio) > .01 or jitter > 700:
                    raise AssertionError(f"Duration {ratio:.4f}x, timing RMS {jitter:.0f} clocks")
                if rms > rms_max or max(gaps) > gap_max or worst > limit:
                    raise AssertionError(f"Expected interval RMS <= {rms_max} clocks, "
                                         f"gap <= {gap_max} and 20 ms error <= {limit:.1%}")
            except AssertionError as exc:
                yield f"{name}: {exc}"


def double_update(trace, rom, front, driver, *, dpcm="exact"):
    """Updates 5 and 6 share a V-blank on PAL. Hear both hits in order."""
    bank = Bank()
    header(bank, None, [("drum", 0, 0)], [], 1, 0)
    bank.label("drum")
    bank.db(0x80, 5, 0x81, 1, 0x82, 1, 0x80, 127, 0xf2)
    events = [{"frame": 5, "note": 0x81}, {"frame": 6, "note": 0x82}]
    tail = bytes(range(64))
    songs = []
    rates = (1, 12, 60, 0)
    for rate in rates:
        for length in (1, 2, 3, 27, 1023):
            first = bytes(i * 17 & 255 for i in range(length))
            # With no other active parts, the Z80 has to finish the first
            # attack outside the track walk. Try both extremes of the new
            # rate. Using the new clock too early can delay the second hit.
            for second in rates if length == 1023 else (12,):
                songs.append(Song(f"Retrigger {length} at {rate:02X} then {second:02X}",
                                  bank.resolve(), samples={0x81: Sample(first, rate),
                                                           0x82: Sample(tail, second)}))
    encoded = encode_samples(songs, dpcm)
    locations, _ = sample_banks(songs, dpcm=dpcm, encoded=encoded)
    rom.write_bytes(cartridge(front, driver, songs, dpcm=dpcm, encoded=encoded))
    expected_tail = dpcm_decode(encoded[tail].data) if locations[tail][1] < PAGE else tail
    for pal in (False, True):
        durations = {}
        for entry, song in enumerate(songs, 1):
            chips, _, _ = simulate(trace, rom, entry, 12, pal)
            if check_pcm(song, locations, chips, events, pal, 10, report=False):
                raise AssertionError(f"{song.name} dropped or delayed an attack (PAL={pal})")
            if not chips.dac.endswith(expected_tail):
                raise AssertionError(f"{song.name} truncated the second hit (PAL={pal})")
            if pal:
                first = song.samples[0x81]
                first_len = (len(first.pcm) + 1) & ~1 if locations[first.pcm][1] < PAGE else len(first.pcm)
                n = len(chips.dac) - len(expected_tail)
                # The player reserves about 1/8 of a PAL frame for this hit.
                clocks = (271 + 26 * (first.rate or 256)) / 2
                if n < min(first_len, int(period(True) / (8 * clocks))):
                    raise AssertionError(f"{song.name} lost part of the first attack")
                elapsed = chips.times[n - 1] - chips.times[0]
                baseline = durations.setdefault(first, elapsed)
                if abs(elapsed - baseline) > clocks:
                    raise AssertionError(f"{song.name} changed the first hit by over a sample period")
    return len(songs) * 2


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--chips", type=Path, required=True, help="Directory containing z80.h")
    parser.add_argument("--all-rates", action="store_true", help="Check all 256 rate bytes in both regions")
    parser.add_argument("--dpcm", choices=("off", "exact", "all"), default="exact",
                        help="Sample storage mode for probes (default: exact)")
    args = parser.parse_args()
    tests = list(probes(args.all_rates, args.dpcm))
    front, driver = assemble(False), assemble()
    with TemporaryDirectory(prefix="opensmps-pcm-") as directory:
        work = Path(directory)
        trace = build_trace(args.chips, work)
        rom = work / "probes.bin"
        # A regular stream on an otherwise idle chip is an easy test.
        # Repeat the same tone under sustained and changing five-part
        # chords. The length alone won't catch a pitch wobble.
        project = work / "chords.smps.json"
        pressure = []
        for case in cases():
            if case.tone:
                project.write_text(json.dumps(case.make()), encoding="utf-8")
                song = read_native(project)
                tests.append((song, True))
                if case.name == "tone-chords":
                    for rate in (1, 5, 9):
                        fast = replace(song, name=f"Fast chords {rate:02X}",
                                       samples={0x81: Sample(*sine(rate))})
                        pressure.append((fast, True))
        failures = []
        # One ROM has 99 menu slots and needs one 32 KiB music bank per song.
        for first in range(0, len(tests), 80):
            failures.extend(run_batch(tests[first:first + 80], trace, rom, front, driver, dpcm=args.dpcm))
        failures.extend(run_batch(pressure, trace, rom, front, driver, pressure=True, dpcm=args.dpcm))
        failures.extend(cadence(trace, rom, front, driver, project, dpcm=args.dpcm))
        if failures:
            raise SystemExit("\n".join(failures))
        pairs = double_update(trace, rom, front, driver, dpcm=args.dpcm)
        print(f"{len(tests)*2} complete hits, {len(pressure)*2} high-load hits, "
              f"{len(CADENCE_CASES)*2} cadence runs and {pairs} retrigger pairs verified")


if __name__ == "__main__":
    main()
