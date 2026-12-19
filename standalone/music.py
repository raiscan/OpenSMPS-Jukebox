# SPDX-License-Identifier: MIT
"""Check reachable music, relocate native banks and score the note view.

Follow the addresses the player actually reads. Scanning the bank for flag
bytes would mistake FM instruments, unreachable data and operands for code.
"""

from dataclasses import dataclass
from struct import pack, pack_into, unpack_from

from .package import MusicError, Song


@dataclass
class Note:
    frame: int
    until: int
    pitch: int
    channel: int
    fill: int


@dataclass(frozen=True)
class Music:
    bank: bytes
    score: bytes
    loops: bool
    tempo: int


# Operand counts for the subset accepted by this build.
ARGS = {
    0xE0: 1, 0xE1: 1, 0xE3: 0, 0xE4: 1, 0xE5: 2, 0xE6: 1, 0xE7: 0,
    0xE8: 1, 0xEC: 1, 0xED: 1, 0xEF: 1, 0xF0: 4, 0xF1: 2, 0xF2: 0, 0xF3: 1,
    0xF4: 1, 0xF5: 1, 0xF6: 2, 0xF7: 4, 0xF8: 2, 0xF9: 0, 0xFA: 0,
    0xFB: 1, 0xFF: 1,
}
META_ARGS = {0: 1, 4: 1, 5: 4, 6: 2}
FLOW = {0xE3, 0xF2, 0xF6, 0xF7, 0xF8, 0xF9}
FM_ONLY = {0xE5, 0xE6, 0xEF}
PSG_ONLY = {0xEC, 0xF3, 0xF5}
DAC, NOISE = 10, 9


def signed(value):
    return (value + 128) % 256 - 128


def word(data, pos):
    return unpack_from("<H", data, pos)[0]


def staff(pitch):
    return 7 * (pitch // 12) + (0, 0, 1, 1, 2, 3, 3, 4, 4, 5, 5, 6)[pitch % 12]


def make_score(notes, end):
    """Place the 60 Hz display events on a diatonic staff."""
    tonal = [staff(n.pitch) for n in notes if n.channel < NOISE]
    low, high = min(tonal, default=0), max(tonal, default=0)
    step = min(6, 136 / max(1, high - low))
    score = bytearray(pack(">4H", 2, 0, len(notes), end))
    for n in sorted(notes, key=lambda n: (n.frame, n.channel)):
        start = n.frame
        length = n.until - start
        if n.fill:
            length = min(n.fill, length)
        icon = n.channel
        if n.channel == DAC:
            icon = 10 + min(3, n.pitch - 0x81)
            row, length = 160, 0
        elif n.channel == NOISE:
            row = 150
        else:
            row = round(72 + ((high + low) / 2 - staff(n.pitch)) * step)
            if n.pitch % 12 in (1, 3, 6, 8, 10):
                icon |= 0x80
        score.extend(pack(">HHBBBB", start, length, row, icon, n.pitch, n.channel))
    return bytes(score)


class Reader:
    def __init__(self, song: Song, passes: int):
        self.song = song
        self.data = song.data
        self.passes = passes
        self.notes = []
        self.relocations = {}
        self.frame = 0
        self.looping = False
        self.occupied = {}
        h = song.header
        if h + 6 > len(self.data):
            raise MusicError("Truncated header")
        fm, psg, self.divider, self.tempo = self.data[h + 2:h + 6]
        self.header_size = 6 + fm * 4 + psg * 6
        if not 1 <= fm <= 6 or psg > 3 or h + self.header_size > len(self.data):
            raise MusicError("Invalid Type 2 track counts or incomplete track table")
        self.lanes = [(h + 6 + 4*i, i - 1 if i else DAC) for i in range(fm)]
        self.lanes.extend((h + 6 + 4*fm + 6*i, 6 + i) for i in range(psg))
        self.claim(h, self.header_size, "header")
        self.voices = song.voice_count
        if word(self.data, h):
            ptr = self.pointer(h)
            if ptr + self.voices * 25 > len(self.data):
                raise MusicError("Truncated FM voice table")
            self.claim(ptr, self.voices * 25, "voices")
        elif self.voices:
            raise MusicError("Declared local voices have no table")
        else:
            self.voices = len(song.global_voices) // 25

    def claim(self, pos, length, kind="stream"):
        owner = (pos, kind)
        for i in range(pos, pos + length):
            if self.occupied.setdefault(i, owner) != owner:
                raise MusicError(f"Overlapping header, data or operands at 0x{i:04X}")

    def pointer(self, pos):
        offset = word(self.data, pos) - self.song.base
        if not 0 <= offset < len(self.data):
            raise MusicError(f"Pointer at 0x{pos:04X} leaves the bank")
        self.relocations[pos] = offset
        return offset

    def lane(self, header, channel):
        """Yield a scaled duration at each time-bearing stream unit."""
        data = self.data
        psg = 6 <= channel <= 8
        fm = channel < 6
        if not word(data, header):
            return
        pc = self.pointer(header)
        transpose = signed(data[header + 2])
        if psg:
            self.envelope(data[header + 4], True)
            self.envelope(data[header + 5], False)
        duration, fill, noise, pitch = self.divider or 256, 0, 0, None
        stack, counters, jumps = [], {}, {}
        hold = voiced = False
        last = None
        commands = 0
        for _ in range(200000):
            if pc >= len(data):
                raise MusicError("Stream exceeds the song or note view")
            pos = pc
            op = data[pos]
            pc += 1
            if op < 0xE0:
                if op >= 0x80:
                    if op == 0x80:
                        pitch = None
                    elif channel == DAC:
                        if op not in self.song.samples:
                            raise MusicError(f"Missing sample for hit 0x{op:02X}")
                        pitch = op
                    else:
                        if fm and not voiced:
                            raise MusicError(f"FM note before a voice selection at 0x{pos:04X}")
                        index = op - 0x81 + transpose
                        if not 0 <= index < (96 if fm else 84):
                            raise MusicError(f"Pitch outside the supported range at 0x{pos:04X}")
                        pitch = (36 if psg else 12) + index
                    if pc < len(data) and data[pc] < 0x80:
                        duration = (data[pc] * self.divider) & 255 or 256
                        pc += 1
                else:
                    duration = (op * self.divider) & 255 or 256
                self.claim(pos, pc - pos)
                commands = 0
                lane = NOISE if noise else channel
                if pitch is None:
                    last = None
                elif not (hold and last and (last.pitch, last.channel) == (pitch, lane)):
                    last = Note(self.frame, self.frame, pitch, lane, fill)
                    self.notes.append(last)
                yield duration
                if last:
                    last.until = self.frame
                hold = False
                continue

            commands += 1
            if commands > 48:
                raise MusicError(f"Too many commands without a timed event at 0x{pos:04X}")
            if (op not in ARGS or (channel == DAC and op not in FLOW | {0xE0, 0xFF})
                    or (fm and op in PSG_ONLY) or (psg and op in FM_ONLY | {0xE0})):
                raise MusicError(f"Unsupported command 0x{op:02X} at 0x{pos:04X}")
            pc += ARGS[op]
            if op == 0xFF and pc <= len(data):
                sub = data[pos + 1]
                if sub not in META_ARGS or (sub in (5, 6) and not fm):
                    raise MusicError(f"Unsupported meta-command FF {sub:02X} at 0x{pos:04X}")
                pc += META_ARGS[sub]
            if pc > len(data):
                raise MusicError(f"Truncated command at 0x{pos:04X}")
            self.claim(pos, pc - pos)
            arg = data[pos + 1] if ARGS[op] else None
            if op in (0xE3, 0xF2):
                return
            if op in (0xF6, 0xF7, 0xF8):
                target = self.pointer(pc - 2)
                if op == 0xF7:
                    if arg > 7 or data[pos + 2] == 0:
                        raise MusicError("Expected loop index 0..7 and a non-zero count")
                    count = counters.get(arg, data[pos + 2]) - 1
                    if not count:
                        counters.pop(arg, None)
                        continue
                    counters[arg] = count
                elif op == 0xF8:
                    if len(stack) >= 4:
                        raise MusicError("More than four nested calls")
                    stack.append(pc)
                elif target <= pos:
                    key = (pos, tuple(stack), tuple(sorted(counters.items())),
                           transpose, noise, pitch, duration, fill, hold, voiced)
                    count, previous = jumps.get(key, (0, -1))
                    if self.frame == previous:
                        raise MusicError(f"Untimed jump cycle at 0x{pos:04X}")
                    if count:
                        self.looping = True
                        if count + 1 >= self.passes:
                            return
                    jumps[key] = (count + 1, self.frame)
                pc = target
            elif op == 0xF9:
                if not stack:
                    raise MusicError(f"Return without a call at 0x{pos:04X}")
                pc = stack.pop()
            elif op == 0xEF:
                if not fm or arg >= self.voices:
                    raise MusicError(f"Missing or external FM voice {arg} at 0x{pos:04X}")
                voiced = True
            elif op == 0xE7:
                hold = True
            elif op == 0xE8:
                fill = (arg * self.divider) & 255
            elif op == 0xED:
                transpose = signed(arg - 0x40)
            elif op == 0xFB:
                transpose = signed(transpose + arg)
            elif op == 0xF3:
                if channel != 8 or (arg and not 0xE0 <= arg <= 0xE7):
                    raise MusicError("Noise requires PSG3 and mode 00 or E0..E7")
                noise = arg
            elif op == 0xF1:
                self.envelope(data[pos + 2] if fm else arg, True)
            elif op in (0xF4, 0xF5):
                self.envelope(arg, op == 0xF4)
            elif op == 0xFF:
                if arg == 0:
                    self.tempo = data[pos + 2]
                elif arg == 4:
                    self.divider = data[pos + 2]
                elif arg == 6:
                    self.envelope(data[pos + 2], False)
        raise MusicError("Expanded stream exceeds the validation budget")

    def envelope(self, index, modulation):
        directory = self.song.modulation if modulation else self.song.volume
        if index and (index not in directory or (modulation and index > 127)):
            kind = "modulation" if modulation else "PSG volume"
            raise MusicError(f"Missing {kind} envelope {index}")

    def relocate(self):
        # Move a native header to the front without making the bank larger.
        # Code before it moves right, code after it stays in place.
        h = self.song.header
        size = self.header_size

        def address(offset):
            if offset < h:
                return offset + size
            if offset < h + size:
                return offset - h
            return offset

        data = bytearray(self.data[h:h+size] + self.data[:h] + self.data[h+size:])
        for pos, offset in self.relocations.items():
            pack_into("<H", data, address(pos), address(offset))
        if not word(self.data, h) and self.voices:
            pack_into("<H", data, 0, len(data))
            data.extend(self.song.global_voices)
        return bytes(data)

    def read(self):
        # Walk lanes in chip order. Changes to tempo and divider are global.
        # FF 00 changes the increment, leaving the accumulator intact.
        lanes = [self.lane(h, c) for h, c in self.lanes]
        remaining = [1] * len(lanes)
        accumulator = self.tempo
        while any(remaining):
            if self.frame > 65535 or len(self.notes) > 65535:
                raise MusicError("Note view exceeds 65535 updates or events. Try fewer display passes")
            if self.frame:
                accumulator += self.tempo
            delay = accumulator > 255
            accumulator &= 255
            for i, left in enumerate(remaining):
                if not left:
                    continue
                # The player adds one to the 8-bit counter before decrement
                # on delay frames. A freshly loaded 256 is stored as zero.
                if delay:
                    left = (left & 255) + 1
                remaining[i] = left - 1 if left > 1 else next(lanes[i], 0)
            if any(remaining):
                self.frame += 1
        score = make_score(self.notes, self.frame)
        return Music(self.relocate(), score, self.looping, self.tempo)


def prepare(song: Song, passes=2) -> Music:
    try:
        return Reader(song, passes).read()
    except MusicError as exc:
        raise MusicError(f"{song.name}: {exc}") from exc
