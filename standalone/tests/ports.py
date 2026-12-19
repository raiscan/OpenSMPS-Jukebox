# SPDX-License-Identifier: MIT
"""Capture timestamped sound writes from an instrumented BlastEm libretro core."""

import argparse
import ctypes as c
import os
from pathlib import Path
from struct import iter_unpack
import tempfile
import sys

from .playback import player


def capture(core, rom, frames, pal):
    """One capture per process. Keep the original input cartridge untouched."""
    image = bytearray(rom.read_bytes())
    if pal:
        image[0x1f0:0x200] = b"E".ljust(16)
    with tempfile.TemporaryDirectory(prefix="opensmps-ports-") as tmp, tempfile.TemporaryFile() as trace:
        path = Path(tmp) / "song.bin"
        path.write_bytes(image)
        os.environ["OPENSMPS_TRACE_FD"] = str(os.dup(trace.fileno()))
        flush = c.CDLL(None).fflush
        ends = []
        with player(c.CDLL(str(core.resolve())), path, pal) as (advance, *_):
            for _ in range(frames):
                advance(1)
                flush(None)
                ends.append(os.lseek(trace.fileno(), 0, os.SEEK_CUR))
        if not ends[-1]:
            raise RuntimeError("No sound writes. Check that log_ports.o was linked.")
        trace.seek(0)
        start = 0
        for frame, end in enumerate(ends):
            for clock, event in iter_unpack("=II", trace.read(end - start)):
                yield frame, clock, event & 65535, event >> 16
            start = end


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("core", type=Path, help="Trusted instrumented BlastEm libretro core")
    parser.add_argument("rom", type=Path)
    parser.add_argument("--frames", type=int, default=240)
    parser.add_argument("--pal", action="store_true")
    args = parser.parse_args()
    # Some cores send their own diagnostics to stdout from C. Reserve a
    # separate descriptor for the trace, leaving the core on stderr.
    with os.fdopen(os.dup(sys.stdout.fileno()), "w") as trace:
        os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
        for event in capture(args.core, args.rom, args.frames, args.pal):
            print(*event, file=trace)
