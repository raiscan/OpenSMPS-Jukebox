# SPDX-License-Identifier: MIT
"""Cartridge layout for the OpenSMPS build of the jukebox (see spec/host.md)."""

from pathlib import Path
from struct import iter_unpack, pack, pack_into
import unicodedata

from .dpcm import MODES, choose_encoding
from .music import prepare
from .package import MusicError


PAGE = 0x8000
MANIFEST = 0x10000
DRIVER = 0x18000
FIRST_BANK = 4
MAX_SIZE = 4 * 1024 * 1024


def title(name):
    text = unicodedata.normalize("NFKD", name).encode("ascii", "ignore")
    return bytes(c if 32 <= c <= 126 else 32 for c in text).strip()[:32] or b"Untitled"


def encode_samples(songs, dpcm="exact"):
    """Encode every distinct sample PCM once according to dpcm mode."""
    if dpcm not in MODES:
        raise MusicError(f"Unsupported DPCM mode {dpcm!r}; choose exact, all or off")
    raw = sorted({sample.pcm for s in songs for sample in s.samples.values()},
                 key=lambda pcm: (-len(pcm), pcm))
    encoded = {}
    for pcm in raw:
        if not 0 < len(pcm) <= PAGE:
            raise MusicError("Each DAC sample must fit in one 32 KiB bank")
        encoded[pcm] = choose_encoding(pcm, dpcm)
    return encoded


def sample_banks(songs, dpcm="exact", *, encoded=None):
    """First fit, longest first. Hits at different rates can share sample data.

    Returns (locations, pages) where locations[pcm] = (bank, address). Bit 15
    of address is 1 (8000h..FFFFh) for 8-bit PCM and 0 (0000h..7FFFh) for
    4-bit DPCM (window address = address | 8000h).
    """
    if encoded is None:
        encoded = encode_samples(songs, dpcm)
    blobs = sorted({item.data for item in encoded.values()},
                   key=lambda blob: (-len(blob), blob))
    placed, pages = {}, []
    for blob in blobs:
        if not 0 < len(blob) <= PAGE:
            raise MusicError("Each DAC sample must fit in one 32 KiB bank")
        bank = next((i for i, page in enumerate(pages) if len(page) + len(blob) <= PAGE),
                    len(pages))
        if bank == len(pages):
            if FIRST_BANK + len(songs) + bank >= MAX_SIZE // PAGE:
                raise MusicError("Songs and samples exceed a 4 MiB cartridge")
            pages.append(bytearray())
        placed[blob] = (FIRST_BANK + len(songs) + bank, len(pages[bank]))
        pages[bank].extend(blob)
    locations = {}
    for pcm, item in encoded.items():
        bank, offset = placed[item.data]
        locations[pcm] = (bank, offset if item.dpcm else PAGE + offset)
    return locations, pages


def music_page(song, music, bank, samples):
    data = bytearray(music.bank)

    def reserve(size):
        pointer = len(data)
        if pointer + size > PAGE:
            raise MusicError(f"{song.name}: music and directories exceed 32 KiB")
        data.extend(bytes(size))
        return pointer

    def envelopes(table):
        if not table:
            return 0
        directory = reserve(2 * max(table))
        for slot, program in sorted(table.items()):
            address = reserve(len(program))
            pack_into("<H", data, directory + 2 * (slot - 1), PAGE + address)
            data[address:address + len(program)] = program
        return PAGE + directory

    reserve(0)
    volume = envelopes(song.volume)
    modulation = envelopes(song.modulation)
    drums = 0
    if song.samples:
        directory = reserve(6 * (max(song.samples) - 0x80))
        drums = PAGE + directory
        for note, sample in song.samples.items():
            sbank, addr = samples[sample.pcm]
            length = (len(sample.pcm) + 1) // 2 if addr < PAGE else len(sample.pcm)
            pack_into("<BHHB", data, directory + 6 * (note - 0x81),
                      sbank, addr, length, sample.rate)
    config = pack("<BHHHH", bank, PAGE, volume, modulation, drums)
    return data, config


def cartridge(front, driver, songs, autoplay=None, passes=2, dpcm="exact", *, encoded=None):
    """Build a ROM. autoplay is a zero-based entry number or None."""
    if not 1 <= len(songs) <= 99:
        raise MusicError("A jukebox holds 1..99 songs")
    if autoplay is not None and not 0 <= autoplay < len(songs):
        raise MusicError("Autoplay entry is outside the song list")
    if not 2 <= passes <= 255:
        raise MusicError("Choose 2..255 display passes")
    if not 512 <= len(front) <= MANIFEST or front[0x100:0x104] != b"SEGA":
        raise MusicError("Expected a Mega Drive front end under 64 KiB")
    if not 0 < len(driver) <= 8192 or any(driver[0x1FF0:]):
        raise MusicError("Driver exceeds 8 KiB or overlaps the mailbox")
    samples, pages = sample_banks(songs, dpcm=dpcm, encoded=encoded)
    rom = bytearray((FIRST_BANK + len(songs) + len(pages)) * PAGE)
    rom[:len(front)] = front
    rom[DRIVER:DRIVER + len(driver)] = driver
    # The first music bank starts at 0x20000. Carry the software notice
    # in the unused space after the Z80 image, even in a bare .bin file.
    notice = b"OpenSMPS Z80 player and jukebox code\n"
    notice += b"Copyright (c) 2026 OpenSMPS contributors\n"
    notice += Path(__file__).with_name("LICENSE").read_bytes().replace(b"\r\n", b"\n")
    if any(song.rom_derived for song in songs):
        notice += b"\nPrivate build. Package declares ROM-derived material.\n"
    notice += b"Music and instruments retain their respective rights.\n"
    rom[0x1A000:0x1A000 + len(notice)] = notice
    for i, pcm in enumerate(pages, FIRST_BANK + len(songs)):
        rom[i*PAGE:i*PAGE + len(pcm)] = pcm
    pack_into(">4sHHH", rom, MANIFEST, b"OSDJ", 3, len(songs),
              0xFFFF if autoplay is None else autoplay)

    writes = MANIFEST + 16 + 48 * len(songs)
    for index, song in enumerate(songs):
        music = prepare(song, passes)
        bank = FIRST_BANK + index
        data, config = music_page(song, music, bank, samples)
        rom[bank*PAGE:bank*PAGE + len(data)] = data
        entry = MANIFEST + 16 + 48 * index
        pack_into(">32sB3xIH2xI", rom, entry, title(song.name), 1, writes, len(config), len(rom))
        for address, value in enumerate(config, 0x1FF2):
            pack_into(">HH", rom, writes, address, value)
            writes += 4
        if len(rom) + len(music.score) > MAX_SIZE:
            raise MusicError("Not enough space for the note view in 4 MiB. Try fewer songs or passes")
        rom.extend(music.score)

    # A power of two keeps the same bank map on flash carts and emulators.
    size = 1 << (len(rom) - 1).bit_length()
    rom.extend(b"\xff" * (size - len(rom)))
    pack_into(">I", rom, 0x1A4, size - 1)
    checksum = sum(w for w, in iter_unpack(">H", memoryview(rom)[512:]))
    pack_into(">H", rom, 0x18E, checksum & 0xFFFF)
    return bytes(rom)
