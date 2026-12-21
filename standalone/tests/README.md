# Does the Z80 play what I wrote?

Run these commands from the repository root. The first check needs Python
3.10 or later. The second adds the Deck CLI. For the third you'll also need
the bundled AS tools, a C11 compiler called `cc` and one external header.
See [the results and known limits](RESULTS.md) for the measurements.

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

Use `--play-rom FILE` instead of `--compare FILE` to test a cartridge made by
Deck. Give the same songs in the same order, with the same patches, samples
and loops. This runs the driver and follows the pointers from the supplied
image. The music and note display can be packed differently. The driver must
match this checkout. The optional `--baseline-driver OLDER.bin` substitutes
an earlier standalone image in a fresh build and reports any skipped PCM
bytes. Use it for measuring the old player. The normal test fails on a skip.

[chip_trace.c](chip_trace.c) loads the Z80 image and mailbox from each
cartridge, runs the CPU and records chip writes with their frame and cycle.
[conformance.py](conformance.py) checks the following against the reference.

- Every FM attack, including the 21 patch bytes, four scaled operator levels,
  SSG-EG settings, pitch and pan
- Pitch, pan and levels throughout each sustained note
- Audible PSG and noise state, including the pitch of PSG3 when it clocks the noise
- Each noise restart in order, even if two identical writes land in the same PAL frame
- DAC starts, sample addresses and the value of each PCM byte actually written
- Missed interrupts, late updates and driver errors

On PAL, two updates can land in one display frame. The check keeps both
FM attacks in order and compares the final sounding state of each frame.

The test models a scanline of INT, 262 or 313 lines of 228 Z80 clocks,
a [YM busy interval and register timing checks](../driver/README.md#timing)
and repeating 3, 3, 4 clock waits for banked reads. Both CPU harnesses
provide the 224-line V counter at `7F08h`, starting at line 224 with
three extra clocks per read. That includes the backwards step in
blanking. The CPU tests don't run the 68000, a full VDP or an analogue
output stage.
There are also [hardware timing notes](https://plutiedev.com/mirror/kabuto-hardware-notes)
worth reading if you want to repeat this on a console.

A drum can interrupt another. The trace follows cartridge addresses
through the buffer so it can tell two identical sample bytes apart. It
checks each hit from the first byte to the last one heard, even if the
next hit cuts it short. The test reports gaps between writes in Z80 clocks.
When the hit list is intact it also reports the latest start relative to
the **requested** frame. A hit 12 clocks into the next PAL frame is 71,376
clocks from its target, so a missed deadline can't look like an early start.
Only hits reaching their final byte count towards the median duration.

### Check the sample clock and the ends of the banks

```sh
python3 -m standalone.tests.pcm --chips "$CHIPS"
python3 -m standalone.tests.pcm --chips "$CHIPS" --all-rates --dpcm off
python3 -m standalone.tests.pcm --chips "$CHIPS" --all-rates --dpcm all
```

Pass `--dpcm off` for pure 8-bit PCM or `--dpcm all` for 4-bit DPCM (including
two 16 KiB DPCM samples sharing a 32 KiB bank so the second finishes on `FFFFh`).
The default `--dpcm exact` uses DPCM only for lossless even-length samples.

This sends known data through the short tail paths, the lookahead threshold,
the 256-byte wrap and the last byte of a full bank. It checks both
sides of the `09` to `0A` refill change and every tail length with a
well-stocked queue. The quick run uses 15 rates, including both sides of the change from pairs to single bytes
and the first repeat of the interval table. The second command tries
every rate byte, including the slowest one at `00`.

For each isolated one-second tone we check every byte, limit the duration error
to 1% and measure how far each write strays from a straight line between
the first and last writes. The RMS limit is 700 Z80 clocks. At rate `0C`
we also slide a window of about 20 ms along the whole note, one sample
at a time. No window can be more than 3.5% long or short. Try this with
the same rate `0C` tone playing under five changing FM patches. A driver can
play every byte in order and still put an audible wobble on the note.

At `0A` we also check the intervals between neighbouring writes. A long
gap followed by a short one can disappear from the average while still
roughening a sound. Try a held chord, then change three or five voices
every six ticks. The [interval test](pcm.py) checks the RMS deviation
from 265.5 clocks, the longest gap and the worst 20 ms stretch.
[See how r6 and r7 compare](RESULTS.md#the-space-between-two-samples).

The separate overload test runs the five patch changes every six
ticks over a tone at `01`, `05` or `09`. Here we check that no gap
exceeds 2,000 clocks and the complete tone stays within 2% of its
nominal duration. We still check every byte and source address and
report the worst 20 ms window. The pitch can move considerably under
this load. See the [measurements](RESULTS.md#keeping-a-note-in-tune).

Both commands run in PAL and NTSC. They also put two
drums on consecutive updates 5 and 6, where PAL has to start both
within one display frame. These 64 pairs cover short and long first
hits at four rates. On PAL the first hit must play at least an eighth
of a frame's worth of whole bytes, up to its actual length. Changing
the second drum's rate must leave the first drum's timing within one
sample period. The second hit has to reach its final byte.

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

The first run in each region checks all 60 FM attacks, 12 drum starts
and the bytes between hits. The next twelve runs move the start of a fade one frame
at a time and check the FM and drum timing during the first second. That
catches the case where the fade sends all the volume writes a second time
and the drum slips into the next frame.

To compare with [the drum table](RESULTS.md#what-happened-to-the-drums)
use the same chord project and two more songs. Set `OLD` to the earlier
Z80 image and add `--baseline-driver "$OLD"` in place of `--fade-sweep`
when measuring that version.

```sh
for region in "" "--pal"
do
  python3 -m standalone.tests.conformance --chips "$CHIPS" --deck "$DECK" \
    $region --passes 4 --fade-sweep "$SONGS/groove-loop.native.smps.json" \
    "$song" "$EXAMPLES/dac-percussion.smps.json" || exit 1
done
```

## Find the first late note

Run the same load with progressively more patch changes, less time between
chords, more commands per note, or one sustained PCM tone under the chords.
Each line of the sweep describes a separate song in one region. The
default set has 18 songs. Add `--variants` to include four PCM variations,
seven 4-bit DPCM variations (drum and tone cases), and two uncached
high-voice-ID equivalents (`combined-hi-voices` and
`dpcm-combined-hi-voices`, using voice IDs `120..123`), and
`--require-match` to exit with a failure after reporting all the results
if any timing or playback check fails.

```sh
python3 -m standalone.tests.stress --sweep "$CHIPS" --require-match > sweep.jsonl
python3 -m standalone.tests.stress --sweep "$CHIPS" --variants --require-match > expanded.jsonl
python3 -m standalone.tests.stress --rate-sweep "$CHIPS" --require-match > rates.jsonl
python3 -m standalone.tests.stress --generate "$work/songs" --variants
```

In `spacing-1`, every tick brings a different patch on each FM part
and another kick or snare. PAL has to play two of these chords on
frames 5, 10 and 15. The extra songs move all three PSG pitches,
change the last operator's attack rate, use the fastest snare rate,
then try all three together, plus seven 4-bit DPCM variants of the
busiest drum and tone cases. The first 18 files keep their order and
contents. Add `--variants` to both `--generate` and `--benchmark` to
include the extra cases on the emulator too.

`--rate-sweep` sweeps all 256 kick rates (`81h`) and all 256 snare rates
(`82h`) on `combined`, `dpcm-combined`, `combined-hi-voices` and
`dpcm-combined-hi-voices` in NTSC and PAL, catching any rate-dependent
or high-voice-ID deadline miss under peak stress.

To regenerate the per-cell r6 vs #5 vs merged r7 comparison appendix and
run the documented overload probes (fade during `combined`, extra
commands on `combined`, and extra distinct `EF` uploads on FM1):

```sh
python3 -m standalone.tests.compare_r6 --chips "$CHIPS" --blastem "$BLASTEM/libblastem.so" \
  --out standalone/tests/RESULTS-R6-COMPARISON.md
python3 -m standalone.tests.compare_r6 --chips "$CHIPS" --overloads-only
```

Try adding `--rom-wait 0` to `--sweep` or `--rate-sweep`. That removes the extra
bus waits and exposes writes that reach the YM too quickly. Try
`--rom-wait 5` to see what happens with five extra clocks on every
cartridge read. These override the normal repeating 3, 3, 4 pattern.
The chip timing checks and display deadlines stay the same.

To compare a previous build directly, run the following with `OLD` set
to its assembled image. The r4 run should exit with a timing failure.

```sh
python3 -m standalone.tests.conformance --chips "$CHIPS" --pal \
  --baseline-driver "$OLD" "$work/songs/spacing-1.smps.json"
python3 -m standalone.tests.conformance --chips "$CHIPS" --pal "$work/songs/spacing-1.smps.json"
```

The generator saves each song as a small native Deck project (with 8-bit PCM
samples). To build standalone cartridges with the local builder, pass
`--dpcm all` for the `dpcm-*` cases and `--dpcm off` for the PCM cases;
`--benchmark` checks each ROM's DAC directory bit-15 flags before running
the emulator so a mismatched build fails immediately:

```sh
mkdir "$work/open"
for song in "$work/songs"/*.smps.json
do
  name=$(basename "$song" .smps.json)
  mode=off
  case "$name" in dpcm-*) mode=all ;; esac
  python3 -m standalone.build "$song" -o "$work/open/$name.bin" --autoplay 1 --dpcm "$mode" || exit 1
done
```

To compare two real cartridge builds using Deck's exporter (for the PCM cases;
the second build is optional and needs your own supported ROM — keep it and
the resulting cartridges private):

```sh
mkdir -p "$work/open" "$work/game"
for song in "$work/songs"/*.smps.json
do
  name=$(basename "$song" .smps.json)
  case "$name" in dpcm-*) continue ;; esac
  java -jar "$DECK" rom-jukebox "$work/open/$name.bin" "$song" --autoplay 1 || exit 1
  if [ -n "$GAME_ROM" ]; then
    java -jar "$DECK" rom-jukebox "$work/game/$name.bin" "$song" --rom "$GAME_ROM" --autoplay 1 || exit 1
  fi
done
```

### Time the sound ports in BlastEm

Use a fresh local checkout of [libretro/BlastEm](https://github.com/libretro/blastem/tree/b910633a2564a167939891c1c66b8b8de0c6f22f)
at that revision. Set `BLASTEM` to its absolute path. These Linux commands
use GNU ld's `--wrap` option to record the chip register, value and master
clock. Keep link-time optimisation off so the linker can see both calls.
The emulator and wrapper are only needed for this comparison.

```sh
cc -std=gnu11 -O2 -fPIC -I"$BLASTEM" -c standalone/tests/log_ports.c -o "$work/log_ports.o"
make -C "$BLASTEM" -j4 NOLTO=1 libblastem.so \
  LIBLDFLAGS="-Wl,--version-script=link.T -Wl,-Bsymbolic -Wl,--wrap=ym_data_write,--wrap=psg_write $work/log_ports.o"
python3 -m standalone.tests.stress --benchmark "$BLASTEM/libblastem.so" "$work/open" > open.jsonl
if [ -n "$GAME_ROM" ]; then
  python3 -m standalone.tests.stress --benchmark "$BLASTEM/libblastem.so" "$work/game" > game.jsonl
fi
```

Each run loads a trusted local core in a fresh process. The probe observes
the sound ports for 420 video frames. If every part has the expected
number of attacks, `fm_frame_misses` counts individual key-ons outside
their expected video frame relative to the first FM1 attack. The report
also gives the time from the first FM1 key-on to the last relative to the
score, the largest spread within a chord and DAC writes. The two tone tests
report their duration relative to the original PCM and the gaps between
writes. The two drivers encode the samples differently. Compare the timing
of those tones, leaving the byte-by-byte check to the standalone trace.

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
