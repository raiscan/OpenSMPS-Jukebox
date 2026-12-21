# How much can the Z80 get through in one frame?

## Native 4-bit DPCM and smoother DAC pacing (r7)

**r7 combines fetch-side 4-bit DPCM decoding with smoother DAC pacing
and deeper read-ahead (merging PR #5 `ea65e4b` and PR #6).** Two
consecutive 256-byte page-aligned tables (`DPCM_HI` at `1900h`,
`DPCM_LO` at `1A00h`, built at boot over the initialisation code) decode
each ROM byte into two unsigned 8-bit samples directly into `PCM_CACHE`
(`1B00h`–`1BFFh`) in `69 + W` Z80 clocks (`34.5 + W/2` clocks per
sample) in the streaming loop and a `2×`-unrolled `IY`-indexed loop in
`DacPrime`, keeping the running accumulator in `A'` during streaming.
All send-side paths (`PcmPaced`, `PcmBurst*`, `PcmFeed`/`FeedByte`,
`PcmHead*`, `DacDrain`, `SlowWrite`) remain completely shared between
PCM and DPCM.

During FM and PSG sustains, envelope reads and modulation setup,
`PcmFeed` at `20h` gives the DAC a single-byte turn between ordinary
`PcmSlot` visits at `30h`. At rates `0A` to `1A`, both formats use the
inter-write wait for extra read-ahead: PCM fetches seven bytes per pair
(+5 net), and DPCM decodes up to four ROM bytes (eight samples, +6 net)
via `DpcmLong` (with a 1-decode `.top` top-up when 4–7 spaces remain)
and uses `DpcmCatchUp` when three or more lines behind. Both `DacCheck`
and `DpcmTail` guard against wrapping a full ring onto the read cursor
before copying the final remainder (`DpcmTail` drains via `DpcmSecond`
when `queued + 2 × rem >= 256`, keeping `BC` safe even when a sample
ends on `FFFFh`). FM voice addresses are computed directly in 102 clocks
for any voice ID `00h`–`7Fh` with no voice cache in RAM (`SetVoiceTable`
+ `FMLoadVoice`), so deadlines hold identically regardless of voice IDs.

The 8 KiB merged r7 image has SHA-256
`1fb411d0d0a7be97ff9f66a7b351e22c3aa036cff97a4a19596bfdc8fd963b65`
(`CodeEnd = 18FCh`, 4 bytes spare before `1900h`; `1CC0h`–`1D3Bh`, 1
byte spare before `RAM_START = 1D3Dh`; `RAM_END = 1FB6h`, 58 bytes
stack: 28 bytes static worst-case call+IRQ depth leaving 30 bytes spare,
22 bytes peak measured across 110 frames with fades 1..12, 20 bytes
without fade).

### The space between two samples (rate `0A` interval checks)

A cymbal can start on time, last the right length and still sound rough
halfway through. We sent the same one-second, 220 Hz tone at rate `0A`
through [r6](https://github.com/raiscan/OpenSMPS-Jukebox/tree/19597827505378d3e16f3037787628c0594d9f0b/standalone/driver),
PR #5 (`ea65e4b`) and the merged r7 driver in [chip_trace.c](chip_trace.c)
with 3, 3, 4 wait clocks, holding the FM chord or changing three or five
patches every six ticks. All six PCM and all six DPCM runs pass
[pcm.py](pcm.py)'s interval, gap, 20 ms window and 700-clock timing-RMS
thresholds (12/12):

| FM changes (rate `0A`) | r6 PCM (intRMS / gap / w20) | #5 PCM (intRMS / gap / w20) | Merged PCM (intRMS / gap / w20) | Merged DPCM (intRMS / gap / w20) |
| --- | ---: | ---: | ---: | ---: |
| Held, NTSC | 96.2 / 828 / 1.27% | 77.3 / 812 / 1.04% | **75.9 / 781** / 1.07% | 78.5 / **751 / 1.00%** |
| Held, PAL | 94.5 / 828 / 1.29% | 74.2 / 903 / **0.94%** | **74.1** / 903 / 1.09% | 76.0 / 903 / 1.06% |
| Three, NTSC | 143.7 / 1,526 / 2.66% | 131.2 / 1,523 / 2.58% | **129.1** / 1,524 / **2.56%** | 130.8 / 1,524 / **2.56%** |
| Three, PAL | 173.7 / 4,302 / 5.83% | 133.9 / 1,523 / 2.67% | 132.6 / 1,524 / 2.75% | **132.5** / 1,524 / **2.58%** |
| Five, NTSC | 154.4 / 2,661 / 3.86% | 146.4 / 2,718 / 3.86% | **138.5** / 2,345 / 3.18% | 140.1 / **2,239 / 3.12%** |
| Five, PAL | 195.4 / 5,443 / 7.86% | 171.6 / 4,719 / 6.27% | **145.9 / 2,660 / 4.00%** | 157.3 / 3,492 / 4.77% |

Merged PCM beats PR #5 PCM on interval RMS in all six cases (6/6), and
both merged PCM and merged DPCM beat PR #5 PCM on all four
changing-chord cases (`Three` and `Five`, NTSC and PAL), cutting PAL
five-change worst gap from `4,719 → 2,660` (PCM) and `3,492` (DPCM).
The five-change PAL case still exceeds the ordinary 3.5% short-term
pitch budget; stagger patch changes under an exposed pitched sample.

### Supported workload

The zero-lateness and zero-skipped-byte guarantee covers every case in
the stress suite (`stress.py --variants --sweep`), the 256-rate drum
sweep under peak stress (`stress.py --rate-sweep`), and the uncached
high-voice-ID (`120..123`) equivalents across both PCM and 4-bit DPCM,
NTSC and PAL, and cartridge read waits `0`, `3/3/4` and `5`:

- **Covered (guaranteed 0 late starts, 0 skipped bytes):** up to 5 FM
  channels + 3 PSG channels + 1 DAC channel (PCM or DPCM, any rate
  `00h`–`FFh`), with full 5-channel FM voice changes, levels, panning,
  moving PSG notes/envelopes and 1-tick alternating drums on PAL double
  updates, for any local voice IDs `00h`–`7Fh` (186/186 stress-sweep
  runs and 12,288/12,288 rate-sweep runs pass).
- **Beyond the supported workload (documented overload probes):**
  deliberate overloads stacked on top of `combined` in PAL (fading
  during `combined`, adding extra coordination commands to every
  `combined` tick, or adding extra distinct `EF` voice uploads per chord
  on top of `combined`) exceed the 71,364-clock PAL double-update budget
  in **r6**, **#5 (`ea65e4b`)**, and **merged r7**. They are tracked
  below as non-gating probes via `python3 -m standalone.tests.compare_r6`.

### Documented overload probes (PAL, 71,364-clock budget)

Merged r7 beats both r6 and #5 on every overload probe (reducing
`--fade-sweep` diffs on PAL `combined` from 138 in r6 and 136 in #5 to
48 in both PCM and DPCM), though all seven remain above 71,364 clocks:

| Probe | Wait | r6 PCM | #5 PCM | Merged PCM | Merged DPCM |
| --- | --- | ---: | ---: | ---: | ---: |
| `combined` PAL, fade at frame 1 | 3,3,4 | 92,303 (3 late) | 92,157 (3 late) | 78,769 (3 late) | 80,270 (3 late) |
| `combined` PAL, fade at frame 1 | 5 | 93,347 (3 late) | 93,422 (3 late) | 80,225 (3 late) | 81,543 (3 late) |
| `combined` PAL, `--fade-sweep` (frames 1..12) | 3,3,4 | 138 diffs across 12 fade frames | 136 diffs across 12 fade frames | 48 diffs across 12 fade frames | 48 diffs across 12 fade frames |
| `combined-hi-voices` (`120..123`) PAL, fade at frame 1 | 5 | 94,065 (3 late) | 93,994 (3 late) | 80,225 (3 late) | 81,543 (3 late) |
| `combined` (`voice_offset=64, extra=1`, rates `0Ch/01h`) PAL | 5 | 77,125 (3 late) | 77,082 (3 late) | 74,966 (3 late) | 76,377 (3 late) |
| `combined` (`voice_offset=64, extra=1`, rates `01h/01h`) PAL | 5 | 78,531 (3 late) | 78,304 (3 late) | 76,074 (3 late) | 78,061 (3 late) |
| `combined` + extra distinct `EF` on FM1 (IDs `124..127`) PAL | 5 | 82,665 (3 late) | 82,477 (3 late) | 80,085 (3 late) | 81,343 (3 late) |

### Design alternatives measured (DPCM fetch-side tables)

On the busiest PAL stress case (`dpcm-combined` / `dpcm-combined-hi-voices`,
71,364-clock frame budget) and rate `01` tones (NTSC, 3/3/4 waits):

| Fetch-side decode table | Cost / ROM byte | `dpcm-combined` PAL (3/3/4) | `dpcm-combined` PAL (wait 5) | Isolated Rate `01` NTSC | `Fast chords 01` NTSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Chosen: 2×256-byte (`DPCM_HI` + `DPCM_LO`, merged r7)** | `69 + W` T | **69,473 (+1,891, 0 late)** | **70,916 (+448, 0 late)** | **1.0016× (RMS 544)** | **1.0023× (gap 1,513)** |
| 1×256-byte (`DPCM_HI` + 4×`rlca`, pre-merge study) | `89 + W` T | 70,967 (+397, 0 late) | 72,394 (−1,030, 3 late) | 1.0020× (RMS 693) | 1.0830× (gap 15,399) |
| 16-byte nibble table (`push`/`pop` + `rrca`×4 + `and 0Fh`) | `124 + W` T | 72,858 (−1,494, 3 late) | 77,209 (−5,845, 3 late) | 1.0437× (RMS 9,916) | 1.2410× (gap 15,653) |

Send-side decoding (storing packed DPCM bytes in `PCM_CACHE` and
decoding inside `PcmSlot`/`PcmBurst*`) was rejected because tracking a
nibble phase bit and decoding inside `sendPcm` breaks the 90-clock
`PcmBurst` loop and adds ~35–45 clocks to every `PcmSlot` visit
(~5,000+ clocks across the chord uploads on PAL `combined`).

### Before and after: tone stability and all-rate sweeps

Measured with [chip_trace.c](chip_trace.c) (3, 3, 4 cartridge waits).
All 708 pure-PCM hits, 710 pure-DPCM hits (including boundary tail
lengths at rates `09`, `0A`, `0C` and two 16 KiB DPCM samples sharing a
32 KiB bank so the second ends on `FFFFh`), 12 high-load fast-chord hits
(`01`, `05`, `09`), 12 rate-`0A` cadence runs and 128 retrigger pairs
(64 PCM + 64 DPCM) passed with zero skipped bytes.

| Tone test (rate `0C`, 1 s 220 Hz) | r6 PCM RMS / w20 | #5 PCM RMS / w20 | Merged PCM RMS / w20 | Merged DPCM RMS / w20 | r6 / #5 / MergedP / MergedD max gap |
| --- | ---: | ---: | ---: | ---: | ---: |
| Held chord (`tone-steady`), NTSC | 158 / 1.33% | — / — | **130 / 1.11%** | 138 / 1.23% | 828 / 838 / **807** / 825 |
| Held chord (`tone-steady`), PAL | 162 / 1.24% | — / — | 135 / **1.01%** | **129** / 1.14% | 828 / 903 / 903 / 903 |
| Changing chords (`tone-chords`), NTSC | 324 / 2.52% | 314 / 2.45% | 271 / **2.40%** | **228** / 2.49% | 1,526 / 1,523 / 1,524 / 1,524 |
| Changing chords (`tone-chords`), PAL | 355 / 2.67% | **259** / 2.70% | 283 / 2.68% | 284 / **2.59%** | 1,526 / 1,523 / 1,524 / 1,524 |

| All-rate & high-load check | r6 PCM | #5 PCM (`ea65e4b`) | Merged PCM (`--dpcm off`) | Merged DPCM (`--dpcm all`) |
| --- | ---: | ---: | ---: | ---: |
| Isolated 512 tones (`00h`–`FFh`, NTSC & PAL) duration | 0.9981–1.0022× | 0.9981–1.0022× | 0.9981–1.0023× | 0.9981–1.0022× |
| Isolated 512 tones mean / max RMS error (clocks) | 208.67 / 689.2 | 204.33 / 650.0 | **107.70 / 543.2** | **116.40 / 599.3** |
| Isolated 512 tones mean / overall max gap (clocks) | 2,400.74 / 4,202 | 2,406.45 / 4,112 | **2,372.53** / 4,149 (PAL `00h`) | **2,435.01** / 4,256 (NTSC `00h`) |
| Isolated rate `0Ch` worst 20 ms (NTSC / PAL) | 0.98% / 0.89% | 0.96% / 0.92% | **0.89% / 0.85%** | 0.96% / 1.14% |
| `Fast chords 01` NTSC (dur / RMS / gap / w20) | 1.0109× / 14,099 / 1,515 / 45.31% | — / — / — / 45.42% | 1.0019× / 14,496 / **1,513** / **43.86%** | 1.0023× / 18,317 / **1,513** / **43.68%** |
| `Fast chords 05` NTSC (dur / RMS / gap / w20) | 1.0034× / 7,844 / 1,515 / 27.87% | — | 0.9996× / **5,306** / **1,513** / **26.31%** | 0.9995× / **5,706** / **1,513** / **27.17%** |
| `Fast chords 09` NTSC (dur / RMS / gap / w20) | 1.0039× / 4,329 / 1,515 / 11.30% | — | 1.0018× / **1,257** / **1,512** / **9.04%** | 1.0019× / **1,351** / **1,513** / **9.69%** |
| `Fast chords 01` PAL (dur / RMS / gap / w20) | 1.0113× / 14,914 / 1,515 / 50.77% | — / — / — / 51.38% | 1.0114× / **14,843** / **1,513** / **49.85%** | 1.0118× / **13,983** / **1,512** / 50.88% |
| `Fast chords 05` PAL (dur / RMS / gap / w20) | 1.0052× / 10,860 / 1,515 / 29.87% | — | 0.9996× / **6,220** / **1,513** / **28.62%** | 0.9996× / **6,642** / **1,513** / **29.44%** |
| `Fast chords 09` PAL (dur / RMS / gap / w20) | 1.0048× / 5,882 / 1,515 / 15.82% | — | 1.0020× / **1,507** / **1,513** / **12.05%** | 1.0019× / **1,620** / **1,513** / **11.91%** |

### Honest per-metric comparison against r6 and #5 (better / worse / tie)

The full generated per-cell comparison across all 126 common stress
cells, 6 rate-`0A` cadence cases, 44 BlastEm PCM runs, all 512 isolated
PCM and DPCM tones, and the 7 overload probes lives in
[RESULTS-R6-COMPARISON.md](RESULTS-R6-COMPARISON.md) (generated by
`python3 -m standalone.tests.compare_r6 --chips "$CHIPS" --blastem "$BLASTEM"`).
Summary counts (r6 → Merged r7 and #5 → Merged r7):

| Suite & metric | Cells | vs r6 (B / W / T) | vs #5 (B / W / T) | Worst worse delta (vs #5) |
| --- | ---: | ---: | ---: | --- |
| Stress PCM (21 cases × 2 regions × 3 waits) — latest DAC start | 126 | 116 / 10 / 0 | **126 / 0 / 0** | — (beats #5 on every cell) |
| Stress PCM — median within-hit gap | 126 | 93 / 33 / 0 | 90 / 33 / 3 | `spacing-1` NTSC w0: `641→759` |
| Stress PCM — p95 within-hit gap | 126 | 63 / 61 / 2 | 70 / 13 / 43 | `fast-snare` NTSC 3/3/4: `658→807` |
| Stress PCM — worst within-hit gap | 126 | 70 / 54 / 2 | 59 / 33 / 34 | `moving-psg` NTSC 3/3/4: `986→1,132` (mean `952.00→941.57`; `spacing-2` PAL crushed from `3,328/3,345/4,126` r6 → `944/1,073/1,076`) |
| Stress PCM — median hit duration error | 108 | 41 / 8 / 59 | 38 / 8 / 62 | `combined` PAL w0: `0.000→0.002` |
| Cadence `0Ah` PCM — interval RMS / gap / w20 | 6 | 6/0/0, 5/1/0, 6/0/0 | **6/0/0**, 3/2/1, 3/3/0 | `Three` NTSC gap `1,523→1,524`, `Held` PAL w20 `0.94%→1.09%` |
| Cadence `0Ah` DPCM — interval RMS / gap / w20 | 6 | 6/0/0, 5/1/0, 6/0/0 | 4/2/0, 3/2/1, 5/1/0 | `Held` PAL RMS `74.2→76.0`, `Three` NTSC gap `1,523→1,524`, `Held` PAL w20 `0.94%→1.06%` |
| Isolated 512 PCM — RMS (unrounded / rounded) | 512 | 471/41/0 / 471/41/0 | 486/26/0 / 486/26/0 | NTSC `92h`: `152.8→325.8` (mean `204.33→107.70`, max `650.0→543.2`) |
| Isolated 512 PCM — duration error | 512 | 276 / 236 / 0 | 273 / 239 / 0 | PAL `02h`: `0.00150→0.00180` (all within `0.9981–1.0023×`) |
| Isolated 512 PCM — max gap | 512 | 360 / 152 / 0 | **393 / 118 / 1** | PAL `DFh`: `3,378→3,691` (mean `2,406.45→2,372.53`, beats both r6 and #5) |
| Isolated 512 DPCM — RMS (unrounded / rounded) | 512 | 460/52/0 / 460/52/0 | 466/46/0 / 466/46/0 | NTSC `08h`: `131.5→399.2` (mean `116.40`, max `599.3` — beats pre-merge `121.30 / 639.3`) |
| Isolated 512 DPCM — duration error | 512 | 271 / 241 / 0 | 276 / 236 / 0 | PAL `02h`: `0.00150→0.00182` (all within `0.9981–1.0022×`) |
| Isolated 512 DPCM — max gap | 512 | 158 / 354 / 0 | 155 / 355 / 2 | NTSC `63h`: `1,727→2,198` (mean `2,435.01`, beats pre-merge DPCM `2,452.07`) |
| BlastEm (44 original PCM runs) — `fm_frame_misses` | 44 | 0 / 0 / 44 | 0 / 0 / 44 | 0 misses in r6, #5 and merged r7 (5,400/5,400 across 62 runs) |
| BlastEm — `peak_abs_drift` | 44 | 40 / 3 / 1 | 40 / 3 / 1 | PAL `fast-snare`: `0.265→0.273` |
| BlastEm — `worst_chord_span` | 44 | 37 / 2 / 5 | 36 / 2 / 6 | NTSC `voices-2`: `0.262→0.264` |
| BlastEm — `tone_max_t` (4 PCM tone runs) | 4 | **4 / 0 / 0** | **2 / 0 / 2** | — (`tone-steady` cut `859.6→806.4` NTSC, `901.6→795.2` PAL; `tone-chords` tied `1,520.4`) |
| BlastEm — `|tone_duration - 1|` (4 PCM tone runs) | 4 | 1 / 0 / 3 | **1 / 0 / 3** | — (PAL `tone-chords` improved `0.9992→0.9993`) |

**Aggregate and disclosed per-cell trade-offs vs r6, #5 (`ea65e4b`), and pre-merge (`cbb2908`) (full per-cell tables in [RESULTS-R6-COMPARISON.md](RESULTS-R6-COMPARISON.md)):**
- *Every aggregate metric now beats its baseline:* PCM isolated mean RMS (`204.33→107.70`), PCM isolated mean max gap (`2,406.45→2,372.53`, also beating r6 `2,400.74`), PCM stress mean worst gap (`952.00→941.57`, 59 B / 33 W / 34 T vs #5), DPCM isolated mean RMS (`121.30→116.40`), DPCM isolated mean max gap (`2,452.07→2,435.01`), and DPCM stress mean worst gap (`1,027.02→1,011.42`, 35 B / 7 W / 6 T vs pre-merge `cbb2908`).
- *Overall worst gap across the stress suite (`spacing-2` PAL) dropped by >3,000 clocks:* combining #5's `PcmFeed` + 7-byte read-ahead with four-way `MapDispatch` cut `spacing-2` PAL worst gap from `3,328 / 3,345 / 4,126` (r6) and `3,291 / 3,307 / 4,060` (pre-merge) down to `944 / 1,073 / 1,076` across waits `0`, `3/3/4` and `5`.
- *Individual cells worse than #5:* 33 of 126 PCM stress cells have higher worst within-hit gap (largest delta `moving-psg` NTSC 3/3/4 `986→1,132`, `spacing-1` NTSC w5 `989→1,135`), and 118 of 512 isolated PCM tones / 355 of 512 DPCM tones have higher per-tone max gap than #5 PCM (DPCM mean max-gap `2,435.01` vs #5 PCM `2,406.45` because DPCM fetches decode two samples at once). These reflect scanline-boundary phase shifts from `PcmFeed` checkpoints, `IRQ_PAD = 9` (+32 T per V-blank) and uncached `FMLoadVoice`, while every aggregate mean, max RMS, BlastEm tone gap, and 126/126 PCM latest-start cell beats #5.
- *PAL wait-5 tightest DPCM kick-rate margin (`71,247 / 71,364`, +117 clocks spare at rate `05h`, vs pre-merge `71,138`, +226 clocks spare):* removing the dead `ld b,0` and switching `jr nz,.dloop → jp nz,.dloop` in `DacPrime .dpcm_prime` recovered 109 clocks on the tightest PAL wait-5 double-update frame while keeping all 12,288 rate-sweep runs at 0 late starts. A widened review search found a slightly tighter case outside the standard sweep: a 120-chord sequence at PAL wait 5 with kick `05h` and snare `01h` reaches `71,252 / 71,364` at frame 85, leaving 112 clocks. Treat 112 clocks as the measured worst case. It's a measured bound, not a proof.

### Before and after: stress sweep (all 62 runs, three ROM wait settings)

All 62 runs of `stress.py --variants` (18 base + 4 PCM variants + 7 DPCM
variants + 2 uncached high-voice-ID variants `combined-hi-voices` and
`dpcm-combined-hi-voices` using voice IDs `120..123`, NTSC and PAL)
passed with zero late starts and zero skipped bytes at `--rom-wait 0`,
default 3/3/4 waits, and `--rom-wait 5` (186/186 runs matched). Latest
DAC start (clocks remaining out of 71,364 on PAL, 59,736 on NTSC):

| Case (PAL, 71,364 budget) | Wait | r6 PCM (left) | #5 PCM (left) | Merged PCM (left) | Merged DPCM (left) |
| --- | --- | ---: | ---: | ---: | ---: |
| `spacing-1` | 0 | 60,391 (+10,973) | 60,633 (+10,731) | 59,513 (+11,851) | 60,727 (+10,637) |
| `moving-psg` | 0 | 62,828 (+8,536) | 63,030 (+8,334) | 61,843 (+9,521) | 62,911 (+8,453) |
| `vary-attack` | 0 | 61,828 (+9,536) | 61,895 (+9,469) | 60,376 (+10,988) | 61,286 (+10,078) |
| `fast-snare` | 0 | 64,115 (+7,249) | 64,181 (+7,183) | 63,346 (+8,018) | 64,743 (+6,621) |
| `combined` | 0 | 67,745 (+3,619) | 68,012 (+3,352) | 66,387 (+4,977) | 67,566 (+3,798) |
| `combined-hi-voices` (`120..123`) | 0 | — | — | 66,387 (+4,977) | 67,566 (+3,798) |
| `spacing-1` | 3,3,4 | 62,529 (+8,835) | 62,802 (+8,562) | 61,520 (+9,844) | 62,707 (+8,657) |
| `moving-psg` | 3,3,4 | 64,664 (+6,700) | 65,055 (+6,309) | 63,927 (+7,437) | 64,907 (+6,457) |
| `vary-attack` | 3,3,4 | 64,320 (+7,044) | 64,127 (+7,237) | 62,238 (+9,126) | 63,415 (+7,949) |
| `fast-snare` | 3,3,4 | 66,490 (+4,874) | 66,349 (+5,015) | 65,493 (+5,871) | 66,945 (+4,419) |
| `combined` | 3,3,4 | 70,255 (+1,109) | 70,315 (+1,049) | 68,577 (+2,787) | 69,473 (+1,891) |
| `combined-hi-voices` (`120..123`) | 3,3,4 | — | — | 68,577 (+2,787) | 69,473 (+1,891) |
| `spacing-1` | 5 | 63,574 (+7,790) | 63,625 (+7,739) | 62,746 (+8,618) | 63,438 (+7,926) |
| `moving-psg` | 5 | 65,854 (+5,510) | 65,904 (+5,460) | 64,969 (+6,395) | 65,695 (+5,669) |
| `vary-attack` | 5 | 65,160 (+6,204) | 65,363 (+6,001) | 63,425 (+7,939) | 64,153 (+7,211) |
| `fast-snare` | 5 | 67,660 (+3,704) | 67,461 (+3,903) | 66,529 (+4,835) | 67,853 (+3,511) |
| `combined` | 5 | 71,183 (+181) | 71,202 (+162) | 69,469 (+1,895) | 70,916 (+448) |
| `combined-hi-voices` (`120..123`) | 5 | — | — | 69,469 (+1,895) | 70,916 (+448) |

On NTSC (59,736-clock budget), every drum variant finishes with over
26,300 clocks to spare: `combined` and `combined-hi-voices` are
cycle-for-cycle identical at 31,740 PCM / 32,110 DPCM (wait 0), 32,357
PCM / 32,727 DPCM (3/3/4 waits, vs 36,254 in r6 PCM), and 32,831 PCM /
33,340 DPCM (wait 5).

### Before and after: all 256 kick and snare rates under peak stress

`stress.py --rate-sweep` sweeps all 256 kick (`81h`) rates (with snare
fixed at `01h`) and all 256 snare (`82h`) rates (with kick fixed at `0Ch`)
on `combined`, `dpcm-combined`, `combined-hi-voices` and
`dpcm-combined-hi-voices` across NTSC, PAL and all three ROM wait
settings (12,288 simulations). Every single rate passes with 0 late
starts and 0 skipped bytes, and the uncached high-voice-ID (`120..123`)
sweeps match the low-voice-ID (`0..3`) sweeps to the exact clock:

| Region | Wait | Swept drum | r6 PCM (fails / worst) | Merged PCM `combined` & `hi-voices` | Merged DPCM `combined` & `hi-voices` |
| --- | --- | --- | ---: | ---: | ---: |
| NTSC | 0 | kick (`81h`) | 0 / 36,088 (`E4h`) | 0 / 32,549 (`8Bh`) | 0 / 32,546 (`ECh`) |
| NTSC | 0 | snare (`82h`) | 0 / 35,614 (`00h`) | 0 / 31,866 (`76h`) | 0 / 32,110 (`00h`) |
| PAL | 0 | kick (`81h`) | 0 / 68,316 (`02h`) | 0 / 66,518 (`06h`) | 0 / 68,071 (`03h`) |
| PAL | 0 | snare (`82h`) | 0 / 67,745 (`01h`) | 0 / 66,387 (`01h`) | 0 / 67,566 (`01h`) |
| NTSC | 3,3,4 | kick (`81h`) | 0 / 36,731 (`E4h`) | 0 / 33,157 (`FDh`) | 0 / 33,139 (`FAh`) |
| NTSC | 3,3,4 | snare (`82h`) | 0 / 36,254 (`00h`) | 0 / 32,758 (`C8h`) | 0 / 32,876 (`04h`) |
| PAL | 3,3,4 | kick (`81h`) | 0 / 70,572 (`01h`) | 0 / 68,910 (`01h`) | 0 / 70,202 (`05h`) |
| PAL | 3,3,4 | snare (`82h`) | 0 / 70,255 (`01h`) | 0 / 68,577 (`01h`) | 0 / 69,473 (`01h`) |
| NTSC | 5 | kick (`81h`) | 0 / 37,004 (`E4h`) | 0 / 33,693 (`C4h`) | 0 / 33,693 (`7Ah`) |
| NTSC | 5 | snare (`82h`) | 0 / 36,525 (`00h`) | 0 / 33,007 (`A1h`) | 0 / 33,373 (`05h`) |
| PAL | 5 | kick (`81h`) | **9 / 72,040 (`01h`)** | **0 / 69,891 (`02h`)** | **0 / 71,247 (`05h`)** |
| PAL | 5 | snare (`82h`) | 0 / 71,183 (`01h`) | 0 / 69,469 (`01h`) | 0 / 70,916 (`01h`) |

### Full-system emulators, conformance, stack depth and fuzzing

- **Whole cartridges in instrumented BlastEm** (`stress.py --variants
  --benchmark`, 62 runs: 46 PCM + 16 DPCM, with directory bit-15 flags
  verified on every ROM): **5,400 of 5,400 FM attacks** landed in their
  expected frames with **0 frame misses**. On the four PCM tone runs,
  `tone-steady` beats PR #5 (`806.4` vs `859.6` NTSC, `795.2` vs `901.6`
  PAL) and both `tone-chords` match PR #5 (`1,520.4`, beating r6's
  `1,523.2`); both DPCM `tone-chords` runs also achieve `1,520.4`
  (`826.0` NTSC / `901.6` PAL on `dpcm-tone-steady`). All four PCM tone
  runs wrote 12,281 bytes (`0.9991–0.9993×` nominal); all four DPCM tone
  runs wrote 12,282 bytes (`0.9991–0.9992×` nominal). On PAL `combined`
  and `combined-hi-voices`, `worst_chord_span` improved from `0.325`
  (r6 and #5) to `0.316` for both PCM and DPCM (4,872–4,876 PCM /
  4,835–4,839 DPCM DAC writes).
- **Stack depth (static and measured with fades):** the static
  worst-case call+IRQ depth is **28 bytes** (a new FM voice upload
  during a fade or `FF 06` volume envelope: `ServiceTick` 2 +
  `MusicService` 2 + `UpdateFM` 2 + `ParseFM` 2 + `ParseFM` `HL`/`BC` 4
  + `FMLoadVoice` 2 + `FMWriteTLsDirect` `HL`/`DE`/`BC` 6 + `FMOutOneTL`
  or `rst PcmSlot` 2 + `Irq` `PC`/`AF`/`BC` 6), leaving **30 bytes
  spare** in the 58-byte stack (`1FB6h`–`1FEFh`). Recording
  `min(cpu.sp)` across 110 frames both without fade and with fade
  requested at each frame `1..12` across `combined`, `dpcm-combined`,
  `combined-hi-voices`, `dpcm-combined-hi-voices`, `tone-chords` and
  `dpcm-tone-chords` (NTSC & PAL) gave peaks of **20 bytes** without
  fade and **22 bytes** with fade, leaving **36 bytes spare** above the
  measured peak.
- **Full-cartridge audio playback** (`playback.py`): the four-song demo
  passed in both **BlastEm** and **Genesis Plus GX**, NTSC and PAL, built
  with both `--dpcm exact` and `--dpcm all` (8/8 runs).
- **Conformance, fades and fuzzer:** all four fixtures and all 7 oracle
  stimuli passed `conformance.py` in NTSC and PAL with `--dpcm off`,
  `--dpcm exact` and `--dpcm all`; the 12-frame `--fade-sweep` passed on
  `groove-loop` and `patch_changes` in `off`, `exact` and `all` modes
  and both regions; `diffcheck.py` passed 14/14; `fuzz.py --seeds 0:150`
  passed 150/150 NTSC and 150/150 PAL; `unittest discover` passed 55/55
  tests including Z80 DPCM trace tests (`dpcm-walk.writes`, retrigger
  from `B0h`, PAL double hits, `FADE_DAC_CUT`, short DPCM lengths,
  `FFFFh` bank-end under five changing FM patches, instrumented
  `DpcmTailGuard -> DpcmSecond` drain-guard branch coverage on a
  256-ROM-byte sample ending at `FFFFh`, deduplicated PCM/DPCM shared
  ROM bytes, high-voice-ID stress variants, ROM directory flag
  verification, `compare_r6` helper tests, `rest_chords` fade completion
  and 96-case fade acceptance/completion/PSG-latch regression tests).

### Space and cycle optimisations made in r7

To fit both the two 256-byte DPCM lookup tables (`1900h`–`1AFFh`),
PR #5's `PcmFeed`/`FeedByte` checkpoints, 7-byte PCM read-ahead,
4-ROM-byte DPCM read-ahead (`DpcmLong`/`.top`) and full-queue end guards
inside the 8 KiB Z80 RAM image while keeping 0 late starts across all
256 rates and all 128 local voice IDs:

- **Memory layout & RAM.** Moved `Init` into `BootArea` (`1900h`,
  tail-jumping to `BuildRates` which overwrites `BootArea` and jumps to
  `MainLoop`), placing `PcmFeed` (`0020h`), `PcmSlot` (`0030h`), `Irq`
  (`0038h`, `IRQ_PAD = 9`), `KeyCodes` (`0008h`), `CalcQuarterFrame`,
  `cfTie`/`cfNone`/`cfSkip1`, `SetError`, `ClampFMVol`, `cfSetKey` and
  `cfKeyAdd` into `0000h`–`00BFh`; moved `FMNoteTable` (192 B),
  `CatchUp`/`DpcmCatchUp` and cold helpers (`WriteYM0`/`WriteYM1`,
  `AlgoCarriers`, `cfUnsupported`, `CmdStop`/`SilenceStatus`) to
  `1C00h`–`1D3Bh`;
  replaced the 256-byte `QuarterFrameBytes` page (`1A00h`–`1AFFh`) with
  a 14-entry fast-rate cache (`01h`–`0Eh`) plus on-demand
  `CalcQuarterFrame`, freeing `1A00h`–`1AFFh` for `DPCM_LO`; aliased
  mutually exclusive FM and PSG fields in track records (`TR_SIZE` 72 →
  65 B, −63 B RAM); replaced `VoiceIndex` (60 B in r6/#5) and `VoiceTbl`
  (2 B) with self-modifying `SetVoiceTable` + 102-clock uncached
  `FMLoadVoice` (−62 B RAM, keeping 58 B stack = 30 B spare above the
  28-byte static worst case) and dropped `BankValid`/`HdrFM`/`HdrPSG`.
- **Code compaction.** 57-byte low-byte `ClockSteps` + `StepSize` from
  #5 (−43 B vs 57 words); 2-byte `FlagTable` with `PUSH`/`RET` dispatch
  (−64 B); shared `PcmOff` helper; 2×-unrolled `IY`-indexed
  `DacPrime .dpcm_prime` (with `jp nz,.dloop` and no dead `ld b,0`);
  unified no-poll `FMWriteTLs`/`FMOutOneTL` (saving ~35 B code, 4 B
  stack and ~14,500 T during PAL `combined` fades); shared `FMApplyVol`
  and `VolEnvCmd`; inlined `WriteTrackFMReg` into `cfPan`; `StopTrack`
  DAC tail-jump to `FMRelease`; `IxOffset` and `ClearModEnv`;
  `cfStackError → cfErrStop`; `FadeRefresh` `DE = TR_SIZE` reuse;
  consecutive `Playing`/`Fading`/`FadeLevel`; `InitPSGEntry` direct
  channel byte `C` (`80h`/`A0h`/`C0h`).
- **Cycle optimisations & timing symmetry.** Adopted #5's `service`
  macro sign-bit check, song-end DAC-lane fast check, `PcmFeed`
  checkpoints during sustains/envelopes/modulation, 7-byte PCM
  read-ahead (`0Ah`–`1Ah`) and `DacCheck` full-queue guard; added
  4-ROM-byte (8-sample) DPCM read-ahead (`DpcmLong` + `.top`) with
  zero-overhead `DpcmFullBranch` patching (`jr c` on `01h`–`09h`,
  `jr DpcmLong` on `0Ah`–`1Ah`), unconditional `DpcmCatchUp` across all
  pair rates `01h`–`1Ah`, and paced single-byte-per-visit `DpcmTail`
  stepping (`DpcmTailGuard -> DpcmSecond` when full or `rem >= 3`,
  eliminating multi-byte end-of-sample stalls); `DacBreakSaved` runs
  `rst PcmSlot` before arming `PcmFeed` (−51 T post-V-blank latency);
  restored `81h`/`83h` fast-path checks in `PSGEnvStep`, unrolled
  `PSGDropCaches`, and placed `rst PcmSlot` at `UploadVoice:` after
  `FMLoadVoice`; four-way `MapDispatch` moving `SlowTickCmp+1` and
  `TailTickCmp+1` off the fast path; phase-locked Sample 0 via
  `VCOUNT + 1.50` (`01h`–`1Ah`) and `VCOUNT + 3.50` (`1Bh`–`FFh`, `00h`);
  `DpcmWait2 = rate - 4` (`r >= 5`, `jr $+6` for `r <= 4`); `ParseFMSame`,
  `ParseFM` above `ParseSettings`, `jp ParseSettings` in `ParsePSG`,
  self-modifying `ParseSetDur`, 2×-unrolled `PSGExpire .same`, inlined
  `.fourth` operator write in `UploadVoice`, `CurBank = FFh`, and
  race-free `MainLoop` (`ST_TICKS` before `MB_CMD` with `djnz .late`).

```sh
python3 -m standalone.tests.pcm --chips "$CHIPS" --all-rates --dpcm off
python3 -m standalone.tests.pcm --chips "$CHIPS" --all-rates --dpcm all
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match --rom-wait 0
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match --rom-wait 5
python3 -m standalone.tests.stress --rate-sweep "$CHIPS" --require-match
python3 -m standalone.tests.stress --rate-sweep "$CHIPS" --require-match --rom-wait 0
python3 -m standalone.tests.stress --rate-sweep "$CHIPS" --require-match --rom-wait 5
python3 -m standalone.tests.compare_r6 --chips "$CHIPS" --blastem "$BLASTEM" --out standalone/tests/RESULTS-R6-COMPARISON.md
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
