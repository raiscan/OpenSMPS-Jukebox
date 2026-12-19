# SPDX-License-Identifier: MIT
"""Play the four-song demo in a libretro core and check the actual audio.

Run once per process. Pass a trusted local emulator library. No BIOS, game
image, existing save directory or audio device is required.
"""

import argparse
from array import array
from contextlib import contextmanager
import ctypes as c
import math
import os
from pathlib import Path
from struct import unpack_from
import tempfile


class SystemInfo(c.Structure):
    _fields_ = [("name", c.c_char_p), ("version", c.c_char_p), ("extensions", c.c_char_p),
                ("fullpath", c.c_bool), ("block_extract", c.c_bool)]


class Game(c.Structure):
    _fields_ = [("path", c.c_char_p), ("data", c.c_void_p),
                ("size", c.c_size_t), ("meta", c.c_char_p)]


class AV(c.Structure):
    _fields_ = [("geometry", c.c_uint * 4), ("aspect", c.c_float),
                ("fps", c.c_double), ("rate", c.c_double)]


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def rms(values):
    return math.sqrt(sum(v*v for v in values) / len(values))


def frequency(values, rate):
    # Hysteresis avoids counting the small steps either side of zero twice.
    threshold = (max(values) - min(values)) / 8
    crossings = []
    low = False
    for pos, sample in enumerate(values):
        if sample < -threshold:
            low = True
        elif low and sample > threshold:
            crossings.append(pos)
            low = False
    check(len(crossings) > 2, "Could not measure the calibration tone")
    return (len(crossings) - 1) * rate / (crossings[-1] - crossings[0])


@contextmanager
def player(core, path, pal):
    binary = path.read_bytes()
    data = c.create_string_buffer(binary)
    game = Game(os.fsencode(path), c.addressof(data), len(binary), None)
    directory = os.fsencode(path.parent)
    callbacks = []
    button = None
    audio = bytearray()

    # Only the libretro v1 calls needed for this particular test.
    def bind(name, handler, result, *args):
        callback = c.CFUNCTYPE(result, *args)(handler)
        callbacks.append(callback)
        getattr(core, "retro_set_" + name)(callback)

    def environment(command, ptr):
        if command in (9, 31):  # System and save directories
            c.cast(ptr, c.POINTER(c.c_char_p))[0] = directory
            return True
        return command == 10  # Any pixel format. No video buffer access.

    def batch(ptr, count):
        audio.extend(c.string_at(ptr, 4 * count))
        return count

    bind("environment", environment, c.c_bool, c.c_uint, c.c_void_p)
    bind("video_refresh", lambda *_: None, None, c.c_void_p, c.c_uint, c.c_uint, c.c_size_t)
    bind("input_poll", lambda: None, None)
    bind("input_state", lambda p, dev, i, k: int(p == 0 and dev == 1 and k == button),
         c.c_int16, c.c_uint, c.c_uint, c.c_uint, c.c_uint)
    bind("audio_sample", lambda l, r: audio.extend(array('h', (l, r))), None, c.c_int16, c.c_int16)
    bind("audio_sample_batch", batch, c.c_size_t, c.c_void_p, c.c_size_t)
    core.retro_load_game.restype = c.c_bool
    core.retro_get_memory_data.restype = c.c_void_p
    core.retro_get_memory_size.restype = c.c_size_t
    info = SystemInfo()
    core.retro_get_system_info(c.byref(info))
    # The cores wire the three face buttons to different RetroPad IDs.
    key_a, key_b = (0, 8) if info.name == b"BlastEm" else (1, 0)
    core.retro_init()
    loaded = core.retro_load_game(c.byref(game))
    try:
        check(loaded, "Core rejected the cartridge")
        av = AV()
        core.retro_get_system_av_info(c.byref(av))
        check((av.fps < 55) == pal, f"Unexpected region, {av.fps:.3f} Hz")

        def advance(frames, key=None):
            nonlocal button
            audio.clear()
            button = key
            # A pad read can straddle the core's frame boundary. Hold the
            # button over three frames, well below the cursor repeat delay.
            for frame in range(frames):
                core.retro_run()
                if frame == 2:
                    button = None

        yield advance, audio, av, info.name.decode(), key_a, key_b
    finally:
        if loaded:
            core.retro_unload_game()
        core.retro_deinit()


def exercise(core, path, pal):
    check(path.read_bytes()[0x10000:0x1000a] == b"OSDJ\x00\x03\x00\x04\x00\x00",
          "Use the four-song demo in the order given in standalone/README.md")
    with player(core, path, pal) as (advance, audio, av, name, key_a, key_b):
        ram = core.retro_get_memory_data(2)
        check(ram and core.retro_get_memory_size(2) >= 65536, "Core did not expose work RAM")
        print(f"{name} at {av.fps:.3f} Hz, {av.rate:.1f} samples/s")

        def run(frames, key=None):
            advance(frames, key)
            # RAM_Start in jukebox.asm. Cores can store the words either way round.
            state = bytearray(c.string_at(ram + 0x8000, 32))
            if state[14] == 4:
                state[::2], state[1::2] = state[1::2], state[::2]
            playing, count, region, view, tick = unpack_from(">hH9xBBxi", state, 12)
            check(count == 4 and bool(region) == pal, "Host lost the song list or region")
            return playing, view, tick

        # Start with a whole loop, then go down the list without reloading the ROM.
        _, _, first = run(100)
        song, view, tick = run(500)
        check(song == 0 and view == 1 and tick >= 480, "Did not play through the first loop")
        check(tick - first == (600 if pal else 500), "Note display drifted from the music")
        check(audio and rms(array('h', audio)[-12000:]) > 50, "Loop went quiet")
        for target in (1, 2):
            check(run(80, 5)[0] == target and rms(array('h', audio)[-12000:]) > 50,
                  f"Could not hear entry {target + 1}")
        check(run(20, 5)[0] == 3, "Could not select the tuning exercise")

        levels, tones = [], []
        for i in range(14):
            for _ in range(100):
                if run(1)[2] >= 90 * i + 14:
                    break
            else:
                raise AssertionError("Calibration playhead stalled")
            run(26 if pal else 31)
            pcm = array('h', audio)
            left, right = pcm[::2], pcm[1::2]
            levels.append((rms(left), rms(right)))
            freq = frequency(right if i == 9 else left, av.rate)
            expected = 436.5 if pal else 440.5
            check(abs(freq - expected) < 1, f"Probe {i} out of tune at {freq:.2f} Hz")
            tones.append(freq)
        print("A4 in Hz", *(round(f, 1) for f in tones))
        check(levels[8][0] > levels[8][1] * 5 and levels[9][1] > levels[9][0] * 5,
              "Panned notes failed")
        for full, reduced, low in ((0, 10, 11), (5, 12, 13)):
            check(levels[full][0] > levels[reduced][0] > levels[low][0], "Volume step failed")

        check(run(8, 3)[:2] == (3, 0), "Start did not return to the song list")
        check(run(40, key_b)[0] == -1, "B did not stop")
        check(rms(array('h', audio)[-12000:]) < 50, "Still playing after stop")
        run(5, 4)  # Up
        check(run(60, key_a)[:2] == (2, 1), "A did not restart the selected song")
        check(run(80, 6)[0] == 2, "Left stopped the song too early")
        check(run(205)[:2] == (-1, 0), "Fade did not return to the list")
        check(rms(array('h', audio)[-12000:]) < 50, "Still playing after fade")
        print("PASS loop, song changes, tuning, pan, level, stop, restart and fade")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("core", type=Path, help="Trusted local libretro core library")
    parser.add_argument("demo", type=Path, help="Four-song demo cartridge")
    parser.add_argument("--pal", action="store_true", help="Use a Europe-only copy")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="opensmps-play-") as temp:
        image = bytearray(args.demo.read_bytes())
        if args.pal:
            image[0x1F0:0x200] = b"E".ljust(16)
        path = Path(temp) / "demo.bin"
        path.write_bytes(image)
        exercise(c.CDLL(str(args.core.resolve())), path, args.pal)


if __name__ == "__main__":
    main()
