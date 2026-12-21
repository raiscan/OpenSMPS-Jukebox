# SPDX-License-Identifier: MIT
"""Unit tests for 4-bit DPCM encoding, decoding and cartridge builder modes."""

from dataclasses import replace
from itertools import product
from math import isinf
from pathlib import Path
from struct import pack, unpack_from
import unittest

from standalone.build import format_sample_report
from standalone.dpcm import STEPS, choose_encoding, decode, encode_dpcm, encode_exact, snr_db
from standalone.image import PAGE, cartridge, encode_samples, music_page, sample_banks
from standalone.music import prepare
from standalone.package import Sample, Song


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


if __name__ == "__main__":
    unittest.main()
