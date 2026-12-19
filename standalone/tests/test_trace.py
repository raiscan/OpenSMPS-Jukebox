# SPDX-License-Identifier: MIT
"""Tests of the measurements themselves. No emulator or JAR required."""

from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from standalone.package import Sample, Song, read_native
from standalone.spec.oracle import SongBundle, SpecOracle, build_synthetic_stimuli
from standalone.music import prepare
from standalone.tests.conformance import Chips, PSG, check_pcm, period, reference
from standalone.tests.patch_changes import chord_project


class TraceTests(unittest.TestCase):
    def test_chord_stress_resets_every_voice_and_alternates_the_drums(self):
        with TemporaryDirectory() as scratch:
            path = Path(scratch) / "changes.smps.json"
            path.write_text(json.dumps(chord_project()), encoding="utf-8")
            song = read_native(path)
        keys, psg, _, drums = reference(song, prepare(song), 145)
        beats = list(range(0, 144, 12))
        self.assertEqual([e["frame"] for e in drums], beats)
        self.assertEqual([e["note"] for e in drums], [129, 130] * 6)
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
        # Sixteen bytes played. A skip of one pair is within budget.
        layout = {raw: (7, 0x8000)}
        chips.write(1, 0x2A, raw[18], period(False) + 6000, 7*32768 + 18)
        self.assertEqual(check_pcm(song, layout, chips, hits, False, 2), 0)
        chips.dac[-1] = raw[20]
        chips.addresses[-1] += 2
        with self.assertRaisesRegex(AssertionError, "Skipped the attack"):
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

    def test_pcm_can_skip_forward_but_must_use_the_right_bank_and_byte(self):
        song = Song("Probe", b"", samples={129: Sample(b"ABC", 12)})
        layout = {b"ABC": (7, 0x8000), b"XYZ": (8, 0x8000)}
        hits = [{"frame": 6, "note": 129}]
        chips = Chips()
        chips.write(5, 0x2B, 0x80)
        start = 5 * period(True)
        chips.write(5, 0x2A, 65, start, 7 * 32768)
        chips.write(5, 0x2A, 67, start + 583, 7 * 32768 + 2)
        with redirect_stdout(StringIO()) as report:
            self.assertEqual(check_pcm(song, layout, chips, hits, True, 6), 0)
            self.assertIn("66.7%", report.getvalue())
            chips.dac[1] = 66
            with self.assertRaisesRegex(AssertionError, "Incorrect PCM byte"):
                check_pcm(song, layout, chips, hits, True, 6)
            # Even a byte-perfect copy of another sample isn't this hit.
            chips.dac[:] = b"XZ"
            for i in range(2):
                chips.addresses[i] += 32768
            self.assertGreater(check_pcm(song, layout, chips, hits, True, 6), 0)


if __name__ == "__main__":
    unittest.main()
