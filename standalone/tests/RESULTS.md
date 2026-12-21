# How much can the Z80 get through in one frame?

## Native 4-bit DPCM (r7)

**r7 decodes 4-bit DPCM samples on the fetch side using two page-aligned
256-byte lookup tables** (`DPCM_HI` at `1900h`, `DPCM_LO` at `1A00h`,
built at boot over the initialisation code). Each ROM byte decodes into
two unsigned 8-bit samples directly into `PCM_CACHE` (`1B00h`–`1BFFh`)
in `69 + W` Z80 clocks (`34.5 + W/2` clocks per sample), keeping the
running accumulator in `A'`. All paced send paths (`PcmPaced`,
`PcmBurst*`, `PcmHead*`, `DacDrain`, `SlowWrite`) remain completely
shared between PCM and DPCM. The 8 KiB r7 image has SHA-256
`0d6f45f54b11d7c048016c06a4fa5b5a7b5923cec61311111613b1fe0ba8f8be`
(`CodeEnd = 1900h`, `RAM_END = 1FACh`, 68 bytes stack with 20 bytes
peak measured usage).

### Design alternatives measured

On the busiest PAL stress case (`dpcm-combined`, 71,364-clock frame
budget) and rate `01` tones (NTSC, 3/3/4 waits):

| Fetch-side decode table | Cost / ROM byte | `dpcm-combined` PAL (3/3/4) | `dpcm-combined` PAL (wait 5) | Isolated Rate `01` NTSC | `Fast chords 01` NTSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Chosen: 2×256-byte (`DPCM_HI` + `DPCM_LO`)** | `69 + W` T | **70,341 (+1,023, 0 late)** | **71,351 (+13, 0 late)** | **1.0015× (RMS 535)** | **1.0126× (gap 1,518)** |
| 1×256-byte (`DPCM_HI` + 4×`rlca`) | `89 + W` T | 70,967 (+397, 0 late) | 72,394 (−1,030, 3 late) | 1.0020× (RMS 693) | 1.0830× (gap 15,399) |
| 16-byte nibble table (`push`/`pop` + `rrca`×4 + `and 0Fh`) | `124 + W` T | 72,858 (−1,494, 3 late) | 77,209 (−5,845, 3 late) | 1.0437× (RMS 9,916) | 1.2410× (gap 15,653) |

Send-side decoding (storing packed DPCM bytes in `PCM_CACHE` and
decoding inside `PcmSlot`/`PcmBurst*`) was rejected because tracking a
nibble phase bit and decoding inside `sendPcm` breaks the 90-clock
`PcmBurst` loop and adds ~35–45 clocks to every `PcmSlot` visit
(~5,000+ clocks across the chord uploads on PAL `combined`).

### Before and after: tone stability and all-rate sweeps

Measured with [chip_trace.c](chip_trace.c) (3, 3, 4 cartridge waits).
All 548 pure-PCM hits, 550 pure-DPCM hits (including two 16 KiB DPCM
samples sharing a 32 KiB bank so the second ends on `FFFFh`), 12
high-load fast-chord hits (`01`, `05`, `09`) and 128 retrigger pairs
(64 PCM + 64 DPCM) passed with zero skipped bytes.

| Tone test (rate `0C`, 1 s 220 Hz) | r6 PCM RMS | r7 PCM RMS | r7 DPCM RMS | r6 PCM w20 | r7 PCM w20 | r7 DPCM w20 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Held chord (`tone-steady`), NTSC | 158 | 161 | 234 | 1.33% | 1.40% | 1.35% |
| Held chord (`tone-steady`), PAL | 162 | 171 | 271 | 1.24% | 1.10% | 1.14% |
| Changing chords (`tone-chords`), NTSC | 324 | 257 | 422 | 2.52% | 2.45% | 2.39% |
| Changing chords (`tone-chords`), PAL | 355 | 471 | 457 | 2.67% | 2.60% | 2.59% |

| All-rate & high-load check | r6 PCM | r7 PCM (`--dpcm off`) | r7 DPCM (`--dpcm all`) |
| --- | ---: | ---: | ---: |
| Isolated 512 tones (`00h`–`FFh`, NTSC & PAL) duration | 0.9981–1.0022× | 0.9981–1.0022× | 0.9980–1.0022× |
| Isolated 512 tones highest RMS error (clocks) | 689 | 561 | 592 |
| `Fast chords 01` NTSC (duration / gap / w20) | 1.0109× / 1,515 / 45.31% | 1.0018× / 1,518 / 44.41% | 1.0126× / 1,518 / 44.23% |
| `Fast chords 05` NTSC (duration / gap / w20) | 1.0034× / 1,515 / 27.87% | 0.9996× / 1,518 / 26.94% | 0.9995× / 1,518 / 28.18% |
| `Fast chords 09` NTSC (duration / gap / w20) | 1.0039× / 1,515 / 11.30% | 1.0019× / 1,517 / 9.45% | 1.0018× / 1,518 / 10.76% |
| `Fast chords 01` PAL (duration / gap / w20) | 1.0113× / 1,515 / 50.77% | 1.0111× / 1,518 / 50.10% | 1.0115× / 1,518 / 51.59% |
| `Fast chords 05` PAL (duration / gap / w20) | 1.0052× / 1,515 / 29.87% | 0.9996× / 1,518 / 29.04% | 0.9995× / 1,518 / 30.18% |
| `Fast chords 09` PAL (duration / gap / w20) | 1.0048× / 1,515 / 15.82% | 1.0018× / 1,518 / 12.05% | 1.0018× / 1,518 / 12.34% |

### Before and after: stress sweep (all 58 runs, three ROM wait settings)

All 58 runs of `stress.py --variants` (18 base + 4 PCM variants + 7 DPCM
variants, NTSC and PAL) passed with zero late starts and zero skipped
bytes at `--rom-wait 0`, default 3/3/4 waits, and `--rom-wait 5` (174/174
runs matched). Latest DAC start (clocks remaining out of 71,364 on PAL,
59,736 on NTSC):

| Case (PAL, 71,364 budget) | Wait | r6 PCM (left) | r7 PCM (left) | r7 DPCM (left) |
| --- | --- | ---: | ---: | ---: |
| `spacing-1` | 0 | 60,391 (+10,973) | 61,074 (+10,290) | 61,787 (+9,577) |
| `moving-psg` | 0 | 62,828 (+8,536) | 63,296 (+8,068) | 63,920 (+7,444) |
| `vary-attack` | 0 | 61,828 (+9,536) | 61,898 (+9,466) | 62,667 (+8,697) |
| `fast-snare` | 0 | 64,115 (+7,249) | 64,012 (+7,352) | 65,125 (+6,239) |
| `combined` | 0 | 67,745 (+3,619) | 67,035 (+4,329) | 68,231 (+3,133) |
| `spacing-1` | 3,3,4 | 62,529 (+8,835) | 63,073 (+8,291) | 63,840 (+7,524) |
| `moving-psg` | 3,3,4 | 64,664 (+6,700) | 65,636 (+5,728) | 66,164 (+5,200) |
| `vary-attack` | 3,3,4 | 64,320 (+7,044) | 64,032 (+7,332) | 64,785 (+6,579) |
| `fast-snare` | 3,3,4 | 66,490 (+4,874) | 66,096 (+5,268) | 67,370 (+3,994) |
| `combined` | 3,3,4 | 70,255 (+1,109) | 69,049 (+2,315) | 70,341 (+1,023) |
| `spacing-1` | 5 | 63,574 (+7,790) | 64,370 (+6,994) | 64,987 (+6,377) |
| `moving-psg` | 5 | 65,854 (+5,510) | 66,455 (+4,909) | 66,992 (+4,372) |
| `vary-attack` | 5 | 65,160 (+6,204) | 65,099 (+6,265) | 65,568 (+5,796) |
| `fast-snare` | 5 | 67,660 (+3,704) | 67,018 (+4,346) | 68,365 (+2,999) |
| `combined` | 5 | 71,183 (+181) | 70,104 (+1,260) | 71,351 (+13) |

On NTSC (59,736-clock budget), every single drum variant had over 22,400
clocks to spare: `combined` latest start was 36,254 (+23,482) in r6 PCM,
36,753 (+22,983) in r7 PCM, and 36,991 (+22,745) in r7 DPCM at 3/3/4
waits (and +23,623 / +23,385 at wait 0; +22,712 / +22,474 at wait 5).

### Full-system emulators, conformance and fuzzing

- **Whole cartridges in instrumented BlastEm** (`stress.py --variants
  --benchmark`, 58 runs: 44 PCM + 14 DPCM): **4,920 of 4,920 FM attacks**
  (3,540 PCM + 1,380 DPCM) landed in their expected frames with **0 frame
  misses**. All four PCM tone runs wrote 12,281 DAC bytes (`0.9990`–`0.9992×`
  nominal); all four DPCM tone runs wrote 12,282 DAC bytes (`0.9990`–`0.9991×`
  nominal, max gap 896–899 clocks steady and 1,526 clocks under chords).
  On PAL `combined`, `worst_chord_span` improved from 0.325 (r6) to 0.318
  for both PCM and DPCM (4,833 PCM / 4,819 DPCM DAC writes vs 4,787 in r6).
- **Full-cartridge audio playback** (`playback.py`): the four-song demo
  passed in both **BlastEm** and **Genesis Plus GX**, NTSC and PAL, built
  with both `--dpcm exact` and `--dpcm all` (8/8 runs).
- **Conformance, fades and fuzzer:** all four fixtures passed
  `conformance.py` in NTSC and PAL with `--dpcm exact` and `--dpcm all`;
  the 12-frame `--fade-sweep` passed on `groove-loop` and `patch_changes`
  in both modes and regions; `diffcheck.py` passed all 7 oracle stimuli
  in both regions (14/14); `fuzz.py --seeds 0:150` passed 150/150 NTSC
  and 150/150 PAL; `unittest discover` passed 46/46 tests including Z80
  DPCM trace tests (`dpcm-walk.writes`, retrigger from `B0h`, PAL double
  hits, `FADE_DAC_CUT`, and short DPCM lengths across rate boundaries).

### Space and cycle optimisations made in r7

To fit the two 256-byte DPCM lookup tables (`1900h`–`1AFFh`) and 419
bytes of DPCM streaming/priming/catch-up code inside the 8 KiB Z80 RAM
image without losing any rate or margin:

- **Memory layout & RAM.** Moved `FMNoteTable` (192 B) and `CatchUp` /
  `DpcmCatchUp` (71 B) to `1C00h`–`1D07h`; replaced the 256-byte
  `QuarterFrameBytes` page (`1A00h`–`1AFFh`) with a 12-entry fast-rate
  cache (`01h`–`0Ch`) plus on-demand `CalcQuarterFrame` (82 B in page 0),
  freeing `1A00h`–`1AFFh` for `DPCM_LO`; aliased mutually exclusive FM
  and PSG fields in track records (`TR_SIZE` 72 → 65 B, saving 63 B RAM);
  trimmed `VoiceIndex` from 30 to 8 entries (−44 B RAM) and added a
  24-byte `ClockCache` for rates `01h`–`0Ch`.
- **Code compaction.** 2-byte `FlagTable` with `PUSH`/`RET` dispatch
  (−64 B); arithmetic `CalcClockStep` (`152 + 14r + floor((36+34r)/57)`)
  replacing the 57-word `ClockSteps` table (−114 B table, net −38 B code);
  shared `FMOutOneTL` and `FastOneTL` loops plus unified `VolEnvCmd`
  (−226 B across `FMWriteTLs..ParseFM`); unified `cfLoop`/`cfCall`/`cfReturn`
  and `ClearModEnv` (−142 B); `SilenceAll` PSG loop and `WriteYMPort`
  trims (−49 B).
- **Cycle optimisations.** Inlined the 4th-operator write (`.fourth`) in
  `UploadVoice` (~710 clocks saved on PAL `combined` / `vary-attack`);
  `ClockCache` for rates `01h`–`0Ch` (~550 clocks saved before Drum 2
  start); 2×-unrolled `DacPrime .dloop` and inlined `decodeDpcm` inside
  `DpcmCatchUp` (−27 T/4 samples, enabling full recovery between fast
  chords at rate `01`); `DacBreakSaved` disabling the 64-byte reserve
  once `DacLeft == 0` (cutting isolated peak RMS from 689 → 561 on PCM
  and 866 → 302 on PAL DPCM rate `02`, and cutting `Fast chords 05/09`
  RMS by ~50–65%).

```sh
python3 -m standalone.tests.pcm --chips "$CHIPS" --all-rates --dpcm off
python3 -m standalone.tests.pcm --chips "$CHIPS" --all-rates --dpcm all
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match --rom-wait 0
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match --rom-wait 5
```

## Keeping a note in tune (r6)

**r6 uses the video chip's line counter to pace the DAC.** Try playing
one second of a 220 Hz sine wave with all five FM patches changing
every six ticks. The pitch used to dip as the chord came in and rise
as the Z80 caught up. Counting bytes or listening for late drum hits
missed it. Even the whole note was within 1% of the right length.

We checked the same 12,281 bytes at rate `0C` in both players using
the [CPU harness](chip_trace.c) with 3, 3, 4 clocks of cartridge wait.
For each write we measured its distance in Z80 clocks from an even
spacing between the first and last writes. The RMS figure measures
how far the timing wandered over the note. The last two columns give
the largest duration error in any run of about 20 ms, sliding one byte
at a time. Smaller is better in all four columns.

| What the other channels played | r5 RMS | r6 RMS | r5 worst 20 ms | r6 worst 20 ms |
| --- | ---: | ---: | ---: | ---: |
| Held chord, NTSC | 1,233 | 158 | 5.49% | 1.33% |
| Held chord, PAL | 2,820 | 162 | 9.02% | 1.24% |
| Changing chords, NTSC | 8,492 | 324 | 30.83% | 2.52% |
| Changing chords, PAL | 9,332 | 355 | 34.51% | 2.67% |

Individual writes can still be far apart. The longest gap under changing
chords grew from 1,446 to 1,526 clocks. The improvement comes from
correcting the speed throughout the note instead of once a frame.

### What happens at the limit?

- **On its own**, a tone at each of the 256 rate codes in both regions
  played every byte in order, with a duration between 0.9981 and 1.0022
  times nominal. The highest RMS error was 689 clocks. We also checked
  short hits, the last byte of a bank and 64 pairs of rapid attacks.
- **With five patches changing every six ticks**, the three fast rates
  `01`, `05` and `09` still reached the last byte. The longest gap
  was 1,515 clocks. At `01` the whole note ran about 1.1% long, but
  the worst 20 ms window was off by 45.31% on NTSC and 50.77% on PAL.
  For exposed pitched samples, use a slower rate or stagger patch
  changes. Shortening the gaps alone can't make this load sound clean.
- **Sequencing** passed all 44 runs of the [load sweep](README.md)
  with each of three cartridge wait settings. The least time left in
  the frame after a DAC start came on `combined` in PAL. It was 3,619
  clocks with no wait, 1,109 with 3, 3, 4 and 181 with a fixed five.
- **Whole cartridges in BlastEm** gave 3,540 of 3,540 FM attacks in
  their expected frames across the 44 runs. All four tone runs wrote
  12,281 bytes. These are emulator and CPU model results. Cartridge
  contention and the timing of VDP reads on a console remain untested.

To repeat the measurements, use the [test setup](README.md) and run
these commands from the repository root. For r5 use the driver from
[the preceding revision](https://github.com/raiscan/OpenSMPS-Jukebox/tree/6e0ea40c9bea78a4cf6a9b843d16747c0b29dbb0/standalone/driver)
with the same harness. The stricter timing tests will fail on r5.

```sh
python3 -m standalone.tests.pcm --chips "$CHIPS" --all-rates
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match --rom-wait 0
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match --rom-wait 5
```

The results below describe earlier builds.

## Two chords in one PAL frame

**r5 passed all 36 original runs and eight more with changes to the
music.** Try `spacing-1` if you want to hear what that entails. Every
tick, all five FM instruments change, with fresh levels and panning.
All three PSG parts restart and the drums alternate between a kick
and a snare. On PAL the Z80 has to do that twice on frames 5, 10 and 15.

Here's the same PAL song on the [r4 player](https://github.com/raiscan/OpenSMPS-Jukebox/tree/9fb5688540a4539f2f75e16b9d29d56a6890564c/standalone/driver)
and on r5. The CPU test gives both players 71,364 clocks per frame,
90 clocks of YM busy time and repeating cartridge read waits of 3, 3
and 4 clocks. Each start is timed from the beginning of the frame it
was meant to play in. A missing or extra attack fails the comparison too.

| On the one-tick chord test | r4 | r5 |
| --- | ---: | ---: |
| FM key-ons in the right frame | 102/120 | 120/120 |
| Noise restarts in the right frame | 15/24 | 24/24 |
| Drum starts in the right frame | 15/24 | 24/24 |
| Latest first byte of a drum, in Z80 clocks | 106,718 | 62,812 |
| PCM bytes played | 2,079 | 3,559 |
| PCM bytes skipped inside a hit | 0 | 0 |

The second drum now starts with **8,552 clocks to spare** on the
busiest frame. In r4 we spent time playing the first drum before
starting work on the next chord. In r5 the player saves that attack
in RAM and plays it between groups of instrument writes. It also does
less work on repeated settings. The [driver notes](../driver/README.md#timing)
explain which writes can be left out. The music and the original
eighteen test projects are unchanged.

### What if the instruments are different?

The four voices in the exercise have identical attack rates. The PSG
parts also keep playing the same pitches. We changed those details
and the sample rate to see how much the result depended on the song.

| PAL variation | Latest drum start | Clocks left |
| --- | ---: | ---: |
| Move the three PSG pitches every tick | 65,430 | 5,934 |
| Change the fourth operator's attack rate on every new patch | 64,586 | 6,778 |
| Play the snare at the fastest rate, `01` | 66,648 | 4,716 |
| All three together | 71,122 | 242 |

That last result is very close. With a fixed four extra clocks on
every cartridge read the combined test still passed. At five, three
PAL drum starts were late. The original 36 runs still passed at seven.
With the extra waits removed all 44 passed the same chip timing checks.
These are sensitivity tests. They don't model every way a game or a VDP
transfer can hold up the bus.

### Does it keep up with the display running?

In instrumented BlastEm, all 3,540 FM attacks across the 44 full
cartridge runs landed in the expected video frames relative to the
first FM1 attack. We also checked the five one-tick PAL runs against
the kick and snare bytes and the noise writes. Each had 24 on-time
drum starts and 24 noise restarts. In the original exercise the shortest
drum lasted 29 bytes. In the combined test one got just six bytes
before the next hit. There's still only one DAC.

The six percussion runs in the table below played 456,127 PCM bytes
on r5, with no holes. All 544 complete samples and 64 retrigger pairs
passed. The 512 one-second tones lasted 0.9925 to 1.0026 times their
nominal duration. Median RMS timing error after removing drift was
about 2,637 clocks, up from 2,380 in r4. The worst was 7,813 clocks
on NTSC at rate `E3`. A better attack time doesn't guarantee a steadier
pitch between attacks.

The [test guide](README.md#find-the-first-late-note) gives the commands.
The 8 KiB r5 image has SHA-256
`b6c50657da14419be04dd514b02de3314db226b2be2bca8aa717105204b894d3`.
All of these measurements are from emulation. We haven't tested on a
physical Mega Drive.

## Earlier measurements with r3 and r4

Try playing a kick on its own, then on the first note of a big chord.
Both kicks can start on the right frame and still sound different.
The original OpenSMPS player (r3) held the DAC at its last value while
it changed instruments, then moved the sample pointer on to catch up.

In r4 the Z80 reads ahead. It can play a byte from RAM while the cartridge
window points at the music. After a busy spell it adjusts the wait between
writes. The [driver notes](../driver/README.md#playing-pcm-while-reading-the-music)
explain the buffer and the sample clock.

The measurements below used the 8 KiB r4 image with SHA-256
`fdb2b82c405ad7ffd7e07ad62636eaee4372e84e944db226a60760d13ccc71dc`.
[How to run the tests](README.md) includes the tool revisions and the
instructions for generating the songs. These are **emulator measurements**.
We haven't run the cartridge on a physical Mega Drive.

## What happened to the drums?

We traced each byte from a cartridge address, through the buffer if used,
to a write to the YM2612's DAC. We ran the same songs with the
[r3 player](https://github.com/raiscan/OpenSMPS-Jukebox/tree/2c6f5075e857037f4bee43e77584213307f3f322/standalone/driver)
and r4. The groove runs for four passes, the chord exercise changes all
five patches every twelve ticks, and the percussion example comes from
Deck. A gap is the longest time between two writes **within a hit**, in
Z80 clocks. The last column is the median duration of hits that reached
their final byte, divided by the duration requested by the song.

| Song | TV | Skipped bytes r3 | Skipped bytes r4 | Worst gap r3 | Worst gap r4 | r4 duration |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Groove | NTSC | 12,506 | 0 | 8,962 | 1,355 | 1.005 |
| Groove | PAL | 12,022 | 0 | 14,662 | 1,052 | 1.006 |
| Five changes | NTSC | 1,672 | 0 | 7,532 | 1,342 | 0.999 |
| Five changes | PAL | 1,440 | 0 | 11,327 | 775 | 1.003 |
| DAC percussion | NTSC | 9,074 | 0 | 6,696 | 1,123 | 1.001 |
| DAC percussion | PAL | 8,552 | 0 | 10,850 | 1,123 | 0.998 |

Across those six runs r3 played 409,948 bytes and skipped 45,266.
**r4 played 456,199 and skipped none.** A snare can still cut a kick
short. That's a new hit on the same channel. We count a skip only if
the player jumps over bytes inside a sound. The totals can therefore
change slightly when the timing of the next hit changes.

We also fed the DAC 256 one-second tones per region, one for every rate
byte, and 32 shorter or boundary cases across the two regions. All 544
reached the last byte in order. The isolated tones lasted 0.9944 to
1.0031 times as long as requested. There's still variation within a
tone. After removing the overall speed difference, the median RMS timing
error across the 512 tones was 2,380 Z80 clocks, about 0.7 ms. The worst
was 9,595 clocks at rate `E0` on PAL. A short drum and a sustained note
are quite different tests of a sample player.

## Where r4 ran out of time

The [load sweep](stress.py) compares the assembled program with the
[reference interpreter](../spec/README.md) on each display frame. We
ran 18 songs in both regions. The chip model allows 59,736 clocks per
NTSC frame and 71,364 per PAL frame, holds YM busy for 90 clocks after
data and adds repeating waits of 3, 3 and 4 clocks per cartridge read.
It checks the operator settings and the sound of held notes as well as
the attacks. Two key-ons in one PAL frame have to arrive in order.

| What we changed | NTSC | PAL |
| --- | --- | --- |
| Change 0, 1, 2, 3, 4 or 5 patches every twelve ticks | 6/6 | 6/6 |
| All five changes without drums | 1/1 | 1/1 |
| All five every six, three, two or one ticks | 4/4 | 3/4 |
| Add 1, 2, 4, 8 or 16 adjacent detunes to each FM part | 5/5 | 5/5 |
| Hold a 220 Hz sample under a steady chord or changing patches | 2/2 | 2/2 |

**35 of 36 runs matched.** In `spacing-1` all five channels switch patch,
pan and level, all three PSG parts restart and the drum changes on every
tick. On PAL, every fifth V-blank has to accommodate two music updates.
At frame 5 some of the second chord landed in the next frame. The trace
still counted 120 FM attacks and 24 drum starts, with nine drum starts
late. At two ticks between chords the same test passed in both regions.

This exposed a separate problem with the original read-ahead code. The
score called for 24 drum starts but we only got 18. A second hit could
replace the first before it played a single byte. `DacRetrigger` now
gives the previous hit a short turn if that happens. The test reports
the requested and observed counts separately. A smaller test plays two
drums on updates 5 and 6 without the rest of the band. All 40 pairs
started on the intended frames, including both hits in PAL frame 5.

For a busy passage, try keeping the same voice across a phrase or moving
one patch change into a rest just before the chord. The extra-detune
test exercises consecutive assignments to the same parameter. Sixteen
arbitrary commands, particularly commands that write to the chip, can
cost much more.

## The same scores on the S&K driver

For this comparison we built each of the 18 songs twice using Deck.
One cartridge uses OpenSMPS r4. The other uses the original game driver
from a locally supplied locked-on S3K ROM. We logged the sound ports
in BlastEm, with the 68000, display and Z80 running together. No game
code or game audio is needed to repeat the standalone half.

These figures show **how many frames longer or shorter** the interval
from the first FM1 key-on to the last was than the score specified.
The first and last writes can be at different points within a frame.
A negative fraction can be explained by that difference alone. The
figures can't tell you whether a single note in the middle was late.

| Test | S&K NTSC | OpenSMPS NTSC | S&K PAL | OpenSMPS PAL |
| --- | ---: | ---: | ---: | ---: |
| No patch changes after the first chord | +1.016 | −0.245 | +0.176 | −0.138 |
| Three changes every twelve ticks | +1.137 | −0.189 | +0.278 | −0.094 |
| Four changes every twelve ticks | +11.137 | −0.190 | +0.278 | −0.093 |
| Five changes every twelve ticks | +11.137 | −0.189 | +10.278 | −0.093 |
| Five changes, drums removed | +11.137 | −0.191 | +10.278 | −0.093 |
| Five changes every tick | +23.139 | −0.171 | +21.278 | −0.138 |
| Five changes and 16 extra detunes per part | +11.137 | −0.190 | +11.278 | −0.093 |

Both players produced the expected number of FM key-ons in all 36 runs.
Changing the fourth patch on NTSC or the fifth on PAL was where the
original player first slipped by roughly a frame per chord in the
twelve-tick exercise. Taking the drums away didn't prevent it. Even
when a chord fits in a frame, its notes don't all start at once. With
five changes the widest NTSC chord took 0.835 frames on S&K and 0.479
on OpenSMPS, measured from first key-on to last.

We then played a one-second 220 Hz tone at rate `0C`. The two players
use different sample encodings, 4-bit DPCM and unsigned 8-bit PCM.
These are durations in multiples of the nominal interval, measured
between the first and last DAC writes. The instrumented emulator is a
different timing model from the CPU test above.

| Backing | S&K NTSC | OpenSMPS NTSC | S&K PAL | OpenSMPS PAL |
| --- | ---: | ---: | ---: | ---: |
| Sustained | 1.1992 | 0.9998 | 1.2042 | 1.0006 |
| Five new patches every six ticks | 1.4159 | 1.0100 | 1.3956 | 1.0113 |

These are results for these particular builds and songs. A whole game
running alongside the driver, different patch data, bus contention and
the console revision can all affect the figures.

## Other checks and known differences

- The Python reference matched Deck's VGM exports on the six examples,
  four fixtures, seven generated edge cases and the five-patch exercise.
  The assembled code passed the same 18 in both regions. The three
  percussion tests also passed with the fade moved through twelve start
  frames per song per region.
- The separate Z80 simulator passed 1,200 generated runs, including
  variable dividers, PAL and longer songs. The [driver test commands](../driver/README.md#tests)
  give the groups and seeds.
- We compare the chip state that determines a note. The player can skip
  redundant writes, preload the first voices and combine adjacent settings.
  Reloading the same voice can leave a slightly longer release tail. See
  [the full list](../driver/README.md#semantics-checked-against-the-oracle).
- Genesis Plus GX and BlastEm passed the four-song demo in both regions.
  PAL compensates the rate of music updates. The chip clock still affects
  pitch. A4 measured about 440.5 Hz on NTSC and 436.5 Hz on PAL.
- Both the Java and Python builders produced 4 MiB cartridges that started
  entry 99 in both emulators and regions. Both builders also passed the
  trace checks on ten self-contained, source-free portable packages.
- Two hits scheduled for the same instant still share one DAC. A rapid
  retrigger can cut the first drum down to a tiny fraction of its length.
- The player targets music. Game sound effects, channel stealing and FM3
  special mode are outside the supported set. The packer checks song data
  before playback. The Z80 itself trusts the pointers and sample directory.
