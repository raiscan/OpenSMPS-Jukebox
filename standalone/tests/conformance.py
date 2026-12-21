# SPDX-License-Identifier: MIT
"""Run actual instructions and compare state changes with the reference player."""

from argparse import ArgumentParser
from array import array
from collections import defaultdict
from pathlib import Path
from statistics import median
from math import ceil
from struct import unpack_from
from subprocess import Popen, PIPE, run
import tempfile

from ..assemble import assemble
from ..build import load
from ..dpcm import decode as dpcm_decode, encode_dpcm
from ..image import cartridge, encode_samples, sample_banks, DRIVER, MANIFEST, MAX_SIZE, PAGE
from ..music import prepare
from ..spec.oracle import OP_REG_OFFSETS, PATCH_REGISTERS, SongBundle, SpecOracle


class PSG:
    """Maintain the four latches, even when a silent tone changes frequency."""

    def __init__(self):
        self.latched = 0
        self.registers = [0, 15, 0, 15, 0, 15, 0, 15]
        self.resets = []
        self.writes = []

    def write(self, value, frame=-1):
        if frame >= 0:
            self.writes.append((frame, value))
        if value & 128:
            self.latched = (value >> 4) & 7
        reg = self.latched
        # Rewriting the same noise control restarts the shift register.
        # Checking only the final pitch and level would miss a lost hit.
        if reg == 6 and frame >= 0:
            self.resets.append((frame, value & 7))
        if reg & 1 or reg == 6:
            self.registers[reg] = value & 15
        elif value & 128:
            self.registers[reg] = (self.registers[reg] & 0x3F0) | (value & 15)
        else:
            self.registers[reg] = (self.registers[reg] & 15) | ((value & 63) << 4)

    def state(self):
        out = []
        for i in range(0, 8, 2):
            value, volume = self.registers[i:i + 2]
            if volume == 15:
                out.append(None)
            elif i == 6 and value & 3 == 3:
                out.append((value, volume, self.registers[4]))
            else:
                out.append((value, volume))
        return tuple(out)


class Chips:
    def __init__(self):
        self.ym = bytearray(512)
        self.psg = PSG()
        self.keys = defaultdict(list)
        self.frequency = {}
        self.dac = bytearray()
        self.times = array("Q")
        self.addresses = array("I")
        self.keyed = set()

    def voice(self, ch):
        slot = ((ch & 4) << 6) | (ch & 3)
        tl = tuple(self.ym[slot + 0x40 + i] & 127 for i in (0, 8, 4, 12))
        return self.frequency[ch], self.ym[slot + 0xB4], tl

    def state(self):
        return {ch: self.voice(ch) for ch in self.keyed}

    def write(self, frame, reg, value, time=0, address=0):
        if reg == 512:
            self.psg.write(value, frame)
            return
        self.ym[reg] = value
        if reg == 0x28:
            ch = value & 7
            if not value & 0xF0:
                self.keyed.discard(ch)
            else:
                if ch in self.keyed:
                    raise AssertionError(f"Duplicate key-on without release at {frame}, channel {ch}")
                if value >> 4 != 15:
                    raise AssertionError(f"Partial key-on at {frame}, channel {ch}")
                self.keyed.add(ch)
                slot = ((ch & 4) << 6) | (ch & 3)
                patch = bytes(self.ym[slot + r] for r in PATCH_REGISTERS).hex()
                ssg = tuple(self.ym[slot + 0x90 + op] for op in OP_REG_OFFSETS)
                self.keys[frame, ch].append((*self.voice(ch), patch, ssg))
        elif 0xA0 <= (reg & 255) <= 0xA2:
            ch = ((reg >> 6) & 4) | (reg & 3)
            self.frequency[ch] = ((self.ym[reg + 4] & 63) << 8) | value
        elif reg == 0x2A and frame >= 0 and self.ym[0x2B] & 128:
            self.dac.append(value)
            self.times.append(time)
            self.addresses.append(address)


def period(pal):
    return 228 * (313 if pal else 262)


def simulate(trace_tool, rom, entry, frames, pal=False, fade=None):
    """One frame can contain a pair of logical updates on a PAL console."""
    chips = Chips()
    actual_psg, actual_fm = [], []
    count = frames - (frames - 1) // 6 if pal else frames
    command = [trace_tool, rom, str(entry), str(count), str(int(pal))]
    if fade is not None:
        command.append(str(fade))
    with Popen(command, stdout=PIPE) as proc:
        for line in proc.stdout:
            f, cycle, reg, value, source = map(int, line.split())
            while len(actual_psg) < f:
                actual_psg.append(chips.psg.state())
                actual_fm.append(chips.state())
            chips.write(f, reg, value, period(pal)*f + cycle, source)
        if proc.wait():
            raise AssertionError("Driver did not keep up or accessed unmapped memory")
    while len(actual_psg) < count:
        actual_psg.append(chips.psg.state())
        actual_fm.append(chips.state())
    return chips, actual_psg, actual_fm


def reference(song, music, frames):
    bundle = SongBundle(music.bank, psg_envs=song.volume, mod_envs=song.modulation,
                        dac_map={n: (n, hit.rate) for n, hit in song.samples.items()})
    events = SpecOracle(bundle).run(frames)
    keys = {(e["frame"], e["ch"]): (e["freq"], e["pan"], tuple(e["tl"]),
                                     e["patch"], tuple(e["ssg"]))
            for e in events["fm_keyons"]}
    psg = PSG()
    by_frame = defaultdict(list)
    for e in events["psg_writes"]:
        by_frame[e["frame"]].append(e["val"])
    psg_states = []
    for f in range(frames):
        for byte in by_frame[f]:
            psg.write(byte, f)
        psg_states.append(psg.state())
    off = defaultdict(list)
    for e in events["fm_keyoffs"]:
        off[e["frame"]].append(e["ch"])
    freqs = defaultdict(dict)
    for e in events["fm_freq_writes"]:
        freqs[e["frame"]][e["ch"]] = (e["blk"] << 11) | e["fnum"]
    pans, totals = defaultdict(list), defaultdict(list)
    for e in events["fm_pan_writes"]:
        pans[e["frame"]].append(e)
    for e in events["fm_tl_writes"]:
        totals[e["frame"]].append(e)
    fm_states, state, pan = [], {}, {}
    levels = defaultdict(lambda: [0] * 4)
    for f in range(frames):
        for e in pans[f]:
            pan[e["ch"]] = e["pan"]
        for e in totals[f]:
            levels[e["ch"]][(0, 8, 4, 12).index(e["reg"] & 12)] = e["val"]
        for ch in off[f]:
            state.pop(ch, None)
        for ch, freq in freqs[f].items():
            if ch in state or (f, ch) in keys:
                state[ch] = freq
        fm_states.append({ch: (freq, pan.get(ch, 192), tuple(levels[ch]))
                          for ch, freq in state.items()})
    return keys, psg_states, fm_states, events["dac_triggers"], psg.resets


def differences(label, expected, actual):
    if isinstance(expected, list):
        expected, actual = dict(enumerate(expected)), dict(enumerate(actual))
    missing = sorted(k for k in expected.keys() | actual.keys() if expected.get(k) != actual.get(k))
    if missing:
        key = missing[0]
        print(f"  {label} has {len(missing)} differences. First at {key}: "
              f"expected {expected.get(key)}, got {actual.get(key)}")
    return len(missing)


def check_pcm(song, locations, chips, drums, pal, frames, report=True, allow_skips=False, decoded=None):
    """Check hit positions and bytes independently of pauses to sequence notes."""
    samples = {}
    formats_at = defaultdict(set)
    for raw, (bank, offset) in locations.items():
        is_dpcm = offset < PAGE
        start = bank * PAGE + (offset if is_dpcm else offset - PAGE)
        if is_dpcm:
            expected_pcm = decoded[raw] if decoded is not None and raw in decoded else dpcm_decode(encode_dpcm(raw))
        else:
            expected_pcm = raw
        samples[start, is_dpcm] = expected_pcm
        formats_at[start].add(is_dpcm)
    expected, expected_dpcm, observed = [], [], []
    rates = {}
    for hit in drums:
        f = hit["frame"]
        if pal:
            f -= f // 6
        if f >= frames:
            continue
        sample = song.samples[hit["note"]]
        bank, offset = locations[sample.pcm]
        is_dpcm = offset < PAGE
        start = bank * PAGE + (offset if is_dpcm else offset - PAGE)
        expected.append((f, start))
        expected_dpcm.append(is_dpcm)
        rates[f, start, is_dpcm] = sample.rate or 256

    # Count holes inside every hit, including those cut short by the
    # next strike. An unplayed tail isn't a hole. Time only complete hits.
    durations, longest = [], []
    skipped = 0
    start = None
    is_dpcm = False
    expected_bytes = b""
    last = -1
    starts = []
    for i, addr in enumerate(chips.addresses):
        # For DPCM, nibble 0 and nibble 1 of ROM byte 0 both have addr == start.
        continuing_byte0 = (start == addr and is_dpcm and last == 0)
        if addr in formats_at and not continuing_byte0:
            start = addr
            idx = len(observed)
            if idx < len(expected) and expected[idx][1] == addr:
                is_dpcm = expected_dpcm[idx]
            elif len(formats_at[addr]) == 1:
                is_dpcm = next(iter(formats_at[addr]))
            else:
                # Out-of-sync deduplicated address: match byte 0 against PCM vs DPCM.
                is_dpcm = chips.dac[i] == samples[addr, True][0]
            expected_bytes = samples[start, is_dpcm]
            first = i
            last = -1
            event = chips.times[i] // period(pal), addr
            observed.append(event)
            starts.append(chips.times[i])
            longest.append(0)
        if start is None:
            raise AssertionError(f"DAC read outside a sample at 0x{addr:06X}")
        rom_len = len(expected_bytes) // 2 if is_dpcm else len(expected_bytes)
        if not 0 <= addr - start < rom_len:
            raise AssertionError(f"DAC read outside a sample at 0x{addr:06X}")
        if is_dpcm:
            byte_idx = addr - start
            if last >= 0 and byte_idx == (last >> 1) and (last & 1) == 0:
                pos = last + 1
            else:
                pos = byte_idx * 2
        else:
            pos = addr - start
        if pos <= last or chips.dac[i] != expected_bytes[pos]:
            raise AssertionError(f"Incorrect PCM byte or position at 0x{addr:06X}")
        if pos != last + 1:
            if not allow_skips:
                raise AssertionError(f"Missing PCM at frame {event[0]}: byte {last} followed by {pos}")
            skipped += pos - last - 1
        if pos:
            longest[-1] = max(longest[-1], chips.times[i] - chips.times[i-1])
        last = pos
        rate_key = (*event, is_dpcm)
        if pos and pos + 1 == len(expected_bytes) and rate_key in rates:
            elapsed = chips.times[i] - chips.times[first]
            nominal = pos * (297 + 26 * (rates[rate_key] - 1)) / 2
            durations.append(elapsed / nominal)
    if report and (expected or observed):
        print(f"  DAC starts: {len(observed)} observed, {len(expected)} requested")
    if report and observed:
        # Measure from the requested frame, so a late hit can't look
        # deceptively early just because the frame counter wrapped.
        if [a for _, a in expected] == [a for _, a in observed]:
            budget = period(pal)
            offsets = [t - f * budget for t, (f, _) in zip(starts, expected)]
            late = sum(t >= budget for t in offsets)
            early = sum(t < 0 for t in offsets)
            print(f"  Latest DAC start: clock {max(offsets)} of {budget}, {late} late, {early} early")
        print(f"  PCM bytes: {len(chips.dac)} played, {skipped} skipped. "
              f"Longest gap per hit in Z80 clocks: median {median(longest):.0f}, "
              f"p95 {sorted(longest)[ceil(.95*len(longest))-1]}, worst {max(longest)}")
        if durations:
            print(f"  Hits reaching the last byte: {len(durations)}, median duration "
                  f"{median(durations):.3f}x nominal")
    return differences("DAC starts (frame, sample address)", expected, observed)


def fade_psg_reference(psg_updates, fade, pal, count):
    """Expected PSG state per frame during a fade requested at `fade`."""
    u_accept = fade + ((fade - 1) // 5 if pal else 0)
    u_end = u_accept + 215
    end_frame = u_end - u_end // 6 if pal else u_end
    expected = []
    for f in range(count):
        u = f + f // 5 if pal else f
        if u >= u_end:
            expected.append((None, None, None, None))
            continue
        step = (u - u_accept + 1) // 3 if u >= u_accept else 0
        att = step >> 2
        row = []
        for ch in psg_updates[u]:
            if ch is None:
                row.append(None)
            else:
                vol = ch[1] + att
                row.append(None if vol >= 15 else (ch[0], vol, *ch[2:]))
        expected.append(tuple(row))
    return expected, u_accept, end_frame


def _dac_prefix(chips, cutoff_time):
    view = Chips()
    for i, t in enumerate(chips.times):
        if t >= cutoff_time:
            break
        view.dac.append(chips.dac[i])
        view.times.append(t)
        view.addresses.append(chips.addresses[i])
    return view


def check(song, entry, locations, trace, rom, pal, passes, fade_sweep=False, allow_skips=False):
    music = prepare(song, passes)
    frames = min(65535, unpack_from(">H", music.score, 6)[0] + 5)
    chips, psg, fm = simulate(trace, rom, entry, frames, pal)
    expected, raw_psg_ref, raw_fm_ref, drums, resets = reference(song, music, frames + int(pal) + 5)
    if pal:
        # The command starts update 0. VBlanks 5, 10, 15... do two updates.
        psg_ref = [raw_psg_ref[f + f // 5] for f in range(len(psg))]
        fm_ref = [raw_fm_ref[f + f // 5] for f in range(len(fm))]
    else:
        psg_ref = raw_psg_ref[:len(psg)]
        fm_ref = raw_fm_ref[:len(fm)]
    # Two consecutive attacks can fall within a single PAL frame. Keep both.
    hits = defaultdict(list)
    for (f, ch), state in expected.items():
        frame = f - f // 6 if pal else f
        if frame < len(psg):
            hits[frame, ch].append(state)
    noise = [(f - f // 6 if pal else f, value) for f, value in resets]
    noise = [(f, value) for f, value in noise if f < len(psg)]
    count = sum(map(len, chips.keys.values()))
    print(f"{song.name} ({'PAL' if pal else 'NTSC'}): {count} FM attacks, "
          f"{len(psg)} PSG frames, {len(chips.psg.resets)} noise resets")
    errors = differences("FM attacks (pitch, pan, levels, patch, SSG-EG)", hits, chips.keys)
    errors += differences("FM sounding notes (pitch, pan, levels)", fm_ref, fm)
    errors += differences("PSG sounding pitches and levels", psg_ref, psg)
    errors += differences("PSG noise resets (frame, control)", noise, chips.psg.resets)
    errors += check_pcm(song, locations, chips, drums, pal, len(psg), allow_skips=allow_skips)
    if fade_sweep:
        # Sweep the fade request across a twelve-tick chord. Compare FM
        # attacks and PCM before the fade deliberately cuts off the DAC,
        # PSG state across the full faded window, and fade completion when
        # the song outlasts the 216-update fade.
        span = min(60, frames)
        stop = span - (span - 1) // 6 if pal else span
        attacks = {k: len(v) for k, v in hits.items() if k[0] < stop}
        for fade in range(1, min(stop, 13)):
            u_accept = fade + ((fade - 1) // 5 if pal else 0)
            u_end = u_accept + 215
            fade_span = min(frames, max(span, u_end + 4))
            faded, faded_psg, faded_fm = simulate(trace, rom, entry, fade_span, pal, fade)
            faded_keys = {k: len(v) for k, v in faded.keys.items() if k[0] < stop}
            errors += differences(f"FM attacks during fade from frame {fade}", attacks, faded_keys)
            dac_view = _dac_prefix(faded, stop * period(pal)) if fade_span > span else faded
            errors += check_pcm(song, locations, dac_view, drums, pal, stop, report=False,
                                allow_skips=allow_skips)
            exp_psg, _, end_frame = fade_psg_reference(raw_psg_ref, fade, pal, len(faded_psg))
            errors += differences(f"PSG state during fade from frame {fade}", exp_psg, faded_psg)
            if end_frame < len(faded_fm) and (fm[end_frame] or any(psg[end_frame])):
                if faded_fm[end_frame] or any(faded_psg[end_frame]):
                    print(f"  Fade from frame {fade} did not complete at frame {end_frame}")
                    errors += 1
                elif ((fm[end_frame - 1] or any(psg[end_frame - 1]))
                      and not (faded_fm[end_frame - 1] or any(faded_psg[end_frame - 1]))):
                    # Only a song that still sounds just before the expected
                    # completion can show that the fade finished early.
                    print(f"  Fade from frame {fade} completed before frame {end_frame}")
                    errors += 1
    return errors


def build_trace(chips, scratch, *, rom_wait=None):
    trace = scratch / "chip_trace"
    options = [] if rom_wait is None else [f"-DROM_WAIT={rom_wait}"]
    run(["cc", "-std=c11", "-O3", *options, "-I", chips, Path(__file__).with_name("chip_trace.c"),
         "-o", trace], check=True)
    return trace


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--chips", type=Path, required=True, help="Directory containing chips/z80.h as z80.h")
    parser.add_argument("--deck", type=Path, help="Headless Deck JAR if passing project files")
    parser.add_argument("--pal", action="store_true", help="Check PAL rather than NTSC")
    parser.add_argument("--fade-sweep", action="store_true",
                        help="Also fade from frames 1 to 12 in turn and compare attack timing")
    parser.add_argument("--passes", type=int, default=2, help="Loop passes to score and check")
    parser.add_argument("--dpcm", choices=("exact", "all", "off"), default=None,
                        help="Sample storage mode (defaults to exact, or off with --play-rom/--baseline-driver)")
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--compare", type=Path, help="Require this exact cartridge (built with --autoplay 1)")
    source.add_argument("--play-rom", type=Path,
                        help="Trace this Deck-built cartridge against the supplied songs in order")
    source.add_argument("--baseline-driver", type=Path,
                        help="Measure an earlier 8 KiB build, reporting PCM skips instead of failing on them")
    parser.add_argument("songs", nargs="*", type=Path, help="Deck projects or packages")
    args = parser.parse_intermixed_args()
    tests = Path(__file__).resolve().parent
    paths = args.songs or sorted((tests / "fixtures").glob("*.smps.json"))
    songs = [load(path, args.deck) for path in paths]
    driver = args.baseline_driver.read_bytes() if args.baseline_driver else assemble()
    dpcm_mode = args.dpcm or ("off" if (args.play_rom or args.baseline_driver) else "exact")
    encoded = encode_samples(songs, dpcm_mode)
    if args.play_rom:
        # Deck builds its own note view and compacts imported music. Compare
        # what the Z80 plays, without substituting the Python packer's bytes.
        if args.play_rom.stat().st_size > MAX_SIZE:
            parser.error("Cartridge exceeds 4 MiB")
        binary = args.play_rom.read_bytes()
        if binary[DRIVER:DRIVER + len(driver)] != driver:
            parser.error("Cartridge was built with a different sound driver")
        if binary[MANIFEST:MANIFEST + 6] != b"OSDJ\x00\x03" or unpack_from(">H", binary, MANIFEST+6)[0] != len(songs):
            parser.error("Expected a v3 cartridge with one entry per song")
    else:
        binary = cartridge(assemble(False), driver, songs, autoplay=0, passes=args.passes,
                           dpcm=dpcm_mode, encoded=encoded)
    if args.compare and args.compare.read_bytes() != binary:
        raise SystemExit("Cartridge differs. Check the songs, order, --passes and build revision.")
    locations, _ = sample_banks(songs, dpcm=dpcm_mode, encoded=encoded)
    with tempfile.TemporaryDirectory(prefix="opensmps-trace-") as tmp:
        scratch = Path(tmp)
        rom = scratch / "test.bin"
        rom.write_bytes(binary)
        trace = build_trace(args.chips, scratch)
        errors = sum(check(song, index, locations, trace, rom, args.pal, args.passes,
                           args.fade_sweep, args.baseline_driver is not None)
                     for index, song in enumerate(songs, 1))
        if errors:
            raise SystemExit(f"Found {errors} differences")


if __name__ == "__main__":
    main()
