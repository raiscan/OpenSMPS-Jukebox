#!/usr/bin/env python3
"""
Independent black-box conformance oracle and stimulus generator for the
OpenSMPS S3K Type 2 music interoperability specification (music.md).

SPDX-License-Identifier: MIT

Copyright (c) 2026 OpenSMPS Z80 Compatibility Prototype Contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
"""

from __future__ import annotations

import argparse
import base64
import json
import pathlib
import struct
import subprocess
import sys
import tempfile
import zipfile
from dataclasses import dataclass, field
from typing import Any

# NTSC YM2612 12-TET F-numbers (C..B, base note C)
FM_FNUMS = (644, 683, 723, 766, 813, 860, 911, 965, 1023, 1084, 1148, 1216)

# NTSC SN76489 10-bit half-period dividers (C2..B8, 84 entries, base note C)
PSG_PERIODS = (
    0x3FF, 0x3FF, 0x3FF, 0x3FF, 0x3FF, 0x3FF, 0x3FF, 0x3FF, 0x3FF, 0x3F7, 0x3BE, 0x388,
    0x356, 0x326, 0x2F9, 0x2CE, 0x2A5, 0x280, 0x25C, 0x23A, 0x21A, 0x1FB, 0x1DF, 0x1C4,
    0x1AB, 0x193, 0x17D, 0x167, 0x153, 0x140, 0x12E, 0x11D, 0x10D, 0x0FE, 0x0EF, 0x0E2,
    0x0D6, 0x0C9, 0x0BE, 0x0B4, 0x0A9, 0x0A0, 0x097, 0x08F, 0x087, 0x07F, 0x078, 0x071,
    0x06B, 0x065, 0x05F, 0x05A, 0x055, 0x050, 0x04B, 0x047, 0x043, 0x040, 0x03C, 0x039,
    0x036, 0x033, 0x030, 0x02D, 0x02B, 0x028, 0x026, 0x024, 0x022, 0x020, 0x01F, 0x01D,
    0x01B, 0x01A, 0x018, 0x017, 0x016, 0x015, 0x013, 0x012, 0x011, 0x010, 0x000, 0x000,
)

# S3K stored operator slot -> YM2612 register offset (+0, +8, +4, +C)
OP_REG_OFFSETS = (0x00, 0x08, 0x04, 0x0C)
# The 21 bytes preceding the four independently scaled TLs in a patch.
PATCH_REGISTERS = (0xB0,) + tuple(
    base + op for base in (0x30, 0x50, 0x60, 0x70, 0x80) for op in OP_REG_OFFSETS
)

# Header slot -> YM2612 hardware channel ID (0..5) or DAC
FM_SLOT_HW_CH = (5, 0, 1, 2, 3, 4, 5)
# YM2612 key-on/off 0x28 channel codes for linear channel 0..5
KEY_CH_CODE = (0, 1, 2, 4, 5, 6)

# Approximate VGM 44.1 kHz samples per NTSC Genesis V-blank (~59.922743 Hz)
NTSC_VGM_SAMPLES_PER_FRAME = 44100.0 / (53693175.0 / (3420.0 * 262.0))


def s8(v: int) -> int:
    v &= 0xFF
    return v - 256 if v >= 128 else v


def s16(v: int) -> int:
    v &= 0xFFFF
    return v - 65536 if v >= 32768 else v


def psg_high_byte(period: int) -> int:
    combined = ((period & 0xF0) | ((period >> 8) & 0xFF)) & 0xFF
    return ((combined >> 4) | (combined << 4)) & 0xFF


@dataclass
class SongBundle:
    bank: bytes
    bank_base: int = 0
    header_offset: int = 0
    psg_envs: dict[int, bytes] = field(default_factory=dict)
    mod_envs: dict[int, bytes] = field(default_factory=dict)
    dac_map: dict[int, tuple[int, int]] = field(default_factory=dict)  # note -> (sample_id, rate)
    global_voices: bytes = b""

    @classmethod
    def from_zip(cls, path: pathlib.Path) -> "SongBundle":
        with zipfile.ZipFile(path) as zf:
            manifest = json.loads(zf.read("manifest.json"))
            bank = zf.read(manifest["track"]["path"])
            bank_base = int(manifest.get("bankBase", 0))
            header_offset = int(manifest.get("headerOffset", 0))
            psg_envs: dict[int, bytes] = {}
            mod_envs: dict[int, bytes] = {}
            env_by_id: dict[str, tuple[str, bytes]] = {}
            for e in manifest.get("envelopes", []):
                raw = zf.read(e["path"])
                env_by_id[e["id"]] = (e["kind"], raw)
                if "index" in e:
                    if e["kind"] == "PSG_VOLUME":
                        psg_envs[int(e["index"])] = raw
                    elif e["kind"] == "MODULATION":
                        mod_envs[int(e["index"])] = raw
            for b in manifest.get("envelopeBindings", []):
                kind, raw = env_by_id[b["assetId"]]
                slot = int(b["slot"])
                if kind == "PSG_VOLUME":
                    psg_envs[slot] = raw
                elif kind == "MODULATION":
                    mod_envs[slot] = raw
            dac_map: dict[int, tuple[int, int]] = {}
            dac = manifest.get("dac")
            if dac:
                for s in dac.get("samples", []):
                    if "note" in s:
                        dac_map[int(s["note"])] = (int(s["sampleId"]), int(s["rate"]))
                for b in dac.get("bindings", []):
                    dac_map[int(b["note"])] = (int(b["sampleId"]), int(b["rate"]))
            external = manifest.get("globalVoices")
            voices = zf.read(external["path"]) if external else b""
            return cls(bank, bank_base, header_offset, psg_envs, mod_envs, dac_map, voices)

    @classmethod
    def from_bin(cls, path: pathlib.Path, bank_base: int = 0) -> "SongBundle":
        return cls(path.read_bytes(), bank_base=bank_base)


@dataclass
class TrackState:
    kind: str  # "DAC", "FM", "PSG"
    hw_ch: int
    pos: int
    dividing_timing: int
    key_offset: int = 0
    volume_offset: int = 0
    active: bool = True
    duration: int = 1
    scaled_duration: int = 0
    note: int = 0x80
    resting: bool = False
    tie_next: bool = False
    fill: int = 0
    fill_counter: int = 0
    pan: int = 0xC0
    ams: int = 0
    fms: int = 0
    detune: int = 0
    voice_data: bytes | None = None
    base_block: int = 0
    base_fnum: int = 0
    # Custom modulation (F0)
    mod_enabled: bool = False
    custom_mod: bool = False
    p_delay: int = 0
    p_rate: int = 1
    p_delta: int = 0
    p_steps_init: int = 0
    p_steps_full: int = 0
    mod_delay: int = 0
    mod_rate_cnt: int = 0
    mod_step_cnt: int = 0
    mod_cur_delta: int = 0
    mod_accum: int = 0
    # Modulation envelope (F1/F4)
    mod_env_id: int = 0
    mod_env: bytes | None = None
    mod_env_pos: int = 0
    mod_env_mult: int = 0
    mod_env_cache: int = 0
    mod_env_hold: bool = False
    sustain_fm_freq: bool = False
    # PSG state
    psg_env_id: int = 0
    psg_env: bytes | None = None
    psg_env_pos: int = 0
    psg_env_val: int = 0
    psg_env_hold: bool = False
    noise_mode: bool = False
    noise_param: int = 0
    # FM volume envelope & SSG-EG
    fm_vol_env: bytes | None = None
    fm_vol_pos: int = 0
    fm_vol_val: int = 0
    fm_vol_hold: bool = False
    fm_vol_mask: int = 0
    ssg_eg: list[int] = field(default_factory=lambda: [0, 0, 0, 0])
    # Control flow
    loops: dict[int, int] = field(default_factory=dict)
    call_stack: list[int] = field(default_factory=list)


class SpecOracle:
    """Reference interpreter implementing music.md semantics."""

    def __init__(self, bundle: SongBundle) -> None:
        self.b = bundle
        hdr = bundle.bank[bundle.header_offset:]
        self.voice_ptr, self.fm_cnt, self.psg_cnt, self.div, self.tempo = struct.unpack_from("<HBBBB", hdr, 0)
        self.tempo_acc = self.tempo
        self.tracks: list[TrackState] = []
        off = 6
        for i in range(min(self.fm_cnt, 6)):
            ptr, tr, vol = struct.unpack_from("<Hbb", hdr, off)
            off += 4
            rel = self._relocate(ptr)
            if rel < 0:
                continue
            if i == 0:
                t = TrackState("DAC", 5, rel, self.div)
            else:
                t = TrackState("FM", FM_SLOT_HW_CH[i], rel, self.div, key_offset=tr, volume_offset=vol & 0xFF)
                t.voice_data = self._voice(0)
            self.tracks.append(t)
        off = 6 + 4 * self.fm_cnt
        for i in range(self.psg_cnt):
            ptr, tr, vol, mod_id, psg_id = struct.unpack_from("<HbbBB", hdr, off)
            off += 6
            rel = self._relocate(ptr)
            if rel < 0:
                continue
            t = TrackState("PSG", i, rel, self.div, key_offset=tr, volume_offset=vol & 0xFF)
            if mod_id:
                t.mod_env_id = mod_id
                t.mod_env = bundle.mod_envs.get(mod_id)
                t.mod_enabled = t.mod_env is not None
            if psg_id:
                t.psg_env_id = psg_id
                t.psg_env = bundle.psg_envs.get(psg_id)
            self.tracks.append(t)

        # Shadow chip register state for canonical event recording
        self.fm_freq: dict[int, int] = {}
        self.fm_pan: dict[int, int] = {5: 0xC0}
        self.fm_tl: dict[tuple[int, int], int] = {}
        self.fm_ssgeg: dict[tuple[int, int], int] = {}
        self.psg_period: list[int] = [0, 0, 0, 0]
        self.psg_vol: list[int] = [15, 15, 15, 15]
        self.psg_noise: int = 0
        self.frame = 0
        self.events: dict[str, list[dict[str, Any]]] = {
            "fm_keyons": [],
            "fm_keyoffs": [],
            "fm_freq_writes": [],
            "fm_pan_writes": [],
            "fm_tl_writes": [],
            "fm_ssgeg_writes": [],
            "psg_writes": [],
            "dac_triggers": [],
        }

    def _relocate(self, ptr: int) -> int:
        if ptr == 0:
            return -1
        rel = ptr - self.b.bank_base
        return rel if 0 <= rel < len(self.b.bank) else -1

    def _voice(self, vid: int) -> bytes | None:
        if vid < 0 or vid >= 128:
            return None
        if self.voice_ptr == 0:
            patch = self.b.global_voices[vid * 25:(vid + 1) * 25]
            return patch if len(patch) == 25 else None
        base = self._relocate(self.voice_ptr)
        if base < 0:
            return None
        start = base + vid * 25
        if start + 25 > len(self.b.bank):
            return None
        return self.b.bank[start:start + 25]

    def _write_fm_tl(self, t: TrackState) -> None:
        if not t.voice_data or len(t.voice_data) < 25:
            return
        ch_code = KEY_CH_CODE[t.hw_ch]
        ch_in_port = t.hw_ch % 3
        for slot in range(4):
            raw = t.voice_data[21 + slot]
            if raw & 0x80:
                val = (raw & 0x7F) + t.volume_offset
                if t.fm_vol_env is not None and (t.fm_vol_mask & (1 << slot)):
                    val += t.fm_vol_val
                val &= 0x7F
            else:
                val = raw & 0x7F
            op_off = OP_REG_OFFSETS[slot]
            self.fm_tl[(ch_code, op_off)] = val
            self.events["fm_tl_writes"].append({
                "frame": self.frame,
                "ch": ch_code,
                "reg": 0x40 + op_off + ch_in_port,
                "val": val,
            })

    def _write_fm_pan(self, t: TrackState) -> None:
        ch_code = KEY_CH_CODE[t.hw_ch]
        val = (t.pan & 0xC8) | ((t.ams & 0x03) << 4) | (t.fms & 0x07)
        self.fm_pan[ch_code] = val
        self.events["fm_pan_writes"].append({"frame": self.frame, "ch": ch_code, "pan": val})

    def _write_fm_freq(self, t: TrackState, delta: int) -> None:
        ch_code = KEY_CH_CODE[t.hw_ch]
        packed = ((t.base_block << 11) | t.base_fnum) + delta + t.detune
        blk = (packed >> 11) & 7
        fn = packed & 0x7FF
        word = (blk << 11) | fn
        self.fm_freq[ch_code] = word
        self.events["fm_freq_writes"].append({"frame": self.frame, "ch": ch_code, "blk": blk, "fnum": fn})

    def _write_psg(self, byte: int) -> None:
        byte &= 0xFF
        self.events["psg_writes"].append({"frame": self.frame, "val": byte})

    def _write_psg_freq(self, t: TrackState, delta: int) -> None:
        noise_uses_tone2 = t.noise_mode and t.hw_ch == 2 and (t.noise_param & 0x03) == 0x03
        if t.hw_ch < 3 and (not t.noise_mode or noise_uses_tone2):
            reg = (t.base_fnum + delta + t.detune) & 0xFFFF
            self.psg_period[t.hw_ch] = reg & 0x3FF
            self._write_psg(0x80 | (t.hw_ch << 5) | (reg & 0x0F))
            self._write_psg(psg_high_byte(reg))

    def _write_psg_vol(self, t: TrackState) -> None:
        if t.resting:
            return
        total = (t.volume_offset + t.psg_env_val) & 0xFF
        att = 0x0F if (total & 0x10) else total
        latch = (0x80 | (t.hw_ch << 5) | att) + 0x10
        if t.noise_mode:
            latch += 0x20
        self._write_psg(latch & 0xFF)

    def _stop_note(self, t: TrackState) -> None:
        if t.kind == "FM":
            ch_code = KEY_CH_CODE[t.hw_ch]
            self.events["fm_keyoffs"].append({"frame": self.frame, "ch": ch_code})
        elif t.kind == "PSG":
            self._write_psg(0x80 | (t.hw_ch << 5) | 0x1F)
            if t.noise_mode:
                self._write_psg(0xFF)

    def _set_duration(self, t: TrackState, raw: int) -> None:
        scaled = (raw * t.dividing_timing) & 0xFF
        if scaled == 0:
            scaled = 256
        t.scaled_duration = scaled
        t.duration = scaled

    def _reuse_duration(self, t: TrackState) -> None:
        if t.scaled_duration == 0:
            self._set_duration(t, 1)
        else:
            t.duration = t.scaled_duration

    def _prepare_custom_mod(self, t: TrackState) -> None:
        t.mod_delay = t.p_delay
        t.mod_rate_cnt = t.p_rate
        t.mod_step_cnt = t.p_steps_init
        t.mod_cur_delta = t.p_delta
        t.mod_accum = 0

    def _step_modulation(self, t: TrackState) -> tuple[int, bool]:
        if not t.mod_enabled:
            return 0, False
        c_active = False
        c_delta = 0
        if t.custom_mod:
            c_active = True
            t.mod_delay = (t.mod_delay - 1) & 0xFF
            if t.mod_delay == 0:
                t.mod_delay = 1
                t.mod_rate_cnt = (t.mod_rate_cnt - 1) & 0xFF
                if t.mod_rate_cnt == 0:
                    t.mod_rate_cnt = t.p_rate
                    t.mod_accum = s16(t.mod_accum + t.mod_cur_delta)
                t.mod_step_cnt = (t.mod_step_cnt - 1) & 0xFF
                if t.mod_step_cnt == 0:
                    t.mod_step_cnt = t.p_steps_full
                    t.mod_cur_delta = -t.mod_cur_delta
            c_delta = t.mod_accum

        e_active = False
        e_delta = 0
        aborted = False
        if t.mod_env_id != 0 and t.mod_env:
            e_active = True
            if t.mod_env_hold:
                e_delta = t.mod_env_cache
                if t.mod_env_pos < len(t.mod_env) and t.mod_env[t.mod_env_pos] in (0x81, 0x83):
                    aborted = True
            else:
                for _ in range(512):
                    if t.mod_env_pos >= len(t.mod_env):
                        t.mod_env_pos = 0
                    v = t.mod_env[t.mod_env_pos]
                    t.mod_env_pos += 1
                    if v < 0x80 or v > 0x84:
                        t.mod_env_cache = s16(s8(v) * (t.mod_env_mult + 1))
                        e_delta = t.mod_env_cache
                        break
                    elif v == 0x80:
                        t.mod_env_pos = 0
                    elif v in (0x81, 0x83):
                        t.mod_env_pos -= 1
                        t.mod_env_hold = True
                        if t.kind == "FM":
                            t.sustain_fm_freq = True
                        aborted = True
                        e_delta = t.mod_env_cache
                        break
                    elif v == 0x82 and t.mod_env_pos < len(t.mod_env):
                        t.mod_env_pos = t.mod_env[t.mod_env_pos]
                    elif v == 0x84 and t.mod_env_pos < len(t.mod_env):
                        t.mod_env_mult = (t.mod_env_mult + t.mod_env[t.mod_env_pos]) & 0xFF
                        t.mod_env_pos += 1
                    else:
                        t.mod_env_hold = True
                        break
        if not c_active and not e_active:
            t.mod_enabled = False
        return c_delta + e_delta, aborted

    def _step_psg_env(self, t: TrackState) -> None:
        if t.psg_env is None or t.psg_env_hold:
            return
        for _ in range(len(t.psg_env)):
            if t.psg_env_pos >= len(t.psg_env):
                t.psg_env_hold = True
                return
            v = t.psg_env[t.psg_env_pos]
            t.psg_env_pos += 1
            if v < 0x80:
                t.psg_env_val = v
                self._write_psg_vol(t)
                return
            if v == 0x80:
                t.psg_env_pos = 0
            elif v == 0x81:
                t.psg_env_pos -= 1
                t.resting = True
                return
            elif v == 0x82 and t.psg_env_pos < len(t.psg_env):
                t.psg_env_pos = t.psg_env[t.psg_env_pos]
            elif v == 0x83:
                t.psg_env_pos -= 1
                t.resting = True
                self._stop_note(t)
                return
            elif v == 0x84 and t.psg_env_pos < len(t.psg_env):
                t.psg_env_pos += 1
            else:
                t.psg_env_hold = True
                return

    def _step_fm_vol_env(self, t: TrackState) -> None:
        if t.fm_vol_env is None or t.fm_vol_hold:
            return
        for _ in range(len(t.fm_vol_env) + 1):
            if t.fm_vol_pos >= len(t.fm_vol_env):
                t.fm_vol_hold = True
                return
            v = t.fm_vol_env[t.fm_vol_pos]
            t.fm_vol_pos += 1
            if v < 0x80:
                t.fm_vol_val = v
                self._write_fm_tl(t)
                return
            if v == 0x80:
                t.fm_vol_pos = 0
            elif v == 0x81:
                t.fm_vol_hold = True
                return
            elif v == 0x82 and t.fm_vol_pos < len(t.fm_vol_env):
                t.fm_vol_pos = t.fm_vol_env[t.fm_vol_pos]
            elif v == 0x84 and t.fm_vol_pos < len(t.fm_vol_env):
                t.fm_vol_pos += 1
            else:
                t.fm_vol_hold = True
                t.fm_vol_val = 0x7F
                self._write_fm_tl(t)
                return

    def _read_u8(self, t: TrackState) -> int:
        v = self.b.bank[t.pos]
        t.pos += 1
        return v

    def _read_ptr(self, t: TrackState) -> int:
        raw = struct.unpack_from("<H", self.b.bank, t.pos)[0]
        t.pos += 2
        return self._relocate(raw)

    def _exec_flag(self, t: TrackState, cmd: int) -> None:
        if cmd == 0xE0:
            op = self._read_u8(t)
            val = (t.pan & 0x08) | (t.ams << 4) | t.fms | op
            t.pan = val & 0xC8
            t.ams = (val >> 4) & 3
            t.fms = val & 7
            if t.kind != "PSG":
                self._write_fm_pan(t)
        elif cmd == 0xE1:
            t.detune = s8(self._read_u8(t))
        elif cmd == 0xE2:
            self._read_u8(t)
        elif cmd == 0xE3:
            t.active = False
            self._stop_note(t)
        elif cmd == 0xE4:
            raw = self._read_u8(t)
            if t.kind == "FM":
                t.volume_offset = (~raw) & 0x7F
                self._write_fm_tl(t)
            elif t.kind == "PSG":
                t.volume_offset = ((raw >> 3) & 0x0F) ^ 0x0F
        elif cmd == 0xE5:
            _ignored = self._read_u8(t)
            d = s8(self._read_u8(t))
            if t.kind == "FM":
                t.volume_offset = max(0, min(0x7F, t.volume_offset + d))
                self._write_fm_tl(t)
        elif cmd == 0xE6:
            d = s8(self._read_u8(t))
            if t.kind == "FM":
                t.volume_offset = max(0, min(0x7F, t.volume_offset + d))
                self._write_fm_tl(t)
        elif cmd == 0xE7:
            t.tie_next = True
        elif cmd == 0xE8:
            f = self._read_u8(t)
            t.fill = (f * t.dividing_timing) & 0xFF
            t.fill_counter = t.fill
        elif cmd == 0xE9:
            pass
        elif cmd == 0xEA:
            dac_id = self._read_u8(t)
            self.events["dac_triggers"].append({"frame": self.frame, "note": dac_id})
        elif cmd == 0xEB:
            t.pos += 4  # Deck pinned handler arity (see music.md caveat)
        elif cmd == 0xEC:
            d = s8(self._read_u8(t))
            if t.kind == "PSG":
                u = (t.volume_offset + d) & 0xFF
                t.volume_offset = 0x0F if u > 0x0F else u
                t.resting = False
                t.psg_env_pos = (t.psg_env_pos - 1) & 0xFF
        elif cmd == 0xED:
            t.key_offset = s8((self._read_u8(t) - 0x40) & 0xFF)
        elif cmd == 0xEE:
            t.pos += 2
        elif cmd == 0xEF:
            vid = self._read_u8(t)
            if t.kind == "PSG":
                if vid & 0x80:
                    self._read_u8(t)
                t.psg_env_id = vid
                t.psg_env = None if vid == 0 else self.b.psg_envs.get(vid)
                t.psg_env_hold = False
                if t.psg_env is None:
                    t.psg_env_val = 0
            else:
                v = self._voice(vid)
                if v is not None:
                    t.voice_data = v
                    # EF leaves the 90h group untouched on the chip.
                    self._write_fm_pan(t)
                    self._write_fm_tl(t)
        elif cmd == 0xF0:
            t.p_delay = self._read_u8(t)
            r = self._read_u8(t)
            t.p_rate = 256 if r == 0 else r
            t.p_delta = s8(self._read_u8(t))
            st = self._read_u8(t)
            t.p_steps_full = st
            t.p_steps_init = st >> 1
            t.custom_mod = True
            t.mod_env_id = 0
            t.mod_env = None
            t.mod_env_pos = 0
            t.mod_env_mult = 0
            t.mod_env_cache = 0
            t.mod_env_hold = False
            t.mod_enabled = True
        elif cmd == 0xF1:
            p_id = self._read_u8(t)
            f_id = self._read_u8(t)
            self._select_mod_env(t, p_id if t.kind == "PSG" else f_id)
        elif cmd == 0xF2:
            t.active = False
            if t.kind == "PSG":
                # Deck stops the lane, then mutes noise unconditionally.
                # A lane already in noise mode therefore emits FF twice.
                self._stop_note(t)
                self._write_psg(0xFF)
            elif t.kind == "DAC":
                if not t.tie_next:
                    self.events["fm_keyoffs"].append({"frame": self.frame, "ch": 6})
            else:
                self._stop_note(t)
        elif cmd == 0xF3:
            nv = self._read_u8(t)
            if t.kind == "PSG":
                self._write_psg(0xDF)
                if nv == 0:
                    t.noise_mode = False
                    t.noise_param = 0
                    self._write_psg(0xFF)
                else:
                    reg = nv if (nv & 0xE0) == 0xE0 else (0xE0 | (nv & 0x0F))
                    t.noise_mode = True
                    t.noise_param = reg & 0x0F
                    self.psg_noise = reg
                    self._write_psg(reg)
        elif cmd == 0xF4:
            self._select_mod_env(t, self._read_u8(t))
        elif cmd == 0xF5:
            eid = self._read_u8(t)
            if t.kind == "PSG":
                t.psg_env_id = eid
                t.psg_env = None if eid == 0 else self.b.psg_envs.get(eid)
                t.psg_env_hold = False
                if t.psg_env is None:
                    t.psg_env_val = 0
        elif cmd == 0xF6:
            tgt = self._read_ptr(t)
            if tgt >= 0:
                t.pos = tgt
            else:
                t.active = False
        elif cmd == 0xF7:
            idx = self._read_u8(t)
            cnt = self._read_u8(t)
            tgt = self._read_ptr(t)
            if tgt < 0:
                t.active = False
            elif cnt == 0:
                t.pos = tgt
            else:
                if t.loops.get(idx, 0) == 0:
                    t.loops[idx] = cnt
                t.loops[idx] -= 1
                if t.loops[idx] > 0:
                    t.pos = tgt
        elif cmd == 0xF8:
            tgt = self._read_ptr(t)
            if tgt < 0 or len(t.call_stack) >= 16:
                t.active = False
            else:
                t.call_stack.append(t.pos)
                t.pos = tgt
        elif cmd == 0xF9:
            if t.call_stack:
                t.pos = t.call_stack.pop()
            else:
                t.active = False
        elif cmd == 0xFA:
            if t.custom_mod:
                t.custom_mod = False
                t.mod_enabled = False
        elif cmd == 0xFB:
            t.key_offset = s8(t.key_offset + s8(self._read_u8(t)))
        elif cmd == 0xFC:
            t.pos += 2
        elif cmd == 0xFD:
            t.pos += 1
        elif cmd == 0xFE:
            t.pos += 4
        elif cmd == 0xFF:
            sub = self._read_u8(t)
            if sub == 0x00:
                self.tempo = self._read_u8(t)
            elif sub in (0x01, 0x02):
                t.pos += 1
            elif sub == 0x03:
                t.pos += 3
            elif sub == 0x04:
                self.div = self._read_u8(t)
                for trk in self.tracks:
                    trk.dividing_timing = self.div
            elif sub == 0x05:
                vals = [self._read_u8(t) for _ in range(4)]
                if t.kind == "FM":
                    t.ssg_eg = vals
                    ch_code = KEY_CH_CODE[t.hw_ch]
                    ch_in_port = t.hw_ch % 3
                    for slot, val in enumerate(vals):
                        self.events["fm_ssgeg_writes"].append({
                            "frame": self.frame,
                            "ch": ch_code,
                            "reg": 0x90 + OP_REG_OFFSETS[slot] + ch_in_port,
                            "val": val,
                        })
            elif sub == 0x06:
                eid = self._read_u8(t)
                mask = self._read_u8(t) & 0x0F
                if t.kind == "FM" and eid != 0 and mask != 0:
                    t.fm_vol_env = self.b.psg_envs.get(eid)
                    t.fm_vol_pos = 0
                    t.fm_vol_val = 0
                    t.fm_vol_hold = False
                    t.fm_vol_mask = mask
                else:
                    t.fm_vol_env = None
                    t.fm_vol_pos = 0
                    t.fm_vol_val = 0
                    t.fm_vol_hold = True
                    t.fm_vol_mask = 0
                if t.kind == "FM":
                    self._write_fm_tl(t)
            elif sub == 0x07:
                pass

    def _select_mod_env(self, t: TrackState, eid: int) -> None:
        t.mod_env_id = eid
        if eid == 0:
            t.custom_mod = False
            t.mod_enabled = False
            t.mod_env = None
            t.mod_accum = 0
        else:
            t.custom_mod = False
            t.mod_env = self.b.mod_envs.get(eid)
            t.mod_env_pos = 0
            t.mod_env_mult = 0
            t.mod_env_cache = 0
            t.mod_env_hold = False
            t.mod_enabled = t.mod_env is not None

    def _play_note(self, t: TrackState, note_byte_read: bool) -> None:
        prevent = t.tie_next
        if not prevent:
            t.fill_counter = t.fill
            t.psg_env_pos = 0
            t.mod_rate_cnt = 0
            t.mod_accum = s16(t.mod_accum & 0xFF00)
            if t.note != 0x80 and t.custom_mod:
                self._prepare_custom_mod(t)
            if t.mod_env_id != 0:
                t.mod_env_pos = 0
                t.mod_env_mult = 0
                t.mod_env_cache = 0
                t.mod_env_hold = False
                t.mod_enabled = t.custom_mod or (t.mod_env is not None)

        t.resting = (note_byte_read and t.kind != "DAC" and t.note == 0x80)
        if note_byte_read and t.note == 0x80:
            if t.kind != "DAC":
                self._stop_note(t)
            return
        if t.kind == "DAC":
            if t.note == 0x80:
                return
            if not prevent:
                self.events["fm_keyoffs"].append({"frame": self.frame, "ch": 6})
            self.events["dac_triggers"].append({"frame": self.frame, "note": t.note})
            return

        n = (t.note - 0x81) + t.key_offset
        psg_vol_sent = False

        if t.kind == "FM":
            if note_byte_read:
                fm_n = n & 0xFF
                t.base_block = (fm_n // 12) & 7
                t.base_fnum = FM_FNUMS[fm_n % 12]
            if not prevent:
                self._stop_note(t)
            if t.mod_enabled:
                delta, aborted = self._step_modulation(t)
                if aborted:
                    return
                self._write_fm_freq(t, delta)
            else:
                self._write_fm_freq(t, 0)
            if not prevent:
                ch_code = KEY_CH_CODE[t.hw_ch]
                self.events["fm_keyons"].append({
                    "frame": self.frame,
                    "ch": ch_code,
                    "freq": self.fm_freq.get(ch_code, 0),
                    "pan": self.fm_pan.get(ch_code, 0xC0),
                    "patch": (t.voice_data or bytes(25))[:21].hex(),
                    "ssg": t.ssg_eg.copy(),
                    "tl": [self.fm_tl.get((ch_code, o), 0) for o in OP_REG_OFFSETS],
                })
        else:  # PSG
            if note_byte_read:
                idx = max(0, min(len(PSG_PERIODS) - 1, n))
                t.base_fnum = PSG_PERIODS[idx]
            if t.mod_enabled:
                delta, aborted = self._step_modulation(t)
                if aborted:
                    return
                self._write_psg_freq(t, delta)
                if t.psg_env_id == 0 and t.hw_ch < 3 and not t.resting:
                    self._write_psg_vol(t)
                    psg_vol_sent = True
            else:
                self._write_psg_freq(t, 0)

        if not prevent:
            t.psg_env_pos = 0
            t.psg_env_hold = False
            if t.psg_env:
                if t.psg_env[0] < 0x80:
                    t.psg_env_val = t.psg_env[0]
                    t.psg_env_pos = 1
            else:
                t.psg_env_val = 0
            if t.kind == "PSG" and not psg_vol_sent:
                self._write_psg_vol(t)
            if t.kind == "FM" and t.fm_vol_env is not None:
                t.fm_vol_pos = 0
                t.fm_vol_val = 0
                t.fm_vol_hold = False
                self._write_fm_tl(t)

    def _tick_track(self, t: TrackState) -> None:
        if not t.active:
            return
        if t.duration > 0:
            t.duration -= 1
            if t.duration > 0 and t.kind == "FM" and t.resting:
                return
            if t.duration > 0:
                if t.kind != "DAC":
                    if t.kind == "FM":
                        self._step_fm_vol_env(t)
                    if t.fill_counter > 0:
                        t.fill_counter -= 1
                        if t.fill_counter == 0:
                            if t.kind == "PSG":
                                t.resting = True
                                self._stop_note(t)
                            elif not t.tie_next:
                                self._stop_note(t)
                            return
                    if t.kind == "FM" and t.sustain_fm_freq:
                        return
                    delta, aborted = self._step_modulation(t) if t.mod_enabled else (0, False)
                    if aborted:
                        return
                    if t.kind == "FM":
                        if not t.resting:
                            self._write_fm_freq(t, delta)
                    else:
                        self._write_psg_freq(t, delta)
                        if t.psg_env_id == 0:
                            self._write_psg_vol(t)
                        else:
                            self._step_psg_env(t)
                return

        if t.duration == 0 and t.kind != "DAC":
            t.tie_next = False
        # Cap same-tick jumps even when simulating a bare, unvalidated bank.
        flags = 0
        while t.duration == 0 and t.active:
            if t.pos >= len(self.b.bank):
                t.active = False
                self._stop_note(t)
                break
            b = self._read_u8(t)
            if b >= 0xE0:
                flags += 1
                if flags > 4096:
                    raise ValueError(f"Too many flags without a duration at frame {self.frame}")
                self._exec_flag(t, b)
            elif b >= 0x80:
                t.note = b
                if t.pos < len(self.b.bank) and self.b.bank[t.pos] < 0x80:
                    self._set_duration(t, self._read_u8(t))
                else:
                    self._reuse_duration(t)
                self._play_note(t, True)
                break
            else:
                self._set_duration(t, b)
                self._play_note(t, False)
                break

        if t.active and t.kind == "PSG" and not t.resting and t.tie_next:
            self._step_psg_env(t)

    def run(self, max_frames: int) -> dict[str, list[dict[str, Any]]]:
        for f in range(max_frames):
            self.frame = f
            if f > 0:
                self.tempo_acc += self.tempo
                if self.tempo_acc >= 256:
                    self.tempo_acc -= 256
                    for t in self.tracks:
                        t.duration = (t.duration & 0xFF) + 1
            for t in self.tracks:
                self._tick_track(t)
            if all(not t.active for t in self.tracks):
                break
        return self.events


def extract_vgm(vgm_path: pathlib.Path) -> dict[str, list[dict[str, Any]]]:
    """Extract canonical frame-indexed chip events from a Deck-exported VGM."""
    raw = vgm_path.read_bytes()
    if raw[:4] != b"Vgm ":
        raise ValueError(f"Not a VGM file: {vgm_path}")
    ver = struct.unpack_from("<I", raw, 0x08)[0]
    pos = (struct.unpack_from("<I", raw, 0x34)[0] + 0x34) if ver >= 0x150 else 0x40
    sample = 0

    fm_a4: dict[int, int] = {}
    registers = [bytearray(256), bytearray(256)]
    fm_freq: dict[int, int] = {}
    fm_pan: dict[int, int] = {}
    fm_tl: dict[tuple[int, int], int] = {}
    events: dict[str, list[dict[str, Any]]] = {
        "fm_keyons": [],
        "fm_keyoffs": [],
        "fm_freq_writes": [],
        "fm_pan_writes": [],
        "fm_tl_writes": [],
        "fm_ssgeg_writes": [],
        "psg_writes": [],
        "dac_triggers": [],
    }
    # Boot-init emits 4 PSG silence bytes (9F, BF, DF, FF) at sample 0 and
    # YM2612 channel silences ending just before song activation (port 1 B6=C0).
    # Because YM2612 writes incur bus-settle cycles while PSG writes do not,
    # frame-0 song PSG writes appear at sample 0 right after the 4 boot bytes.
    ym_song_started = False
    boot_psg_remaining = [0x9F, 0xBF, 0xDF, 0xFF]
    prev_fm0: tuple[int, int] | None = None

    while pos < len(raw):
        cmd = raw[pos]
        pos += 1
        frame = int(round(sample / NTSC_VGM_SAMPLES_PER_FRAME))
        if cmd == 0x50:
            val = raw[pos]
            pos += 1
            if boot_psg_remaining and val == boot_psg_remaining[0]:
                boot_psg_remaining.pop(0)
                continue
            events["psg_writes"].append({"frame": frame, "val": val})
        elif cmd in (0x52, 0x53):
            port = 0 if cmd == 0x52 else 1
            reg, val = raw[pos], raw[pos + 1]
            pos += 2
            registers[port][reg] = val
            if not ym_song_started:
                if port == 1 and reg == 0xB6 and val == 0xC0:
                    ym_song_started = True
                    fm_pan[6] = 0xC0
                continue
            if port == 0 and reg == 0x28:
                ch = val & 7
                ops = (val >> 4) & 0xF
                if ops:
                    bank = registers[ch >> 2]
                    slot = ch & 3
                    events["fm_keyons"].append({
                        "frame": frame,
                        "ch": ch,
                        "freq": fm_freq.get(ch, 0),
                        "pan": fm_pan.get(ch, 0xC0),
                        "patch": bytes(bank[r + slot] for r in PATCH_REGISTERS).hex(),
                        "ssg": [bank[0x90 + o + slot] for o in OP_REG_OFFSETS],
                        "tl": [fm_tl.get((ch, o), 0) for o in OP_REG_OFFSETS],
                    })
                else:
                    events["fm_keyoffs"].append({"frame": frame, "ch": ch})
            elif port == 0 and reg == 0x27 and val == 0x00 and prev_fm0 == (0x28, 0x06):
                events["dac_triggers"].append({"frame": frame})
            elif 0xA4 <= reg <= 0xA6:
                ch = (reg - 0xA4) + (4 if port else 0)
                fm_a4[ch] = val
            elif 0xA0 <= reg <= 0xA2:
                ch = (reg - 0xA0) + (4 if port else 0)
                blk = (fm_a4.get(ch, 0) >> 3) & 7
                fn = ((fm_a4.get(ch, 0) & 7) << 8) | val
                fm_freq[ch] = (blk << 11) | fn
                events["fm_freq_writes"].append({"frame": frame, "ch": ch, "blk": blk, "fnum": fn})
            elif 0xB4 <= reg <= 0xB6:
                ch = (reg - 0xB4) + (4 if port else 0)
                fm_pan[ch] = val
                events["fm_pan_writes"].append({"frame": frame, "ch": ch, "pan": val})
            elif 0x40 <= reg <= 0x4F and (reg & 3) != 3:
                ch = (reg & 3) + (4 if port else 0)
                fm_tl[(ch, reg & 0x0C)] = val
                events["fm_tl_writes"].append({"frame": frame, "ch": ch, "reg": reg, "val": val})
            elif 0x90 <= reg <= 0x9F and (reg & 3) != 3:
                ch = (reg & 3) + (4 if port else 0)
                events["fm_ssgeg_writes"].append({"frame": frame, "ch": ch, "reg": reg, "val": val})
            if port == 0:
                prev_fm0 = (reg, val)
        elif cmd == 0x61:
            sample += struct.unpack_from("<H", raw, pos)[0]
            pos += 2
        elif cmd == 0x62:
            sample += 735
        elif cmd == 0x63:
            sample += 882
        elif 0x70 <= cmd <= 0x7F:
            sample += (cmd & 0x0F) + 1
        elif cmd == 0x66:
            break
        elif cmd == 0x67:
            pos += 2
            dsize = struct.unpack_from("<I", raw, pos)[0]
            pos += 4 + dsize
        elif 0x80 <= cmd <= 0x8F:
            sample += cmd & 0x0F
        else:
            raise ValueError(f"Unsupported VGM command 0x{cmd:02X}")
    return events


def compare_traces(spec_ev: dict[str, Any], vgm_ev: dict[str, Any], label: str) -> list[str]:
    errs: list[str] = []

    for key in ("fm_keyons", "fm_keyoffs", "fm_freq_writes", "fm_pan_writes", "fm_tl_writes", "fm_ssgeg_writes"):
        s_list, v_list = spec_ev[key], vgm_ev[key]
        if s_list != v_list:
            errs.append(f"[{label}] {key} mismatch: spec={len(s_list)} vgm={len(v_list)}")
            for i, (a, b) in enumerate(zip(s_list, v_list)):
                if a != b:
                    errs.append(f"  first diff at {key}[{i}]: spec={a} vs vgm={b}")
                    break

    # Compare DAC trigger frames
    s_dac = [x["frame"] for x in spec_ev["dac_triggers"]]
    v_dac = [x["frame"] for x in vgm_ev["dac_triggers"]]
    if s_dac != v_dac:
        errs.append(f"[{label}] DAC trigger frames mismatch: spec={s_dac[:10]} ({len(s_dac)}) vs vgm={v_dac[:10]} ({len(v_dac)})")

    # Compare every single PSG write byte and service frame
    s_psg = [(x["frame"], x["val"]) for x in spec_ev["psg_writes"]]
    v_psg = [(x["frame"], x["val"]) for x in vgm_ev["psg_writes"]]
    if s_psg != v_psg:
        errs.append(f"[{label}] PSG writes mismatch: spec={len(s_psg)} vgm={len(v_psg)}")
        for i, (a, b) in enumerate(zip(s_psg, v_psg)):
            if a != b:
                errs.append(f"  first diff at psg[{i}]: spec={a} vs vgm={b}")
                break

    return errs


def build_synthetic_stimuli(out_dir: pathlib.Path) -> list[pathlib.Path]:
    """Generate clean synthetic S3K v5 projects exercising edge cases."""
    out_dir.mkdir(parents=True, exist_ok=True)

    def make_bank(div: int, tempo: int, fm1: bytes, psg3: bytes | None = None, voice: bytes | None = None) -> bytes:
        if voice is None:
            # Algorithm 4, TL bit 7 set on slots 1 (+8, OP2) and 3 (+C, OP4)
            voice = bytes([4, 1, 1, 1, 1, 31, 31, 31, 31, 0, 0, 0, 0, 0, 0, 0, 0, 15, 15, 15, 15, 0x10, 0x88, 0x20, 0x84])
        fm_cnt = 2
        psg_cnt = 3 if psg3 is not None else 0
        hdr_len = 6 + 4 * fm_cnt + 6 * psg_cnt
        dac_ptr = hdr_len
        fm1_ptr = dac_ptr + 1
        psg_stop_ptr = fm1_ptr + len(fm1)
        psg3_ptr = psg_stop_ptr + 1
        vptr = (psg3_ptr + len(psg3)) if psg3 is not None else psg_stop_ptr
        buf = bytearray(struct.pack("<HBBBB", vptr, fm_cnt, psg_cnt, div, tempo))
        buf += struct.pack("<Hbb", dac_ptr, 0, 0)
        buf += struct.pack("<Hbb", fm1_ptr, 0, 0)
        if psg3 is not None:
            buf += struct.pack("<HbbBB", psg_stop_ptr, 0, 0, 0, 0)
            buf += struct.pack("<HbbBB", psg_stop_ptr, 0, 0, 0, 0)
            buf += struct.pack("<HbbBB", psg3_ptr, 0, 0, 0, 0)
        buf.append(0xF2)
        buf += fm1
        if psg3 is not None:
            buf.append(0xF2)
            buf += psg3
        buf += voice
        return bytes(buf)

    def write_v5(name: str, bank: bytes, frames: int, envelopes: list[dict[str, Any]] | None = None) -> pathlib.Path:
        envs = envelopes or []
        doc = {
            "formatVersion": 5,
            "name": name,
            "mode": "S3K",
            "ticksPerBeat": 12,
            "voices": [],
            "envelopes": envs,
            "samples": [],
            "nativeProgram": {
                "bankBase": 0,
                "headerOffset": 0,
                "localVoiceCount": 1,
                "previewFrames": frames,
                "bankBase64": base64.b64encode(bank).decode("ascii"),
                "envelopeSlots": [{"assetId": e["id"], "slot": i + 1} for i, e in enumerate(envs)],
                "dacSlots": [],
            },
        }
        p = out_dir / f"{name}.smps.json"
        p.write_text(json.dumps(doc, indent=2) + "\n")
        return p

    files: list[pathlib.Path] = []
    # 1. tempo=0, duration reuse, bare duration re-attack vs E7 hold, detune sign + PSG3 noise F3
    files.append(write_v5(
        "edge-tempo0-hold-noise",
        make_bank(
            div=1, tempo=0,
            fm1=bytes([0xEF, 0x00, 0xE4, 0x70, 0xB1, 0x04, 0xB5, 0xED, 0x4C, 0x04, 0xE7, 0x04, 0x80, 0x04, 0xF2]),
            psg3=bytes([0xE4, 0x7F, 0xE1, 0x02, 0x99, 0x04, 0xE1, 0xFE, 0x99, 0x04, 0xF3, 0xE7, 0x99, 0x04, 0xF3, 0x00, 0x99, 0x04, 0xF2]),
        ),
        frames=40,
    ))
    # 2. div=0 with tempo=0 (256-tick wrap)
    files.append(write_v5(
        "edge-div0-tempo0",
        make_bank(div=0, tempo=0, fm1=bytes([0xEF, 0x00, 0xE4, 0x7F, 0xB1, 0x01, 0xB5, 0x01, 0xF2])),
        frames=540,
    ))
    # 3. div=0 with tempo=128 (delay-frame 8-bit wrap on 256 -> 1 -> expires on frame 1!)
    files.append(write_v5(
        "edge-div0-tempo128",
        make_bank(div=0, tempo=128, fm1=bytes([0xEF, 0x00, 0xE4, 0x7F, 0xB1, 0x01, 0xB5, 0x01, 0xF2])),
        frames=560,
    ))
    # 4. E8 note fill, FB additive transpose, FF 05 SSG-EG, FF 06 FM volume envelope
    files.append(write_v5(
        "edge-fill-fb-ssgeg-fmvolenv",
        make_bank(
            div=1, tempo=0,
            fm1=bytes([
                0xEF, 0x00, 0xE4, 0x70,
                0xFF, 0x05, 0x08, 0x09, 0x0A, 0x0B,
                0xFF, 0x06, 0x01, 0x0A,  # mask bits 1 & 3 (slots +8 & +C, both have TL bit 7)
                0xE8, 0x03, 0xB1, 0x06,
                0xFB, 0x02, 0xB1, 0x04,
                0xE7, 0x04, 0xF2,
            ]),
        ),
        frames=30,
        envelopes=[{"id": "fm-env", "name": "FM step", "type": "PSG_VOLUME", "bytes": [0, 4, 8, 0x81]}],
    ))
    # 5. E0 AMS/FMS bit-OR retention, E5 two-byte FM volume, FF 00 mid-song tempo,
    #    F1 dual mod env, and F0 zero-rate wrap (rate=0 -> 256)
    files.append(write_v5(
        "edge-e0or-e5-ff00-f1-f0rate0",
        make_bank(
            div=1, tempo=0,
            fm1=bytes([
                0xEF, 0x00, 0xE4, 0x70,
                0xE0, 0xD3,  # L+R + AMS=1 + FMS=3
                0xE0, 0x80,  # Left only -> must retain AMS=1 + FMS=3 -> 0x93!
                0xE5, 0x7F, 0x04,  # ignore 0x7F, add +4 to volOff (15 -> 19)
                0xF0, 0x01, 0x00, 0x02, 0x04,  # rate=0 -> 256 (holds after first step)
                0xB1, 0x04,
                0xFF, 0x00, 0x80,  # mid-song tempo change to 128
                0xF1, 0x00, 0x01,  # FM mod env 1
                0xB5, 0x04,
                0xF2,
            ]),
        ),
        frames=40,
        envelopes=[{"id": "mod-step", "name": "Mod lift", "type": "MODULATION", "bytes": [0, 2, 0xFE, 0x80]}],
    ))
    # 6. SSG-EG persists across voice uploads. Updates 5 and 6 share
    #    one physical frame on PAL and must still produce two attacks.
    files.append(write_v5(
        "edge-ssg-rekey",
        make_bank(div=1, tempo=0, fm1=bytes.fromhex(
            "EF 00 FF 05 08 09 0A 0B B1 05 B9 01 EF 00 B8 01 B7 01 B6 03 F2"
        )),
        frames=30,
    ))
    # 7. Disable the FM envelope at a new attack and during a held note.
    files.append(write_v5(
        "edge-end-swell",
        make_bank(div=1, tempo=0, fm1=bytes.fromhex(
            "EF 00 E4 7F FF 06 01 0A B1 08 FF 06 00 00 B5 08 "
            "FF 06 01 0A B8 08 FF 06 00 00 E7 06 F2"
        )),
        frames=45,
        envelopes=[{"id": "ramp", "name": "FM ramp", "type": "PSG_VOLUME", "bytes": [0, 4, 8, 0x81]}],
    ))
    return files


def run_verify(deck_jar: pathlib.Path, projects: list[pathlib.Path], max_frames: int) -> int:
    failures = 0
    with tempfile.TemporaryDirectory(prefix="opensmps-oracle-") as td:
        tmp = pathlib.Path(td)
        for proj in projects:
            name = proj.stem.replace(".smps", "")
            zpath = tmp / f"{name}.smps.zip"
            vpath = tmp / f"{name}.vgm"
            r1 = subprocess.run(["java", "-jar", str(deck_jar), "compile-package", str(proj), str(zpath)], capture_output=True, text=True)
            if r1.returncode != 0:
                print(f"FAIL {name}: compile-package failed: {r1.stderr.strip()}", file=sys.stderr)
                failures += 1
                continue
            r2 = subprocess.run(["java", "-jar", str(deck_jar), "export", str(proj), str(vpath), "--format", "vgm"], capture_output=True, text=True)
            if r2.returncode != 0:
                print(f"FAIL {name}: export vgm failed: {r2.stderr.strip()}", file=sys.stderr)
                failures += 1
                continue
            bundle = SongBundle.from_zip(zpath)
            # A looping native song doesn't reach a stop. Compare exactly
            # the span captured by Deck, including its wrap back to the loop.
            with vpath.open("rb") as stream:
                samples, loop = struct.unpack_from("<II", stream.read(32), 24)
            frames = round(samples / NTSC_VGM_SAMPLES_PER_FRAME) if loop else max_frames
            if not 0 < frames <= max_frames:
                print(f"FAIL {name}: loop trace requires --frames {frames}", file=sys.stderr)
                failures += 1
                continue
            spec_ev = SpecOracle(bundle).run(frames)
            vgm_ev = extract_vgm(vpath)
            errs = compare_traces(spec_ev, vgm_ev, name)
            if errs:
                failures += 1
                for e in errs:
                    print(e, file=sys.stderr)
            else:
                print(
                    f"PASS {name}: fm_keyons={len(spec_ev['fm_keyons'])} "
                    f"dac_triggers={len(spec_ev['dac_triggers'])} "
                    f"psg_writes={len(spec_ev['psg_writes'])}"
                )
    return 1 if failures else 0


def main() -> int:
    ap = argparse.ArgumentParser(description="OpenSMPS S3K Type 2 black-box conformance oracle")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_sim = sub.add_parser("simulate", help="Run spec oracle on a .smps.zip or .bin and emit JSON trace")
    p_sim.add_argument("input", type=pathlib.Path)
    p_sim.add_argument("--frames", type=int, default=4000)
    p_sim.add_argument("--bank-base", type=lambda s: int(s, 0), default=0)

    p_vgm = sub.add_parser("extract-vgm", help="Extract canonical frame-indexed JSON trace from a VGM")
    p_vgm.add_argument("vgm", type=pathlib.Path)

    p_gen = sub.add_parser("gen-stimuli", help="Generate clean synthetic edge-case .smps.json fixtures")
    p_gen.add_argument("out_dir", type=pathlib.Path)

    p_ver = sub.add_parser("verify", help="Cross-check spec oracle against Deck CLI VGM exports")
    p_ver.add_argument("--deck-jar", type=pathlib.Path, required=True)
    p_ver.add_argument("--frames", type=int, default=4000)
    p_ver.add_argument("projects", type=pathlib.Path, nargs="+")

    args = ap.parse_args()
    if args.cmd == "simulate":
        bundle = SongBundle.from_zip(args.input) if args.input.suffix == ".zip" else SongBundle.from_bin(args.input, args.bank_base)
        print(json.dumps(SpecOracle(bundle).run(args.frames), indent=2))
        return 0
    if args.cmd == "extract-vgm":
        print(json.dumps(extract_vgm(args.vgm), indent=2))
        return 0
    if args.cmd == "gen-stimuli":
        created = build_synthetic_stimuli(args.out_dir)
        for p in created:
            print(p)
        return 0
    if args.cmd == "verify":
        return run_verify(args.deck_jar, args.projects, args.frames)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
