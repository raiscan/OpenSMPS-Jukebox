# SPDX-License-Identifier: MIT
"""Tests of the measurements themselves. No emulator or JAR required."""

from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from standalone.image import cartridge
from standalone.package import Sample, Song, read_native
from standalone.spec.oracle import SongBundle, SpecOracle, build_synthetic_stimuli
from standalone.music import prepare
from standalone.tests.compare_r6 import assemble_rev, bwt, make_extra_ef_project
from standalone.tests.conformance import Chips, PSG, check_pcm, period, reference
from standalone.tests.patch_changes import chord_project
from standalone.tests.pcm import timing, window_error
from standalone.tests.stress import Case, cases, main as stress_main, measure, verify_rom_dpcm


class TraceTests(unittest.TestCase):
    def test_measurement_separates_clock_error_from_jitter(self):
        duration, jitter = timing([7, 298, 590], 12)
        self.assertAlmostEqual(duration, 1)
        self.assertAlmostEqual(jitter, (0.25 / 3) ** 0.5)
        with self.assertRaisesRegex(AssertionError, "increasing"):
            timing([5, 5, 8], 1)

    def test_window_finds_a_wobble_when_overall_duration_is_exact(self):
        # Opposite clock errors cancel out over the whole hit.
        times = [round(291.5 * i) for i in range(1001)]
        for pal in (False, True):
            self.assertLess(window_error(times, 12, pal), .0001)
        for i in range(1, 1000):
            times[i] += 20 * min(i, 1000 - i)
        self.assertEqual(timing(times, 12)[0], 1)
        for pal in (False, True):
            self.assertAlmostEqual(window_error(times, 12, pal), 20 / 291.5, places=4)

    def test_second_pal_update_and_key_off_are_counted_correctly(self):
        case = Case("chord", 5, ticks=6, chords=2)
        clocks = 3420 * 313
        events = [(frame, 123 + frame * clocks + i * 120, 0x28, 0xf0 | ch)
                  for frame in (0, 5) for i, ch in enumerate((0, 1, 2, 4, 5))]
        events.insert(0, (0, 3, 0x28, 0x02))  # key off
        row = measure(case, events, True)
        self.assertEqual(row["attacks"], 10)
        self.assertEqual(row["fm1_target"], 5)
        self.assertEqual(row["fm1_drift"], 0)
        self.assertEqual(row["fm_frame_misses"], 0)
        # FM1 can keep perfect time while the last operator lands late.
        frame, cycle, reg, value = events[-1]
        events[-1] = (frame + 1, cycle + clocks, reg, value)
        self.assertEqual(measure(case, events, True)["fm_frame_misses"], 1)
        self.assertNotIn("fm1_drift", measure(case, events[:-1], True))
        with self.assertRaisesRegex(ValueError, "clock moved backwards"):
            measure(case, events + events, True)

    def test_variants_keep_the_original_songs_and_exercise_the_fast_paths(self):
        original = list(cases())
        extended = list(cases(variants=True))
        self.assertEqual(len(original), 18)
        self.assertEqual(extended[:18], original)
        self.assertEqual(original[10], Case("spacing-1", 5, 1, 24))
        with TemporaryDirectory() as scratch:
            path = Path(scratch) / "probe.smps.json"
            drum_variants = [c for c in extended[18:] if not c.tone]
            tone_variants = [c for c in extended[18:] if c.tone]
            self.assertEqual([c.name for c in tone_variants], ["dpcm-tone-steady", "dpcm-tone-chords"])
            self.assertTrue(all(c.dpcm for c in tone_variants))
            for case in [original[10], *drum_variants]:
                with self.subTest(name=case.name):
                    path.write_text(json.dumps(case.make()), encoding="utf-8")
                    song = read_native(path)
                    keys, psg, _, drums, resets = reference(song, prepare(song), 25)
                    self.assertEqual(len(keys), 120)
                    self.assertEqual(resets, [(i, 7) for i in range(24)])
                    self.assertEqual([e["note"] for e in drums], [129, 130] * 12)
                    self.assertEqual(song.samples[130].rate == 1,
                                     case.fast_snare)
                    for voice in (0, 1, 3):
                        self.assertEqual(psg[0][voice] != psg[1][voice], case.moving_psg)
                    attacks = [bytes.fromhex(keys[i, 0][3])[5:9] for i in range(24)]
                    self.assertEqual({x[:3] for x in attacks}, {b"\x1f" * 3})
                    self.assertEqual(len(set(attacks)), 4 if case.vary_attack else 1)
                    self.assertEqual(song.voice_count, 4 + case.voice_offset)
            self.assertEqual(
                [c.name for c in drum_variants if c.voice_offset],
                ["combined-hi-voices", "dpcm-combined-hi-voices"],
            )

    def test_strict_sweep_finishes_before_reporting_a_failed_case(self):
        rows = [dict(name="busy", region="PAL", matched=False),
                dict(name="quiet", region="NTSC", matched=True)]
        argv = ["stress", "--sweep", "chips", "--require-match", "--rom-wait", "0"]
        with patch("sys.argv", argv), patch("standalone.tests.stress.sweep", return_value=rows) as run:
            with redirect_stdout(StringIO()) as report, self.assertRaisesRegex(SystemExit, "busy .*PAL"):
                stress_main()
            run.assert_called_once_with(Path("chips"), False, 0)
        self.assertEqual([json.loads(line) for line in report.getvalue().splitlines()], rows)

    def test_rate_sweep_cli_requires_match_and_reports_failures(self):
        rows = [dict(name="dpcm-combined", region="PAL", swept="kick", matched=False),
                dict(name="dpcm-combined", region="PAL", swept="snare", matched=True)]
        argv = ["stress", "--rate-sweep", "chips", "--require-match", "--rom-wait", "5"]
        with patch("sys.argv", argv), patch("standalone.tests.stress.rate_sweep", return_value=rows) as run:
            with redirect_stdout(StringIO()) as report, self.assertRaisesRegex(SystemExit, "dpcm-combined .*PAL, kick"):
                stress_main()
            run.assert_called_once_with(Path("chips"), 5)
        self.assertEqual([json.loads(line) for line in report.getvalue().splitlines()], rows)

    def test_verify_rom_dpcm_checks_directory_flags(self):
        front = bytes(256) + b"SEGA" + bytes(252)
        driver = bytes.fromhex("F3 76")
        with TemporaryDirectory() as scratch:
            root = Path(scratch)
            pcm_case = next(c for c in cases(True) if c.name == "combined")
            dpcm_case = next(c for c in cases(True) if c.name == "dpcm-combined")
            proj = root / "song.smps.json"
            proj.write_text(json.dumps(dpcm_case.make()), encoding="utf-8")
            song = read_native(proj)
            pcm_rom = root / "pcm.bin"
            dpcm_rom = root / "dpcm.bin"
            pcm_rom.write_bytes(cartridge(front, driver, [song], autoplay=0, dpcm="off"))
            dpcm_rom.write_bytes(cartridge(front, driver, [song], autoplay=0, dpcm="all"))
            verify_rom_dpcm(pcm_rom, pcm_case)
            verify_rom_dpcm(dpcm_rom, dpcm_case)
            with self.assertRaisesRegex(AssertionError, "expected DPCM"):
                verify_rom_dpcm(pcm_rom, dpcm_case)
            with self.assertRaisesRegex(AssertionError, "expected PCM"):
                verify_rom_dpcm(dpcm_rom, pcm_case)

    def test_late_hit_is_timed_from_the_requested_frame(self):
        chips = Chips()
        chips.write(5, 0x2B, 0x80)
        chips.write(6, 0x2A, 65, 6 * period(True) + 12, 7 * 32768)
        song = Song("Late", b"", samples={129: Sample(b"A", 12)})
        with redirect_stdout(StringIO()) as report:
            errors = check_pcm(song, {b"A": (7, 0x8000)}, chips, [{"frame": 6, "note": 129}], True, 7)
        self.assertGreater(errors, 0)
        self.assertIn("clock 71376 of 71364, 1 late, 0 early", report.getvalue())

    def test_chord_stress_resets_every_voice_and_alternates_the_drums(self):
        with TemporaryDirectory() as scratch:
            path = Path(scratch) / "changes.smps.json"
            path.write_text(json.dumps(chord_project()), encoding="utf-8")
            song = read_native(path)
        keys, psg, _, drums, resets = reference(song, prepare(song), 145)
        beats = list(range(0, 144, 12))
        self.assertEqual([e["frame"] for e in drums], beats)
        self.assertEqual([e["note"] for e in drums], [129, 130] * 6)
        self.assertEqual(resets, [(f, 7) for f in beats])
        self.assertEqual(len(keys), 60)
        for ch in (0, 1, 2, 4, 5):
            hits = [keys[f, ch] for f in beats]
            for a, b in zip(hits, hits[1:]):
                self.assertNotEqual(a[1], b[1])  # pan
                self.assertNotEqual(a[3], b[3])  # patch
        self.assertTrue(all(psg[f][3] for f in beats))

    def test_a_busy_first_frame_must_not_charge_a_drum_for_time_before_its_start(self):
        raw = bytes(range(60))
        song = Song("Attack", b"", samples={129: Sample(raw, 12)})
        hits = [{"frame": 0, "note": 129}]
        chips = Chips()
        chips.write(0, 0x2B, 0x80)
        for i in range(16):
            chips.write(0, 0x2A, raw[i], period(False) - (16 - i) * 300, 7*32768 + i)
        # A long gap is possible. The next byte must still be byte 16.
        layout = {raw: (7, 0x8000)}
        chips.write(1, 0x2A, raw[16], period(False) + 6000, 7*32768 + 16)
        self.assertEqual(check_pcm(song, layout, chips, hits, False, 2), 0)
        chips.dac[-1] = raw[18]
        chips.addresses[-1] += 2
        with self.assertRaisesRegex(AssertionError, "Missing PCM"):
            check_pcm(song, layout, chips, hits, False, 2)

    def test_raw_bank_with_untimed_loop_stops(self):
        bank = bytes.fromhex("00 00 01 00 01 00 0A 00 00 00 F6 0A 00")
        with self.assertRaisesRegex(ValueError, "without a duration"):
            SpecOracle(SongBundle(bank)).run(1)

    def test_raw_bank_with_small_nonzero_base(self):
        # 10h is an absolute address, even though it fits in the file too.
        bank = bytes.fromhex("00 00 01 00 01 00 10 00 00 00 81 04 F2").ljust(32, b"\0")
        events = SpecOracle(SongBundle(bank, bank_base=6, dac_map={129: (1, 12)})).run(5)
        self.assertEqual(events["dac_triggers"], [{"frame": 0, "note": 129}])

    def test_voice_reload_keeps_ssg_and_envelope_stop_restores_volume(self):
        with TemporaryDirectory() as scratch:
            path = Path(scratch)
            build_synthetic_stimuli(path)

            def hits(name):
                song = read_native(path / ("edge-" + name + ".smps.json"))
                bundle = SongBundle(song.data, psg_envs=song.volume)
                return SpecOracle(bundle).run(45)["fm_keyons"]

            self.assertEqual(hits("ssg-rekey")[2]["ssg"], [8, 9, 10, 11])
            self.assertEqual(hits("end-swell")[1]["tl"], [16, 8, 32, 4])

    def test_two_attacks_in_one_pal_frame_on_the_second_port(self):
        chips = Chips()
        chips.write(5, 0x1A4, 0x24)
        chips.write(5, 0x1A0, 0x3C)
        chips.write(5, 0x1B4, 0x80)
        for i in range(4):
            chips.write(5, 0x140 + 4*i, i)
        chips.write(5, 0x28, 0xF4)
        chips.write(5, 0x28, 4)
        chips.write(5, 0x1A0, 0x7C)
        chips.write(5, 0x28, 0xF4)
        self.assertEqual([voice[:3] for voice in chips.keys[5, 4]],
                         [(0x243C, 0x80, (0, 2, 1, 3)), (0x247C, 0x80, (0, 2, 1, 3))])
        with self.assertRaisesRegex(AssertionError, "without release"):
            chips.write(5, 0x28, 0xF4)

    def test_noise_follows_inaudible_tone(self):
        psg = PSG()
        for byte in (0xC5, 0x12, 0xDF, 0xE7, 0xF2):
            psg.write(byte)
        self.assertEqual(psg.state(), (None, None, None, (7, 2, 0x125)))
        psg.write(0xE4)
        self.assertEqual(psg.state()[-1], (4, 2))

    def test_same_noise_control_twice_is_two_restarts_even_in_one_frame(self):
        chips = Chips()
        chips.write(-1, 512, 0xE4)  # silent boot
        for value in (0xDF, 0xE7, 0xF2, 0xDF, 0xE7):
            chips.write(5, 512, value)
        self.assertEqual(chips.psg.resets, [(5, 7), (5, 7)])

    def test_pcm_must_be_contiguous_even_when_a_baseline_was_allowed_to_skip(self):
        song = Song("Probe", b"", samples={129: Sample(b"ABC", 12)})
        layout = {b"ABC": (7, 0x8000), b"XYZ": (8, 0x8000)}
        hits = [{"frame": 6, "note": 129}]
        chips = Chips()
        chips.write(5, 0x2B, 0x80)
        start = 5 * period(True)
        chips.write(5, 0x2A, 65, start, 7 * 32768)
        chips.write(5, 0x2A, 67, start + 583, 7 * 32768 + 2)
        with self.assertRaisesRegex(AssertionError, "Missing PCM"):
            check_pcm(song, layout, chips, hits, True, 6)
        with redirect_stdout(StringIO()) as report:
            self.assertEqual(check_pcm(song, layout, chips, hits, True, 6, allow_skips=True), 0)
            self.assertIn("2 played, 1 skipped", report.getvalue())
            chips.dac[1] = 66
            with self.assertRaisesRegex(AssertionError, "Incorrect PCM byte"):
                check_pcm(song, layout, chips, hits, True, 6)
            # Even a byte-perfect copy of another sample isn't this hit.
            chips.dac[:] = b"XY"
            chips.addresses[1] -= 1
            for i in range(2):
                chips.addresses[i] += 32768
            self.assertGreater(check_pcm(song, layout, chips, hits, True, 6), 0)

    def test_compare_r6_helpers(self):
        self.assertEqual(bwt([("a", 10, 8), ("b", 10, 10), ("c", 10, 15)]), (1, 1, 1, (5, "c", 10, 15)))
        with TemporaryDirectory() as scratch:
            path = Path(scratch) / "ef.smps.json"
            path.write_text(json.dumps(make_extra_ef_project(124)), encoding="utf-8")
            song = read_native(path)
            self.assertEqual(song.voice_count, 128)
            keys, _, _, drums, _ = reference(song, prepare(song), 25)
            self.assertEqual(len(keys), 120)
            self.assertEqual(len(drums), 24)
            # Shallow clones and source archives lack the #5 revision. Skip
            # only then, so a real assembler failure still fails the test.
            root = Path(__file__).resolve().parents[2]
            have = subprocess.run(["git", "-C", str(root), "cat-file", "-e",
                                   "ea65e4b:standalone/driver/opensmps.asm"],
                                  capture_output=True).returncode == 0
            if not have:
                self.skipTest("Git history for ea65e4b is unavailable")
            self.assertEqual(len(assemble_rev("ea65e4b", Path(scratch))), 8192)


if __name__ == "__main__":
    unittest.main()
