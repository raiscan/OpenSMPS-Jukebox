# Does the Z80 play what I wrote?

Run these commands from the repository root. The first check needs Python
3.10 or later. The second adds the Deck CLI. For the third you'll also need
the bundled AS tools, a C11 compiler called `cc` and one external header.

## Check the cartridge builder

```sh
python3 -m unittest discover -s standalone/tests
```

These tests cover the header and bank layout, moving a native song with
code before the header, voice and sample bindings, the score, tempo,
counted loops and the cartridge checksum. Several inputs are deliberately
broken. The builder should reject them before they reach the console.

## Check the reference against Deck

Give `DECK` the path to the headless JAR and `EXAMPLES` the path to
[Deck's examples](https://github.com/raiscan/open-smps-deck/tree/master/examples).
Set `STIMULI` to an empty directory for generated projects.

```sh
SONGS=standalone/tests/fixtures
python3 standalone/spec/oracle.py gen-stimuli "$STIMULI"
python3 standalone/spec/oracle.py verify --deck-jar "$DECK" \
  "$EXAMPLES"/*.smps.json "$STIMULI"/*.smps.json "$SONGS"/*.smps.json
```

This compares the Python [reference interpreter](../spec/README.md) with
register writes from Deck's VGM export. For a looping native bank we use
the duration in the VGM header. The [fixture guide](fixtures/README.md) includes the tuning,
attack counts and individual frames you can check by hand.

## Run the assembled code

Set `CHIPS` to the directory containing
[floooh/chips' z80.h](https://github.com/floooh/chips/blob/7ef8776f637a6424ac615da64de6b968b06de791/chips/z80.h).
For that revision the SHA-256 of the header is
`6ca70ffd91b1bdbaf00f7a41e7092b326145fd1c95dcdd7bb01183370de734f3`.
It is only used for this test. You don't need to put a copy in this tree.

```sh
python3 -m standalone.tests.conformance --chips "$CHIPS" --deck "$DECK"
python3 -m standalone.tests.conformance --chips "$CHIPS" --deck "$DECK" --pal
```

With no song arguments these check all four fixtures. To include the six
Deck examples and seven extra timing and control tests as well, run

```sh
for region in "" "--pal"
do
  python3 -m standalone.tests.conformance --chips "$CHIPS" --deck "$DECK" \
    $region "$SONGS"/*.smps.json "$EXAMPLES"/*.smps.json "$STIMULI"/*.smps.json || exit 1
done
```

For a quick check without Java use `python3 -m standalone.tests.conformance
--chips "$CHIPS" standalone/tests/fixtures/groove-loop.native.smps.json`.
You can also supply SMPS packages directly. All songs go into one image,
so shared samples and bank changes are exercised. To check the exact bytes
of an existing `--autoplay 1` build, use `--compare` and repeat its input
order and `--passes` value. For the one-song example in the main README run

```sh
python3 -m standalone.tests.conformance --chips "$CHIPS" --compare groove.bin \
    --passes 24 "$SONGS/groove-loop.native.smps.json"
```

[chip_trace.c](chip_trace.c) loads the Z80 image and mailbox from each
cartridge, runs the CPU and records chip writes with their frame and cycle.
[conformance.py](conformance.py) checks the following against the reference.

- Every FM attack, including the 21 patch bytes, four scaled operator levels,
  SSG-EG settings, pitch and pan
- Pitch, pan and levels throughout each sustained note
- Audible PSG and noise state, including the pitch of PSG3 when it clocks the noise
- DAC starts, sample addresses and the value of each PCM byte actually written
- Missed interrupts, late updates and driver errors

On PAL, two updates can land in one display frame. The check keeps both
FM attacks in order and compares the final sounding state of each frame.

The test models a scanline of INT, 262 or 313 lines of 228 Z80 clocks,
a YM busy interval and repeating 3, 3, 4 clock waits for banked reads.
Those are approximations. The 68000, VDP and analogue output aren't simulated.
There are also [hardware timing notes](https://plutiedev.com/mirror/kabuto-hardware-notes)
worth reading if you want to repeat this on a console.

A drum hit can interrupt another. Even when a hit runs to completion, the
driver can advance over some bytes while it is busy sequencing notes.
The test prints the median duration and fraction of PCM bytes played for
hits that reached their final byte. It doesn't count interrupted or skipped
tails in those medians. A passing comparison is no substitute for listening
to the whole cartridge.

## Change all five voices at once

How much can the driver do in one frame? Try changing the FM patches, pan
and levels on all five channels together. On every chord we also play a
kick or snare, change the DAC rate and restart the three PSG parts.
[This generator](patch_changes.py) uses the instruments in the test groove.
It writes a native project you can open in Deck or play on its own.

```sh
work=$(mktemp -d)
song="$work/changes.smps.json"
python3 -m standalone.tests.patch_changes "$song"
python3 -m standalone.tests.conformance --chips "$CHIPS" --fade-sweep "$song"
python3 -m standalone.tests.conformance --chips "$CHIPS" --fade-sweep --pal "$song"
```

The first run in each region checks all 60 FM attacks and 12 drum starts,
including the amount of the attack the player can skip in the first
partial frame. The next twelve runs move the start of a fade one frame
at a time and check the FM and drum timing during the first second. That
catches the case where the fade sends all the volume writes a second time
and the drum slips into the next frame.

## Run the whole cartridge

The Z80 tests above can't tell you if the song list works or if the left
and right speakers are the right way round. Build the four-song demo in
the [order shown here](../README.md#try-your-own-song). Set `CORE` to a
trusted local [libretro](https://docs.libretro.com/development/cores/developing-cores/)
library for Genesis Plus GX or BlastEm. The test loads it in this process.
No emulator or game data is supplied.

```sh
python3 -m standalone.tests.playback "$CORE" test-songs.bin
python3 -m standalone.tests.playback "$CORE" test-songs.bin --pal
```

This runs the 68000 and Z80 together. It uses a temporary copy of the
cartridge, requests Europe in the copy for the PAL run, operates the pad
and checks the jukebox's work RAM and the emulator's stereo output. The
calibration plays the same frequency words in both regions. In both
emulators we measured about 440.5 Hz for the first FM A on NTSC and
436.5 Hz on PAL. The pitch tables are unchanged. The extra updates on
PAL compensate for the difference in video speed.

### By hand

Build the [four-song cartridge](../README.md#try-your-own-song). Let the
first song loop twice, press Down to start the lead exercise and Down
again to play the groove once. Check the last song in headphones. The
first eight As should be centred, followed by one on the left and one
on the right. Try B to stop, A to restart, Start to return to the list
and Left to fade a playing song. Check both 50 Hz and 60 Hz if available.
