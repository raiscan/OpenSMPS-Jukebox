# SPDX-License-Identifier: MIT
"""Build a complete jukebox cartridge without a retail ROM."""

from argparse import ArgumentParser
from pathlib import Path
from subprocess import CalledProcessError, run
import sys
import tempfile

from .assemble import assemble
from .dpcm import MODES
from .image import cartridge, encode_samples
from .package import MusicError, read_native, read_package


def format_sample_report(note, rate, item):
    kind = "DPCM" if item.dpcm else "PCM"
    detail = f"{len(item.data)} bytes (saved {item.saved} bytes"
    if item.lossy and item.snr_db is not None:
        detail += f", SNR {item.snr_db:.2f} dB"
    detail += ")"
    return f"    DAC {note:02X} (rate {rate:02X}): {kind}, {detail}"


def load(path, deck):
    if path.name.endswith(".smps.json"):
        if not deck:
            return read_native(path)
        with tempfile.TemporaryDirectory(prefix="opensmps-export-") as work:
            out = Path(work) / "song.smps.zip"
            run(["java", f"-Djava.io.tmpdir={work}", "-jar", deck, "export", path, out,
                 "--format", "package"], check=True)
            return read_package(out)
    return read_package(path)


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("inputs", type=Path, nargs="+", help="Deck packages or .smps.json projects")
    parser.add_argument("--deck", type=Path, help="Headless Deck JAR for project inputs")
    parser.add_argument("--tools", type=Path, help="Directory containing AS and p2bin")
    parser.add_argument("-o", "--output", type=Path, required=True, help="New .bin or .gen file")
    parser.add_argument("--autoplay", type=int, metavar="N", help="Play entry N at boot (first = 1)")
    parser.add_argument("--passes", type=int, default=2,
                        help="Traversals to display for looping tracks. Audio keeps looping")
    parser.add_argument("--dpcm", choices=MODES, default="exact",
                        help="DAC sample encoding: exact (lossless DPCM only, default), "
                             "all (encode every sample as DPCM), or off (8-bit PCM)")
    args = parser.parse_args()
    try:
        if len(args.inputs) > 99:
            raise MusicError("A jukebox holds at most 99 songs")
        if args.output.exists():
            raise MusicError(f"{args.output} already exists")
        songs = [load(path, args.deck) for path in args.inputs]
        encoded = encode_samples(songs, args.dpcm)
        for i, song in enumerate(songs, 1):
            print(f"{i:2}. {song.name} ({len(song.data)} bytes, {len(song.samples)} DAC hits)")
            for note, sample in sorted(song.samples.items()):
                print(format_sample_report(note, sample.rate, encoded[sample.pcm]))
            if song.rom_derived:
                print(f"Warning: {song.name} declares ROM-derived data. Keep this build private.",
                      file=sys.stderr)
        front = assemble(driver=False, tools=args.tools)
        z80 = assemble(tools=args.tools)
        autoplay = None if args.autoplay is None else args.autoplay - 1
        rom = cartridge(front, z80, songs, autoplay, args.passes, dpcm=args.dpcm, encoded=encoded)
        with args.output.open("xb") as output:
            output.write(rom)
        print(f"Wrote {len(rom) // 1024} KiB to {args.output} ({len(z80)} driver bytes)")
    except (CalledProcessError, MusicError, OSError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
