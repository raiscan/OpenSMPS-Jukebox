# SPDX-License-Identifier: MIT
"""Unit tests for 4-bit DPCM encoding, decoding and cartridge builder modes."""

from dataclasses import replace
from itertools import product
import json
from math import isinf
import os
from pathlib import Path
import re
from struct import pack, unpack_from
import subprocess
from tempfile import TemporaryDirectory
import unittest

from standalone.assemble import assemble, tools_dir
from standalone.build import format_sample_report
from standalone.dpcm import STEPS, choose_encoding, decode, encode_dpcm, encode_exact, snr_db
from standalone.driver.tools.smpsbuild import Song as Bank, header
from standalone.image import PAGE, cartridge, encode_samples, music_page, sample_banks
from standalone.music import prepare
from standalone.package import Sample, Song, read_native
from standalone.tests.conformance import (
    Chips, build_trace, check_pcm, fade_psg_reference, period, reference, simulate,
)
from standalone.tests.conformance import check as conformance_check
from standalone.tests.patch_changes import chord_project


FIXTURES = Path(__file__).parent / "fixtures"
FRONT = bytes(256) + b"SEGA" + bytes(252)
PROGRAM = bytes.fromhex("F3 76")


def dac_song(samples):
    return Song("DPCM test", pack("<HBBBBHBB", 0, 1, 0, 1, 0, 10, 0, 0) + b"\x81\x04\xF2",
                samples=samples)


def brute_force_optimal(pcm):
    """Exhaustively test all 16**len(pcm) code sequences; ties go to lowest code."""
    best_err = None
    best_codes = None
    for codes in product(range(16), repeat=len(pcm)):
        acc = 0x80
        err = 0
        for code, target in zip(codes, pcm):
            acc = (acc + STEPS[code]) & 0xFF
            diff = acc - target
            err += diff * diff
        if best_err is None or err < best_err:
            best_err = err
            best_codes = codes
    return best_err, best_codes


class DpcmCodecTests(unittest.TestCase):
    def test_decode_walk_fixture_matches_observed_writes(self):
        dpcm = (FIXTURES / "dpcm-walk.dpcm").read_bytes()
        writes = (FIXTURES / "dpcm-walk.writes").read_bytes()
        self.assertEqual(decode(dpcm), writes)

    def test_exact_encoder_reproduces_all_representable_samples(self):
        # dpcm-walk.writes is 12,282 bytes (even) and came directly from DPCM decoding.
        writes = (FIXTURES / "dpcm-walk.writes").read_bytes()
        encoded = encode_exact(writes)
        self.assertIsNotNone(encoded)
        self.assertEqual(len(encoded), len(writes) // 2)
        self.assertEqual(decode(encoded), writes)
        self.assertEqual(encoded, (FIXTURES / "dpcm-walk.dpcm").read_bytes())

        # Every single step (0..15) including 0x80 wraparound and negatives.
        acc = 0x80
        walk = bytearray()
        for code in range(16):
            acc = (acc + STEPS[code]) & 0xFF
            walk.append(acc)
        packed = encode_exact(bytes(walk))
        self.assertEqual(packed, bytes.fromhex("01 23 45 67 89 AB CD EF"))
        self.assertEqual(decode(packed), bytes(walk))

    def test_exact_encoder_rejects_unrepresentable_and_odd_lengths(self):
        # Step of +3 from 80h (83h) is not in the 16-entry table.
        self.assertIsNone(encode_exact(bytes([0x83, 0x83])))
        # Odd-length walk (dpcm-walk.pcm = 12,281 bytes) cannot play back with identical length.
        pcm = (FIXTURES / "dpcm-walk.pcm").read_bytes()
        self.assertIsNone(encode_exact(pcm))
        # But encode_dpcm encodes all 12,281 bytes with zero error and pads with code 0.
        dpcm = encode_dpcm(pcm)
        self.assertEqual(len(dpcm), (len(pcm) + 1) // 2)
        decoded = decode(dpcm)
        self.assertEqual(decoded[:len(pcm)], pcm)
        self.assertEqual(decoded[-1], pcm[-1])
        self.assertEqual(dpcm[-1] & 0x0F, 0)

    def test_lse_encoder_matches_brute_force_and_tie_breaking(self):
        # Test small sequences including non-greedy lookahead cases and exact ties.
        cases = [
            bytes([0x83]),                         # tie between +2 (code 2 -> 82) and +4 (code 3 -> 84) -> code 2!
            bytes([0x83, 0x83]),                   # optimal lookahead
            bytes([0x83, 0x85, 0x87]),             # non-greedy: stepping +4 then +1 beats +2 then +2
            bytes([0x00, 0xFF, 0x01]),             # wraparound via +80h / -1 / +2
            bytes([0x7D, 0x7A, 0x77, 0x74]),       # 4-sample negative slope
            bytes([0x80, 0x95, 0x6A, 0x83]),       # large jumps
            bytes([0x86, 0x8C, 0x92]),             # steps of +6
            bytes([0xFF, 0xFF, 0x00, 0x00]),       # rail-to-rail wraparound
        ]
        for pcm in cases:
            with self.subTest(pcm=pcm.hex()):
                dpcm = encode_dpcm(pcm)
                self.assertEqual(len(dpcm), (len(pcm) + 1) // 2)
                decoded = decode(dpcm)
                # Extract codes back out
                codes = []
                for b in dpcm:
                    codes.extend((b >> 4, b & 0x0F))
                if len(pcm) & 1:
                    self.assertEqual(codes[-1], 0)
                    self.assertEqual(decoded[-1], decoded[-2])
                got_codes = tuple(codes[:len(pcm)])
                got_err = sum((a - b) ** 2 for a, b in zip(decoded[:len(pcm)], pcm))
                opt_err, opt_codes = brute_force_optimal(pcm)
                self.assertEqual(got_err, opt_err)
                self.assertEqual(got_codes, opt_codes)

    def test_snr_computation(self):
        pcm = bytes([0x80, 0x90, 0xA0, 0xB0])
        self.assertTrue(isinf(snr_db(pcm, pcm)))
        noisy = bytes([0x81, 0x91, 0xA1, 0xB1])
        val = snr_db(pcm, noisy)
        self.assertGreater(val, 20.0)


class BuilderDpcmModeTests(unittest.TestCase):
    def test_mode_selection_exact_all_off(self):
        exact_pcm = bytes([0x80, 0x81, 0x83, 0x87, 0x8F, 0x9F])  # even, all steps in table
        lossy_pcm = bytes([0x83, 0x86, 0x89, 0x8C, 0x8F])        # odd, non-table steps
        song = dac_song({0x81: Sample(exact_pcm, 12), 0x82: Sample(lossy_pcm, 8)})

        # exact (default): exact_pcm -> DPCM, lossy_pcm -> PCM
        enc_exact = encode_samples([song], "exact")
        self.assertTrue(enc_exact[exact_pcm].dpcm)
        self.assertEqual(enc_exact[exact_pcm].saved, 3)
        self.assertFalse(enc_exact[exact_pcm].lossy)
        self.assertIsNone(enc_exact[exact_pcm].snr_db)
        self.assertFalse(enc_exact[lossy_pcm].dpcm)
        self.assertEqual(enc_exact[lossy_pcm].saved, 0)

        # all: both -> DPCM; lossy has SNR
        enc_all = encode_samples([song], "all")
        self.assertTrue(enc_all[exact_pcm].dpcm)
        self.assertFalse(enc_all[exact_pcm].lossy)
        self.assertTrue(enc_all[lossy_pcm].dpcm)
        self.assertTrue(enc_all[lossy_pcm].lossy)
        self.assertEqual(len(enc_all[lossy_pcm].data), 3)
        self.assertEqual(enc_all[lossy_pcm].saved, 2)
        self.assertIsNotNone(enc_all[lossy_pcm].snr_db)

        # off: both -> PCM
        enc_off = encode_samples([song], "off")
        self.assertFalse(enc_off[exact_pcm].dpcm)
        self.assertFalse(enc_off[lossy_pcm].dpcm)

        # Report formatting includes format, bytes saved, and SNR for lossy encodes
        rep_exact = format_sample_report(0x81, 12, enc_exact[exact_pcm])
        self.assertIn("DPCM", rep_exact)
        self.assertIn("saved 3 bytes", rep_exact)
        self.assertNotIn("SNR", rep_exact)
        rep_lossy = format_sample_report(0x82, 8, enc_all[lossy_pcm])
        self.assertIn("DPCM", rep_lossy)
        self.assertIn("saved 2 bytes", rep_lossy)
        self.assertIn("SNR", rep_lossy)

    def test_directory_bit15_flag_and_rom_payload(self):
        exact_pcm = bytes([0x90, 0xB0, 0xB0, 0xB0])  # codes 5, 6, 0, 0 -> bytes 56 00
        lossy_pcm = bytes([0x83, 0x86, 0x89])        # stays PCM in exact mode
        song = dac_song({0x81: Sample(exact_pcm, 12), 0x82: Sample(lossy_pcm, 6)})
        layout, pages = sample_banks([song], dpcm="exact")
        bank1, addr1 = layout[exact_pcm]
        bank2, addr2 = layout[lossy_pcm]
        self.assertLess(addr1, PAGE)      # bit 15 clear = DPCM
        self.assertGreaterEqual(addr2, PAGE)  # bit 15 set = PCM

        rom = cartridge(FRONT, PROGRAM, [song], dpcm="exact")
        # Read directory records from song bank (bank 4 = 0x20000)
        _, config = music_page(song, prepare(song), 4, layout)
        dir_ptr = unpack_from("<H", config, 7)[0] - PAGE
        r1 = unpack_from("<BHHB", rom, 4 * PAGE + dir_ptr)
        r2 = unpack_from("<BHHB", rom, 4 * PAGE + dir_ptr + 6)
        self.assertEqual(r1, (bank1, addr1, 2, 12))
        self.assertEqual(r2, (bank2, addr2, 3, 6))
        # Verify ROM bytes at bank1 / (addr1 | 8000h)
        off1 = bank1 * PAGE + addr1
        self.assertEqual(rom[off1:off1 + 2], b"\x56\x00")
        off2 = bank2 * PAGE + (addr2 - PAGE)
        self.assertEqual(rom[off2:off2 + 3], lossy_pcm)

    def test_check_pcm_handles_deduplicated_pcm_and_dpcm_at_same_address(self):
        # 81h encodes losslessly to DPCM 56h; 82h is raw PCM 56h.
        # sample_banks deduplicates their identical stored byte at the same ROM address.
        dpcm_raw = bytes.fromhex("90 B0")
        pcm_raw = bytes.fromhex("56")
        song = dac_song({0x81: Sample(dpcm_raw, 12), 0x82: Sample(pcm_raw, 12)})
        locs, pages = sample_banks([song], dpcm="exact")
        self.assertEqual(len(pages), 1)
        self.assertEqual(bytes(pages[0]), b"\x56")
        self.assertEqual(locs[dpcm_raw][0], locs[pcm_raw][0])
        self.assertLess(locs[dpcm_raw][1], PAGE)
        self.assertGreaterEqual(locs[pcm_raw][1], PAGE)
        start = locs[dpcm_raw][0] * PAGE + locs[dpcm_raw][1]
        self.assertEqual(start, locs[pcm_raw][0] * PAGE + (locs[pcm_raw][1] - PAGE))

        events = [{"frame": 0, "note": 0x81}, {"frame": 2, "note": 0x82}]
        chips = Chips()
        chips.write(0, 0x2B, 0x80)
        chips.write(0, 0x2A, 0x90, 1000, start)
        chips.write(0, 0x2A, 0xB0, 1291, start)
        chips.write(2, 0x2A, 0x56, 2 * period(False) + 1000, start)
        self.assertEqual(check_pcm(song, locs, chips, events, False, 5, report=False), 0)

        # Playing PCM bytes when DPCM was expected must still fail.
        wrong = Chips()
        wrong.write(0, 0x2B, 0x80)
        wrong.write(0, 0x2A, 0x56, 1000, start)
        wrong.write(2, 0x2A, 0x56, 2 * period(False) + 1000, start)
        with self.assertRaisesRegex(AssertionError, "Incorrect PCM byte"):
            check_pcm(song, locs, wrong, events, False, 5, report=False)


def _chips_dir():
    raw = os.environ.get("CHIPS")
    if raw:
        path = Path(raw)
        if (path / "z80.h").is_file():
            return path
    return None


@unittest.skipUnless(_chips_dir() is not None, "Set CHIPS to a directory containing z80.h")
class DpcmZ80TraceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = TemporaryDirectory(prefix="opensmps-dpcm-z80-")
        cls.work = Path(cls._tmp.name)
        cls.trace = build_trace(_chips_dir(), cls.work)
        cls.front = assemble(False)
        cls.driver = assemble()

    @classmethod
    def tearDownClass(cls):
        cls._tmp.cleanup()

    def _run_song(self, song, frames, pal, *, dpcm="exact", fade=None):
        rom = self.work / "test.bin"
        rom.write_bytes(cartridge(self.front, self.driver, [song], autoplay=0, dpcm=dpcm))
        locations, _ = sample_banks([song], dpcm=dpcm)
        chips, _, _ = simulate(self.trace, rom, 1, frames, pal, fade=fade)
        return chips, locations

    def test_z80_dpcm_walk_writes_match_fixture_exactly(self):
        writes = (FIXTURES / "dpcm-walk.writes").read_bytes()
        bank = Bank()
        header(bank, None, [("drum", 0, 0)], [], 1, 0)
        bank.label("drum")
        bank.db(0x81, 127, 0x80, 127, 0xF2)
        song = Song("dpcm-walk", bank.resolve(), samples={0x81: Sample(writes, 12)})
        for pal in (False, True):
            with self.subTest(pal=pal):
                chips, locs = self._run_song(song, 80, pal, dpcm="exact")
                self.assertLess(locs[writes][1], PAGE)
                self.assertEqual(bytes(chips.dac), writes)

    def test_z80_retrigger_cutting_off_b0_resets_accumulator_to_80h(self):
        # 90 B0 B0 B0 ... encodes as 56 00 00 ...; a retrigger while held at B0h
        # must write 90h (80h + 10h), never C0h (B0h + 10h).
        hold_a = bytes([0x90] + [0xB0] * 1999)
        hold_b = bytes([0x90] + [0xB0] * 1997 + [0xB0, 0xB1])  # distinct sample, also 90 B0 ...
        bank = Bank()
        header(bank, None, [("drum", 0, 0)], [], 1, 0)
        bank.label("drum")
        bank.db(0x81, 4, 0x82, 4, 0x81, 4, 0x80, 20, 0xF2)
        song = Song("retrigger-b0", bank.resolve(),
                    samples={0x81: Sample(hold_a, 12), 0x82: Sample(hold_b, 12)})
        for pal in (False, True):
            with self.subTest(pal=pal):
                chips, locs = self._run_song(song, 25, pal, dpcm="exact")
                self.assertLess(locs[hold_a][1], PAGE)
                self.assertLess(locs[hold_b][1], PAGE)
                start_a = locs[hold_a][0] * PAGE + locs[hold_a][1]
                start_b = locs[hold_b][0] * PAGE + locs[hold_b][1]
                # Find each hit start in the address trace (byte 0, first nibble).
                hit_first_values = []
                for i, addr in enumerate(chips.addresses):
                    if addr in (start_a, start_b) and (i == 0 or chips.addresses[i - 1] != addr):
                        hit_first_values.append(chips.dac[i])
                self.assertEqual(hit_first_values, [0x90, 0x90, 0x90])
                self.assertNotIn(0xC0, chips.dac)

    def test_z80_pal_double_hit_dpcm_and_mixed_formats(self):
        # Updates 5 and 6 share PAL frame 5 (DacPrime). Verify DPCM->DPCM,
        # PCM->DPCM, and DPCM->PCM all play both hits in order with exact bytes.
        dpcm_a = bytes([0x90] + [0xB0] * 199)       # exact DPCM (starts 90h, holds B0h)
        dpcm_b = bytes([0x90] + [0xA0] * 63)        # exact DPCM (starts 90h, holds A0h)
        pcm_a = bytes((i * 17 + 3) & 255 for i in range(200))   # non-exact -> stays PCM in exact mode
        pcm_b = bytes((i * 23 + 5) & 255 for i in range(64))    # non-exact -> stays PCM in exact mode
        bank = Bank()
        header(bank, None, [("drum", 0, 0)], [], 1, 0)
        bank.label("drum")
        bank.db(0x80, 5, 0x81, 1, 0x82, 1, 0x80, 40, 0xF2)
        events = [{"frame": 5, "note": 0x81}, {"frame": 6, "note": 0x82}]
        pairs = [("dpcm-dpcm", dpcm_a, dpcm_b), ("pcm-dpcm", pcm_a, dpcm_b), ("dpcm-pcm", dpcm_a, pcm_b)]
        for label, s1, s2 in pairs:
            with self.subTest(pair=label):
                song = Song(label, bank.resolve(), samples={0x81: Sample(s1, 12), 0x82: Sample(s2, 12)})
                chips, locs = self._run_song(song, 15, True, dpcm="exact")
                self.assertEqual(check_pcm(song, locs, chips, events, True, 12, report=False), 0)
                self.assertTrue(bytes(chips.dac).endswith(s2))
                if label == "dpcm-dpcm":
                    self.assertNotIn(0xC0, chips.dac)

    def test_z80_fade_dac_cut_and_rest_continuation(self):
        # 80h rest lets a running DPCM sample continue to the end; FADE_DAC_CUT
        # (24 fade steps = 72 updates after fade start) stops DPCM cleanly.
        sample = bytes([0x90] + [0xB0] * 19999)  # exact DPCM (>1.5s at rate 12)
        bank = Bank()
        header(bank, None, [("dac", 0, 0)], [], 1, 0)
        bank.label("dac")
        bank.db(0x81, 10, 0x80, 127, 0x80, 127, 0xF2)
        song = Song("rest-fade", bank.resolve(), samples={0x81: Sample(sample, 12)})
        # Without fade: sample plays continuously across 80h rests and reaches end.
        chips_full, locs = self._run_song(song, 120, False, dpcm="exact")
        self.assertLess(locs[sample][1], PAGE)
        self.assertEqual(bytes(chips_full.dac), sample)
        # With fade starting at frame 5: FADE_DAC_CUT stops DAC around frame 77.
        chips_fade, _ = self._run_song(song, 120, False, dpcm="exact", fade=5)
        self.assertGreater(len(chips_fade.dac), 5000)
        self.assertLess(len(chips_fade.dac), len(sample))
        last_frame = chips_fade.times[-1] // period(False)
        self.assertLessEqual(last_frame, 79)

    def test_z80_short_dpcm_lengths_across_rate_boundaries(self):
        # Verify 1..5 DPCM ROM bytes (2..10 samples) across pair-loop and
        # slow-poll rate boundaries (01h, 1Ah, 1Bh, 00h).
        bank = Bank()
        header(bank, None, [("drum", 0, 0)], [], 1, 0)
        bank.label("drum")
        bank.db(0x81, 127, 0xF2)
        songs = []
        for rate in (0x01, 0x1A, 0x1B, 0x00):
            for rom_n in (1, 2, 3, 4, 5):
                raw = bytes((i * 53 + rate * 7) & 255 for i in range(rom_n * 2))
                songs.append(Song(f"short-{rate:02X}-{rom_n}", bank.resolve(),
                                  samples={0x81: Sample(raw, rate)}))
        rom = self.work / "short.bin"
        rom.write_bytes(cartridge(self.front, self.driver, songs, autoplay=0, dpcm="all"))
        locs, _ = sample_banks(songs, dpcm="all")
        for idx, song in enumerate(songs, 1):
            sample = song.samples[0x81]
            expected = decode(encode_dpcm(sample.pcm))
            sbank, soff = locs[sample.pcm]
            start = sbank * PAGE + soff
            chips, _, _ = simulate(self.trace, rom, idx, 8, False)
            self.assertEqual(bytes(chips.dac), expected)
            self.assertEqual(list(chips.addresses), [start + (i >> 1) for i in range(len(expected))])

    def test_z80_deduplicated_pcm_and_dpcm_share_rom_bytes(self):
        # 81h is DPCM (90 B0 -> 56h) and 82h is raw PCM (56h), sharing one ROM byte.
        dpcm_raw = bytes.fromhex("90 B0")
        pcm_raw = bytes.fromhex("56")
        bank = Bank()
        header(bank, None, [("drum", 0, 0)], [], 1, 0)
        bank.label("drum")
        bank.db(0x81, 3, 0x82, 3, 0x81, 3, 0x80, 10, 0xF2)
        song = Song("dedup-mixed", bank.resolve(),
                    samples={0x81: Sample(dpcm_raw, 12), 0x82: Sample(pcm_raw, 12)})
        events = [{"frame": 0, "note": 0x81}, {"frame": 3, "note": 0x82}, {"frame": 6, "note": 0x81}]
        for pal in (False, True):
            with self.subTest(pal=pal):
                chips, locs = self._run_song(song, 15, pal, dpcm="exact")
                self.assertEqual(locs[dpcm_raw][0], locs[pcm_raw][0])
                self.assertLess(locs[dpcm_raw][1], PAGE)
                self.assertGreaterEqual(locs[pcm_raw][1], PAGE)
                self.assertEqual(check_pcm(song, locs, chips, events, pal, 12, report=False), 0)
                self.assertEqual(bytes(chips.dac), bytes.fromhex("90 B0 56 90 B0"))

    def test_z80_fade_acceptance_completion_and_psg_latches(self):
        # Verify fade acceptance update, completion frame, faded PSG state,
        # and PCM-vs-DPCM PSG latch sequence across fade frames 1..12 on both
        # groove-loop and patch_changes in NTSC and PAL.
        groove = read_native(FIXTURES / "groove-loop.native.smps.json")
        patch_path = self.work / "patch_changes_fade.smps.json"
        patch_path.write_text(json.dumps(chord_project(chords=24)), encoding="utf-8")
        patches = read_native(patch_path)
        cases = [("groove-loop", groove, 4), ("patch_changes", patches, 2)]
        total_updates = 260
        for name, song, passes in cases:
            music = prepare(song, passes)
            _, raw_psg_ref, _, _, _ = reference(song, music, total_updates + 5)
            roms = {}
            for mode in ("off", "all"):
                enc = encode_samples([song], mode)
                rom = self.work / f"fade-{name}-{mode}.bin"
                rom.write_bytes(cartridge(self.front, self.driver, [song],
                                          autoplay=0, passes=passes, dpcm=mode, encoded=enc))
                roms[mode] = rom
            for pal in (False, True):
                _, base_psg, base_fm = simulate(self.trace, roms["off"], 1, total_updates, pal)
                for fade in range(1, 13):
                    with self.subTest(song=name, pal=pal, fade=fade):
                        exp_psg, u_accept, end_frame = fade_psg_reference(
                            raw_psg_ref, fade, pal, len(base_psg)
                        )
                        u_step1 = u_accept + 2
                        step1_frame = u_step1 - u_step1 // 6 if pal else u_step1
                        writes_by_mode = {}
                        for mode in ("off", "all"):
                            chips, psg, fm = simulate(
                                self.trace, roms[mode], 1, total_updates, pal, fade
                            )
                            self.assertEqual(psg, exp_psg)
                            first_fm_diff = next(
                                f for f in range(len(fm)) if fm[f] != base_fm[f]
                            )
                            self.assertEqual(first_fm_diff, step1_frame)
                            self.assertTrue(fm[end_frame - 1] or any(psg[end_frame - 1]))
                            self.assertEqual(fm[end_frame], {})
                            self.assertEqual(psg[end_frame], (None, None, None, None))
                            writes_by_mode[mode] = chips.psg.writes
                        self.assertEqual(writes_by_mode["off"], writes_by_mode["all"])

    def test_z80_dpcm_bank_end_under_chords(self):
        # Two distinct 16 KiB DPCM blobs share one 32 KiB bank so the second
        # ends on FFFFh (DacEnd == 0000h). Play the second at rate 0Ah under
        # five changing FM patches so DpcmLong and DpcmCatchUp are exercised
        # at the bank boundary.
        filler = bytes((i * 19 ^ i >> 3) & 255 for i in range(PAGE))
        target = bytes((i * 29 ^ i >> 2 ^ 0x55) & 255 for i in range(PAGE))
        path = self.work / "dpcm-bank-end.smps.json"
        path.write_text(json.dumps(chord_project(5, 6, 30, tone=(target, 0x0A))), encoding="utf-8")
        base = read_native(path)
        s1 = replace(base, name="filler", samples={0x81: Sample(filler, 0x0A)})
        s2 = replace(base, name="bank-end", samples={0x81: Sample(target, 0x0A)})
        enc = encode_samples([s1, s2], "all")
        locs, _ = sample_banks([s1, s2], dpcm="all", encoded=enc)
        bank, off = locs[target]
        self.assertEqual(off, PAGE // 2)  # ends on FFFFh
        rom = self.work / "dpcm-bank-end.bin"
        rom.write_bytes(cartridge(self.front, self.driver, [s1, s2], autoplay=0, dpcm="all", encoded=enc))
        expected = decode(enc[target].data)
        start = bank * PAGE + off
        chips, _, _ = simulate(self.trace, rom, 2, 165, True)
        self.assertEqual(bytes(chips.dac), expected)
        self.assertEqual(list(chips.addresses), [start + (i >> 1) for i in range(len(expected))])

    def test_z80_dpcm_bank_end_drain_guard_taken(self):
        # A 256-ROM-byte (512-sample) DPCM sample ending on FFFFh under five
        # changing FM patches reaches DpcmTail with a full ring and actually
        # takes the DpcmTailGuard -> DpcmSecond branch, decoding cleanly while
        # keeping YM writes >= 90 T apart.
        root = Path(__file__).resolve().parents[1]
        lst_path = self.work / "guard.lst"
        p_path = self.work / "guard.p"
        subprocess.run(
            [tools_dir() / "asl", "-cpu", "z80", "-q", "-U", "-gnuerrors", "-L",
             "-olist", str(lst_path), "-o", str(p_path), str(root / "driver/opensmps.asm")],
            check=True,
        )
        lst = lst_path.read_text(encoding="utf-8", errors="replace")
        guard_pc = int(re.search(r"\bDpcmTailGuard\s+:\s+([0-9A-Fa-f]+)\s+C\b", lst).group(1), 16)
        second_pc = int(re.search(r"\bDpcmSecond\s+:\s+([0-9A-Fa-f]+)\s+C\b", lst).group(1), 16)

        src = (root / "tests/chip_trace.c").read_text(encoding="utf-8")
        inst = src.replace(
            "z80_t cpu;",
            "z80_t cpu; uint16_t prev_m1 = 0; unsigned guard_taken = 0;",
        ).replace(
            "pins = z80_tick(&cpu, pins);",
            f"pins = z80_tick(&cpu, pins);\n"
            f"if ((pins & (Z80_M1 | Z80_MREQ | Z80_RD)) == (Z80_M1 | Z80_MREQ | Z80_RD)) {{\n"
            f"    uint16_t cur_m1 = Z80_GET_ADDR(pins);\n"
            f"    if (cur_m1 != prev_m1) {{\n"
            f"        if (prev_m1 == 0x{guard_pc:04X} && cur_m1 == 0x{second_pc:04X}) ++guard_taken;\n"
            f"        prev_m1 = cur_m1;\n"
            f"    }}\n"
            f"}}",
        ).replace(
            'fprintf(stderr, "%d/%d interrupts',
            'fprintf(stderr, "GUARD_TAKEN=%u ", guard_taken); fprintf(stderr, "%d/%d interrupts',
        )
        c_path = self.work / "guard_trace.c"
        exe_path = self.work / "guard_trace"
        c_path.write_text(inst, encoding="utf-8")
        subprocess.run(
            ["cc", "-O2", f"-I{_chips_dir()}", str(c_path), "-o", str(exe_path)],
            check=True,
        )

        # Pack 16384 + 16128 + 256 = 32768 DPCM bytes into one bank so target ends on FFFFh.
        fill1 = bytes((i * 19 ^ i >> 3) & 255 for i in range(PAGE))
        fill2 = bytes((i * 23 ^ i >> 2 ^ 0xA5) & 255 for i in range(PAGE - 512))
        target = bytes((i * 29 ^ i >> 1 ^ 0x55) & 255 for i in range(512))
        path = self.work / "dpcm-guard.smps.json"
        path.write_text(json.dumps(chord_project(5, 6, 16, tone=(target, 0x0A))), encoding="utf-8")
        base = read_native(path)
        s1 = replace(base, name="fill1", samples={0x81: Sample(fill1, 0x0A)})
        s2 = replace(base, name="fill2", samples={0x81: Sample(fill2, 0x0A)})
        s3 = replace(base, name="guard-256", samples={0x81: Sample(target, 0x0A)})
        enc = encode_samples([s1, s2, s3], "all")
        locs, _ = sample_banks([s1, s2, s3], dpcm="all", encoded=enc)
        bank, off = locs[target]
        self.assertEqual(off, PAGE - 256)  # 7F00h..7FFFh -> FFFFh
        rom = self.work / "dpcm-guard.bin"
        rom.write_bytes(cartridge(self.front, self.driver, [s1, s2, s3],
                                  autoplay=0, dpcm="all", encoded=enc))
        expected = decode(enc[target].data)
        start = bank * PAGE + off
        proc = subprocess.run(
            [str(exe_path), str(rom), "3", "20", "1"],
            capture_output=True, text=True, check=True,
        )
        m = re.search(r"GUARD_TAKEN=(\d+)", proc.stderr)
        self.assertIsNotNone(m, proc.stderr)
        self.assertGreater(int(m.group(1)), 0, "Expected DpcmTailGuard -> DpcmSecond branch to be taken")
        chips, _, _ = simulate(self.trace, rom, 3, 20, True)
        self.assertEqual(bytes(chips.dac), expected)
        self.assertEqual(list(chips.addresses), [start + (i >> 1) for i in range(len(expected))])

    def test_fade_sweep_accepts_a_rest_just_before_completion(self):
        # Chord 17 covers updates 204-215, so the song rests right before a
        # fade from frame 1 completes at frame 216. That silence is the
        # music, not an early fade.
        path = self.work / "rest-before-fade.smps.json"
        path.write_text(json.dumps(chord_project(chords=24, drums=False, rest_chords={17})),
                        encoding="utf-8")
        song = read_native(path)
        for pal in (False, True):
            with self.subTest(pal=pal):
                rom = self.work / "rest-before-fade.bin"
                rom.write_bytes(cartridge(self.front, self.driver, [song], autoplay=0, passes=2))
                locations, _ = sample_banks([song])
                self.assertEqual(conformance_check(song, 1, locations, self.trace, rom, pal, 2,
                                                   fade_sweep=True), 0)


if __name__ == "__main__":
    unittest.main()
