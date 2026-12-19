# SPDX-License-Identifier: MIT
"""Make a short, deliberately busy native project from the test kit."""

from argparse import ArgumentParser
from base64 import b64encode
import json
from pathlib import Path

from ..driver.tools.smpsbuild import Song, header
from ..package import read_native


def chord_project():
    """Change every instrument together, with a new drum rate on every chord."""
    source = Path(__file__).parent / "fixtures" / "groove-loop.native.smps.json"
    kit = read_native(source)
    voices = int.from_bytes(kit.data[:2], "little")
    bank = Song()
    header(bank, "patches", [(i, 0, 0) for i in range(6)],
           [(i, 0, 0, 0, 1) for i in range(6, 9)], div=1, tempo=0)
    for lane in range(9):
        bank.label(lane)
        for i in range(12):
            if lane == 0:
                bank.db(0x81 + i % 2, 12)
            elif lane <= 5:
                # Reset the same controls a clip might set at its start.
                bank.db(0xEF, (i + lane) % kit.voice_count, 0xE4, 0x6A + i % 3,
                        0xE0, 0x80 if (lane+i) % 2 else 0x40, 0xED, 0x40,
                        0xE1, 0, 0xE8, 0, 0xFA, 0xB2 + lane + i % 7, 12)
            else:
                if lane == 8:
                    bank.db(0xF3, 0xE7)
                bank.db(0xE4, 0x78, 0xE1, 0, 0xE8, 0, 0xF5, 1, 0x9C + lane, 12)
        bank.db(0xF2)
    bank.label("patches")
    bank.data.extend(kit.data[voices:voices + 25*kit.voice_count])
    project = json.loads(source.read_bytes())
    project["name"] = "Five patch changes"
    project["ticksPerBeat"] = 24
    project["nativeProgram"].update(bankBase64=b64encode(bank.resolve()).decode(), previewFrames=160)
    return project


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="New .smps.json file")
    with parser.parse_args().output.open("x", encoding="utf-8") as output:
        json.dump(chord_project(), output, indent=2)
        output.write("\n")
