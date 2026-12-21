# How much can the Z80 get through in one frame?

## The space between two samples

A cymbal can start on time, last the right length and still sound
rough halfway through. In r7 the Z80 gets a chance to play a single
byte partway through a sustained FM or PSG note. It also makes better
use of the time it spends waiting between writes. At rates `0A` to
`1A` the player can read seven bytes while playing two. That's handy
when a chord is about to take the cartridge window away from the drums.

We sent the same one-second, 220 Hz tone at rate `0A` through
[r6](https://github.com/raiscan/OpenSMPS-Jukebox/tree/19597827505378d3e16f3037787628c0594d9f0b/standalone/driver)
and r7 in the [CPU harness](chip_trace.c), with 3, 3, 4 wait clocks.
We held the FM chord or changed three or five patches every six ticks.
The interval error is the RMS difference between each pair of adjacent
writes and the intended 265.5 clocks. The longest gap is in Z80 clocks.
The last two columns show the worst duration error over any 20 ms
stretch of the tone.

| FM changes | r6 interval RMS | r7 interval RMS | r6 longest | r7 longest | r6 worst 20 ms | r7 worst 20 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Held, NTSC | 96.2 | 77.3 | 828 | 812 | 1.27% | 1.04% |
| Held, PAL | 94.5 | 74.2 | 828 | 903 | 1.29% | 0.94% |
| Three, NTSC | 143.7 | 131.2 | 1,526 | 1,523 | 2.66% | 2.58% |
| Three, PAL | 173.7 | 133.9 | 4,302 | 1,523 | 5.83% | 2.67% |
| Five, NTSC | 154.4 | 146.4 | 2,661 | 2,718 | 3.86% | 3.86% |
| Five, PAL | 195.4 | 171.6 | 5,443 | 4,719 | 7.86% | 6.27% |

The RMS interval error fell in all six runs. The single longest gap
grew on a held PAL chord and on five changes together on NTSC. The
five-change case still exceeds the usual 3.5% short-term pitch budget.
Stagger the changes if there's an exposed note underneath.

### What we checked in r7

- The [PCM run](pcm.py) checked 708 complete hits across both regions
  at all 256 rates. It also covered six fast overload cases, six
  interval tests and 64 retrigger pairs. We compared the byte and ROM
  address at each write. In development a full queue and a short final
  read could make a whole page look empty. The test now covers those
  lengths and the driver checks the free space before that final read.
- At `0C` with five patches changing, the RMS distance from an even
  timeline was 314 clocks on NTSC and 259 on PAL. The worst 20 ms
  errors were 2.45% and 2.70%. At `01` under the same load they were
  45.42% and 51.38%. A very fast stream can still go badly out of tune.
- All 44 [load tests](README.md#find-the-first-late-note) passed at
  each of three cartridge wait settings. The busiest PAL case left
  3,352 clocks after the last drum start with no waits, 1,049 with
  3, 3, 4 and 162 with five waits on every read.
- Both regions passed the four fixtures, six Deck examples and seven
  generated pieces in the [conformance test](conformance.py). A
  second Z80 simulator also passed the seven probes and 64 generated
  songs per region (seeds 0 to 63). These measurements are from
  emulation. We haven't timed a physical console.

Use the [test setup](README.md) and the commands in the r6 section below
to repeat the checks. Use the current test scripts with the earlier
driver to see the four interval checks that fail on r6.

## Keeping a note in tune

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
these commands from the repository root. Use the r6 versions of the
tests for the historical r5 and r6 figures. For r5 use the driver from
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
