# SPDX-License-Identifier: MIT
"""Make a short, deliberately busy native project from the test kit."""

from argparse import ArgumentParser
from base64 import b64encode
import json
from pathlib import Path

from ..driver.tools.smpsbuild import Song, header
from ..package import read_native


def chord_project(changes=5, ticks=12, chords=12, extra=0, drums=True, tone=None, *,
                  moving_psg=False, vary_attack=False, fast_snare=False, voice_offset=0,
                  rest_chords=()):
    """Change every instrument together, with a new drum rate on every chord.

    Every lane rests through the chords listed in rest_chords.
    """
    if not (0 <= changes <= 5 and 1 <= ticks <= 127 and chords >= 2 and 0 <= extra <= 32):
        raise ValueError("Invalid chord exercise")
    source = Path(__file__).parent / "fixtures" / "groove-loop.native.smps.json"
    kit = read_native(source)
    if not (0 <= voice_offset <= 128 - kit.voice_count):
        raise ValueError("Voice offset exceeds local S3K voice range")
    voices = int.from_bytes(kit.data[:2], "little")
    bank = Song()
    header(bank, "patches", [(i, 0, 0) for i in range(6)],
           [(i, 0, 0, 0, 1) for i in range(6, 9)], div=1, tempo=0)
    for lane in range(9):
        bank.label(lane)
        for i in range(chords):
            if i in rest_chords and i:
                bank.db(0x80, ticks)
                continue
            if lane == 0:
                if tone is not None:
                    bank.db(0x81 if i == 0 else 0x80, ticks)
                else:
                    bank.db(0x81 + i % 2 if drums else 0x80, ticks)
            elif lane <= 5:
                # Reset the same controls a clip might set at its start.
                if not i or lane <= changes:
                    bank.db(0xEF, voice_offset + (i + lane) % kit.voice_count)
                bank.db(0xE4, 0x6A + i % 3,
                        0xE0, 0x80 if (lane+i) % 2 else 0x40, 0xED, 0x40,
                        0xE1, 0, 0xE8, 0, 0xFA)
                # Redundant zero detunes deliberately tax the command reader
                # without changing the requested pitches or the patch count.
                for _ in range(extra):
                    bank.db(0xE1, 0)
                bank.db(0xB2 + lane + i % 7, ticks)
            else:
                if lane == 8:
                    bank.db(0xF3, 0xE7)
                pitch = 0x9C + lane + (i % 5 if moving_psg else 0)
                bank.db(0xE4, 0x78, 0xE1, 0, 0xE8, 0, 0xF5, 1, pitch, ticks)
        bank.db(0xF2)
    bank.label("patches")
    patches = bytearray(25 * voice_offset) + bytearray(kit.data[voices:voices + 25*kit.voice_count])
    if vary_attack:
        # Only the last operator differs. A partial match must still
        # load the new attack rates on every patch change.
        for voice in range(kit.voice_count):
            patches[25 * (voice_offset + voice) + 8] = 31 - voice
    bank.data.extend(patches)
    project = json.loads(source.read_bytes())
    project["name"] = f"{changes} patch changes / {ticks} ticks"
    project["ticksPerBeat"] = 24
    project["nativeProgram"].update(bankBase64=b64encode(bank.resolve()).decode(),
                                    localVoiceCount=kit.voice_count + voice_offset,
                                    previewFrames=ticks * chords + 16)
    if tone is not None:
        data, rate = tone
        project["samples"] = [dict(id="probe", name="Tone", rate=rate,
                                   pcmBase64=b64encode(data).decode())]
        project["nativeProgram"]["dacSlots"] = [dict(note=129, sampleId="probe", rate=rate)]
    elif not drums:
        project["samples"] = []
        project["nativeProgram"]["dacSlots"] = []
    elif fast_snare:
        slot = next(s for s in project["nativeProgram"]["dacSlots"] if s["note"] == 0x82)
        sample = next(s for s in project["samples"] if s["id"] == slot["sampleId"])
        sample["rate"] = slot["rate"] = 1
    return project


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="New .smps.json file")
    with parser.parse_args().output.open("x", encoding="utf-8") as output:
        json.dump(chord_project(), output, indent=2)
        output.write("\n")
