# How much can the Z80 get through in one frame?

## Native 4-bit DPCM (r7)

**r7 decodes 4-bit DPCM samples on the fetch side using two page-aligned
256-byte lookup tables** (`DPCM_HI` at `1900h`, `DPCM_LO` at `1A00h`,
built at boot over the initialisation code). Each ROM byte decodes into
two unsigned 8-bit samples directly into `PCM_CACHE` (`1B00h`–`1BFFh`)
in `69 + W` Z80 clocks (`34.5 + W/2` clocks per sample) in the streaming
loop and `74.75 + W` clocks/byte (`4×`-unrolled `IY`-indexed loop) in
`DacPrime`, keeping the running accumulator in `A'` during streaming.
All paced send paths (`PcmPaced`, `PcmBurst*`, `PcmHead*`, `DacDrain`,
`SlowWrite`) remain completely shared between PCM and DPCM. The 8 KiB r7
image has SHA-256
`031edf71ed26dc6b29e2d630dc7afb6d935b2b3ed312641e80d90c753b651319`
(`CodeEnd = 18FDh`, `RAM_END = 1FC4h`, 44 bytes stack with 30 bytes peak
measured usage including fades and V-blank IRQ, 20 bytes without fade).

### Design alternatives measured

On the busiest PAL stress case (`dpcm-combined`, 71,364-clock frame
budget) and rate `01` tones (NTSC, 3/3/4 waits):

| Fetch-side decode table | Cost / ROM byte | `dpcm-combined` PAL (3/3/4) | `dpcm-combined` PAL (wait 5) | Isolated Rate `01` NTSC | `Fast chords 01` NTSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Chosen: 2×256-byte (`DPCM_HI` + `DPCM_LO`)** | `69 + W` T | **69,559 (+1,805, 0 late)** | **70,789 (+575, 0 late)** | **1.0015× (RMS 504)** | **1.0022× (gap 1,518)** |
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

| Tone test (rate `0C`, 1 s 220 Hz) | r6 PCM RMS | r7 PCM RMS | r7 DPCM RMS | r6 PCM w20 | r7 PCM w20 | r7 DPCM w20 | r6 / r7 PCM / r7 DPCM max gap |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Held chord (`tone-steady`), NTSC | 158 | 159 | 176 | 1.33% | 1.30% | 1.24% | 828 / 828 / 877 |
| Held chord (`tone-steady`), PAL | 162 | 156 | 174 | 1.24% | 1.39% | 1.22% | 828 / 843 / 877 |
| Changing chords (`tone-chords`), NTSC | 324 | 276 | 311 | 2.52% | 2.48% | 2.59% | 1,526 / 1,529 / 1,529 |
| Changing chords (`tone-chords`), PAL | 355 | 402 | 266 | 2.67% | 2.68% | 2.61% | 1,526 / 1,529 / 1,529 |

| All-rate & high-load check | r6 PCM | r7 PCM (`--dpcm off`) | r7 DPCM (`--dpcm all`) |
| --- | ---: | ---: | ---: |
| Isolated 512 tones (`00h`–`FFh`, NTSC & PAL) duration | 0.9981–1.0022× | 0.9981–1.0022× | 0.9981–1.0022× |
| Isolated 512 tones highest RMS error (clocks) | 689 | 504 | 624 |
| Isolated 512 PCM tones vs r6 (better / worse) | — | 283 better / 229 worse (phase) | — |
| `Fast chords 01` NTSC (dur / RMS / gap / w20) | 1.0109× / 14,099 / 1,515 / 45.31% | 1.0019× / 14,143 / 1,518 / 44.08% | 1.0022× / 18,213 / 1,518 / 43.72% |
| `Fast chords 05` NTSC (dur / RMS / gap / w20) | 1.0034× / 7,844 / 1,515 / 27.87% | 0.9996× / 5,255 / 1,518 / 26.56% | 0.9995× / 5,718 / 1,518 / 27.13% |
| `Fast chords 09` NTSC (dur / RMS / gap / w20) | 1.0039× / 4,329 / 1,515 / 11.30% | 1.0018× / 1,277 / 1,517 / 9.07% | 1.0018× / 1,355 / 1,518 / 9.54% |
| `Fast chords 01` PAL (dur / RMS / gap / w20) | 1.0113× / 14,914 / 1,515 / 50.77% | 1.0113× / 14,941 / 1,518 / 49.52% | 1.0117× / 13,990 / 1,518 / 50.71% |
| `Fast chords 05` PAL (dur / RMS / gap / w20) | 1.0052× / 10,860 / 1,515 / 29.87% | 0.9996× / 6,026 / 1,518 / 28.02% | 0.9995× / 6,620 / 1,518 / 29.30% |
| `Fast chords 09` PAL (dur / RMS / gap / w20) | 1.0048× / 5,882 / 1,515 / 15.82% | 1.0019× / 1,475 / 1,518 / 11.93% | 1.0018× / 1,663 / 1,518 / 12.05% |

**Per-metric trade-offs vs r6:**
- *Chord max gap (+3 clocks, `1,526 → 1,529` and `1,515 → 1,518` in `chip_trace`; `1,523.2 → 1,526.0` in BlastEm):* moving `ParseFM` below `ParsePSG` so FM falls straight into `ParseSettings` saved 120 clocks on PAL `combined` Frame 5 (needed for zero late starts across all 256 DPCM kick rates at wait 5), at the cost of a 12-clock `jr ParseSettings` on `ParsePSG` (mostly offset by −10 clocks from `ParseSetDur`).
- *Sub-scanline phase on individual `0C` tones and isolated rates:* faster boot (`BuildRates` builds 14 rates rather than 256) and the `ParseFM .same` fast path shift the first DAC write (`t0`) by ~3,800 clocks, changing `t0 mod 228` relative to the 228-clock `VCOUNT` grid. Across all 512 isolated PCM tones this splits 283 better / 229 higher (with the peak dropping from 689 → 504); on `tone-chords` PAL, RMS is 402 vs 355 in r6 (while NTSC improved 324 → 276 and PAL DPCM is 266), and `tone-steady` PAL w20 is 1.39% vs 1.24% (while RMS improved 162 → 156 and NTSC w20 improved 1.33% → 1.30%).
- *`Fast chords 01` RMS (+44 clocks NTSC, +27 clocks PAL):* switching `PcmRepeat+1` to uncapped `PcmBurst` upon entering `DacDrain` eliminates tail stalling on fast rates (cutting `Fast chords 01` NTSC duration error from +1.09% to +0.19%, cutting `Fast 05/09` RMS by 33%–75%, and lowering the 512-tone max RMS from 689 → 504), with a negligible 0.3% shift in the straight-line residual at rate `01`.

### Before and after: stress sweep (all 58 runs, three ROM wait settings)

All 58 runs of `stress.py --variants` (18 base + 4 PCM variants + 7 DPCM
variants, NTSC and PAL) passed with zero late starts and zero skipped
bytes at `--rom-wait 0`, default 3/3/4 waits, and `--rom-wait 5` (174/174
runs matched). Every single PCM stress run (all 126 case/region/wait
cells) is strictly faster than r6. Latest DAC start (clocks remaining
out of 71,364 on PAL, 59,736 on NTSC):

| Case (PAL, 71,364 budget) | Wait | r6 PCM (left) | r7 PCM (left) | r7 DPCM (left) |
| --- | --- | ---: | ---: | ---: |
| `spacing-1` | 0 | 60,391 (+10,973) | 59,642 (+11,722) | 60,561 (+10,803) |
| `moving-psg` | 0 | 62,828 (+8,536) | 61,897 (+9,467) | 62,791 (+8,573) |
| `vary-attack` | 0 | 61,828 (+9,536) | 60,319 (+11,045) | 61,136 (+10,228) |
| `fast-snare` | 0 | 64,115 (+7,249) | 63,380 (+7,984) | 64,744 (+6,620) |
| `combined` | 0 | 67,745 (+3,619) | 66,436 (+4,928) | 67,500 (+3,864) |
| `spacing-1` | 3,3,4 | 62,529 (+8,835) | 61,770 (+9,594) | 62,555 (+8,809) |
| `moving-psg` | 3,3,4 | 64,664 (+6,700) | 64,096 (+7,268) | 64,711 (+6,653) |
| `vary-attack` | 3,3,4 | 64,320 (+7,044) | 62,514 (+8,850) | 63,423 (+7,941) |
| `fast-snare` | 3,3,4 | 66,490 (+4,874) | 65,660 (+5,704) | 66,765 (+4,599) |
| `combined` | 3,3,4 | 70,255 (+1,109) | 68,386 (+2,978) | 69,559 (+1,805) |
| `spacing-1` | 5 | 63,574 (+7,790) | 63,052 (+8,312) | 63,442 (+7,922) |
| `moving-psg` | 5 | 65,854 (+5,510) | 64,930 (+6,434) | 65,696 (+5,668) |
| `vary-attack` | 5 | 65,160 (+6,204) | 63,661 (+7,703) | 64,144 (+7,220) |
| `fast-snare` | 5 | 67,660 (+3,704) | 66,719 (+4,645) | 67,676 (+3,688) |
| `combined` | 5 | 71,183 (+181) | 69,616 (+1,748) | 70,789 (+575) |

On NTSC (59,736-clock budget), every drum variant improved by ~3,630–3,830
clocks over r6 and finished with over 26,400 clocks to spare: `combined`
latest start dropped from 36,254 (+23,482) in r6 PCM to 32,432 (+27,304)
in r7 PCM and 32,692 (+27,044) in r7 DPCM at 3/3/4 waits (31,809 / 32,069
at wait 0; 32,893 / 33,298 at wait 5).

### Before and after: all 256 kick and snare rates under peak stress

`stress.py --rate-sweep` sweeps all 256 kick (`81h`) rates (with snare
fixed at `01h`) and all 256 snare (`82h`) rates (with kick fixed at `0Ch`)
on `combined` (PCM) and `dpcm-combined` (DPCM) across NTSC, PAL and all
three ROM wait settings (6,144 simulations). Every single rate passes
with 0 late starts and 0 skipped bytes, eliminating both the 9 failing
PAL kick rates in r6 PCM and the 95 failing kick rates in the initial r7
draft:

| Region | Wait | Swept drum | r6 PCM (fails / worst) | r7 PCM (fails / worst) | r7 DPCM (fails / worst) |
| --- | --- | --- | ---: | ---: | ---: |
| NTSC | 0 | kick (`81h`) | 0 / 36,088 (`E4h`) | 0 / 32,280 (`E4h`) | 0 / 32,561 (`E4h`) |
| NTSC | 0 | snare (`82h`) | 0 / 35,614 (`00h`) | 0 / 31,809 (`00h`) | 0 / 32,080 (`F8h`) |
| PAL | 0 | kick (`81h`) | 0 / 68,316 (`02h`) | 0 / 66,801 (`03h`) | 0 / 68,137 (`04h`) |
| PAL | 0 | snare (`82h`) | 0 / 67,745 (`01h`) | 0 / 66,436 (`01h`) | 0 / 67,500 (`01h`) |
| NTSC | 3,3,4 | kick (`81h`) | 0 / 36,731 (`E4h`) | 0 / 32,917 (`FCh`) | 0 / 33,309 (`E4h`) |
| NTSC | 3,3,4 | snare (`82h`) | 0 / 36,254 (`00h`) | 0 / 32,432 (`00h`) | 0 / 32,856 (`F1h`) |
| PAL | 3,3,4 | kick (`81h`) | 0 / 70,572 (`01h`) | 0 / 69,154 (`02h`) | 0 / 70,229 (`03h`) |
| PAL | 3,3,4 | snare (`82h`) | 0 / 70,255 (`01h`) | 0 / 68,386 (`01h`) | 0 / 69,559 (`01h`) |
| NTSC | 5 | kick (`81h`) | 0 / 37,004 (`E4h`) | 0 / 33,426 (`F5h`) | 0 / 33,822 (`F1h`) |
| NTSC | 5 | snare (`82h`) | 0 / 36,525 (`00h`) | 0 / 32,951 (`02h`) | 0 / 33,397 (`FAh`) |
| PAL | 5 | kick (`81h`) | **9 / 72,040 (`01h`)** | **0 / 70,222 (`02h`)** | **0 / 71,328 (`05h`)** |
| PAL | 5 | snare (`82h`) | 0 / 71,183 (`01h`) | 0 / 69,616 (`01h`) | 0 / 70,789 (`01h`) |

### Full-system emulators, conformance, stack depth and fuzzing

- **Whole cartridges in instrumented BlastEm** (`stress.py --variants
  --benchmark`, 58 runs: 44 PCM + 14 DPCM, with directory bit-15 flags
  verified on every ROM): **4,920 of 4,920 FM attacks** (3,540 PCM +
  1,380 DPCM) landed in their expected frames with **0 frame misses**.
  Steady-tone max gap dropped from `1,520.4 → 828.8` clocks on NTSC PCM
  (PAL unchanged at `828.8`); DPCM steady-tone max gap is `879.2` in both
  regions. Changing-chord max gap is `1,526.0` (vs `1,523.2` in r6) for
  both PCM and DPCM in both regions. All four PCM tone runs wrote 12,281
  bytes (`0.9991`–`0.9992×` nominal) and all four DPCM tone runs wrote
  12,282 bytes (`0.9990`–`0.9991×` nominal). On PAL `combined`,
  `worst_chord_span` improved from `0.325` (r6) to `0.316` for both PCM
  and DPCM (4,865 PCM / 4,838 DPCM DAC writes vs 4,787 in r6).
- **Stack peak (with fades):** recording `min(cpu.sp)` across 110 frames
  both without fade and with fade requested at each frame 1..12 across
  `combined`, `dpcm-combined`, `tone-chords`, `dpcm-tone-chords` and
  `groove-loop` (NTSC & PAL) gave peaks of **20 bytes** without fade and
  **30 bytes** with fade (`PAL dpcm-combined`; 26 bytes on NTSC
  `combined`/`dpcm-combined`/`tone-chords` and PAL `combined`/`tone-chords`),
  leaving **14 bytes of headroom** within the 44-byte stack (`1FC4h`–`1FEFh`).
- **Full-cartridge audio playback** (`playback.py`): the four-song demo
  passed in both **BlastEm** and **Genesis Plus GX**, NTSC and PAL, built
  with both `--dpcm exact` and `--dpcm all` (8/8 runs).
- **Conformance, fades and fuzzer:** all four fixtures and all 7 oracle
  stimuli passed `conformance.py` in NTSC and PAL with `--dpcm exact` and
  `--dpcm all`; the 12-frame `--fade-sweep` passed on `groove-loop` and
  `patch_changes` in both modes and regions; `diffcheck.py` passed 14/14;
  `fuzz.py --seeds 0:150` passed 150/150 NTSC and 150/150 PAL; `unittest
  discover` passed 50/50 tests including Z80 DPCM trace tests
  (`dpcm-walk.writes`, retrigger from `B0h`, PAL double hits,
  `FADE_DAC_CUT`, short DPCM lengths, deduplicated PCM/DPCM shared ROM
  bytes, and ROM directory flag verification).

### Space and cycle optimisations made in r7

To fit the two 256-byte DPCM lookup tables (`1900h`–`1AFFh`), the 57-word
`ClockSteps` table and the DPCM streaming/priming/catch-up code inside the
8 KiB Z80 RAM image while beating r6 across every stress case and rate:

- **Memory layout & RAM.** Moved `Init` into `BootArea` (`1900h`, tail-jumping
  to `BuildRates` which overwrites `BootArea` and jumps to `MainLoop`),
  freeing 39 bytes in page 0 for resident helpers (`SetError`, `ClampFMVol`,
  `cfSetKey`, `cfKeyAdd`); moved `FMNoteTable` (192 B), `CatchUp`/`DpcmCatchUp`
  and cold helpers (`WriteYM0`/`WriteYM1`, `AlgoCarriers`, `cfUnsupported`,
  `CmdStop`/`SilenceStatus`) to `1C00h`–`1D3Ch`; replaced the 256-byte
  `QuarterFrameBytes` page (`1A00h`–`1AFFh`) with a 14-entry fast-rate cache
  (`01h`–`0Eh`, covering snare `0Eh`) plus on-demand `CalcQuarterFrame` in
  page 0, freeing `1A00h`–`1AFFh` for `DPCM_LO`; aliased mutually exclusive
  FM and PSG fields in track records (`TR_SIZE` 72 → 65 B, −63 B RAM);
  trimmed `VoiceIndex` from 30 to 6 entries (−48 B RAM) and dropped
  `BankValid`/`HdrFM`/`HdrPSG` (−3 B RAM).
- **Code compaction.** 2-byte `FlagTable` with `PUSH`/`RET` dispatch
  (−64 B); shared `FMOutOneTL`, `FastOneTL`, `FMApplyVol` and unified
  `VolEnvCmd` (−241 B); unified `cfLoop`/`cfCall`/`cfReturn`/`cfModSetup`/
  `FMUploadLevels` via `IxOffset` and `ClearModEnv` (−160 B); shared
  `ClockLookup` in `InitClock`, `FadeStep` tail jump to `DacDoneAfter`,
  compact `InitFMEntry` and `ModEnvStep` register pos (−45 B).
- **Cycle optimisations.** Restored the 57-word `ClockSteps` table (−500 T
  per sample start at rates `0Dh`–`FFh`/`00h`); moved `SlowLoop`/`SlowExit`,
  `MapDispatch` and `DacEnd`/`DpcmEndHi`/`Lo` setup into `InitClock` before
  the `VCOUNT` snapshot (eliminating slow-rate phase lag and saving ~350 T
  on slow starts and −17 T per V-blank resume); added `ParseFM .same` fast
  path for preloaded voices (−1,100+ T on update 0); placed `ParseFM` directly
  above `ParseSettings` (−120 T on PAL `combined` Frame 5); self-modifying
  `ParseSetDur` (`ld (ix+TR_DUR),a` vs `jp ParseMulDur`, −120 T on Frame 5);
  4×-unrolled `IY`-indexed `DacPrime .dpcm_prime` (−150 T on PAL snare `01h`
  prime); 2×-unrolled `PSGExpire .same` (−284 T on Frame 5); single
  `TR_FLAGS` load in `FMExpire` (−80 T on Frame 5); `CurBank = FFh`
  eliminating `BankValid` (−115 T on Frame 5); inlined `.fourth` operator
  write in `UploadVoice` (−710 T on `vary-attack`/`combined`); unrolled
  `PSGDropCaches`; and uncapped `PcmBurst` on `DacDrain` entry (zero
  per-V-blank cost, lowering 512-tone max RMS 689 → 504).

```sh
python3 -m standalone.tests.pcm --chips "$CHIPS" --all-rates --dpcm off
python3 -m standalone.tests.pcm --chips "$CHIPS" --all-rates --dpcm all
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match --rom-wait 0
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match --rom-wait 5
python3 -m standalone.tests.stress --rate-sweep "$CHIPS" --require-match
python3 -m standalone.tests.stress --rate-sweep "$CHIPS" --require-match --rom-wait 0
python3 -m standalone.tests.stress --rate-sweep "$CHIPS" --require-match --rom-wait 5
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
