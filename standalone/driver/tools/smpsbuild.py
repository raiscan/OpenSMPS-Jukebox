# SPDX-License-Identifier: MIT
"""Tiny builder for hand-written S3K-dialect test songs and test ROMs.

Songs are base-zero (offsets relative to the header) exactly like Deck's
track.bin. Directories and samples are placed after the song in the same
bank, with absolute window addresses, as host.md describes.
"""

import struct

WINDOW = 0x8000


class Song:
    def __init__(self):
        self.data = bytearray()
        self.labels = {}
        self.fixups = []  # (offset, label)

    def here(self):
        return len(self.data)

    def label(self, name):
        self.labels[name] = len(self.data)

    def db(self, *values):
        for v in values:
            if isinstance(v, (bytes, bytearray, list, tuple)):
                self.db(*v)
            else:
                self.data.append(v & 0xFF)

    def ptr(self, name):
        self.fixups.append((len(self.data), name))
        self.data += b"\0\0"

    def resolve(self):
        for off, name in self.fixups:
            struct.pack_into("<H", self.data, off, self.labels[name])
        return bytes(self.data)


def header(song, voices, fm, psg, div, tempo):
    """fm: list of (label, key, vol) incl. DAC first; psg: (label, key, vol, mod, env)."""
    song.ptr(voices) if voices else song.db(0, 0)
    song.db(len(fm), len(psg), div, tempo)
    for lab, key, vol in fm:
        song.ptr(lab)
        song.db(key, vol)
    for lab, key, vol, mod, env in psg:
        song.ptr(lab)
        song.db(key, vol, mod, env)


def build_rom(song_bytes, bank=4, psg_envs=(), mod_envs=(), dac_samples=(), dac_bank=None,
              rom_banks=None):
    """Returns (rom, args) where args are the zsim mailbox options."""
    rom_banks = rom_banks or (bank + 2)
    rom = bytearray(b"\xFF" * (rom_banks * 0x8000))
    base = bank * 0x8000
    rom[base:base + len(song_bytes)] = song_bytes
    pos = len(song_bytes)

    def place(blob):
        nonlocal pos
        addr = WINDOW + pos
        rom[base + pos:base + pos + len(blob)] = blob
        pos += len(blob)
        return addr

    args = {"bank": bank, "song": WINDOW}
    for key, envs in (("psgenv", psg_envs), ("modenv", mod_envs)):
        if envs:
            ptrs = [place(bytes(e)) if e is not None else 0 for e in envs]
            args[key] = place(b"".join(struct.pack("<H", p) for p in ptrs))
    if dac_samples:
        records = []
        sbank = dac_bank if dac_bank is not None else bank
        spos = 0 if dac_bank is not None else None
        for pcm, rate in dac_samples:
            if dac_bank is None:
                addr = place(bytes(pcm))
                records.append(struct.pack("<BHHB", bank, addr, len(pcm), rate))
            else:
                sbase = sbank * 0x8000
                rom[sbase + spos:sbase + spos + len(pcm)] = pcm
                records.append(struct.pack("<BHHB", sbank, WINDOW + spos, len(pcm), rate))
                spos += len(pcm)
        args["dac"] = place(b"".join(records))
    return bytes(rom), args


def voice(algo_fb, dtmul, rsar, amd1r, d2r, slrr, tl):
    """25-byte voice; each group is 4 bytes in stored slot order."""
    out = bytes([algo_fb]) + bytes(dtmul) + bytes(rsar) + bytes(amd1r) + bytes(d2r) + bytes(slrr) + bytes(tl)
    assert len(out) == 25
    return out
