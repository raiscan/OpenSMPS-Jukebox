# SPDX-License-Identifier: MIT
"""The host and package contract. Does not require Deck, Java or a retail ROM."""

import base64
from dataclasses import replace
from hashlib import sha256
import json
from pathlib import Path
from struct import iter_unpack, pack, unpack_from
import tempfile
import unittest
from zipfile import ZipFile

from standalone.image import cartridge, music_page, sample_banks, title, DRIVER, MANIFEST, PAGE
from standalone.music import prepare, word
from standalone.package import MusicError, Sample, Song, check_envelope, read_native, read_package


FIXTURE = Path(__file__).parent / "fixtures" / "groove-loop.native.smps.json"
FRONT = bytes(256) + b"SEGA" + bytes(252)
PROGRAM = bytes.fromhex("F3 76")


def dac(stream="F2", tempo=0):
    return Song("Test", pack("<HBBBBHBB", 0, 1, 0, 1, tempo, 10, 0, 0) + bytes.fromhex(stream))


def events(music):
    return list(iter_unpack(">HHBBBB", music.score[8:]))


class BankTests(unittest.TestCase):
    def test_native_loop_and_fractional_tempo(self):
        song = read_native(FIXTURE)
        result = prepare(song, passes=4)
        self.assertTrue(result.loops)
        self.assertEqual(song.data, result.bank)
        self.assertEqual(unpack_from(">4H", result.score), (2, 0, 4 * 228, 1918))
        starts = [e[0] for e in events(result) if e[5] == 10]
        self.assertEqual(starts[::22], [0, 479, 959, 1438])
        self.assertEqual({e[5] for e in events(result)}, {0, 1, 2, 3, 4, 6, 7, 9, 10})

    def test_absolute_bank_call_before_header_with_external_voice(self):
        # A two-tick tie lives at 8000, the song header at 8003. The call
        # follows a C4. The global patch and the hold must survive relocation.
        bank = bytes.fromhex("E7 02 F9 00 00 02 00 01 00 11 80 00 00 12 80 00 00 "
                             "F2 EF 00 FF 00 80 B1 03 F8 00 80 F2")
        song = Song("Early call", bank, base=0x8000, header=3, global_voices=bytes(25))
        music = prepare(song)
        self.assertEqual(music.tempo, 128)
        self.assertEqual(word(music.bank, 0), len(bank))
        self.assertEqual(word(music.bank, 10), 0x12)
        self.assertEqual(word(music.bank, 26), 14)
        self.assertEqual(events(music), [(0, 9, 72, 0, 60, 0)])
        rebuilt = prepare(Song("Normalised", music.bank, voice_count=1))
        self.assertEqual(rebuilt, music)

    def test_bounds_and_control_flow(self):
        for stream, reason in (
            ("F6 0A 00", "Untimed"), ("F6 01 00", "Overlapping"),
            ("F7 00 02 00 80", "leaves"), ("F8 0A 00", "nested"),
            ("F9", "without a call"), ("F8 01", "Truncated"),
            ("80 01 F6 0B 00", "Overlapping"), ("F7 00 00 0A 00", "non-zero"),
            ("81 01 F2", "Missing sample"), ("EE 22 08 F2", "Unsupported command"),
            ("80 01", "exceeds"), ("F7 08 01 0A 00", "loop index"),
        ):
            with self.subTest(stream=stream), self.assertRaisesRegex(MusicError, reason):
                prepare(dac(stream))

    def test_missing_voice_and_envelope(self):
        bank = bytes.fromhex("00 00 02 00 01 00 0E 00 00 00 0F 00 00 00 F2 EF 01 B1 03 F2")
        with self.assertRaisesRegex(MusicError, "voice 1"):
            prepare(Song("External", bank))
        with self.assertRaisesRegex(MusicError, "envelope"):
            prepare(replace(read_native(FIXTURE), volume={}))

    def test_envelope_programs(self):
        for data in ("00 01 02 80", "00 01 02 82 01", "0F 81", "00 83"):
            check_envelope(bytes.fromhex(data), False)
        check_envelope(bytes.fromhex("FF FE 84 01 00 80"), True)

    def test_retail_envelope_levels_above_0f(self):
        # Stock S3K PSG envelopes reach 40h. Sums from 10h silence the channel
        # and the driver handles larger values as the retail driver does.
        for data in ("30 20 10 00 00 00 00 00 08 10 20 30 81",
                     "10 20 30 40 30 20 10 00 80", "7F 83"):
            with self.subTest(data=data):
                check_envelope(bytes.fromhex(data), False)
        for data in ("00", "80", "00 82 01", "00 82", "00 82 07", "00 FF 81"):
            with self.subTest(data=data), self.assertRaises(MusicError):
                check_envelope(bytes.fromhex(data), False)

    def test_counted_loop_exits_and_uses_the_last_duration(self):
        song = replace(dac("81 03 82 F7 00 03 0A 00 F2", tempo=128),
                       samples={129: Sample(b"x", 1), 130: Sample(b"y", 2)})
        self.assertEqual([e[0] for e in events(prepare(song))], [0, 6, 12, 18, 24, 30])

    def test_change_tempo_and_divider_without_rewriting_the_stream(self):
        song = replace(dac("81 04 FF 00 80 FF 04 03 81 01 81 01 F2"),
                       samples={129: Sample(b"x", 12)})
        music = prepare(song)
        self.assertEqual(music.bank, song.data)
        self.assertEqual([e[0] for e in events(music)], [0, 4, 9])
        self.assertEqual(unpack_from(">H", music.score, 6), (15,))

    def test_zero_duration_counter_wraps_on_delay_frame(self):
        song = replace(dac("81 00 81 00 F2", tempo=128), samples={129: Sample(b"x", 12)})
        music = prepare(song)
        self.assertEqual([e[0] for e in events(music)], [0, 1])
        self.assertEqual(unpack_from(">H", music.score, 6), (512,))

    def test_protect_the_driver_from_unsupported_commands(self):
        for stream in ("FF 01 01 F2", "FF 03 00 00 AA F2", "FF 05 00 00 00 00 F2",
                       "FF 06 01 03 F2", "FF 04", "FF", "FE 01 02 03 04 F2"):
            with self.subTest(stream=stream), self.assertRaises(MusicError):
                prepare(dac(stream))

    def test_empty_or_oversized_header(self):
        for bank in (b"", bytes(5), b"\0\0\7\0\1\0", b"\0\0\6\3\1\0"):
            with self.subTest(bank=bank), self.assertRaises(MusicError):
                prepare(Song("Invalid", bank))


class CartridgeTests(unittest.TestCase):
    def test_manifest_mailbox_score_and_checksum(self):
        song = read_native(FIXTURE)
        rom = cartridge(FRONT, PROGRAM, [dac(), song], autoplay=1)
        self.assertEqual(rom[DRIVER:DRIVER+8192], PROGRAM.ljust(8192, b"\0"))
        self.assertEqual(unpack_from(">4sHHH", rom, MANIFEST), (b"OSDJ", 3, 2, 1))
        _, slot, writes, count, score = unpack_from(">32sB3xIH2xI", rom, MANIFEST + 64)
        self.assertEqual((slot, count), (1, 9))
        pairs = [unpack_from(">HH", rom, writes + i*4) for i in range(count)]
        self.assertEqual([p[0] for p in pairs], list(range(0x1FF2, 0x1FFB)))
        bank, ptr, vol, mod, samples = unpack_from("<BHHHH", bytes(p[1] for p in pairs))
        self.assertEqual((bank, ptr, mod), (5, 0x8000, 0))
        self.assertEqual(rom[5*PAGE:5*PAGE + len(song.data)], song.data)
        self.assertEqual(word(rom, 4*PAGE + vol), vol + 8)
        for n, sample in song.samples.items():
            group, start, length, rate = unpack_from("<BHHB", rom, 4*PAGE + samples + 6*(n - 129))
            self.assertEqual(group, 6)
            base = 5*PAGE + start
            self.assertEqual((rom[base:base+length], rate), (sample.pcm, sample.rate))
        music = prepare(song)
        self.assertEqual(rom[score:score+len(music.score)], music.score)
        self.assertEqual(unpack_from(">I", rom, 0x1A4)[0], len(rom) - 1)
        self.assertEqual(unpack_from(">H", rom, 0x18E)[0],
                         sum(w for w, in iter_unpack(">H", rom[512:])) & 0xFFFF)
        self.assertEqual(len(rom) & (len(rom) - 1), 0)
        self.assertIn(b"Permission is hereby granted", rom[0x1A000:0x20000])
        self.assertNotIn(b"Private build", rom)
        marked = cartridge(FRONT, PROGRAM, [replace(song, rom_derived=True)])
        self.assertIn(b"Private build", marked[0x1A000:0x20000])

    def test_drum_packing_is_deterministic_and_rates_share_data(self):
        hits = {129: Sample(bytes(PAGE - 1), 0), 140: Sample(b"x", 2),
                150: Sample(b"x", 4), 152: Sample(b"more", 1)}
        song = replace(dac(), samples=hits)
        layout, pages = sample_banks([song])
        self.assertEqual(list(map(len, pages)), [PAGE, 4])
        self.assertEqual(layout[b"x"], (5, 0xFFFF))
        data, config = music_page(song, prepare(song), 4, layout)
        table = word(config, 7) - PAGE
        self.assertEqual(data[table + 6:table + 12], bytes(6))
        first, second = table + 6*(140-129), table + 6*(150-129)
        self.assertEqual(data[first:first+5], data[second:second+5])
        self.assertEqual((data[first+5], data[second+5]), (2, 4))
        reversed_hits = dict(reversed(list(hits.items())))
        self.assertEqual(cartridge(FRONT, PROGRAM, [song]),
                         cartridge(FRONT, PROGRAM, [replace(song, samples=reversed_hits)]))

    def test_image_and_directory_limits(self):
        for args in ((FRONT, PROGRAM, []), (FRONT, PROGRAM, [dac()] * 100),
                     (FRONT, PROGRAM, [dac()], 1), (FRONT, bytes(8193), [dac()]),
                     (FRONT, bytes(0x1FF0) + b"x", [dac()]), (b"", PROGRAM, [dac()])):
            with self.assertRaises(MusicError):
                cartridge(*args)
        full = replace(dac(), data=dac().data.ljust(PAGE, b"\0"), volume={1: b"\0\x81"})
        with self.assertRaisesRegex(MusicError, "32 KiB"):
            cartridge(FRONT, PROGRAM, [full])

    def test_screen_title(self):
        self.assertEqual(title("Café\nMoon"), b"Cafe Moon")
        self.assertEqual(len(title("I" * 40)), 32)


class PackageTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "test.smps.zip"

    def test_check_digest_without_extracting(self):
        with ZipFile(self.path, "w") as z:
            z.writestr("track.bin", dac().data)
            z.writestr("manifest.json", json.dumps({
                "schemaVersion": 1, "mode": "S3K", "bankBase": 0,
                "track": {"path": "track.bin", "sha256": "wrong"},
            }))
        with self.assertRaisesRegex(MusicError, "damaged asset"):
            read_package(self.path)

    def test_embedded_portable_bank(self):
        track = dac("89 06 F2").data
        for dependent in (False, True):
            with ZipFile(self.path, "w") as z:
                def put(path, data):
                    z.writestr(path, data)
                    return dict(path=path, sha256=sha256(data).hexdigest())

                bank = put("track.bin", track)
                z.writestr("manifest.json", json.dumps({
                    "schemaVersion": 4, "profile": "portable", "driver": "s3k",
                    "package": {"name": "Sparse"}, "driverOptions": {},
                    "requires": {"stockAssets": dependent},
                    "provenance": {"containsRomDerivedData": False},
                    "bank": dict(bank, form="embedded", fills=[], assembledSha256=bank["sha256"],
                                 base=0, headerOffset=0, localVoiceCount=0),
                    "assets": [dict(put("hit", b"abc"), key="kick", kind="DAC_SAMPLE")],
                    "envelopeBindings": [],
                    "dacBindings": [{"note": 137, "asset": "kick", "rate": 8}],
                }))
            if dependent:
                with self.assertRaisesRegex(MusicError, "no dependencies"):
                    read_package(self.path)
            else:
                self.assertEqual(read_package(self.path).samples, {137: Sample(b"abc", 8)})

    def test_portable_global_voice_moves_to_the_song_bank(self):
        # Header, two channel entries, a stopped DAC and one FM note.
        track = bytes.fromhex("00 00 02 00 01 00 0E 80 00 00 0F 80 00 00 F2 EF 00 B1 04 F2")
        for size in (25, 24, 50):
            patch = bytes(range(size))
            digest = sha256(track).hexdigest()
            with ZipFile(self.path, "w") as z:
                z.writestr("track.bin", track)
                z.writestr("global.bin", patch)
                z.writestr("manifest.json", json.dumps({
                    "schemaVersion": 4, "profile": "portable", "driver": "s3k",
                    "package": {"name": "Chime"}, "driverOptions": {},
                    "requires": {"stockAssets": False},
                    "bank": {"path": "track.bin", "sha256": digest, "assembledSha256": digest,
                             "base": 32768, "headerOffset": 0, "localVoiceCount": 0,
                             "form": "embedded", "fills": []},
                    "globalVoices": {"path": "global.bin", "sha256": sha256(patch).hexdigest(),
                                     "voices": ["fm/0"]},
                    "assets": [{"key": "fm/0", "kind": "FM_VOICE"}],
                    "envelopeBindings": [], "dacBindings": [],
                }))
            if size != 25:
                with self.assertRaisesRegex(MusicError, "Invalid global voice bank"):
                    read_package(self.path)
            else:
                bank = prepare(read_package(self.path)).bank
                self.assertEqual(word(bank, 0), len(track))
                self.assertEqual(bank[len(track):], patch)
                self.assertEqual(word(bank, 10), 15)

    def test_native_corruption(self):
        source = json.loads(FIXTURE.read_text())
        source["nativeProgram"]["bankBase64"] = base64.b64encode(b"x").decode() + "!"
        self.path.write_text(json.dumps(source))
        with self.assertRaises(MusicError):
            read_native(self.path)
