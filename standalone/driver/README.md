<!-- SPDX-License-Identifier: MIT -->
# OpenSMPS Z80 player

An independently written Mega Drive Z80 music driver for the S3K dialect of
SMPS Z80 Type 2 music that OpenSMPS-Deck exports. It runs from an
8192-byte Z80 RAM image and follows the host contract in
[host.md](../spec/host.md) and the format in [music.md](../spec/music.md).
The image identifies itself as `OpenSMPS Z80 r3` at `0010h`.

It was written from those two documents, public YM2612, SN76489 and Z80
documentation, and black-box runs of the spec oracle. No other driver's
code, data or tables were used. The FM F-number and PSG period tables are
the interface values listed in music.md 5.2 and 5.3.

## Build

```sh
cd standalone/driver
./build.sh            # writes build/opensmps.bin (8192 bytes) and build/opensmps.lst
```

`build.sh` picks `../../build_tools/<platform>/` and runs

```sh
asl -cpu z80 -q -U -gnuerrors -L -olist build/opensmps.lst -o build/opensmps.p opensmps.asm
p2bin -p=0 build/opensmps.p build/opensmps.bin
```

then checks that the image is exactly 8192 bytes. Builds are reproducible.

## Memory map

| Range | Use |
| --- | --- |
| `0000h`–`1646h` | Code and tables (`CodeEnd` in the listing) |
| `1C00h`–`1EB1h` | Nine track records of 72 bytes each, followed by globals |
| `1EB2h`–`1FEFh` | Stack from `1FF0h` down (assembly fails if work RAM passes `1EF0h`) |
| `1FF0h`–`1FFFh` | Mailbox and telemetry (host.md) |

Self-modifying code: `WriteFMReg` holds the current channel offset and port
in its own operands (`SelectTrackPort`), and the DAC loop compares against a
patched tick count. The image must stay in Z80 RAM.

## Host protocol

- **Boot.** Clears work RAM, initialises both chips (LFO off, timers off,
  `B4`–`B6` = `C0` on both parts, every key off, `80`–`8F` = `FF`, TL = `7F`,
  DAC off, PSG silent), then preloads voices (below) and enables interrupts.
- **Preload.** If `1FF3` holds a window address (bit 15 set), the driver
  selects the music bank and, for header FM entries FM1..FM5, follows leading
  coordination flags (at most 16, through `F6` jumps and `F8` calls) to the
  first `EF id` with `id < 80h` and uploads that voice. This runs before the play
  command, so update 0 does not upload those voices (the `EF` is skipped as
  "same voice"). If `1FF3` or `1FF2` changes before the play command, the
  preload is discarded.
- **`01` play.** Taken as soon as it is seen (the idle loop polls `1FF0`).
  Loads the song and runs update 0 at once; update 1 runs on the next
  V-blank. A fresh image is not silenced or cleared again. A second play on
  the same image silences the chips and reloads.
- **`E1` fade.** 72 steps of 3 updates. Each step adds 1 to the TL of the
  algorithm's output operators (0.75 dB); PSG attenuation rises one step
  (2 dB) every 4 fade steps. The DAC stops at step 24. After 216 updates the
  chips are silenced and the status becomes `05`.
- **Commands during PCM.** The DAC loop only watches for V-blanks, so a
  fade or stop sent while a sample plays is taken at the next V-blank.
- **`FF` stop.** Silences everything at once and sets status `04`.
- **NTSC/PAL.** One update per V-blank. On PAL, every fifth V-blank runs
  two updates; the first double is the fifth V-blank after play
  (updates 5 and 6).
- **Telemetry.** `1FFB` status `00` idle, `01` playing, `02` fading,
  `03` ended (every track stopped), `04` stopped, `05` faded. `1FFC` updates
  run, `1FFD` V-blanks seen, `1FFE` V-blanks serviced late, `1FFF` sticky
  errors: `01` unsupported flag or option, `02` call stack overflow or
  underflow, `04` more than 250 flags without a note, `08` header with more
  than 6 FM/DAC or 3 PSG entries (the extra entries are ignored). Errors
  `02` and `04` stop the track; for `01` see the flag table.

The V-blank handler only counts ticks; the main loop runs one update per
counted tick, so a long update is never lost, only late (`1FFE`).

## Supported music

**Header.** Base-zero song (offsets relative to the header in the music
bank); voice table pointer 0 means no voices. FM entries: slot 0 is the DAC
(FM6), then FM1..FM5 on key codes 0, 1, 2, 4, 5. Up to 3 PSG entries
(`80`, `A0`, `C0`), each with key, volume, modulation and envelope bytes.
Dividing timing and tempo use the S3K overflow tempo including tempo 0 and
divider 0.

**Notes.** `80` rest, `81`–`DF` notes, bare duration bytes (re-attack),
duration reuse, `E7` ties, note fill (`E8`), transpose (`ED`, `FB`), detune,
FM block wrap and the 84-entry PSG period table. DAC notes `81`… select
six-byte records in the DAC directory; `80` on the DAC lets a playing sample
continue. Every DAC note used must have a record (no bounds check).

**Coordination flags** (preflight list):

| Flag | Driver behaviour |
| --- | --- |
| `E0` | Pan/AMS/FMS on FM and DAC (`B6` part II) |
| `E1` | Detune |
| `E2 xx` | Consumed, no effect (`E2 FF` restore is not supported) |
| `E3` | Stop track |
| `E4` `E5` `E6` | Volume. FM TLs are rewritten at once; `E4` on PSG applies at the next volume write |
| `E7` | Tie |
| `E8` | Note fill |
| `E9`, `FF 07` | Consumed, no effect (spindash counter is always 0) |
| `EA` | DAC hit from any track |
| `EC` | PSG volume step (decrements the envelope position) |
| `ED`, `FB` | Transpose |
| `EE reg val` | Raw write to the track's YM part |
| `EF id` | FM voice `id < 80h`; PSG volume envelope (a bit-7 id consumes a second byte) |
| `F0`, `FA` | Custom modulation and its disable |
| `F1`, `F4` | Modulation envelopes (0 clears) |
| `F2` | Track end |
| `F3` | PSG noise control as music.md describes (meant for PSG3); no effect on FM |
| `F5` | PSG volume envelope (0 clears the level) |
| `F6`, `F7`, `F8`, `F9` | Jump, counted loop (index `& 7`), call (depth 4), return |
| `FD xx` | `xx ≠ 01` has no effect |
| `FF 00`, `FF 04`, `FF 05`, `FF 06` | Tempo, divider, SSG-EG, FM volume envelope |
| `FF 01`, `FF 02`, `FF 03` | Operands consumed, no effect (Deck stubs) |
| `EF id ≥ 80h` on FM | Bank byte consumed, error `01`, track continues |
| `EB`, `FC`, `FD 01`, `FE`, `FF 08`+ | Error `01` and the track stops |

**Assets.** PSG volume envelopes (also used by `FF 06`) and modulation
envelopes through 1-based directories; envelope commands `80`–`84` as in
music.md 9.2. DAC samples are raw unsigned 8-bit PCM in one bank. The rate
byte gives `297 + 26 × (rate − 1)` cycles per two samples (rate 0 = 256),
the nominal S3K timing. Each read from the 68000 window adds bus wait states
on real hardware, so pitch can be a little lower than nominal.

## Semantics checked against the oracle

These follow music.md and were confirmed with oracle probes:

- PSG attack applies only a plain `env[0]` and always writes the volume. A
  tie steps the envelope. With no envelope the level is not added.
  `F5 00` and PSG `EF 00` clear the level.
- A PSG volume sum of `20h` or more writes a byte that lands in another
  SN76489 register, as on the original driver. The driver then forgets its
  cached PSG state.
- A PSG period of `800h` or more latches another register; caches are
  dropped the same way.
- A modulation envelope parked on `81`/`83` aborts the attack (FM: key off
  only, PSG: no write) and freezes the frequency. FM hold stays for the track.
- `F0` counters reload on an attack unless the previous note byte was a rest.
  `F1`/`F4` restart the envelope; 0 also clears the accumulator.
- `FF 06` restarts its level and position and rewrites TLs. After a re-attack
  the level returns to 0 in the same update, after key-on. `84 xx` skips.
- An FM rest keys off even after `E7` and keeps the `FF 06` position.
- `EA` does not key off FM6. `A4` writes are masked to `3Fh`.

## Differences from Deck's write stream

For the registers the oracle traces, the state at the end of each update
matches it. The write stream differs in these ways:

- The player can skip unchanged frequency, volume and pan writes. When a
  patch change is followed immediately by an absolute level or pan, the
  player uploads the voice with those settings already applied.
- `EF` with the voice already in the channel is skipped, including its four
  maximum-release writes. If the previous note is already releasing when such
  an `EF` runs, Deck shortens its tail for about 1 ms and this driver does
  not. `EE` makes every FM channel forget its voice and frequency, so later
  writes are not skipped.
- A fresh image is not cleared or silenced again on play.
- While sequencing, the DAC holds its last value. The player estimates how
  many pairs of bytes it missed and advances the sample cursor to catch up.
  A new hit usually starts part way through an update. On that first partial
  frame the correction is capped at one pair per eight pairs played. This
  protects the attack when a long instrument change precedes the hit.

## Undefined input

- Reading past the end of an envelope (for example a tie after `EC` at
  position 0, or after switching envelopes) reads the following bytes in ROM.
  The oracle stops at the end of its data instead.
- DAC notes without a record, songs or assets that cross a bank boundary
  (except samples, each in its own bank), and `E4`/`E5`/`E6` before the
  first `EF` on a track.

## Timing

One voice upload needs 30 YM writes. The player prepares the first set of
voices at boot. During playback it uses a table of DAC pair counts for each
region and rate, so changing drums never needs a division. A fade step
changes the level before the track walk. Afterwards the driver refreshes
only FM channels that still have the old attenuation.

In the [chord test](../tests/README.md#change-all-five-voices-at-once) all
five voices and their pan settings change every twelve ticks. Three PSG
notes and a new drum hit land at the same time. Without a fade the latest
first DAC byte arrived about 55,700 cycles into an NTSC frame (59,736
cycles), or 60,700 into a PAL frame (71,364 cycles). The test models a
90-cycle YM busy interval and three or four wait cycles per cartridge read.
A longer string of commands or a bus stall can still overrun a frame.

## Tests

Tools in `tools/` (Python 3 and a C compiler):

- `zsim.c`, `z80.c`: a cycle-counted Z80 with the sound bus, mailbox and
  V-blank model. It writes a log and a VGM, and can profile cycles by
  address, dump RAM each V-blank and time each update.
- `diffcheck.py`: builds a test ROM, runs the image in zsim and the spec
  oracle on the same song, and compares key-ons (with frequency, pan and TLs),
  key-offs, DAC starts, and frequency, pan, TL, SSG-EG and PSG register state
  per update. `--pal` runs PAL and numbers by update.
- `fuzz.py`: random songs over the supported subset (groups listed in
  `--help`), checked with `diffcheck`.

```sh
work=$(mktemp -d)
python3 ../spec/oracle.py gen-stimuli "$work/stim"
python3 tools/diffcheck.py "$work"/stim/*.smps.json
python3 tools/diffcheck.py --pal "$work"/stim/*.smps.json
python3 tools/fuzz.py --seeds 0:300
python3 tools/fuzz.py --seeds 0:300 --pal
python3 tools/fuzz.py --seeds 0:300 \
  --groups pan,detune,vol,fill,key,mod,modenv,voice,fmenv,ssg,psgenv,noise,ea,tempo,div,misc,tie,loops,calls,dac,fm,psg
python3 tools/fuzz.py --seeds 0:300 --frames 4000
```

Use `--keep DIR` to keep the trace for a specific seed, e.g.
`--seeds 9:10 --keep "$work/seed9"`. This can use several gigabytes for a
full run. By default the fuzzer discards each trace after comparing it.

With r3, all seven oracle stimuli pass, and so do 900 runs of 1,200
frames (NTSC, PAL and the divider group) and 300 runs of 4,000 frames.
The oracle's trace does not include `EE` writes, so `EE` is not fuzzed.
