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
`9a5c6e2d303e8a88eb8098ab25e5def990dfdb5a42f775e2f6d5a8114d611081`
(`CodeEnd = 18FEh`, 2 bytes spare before `1900h`; `1CC0h`–`1D32h`, 10
bytes spare before `RAM_START = 1D3Dh`; `RAM_END = 1FB6h`, 58 bytes
stack: 28 bytes static worst-case call+IRQ depth leaving 30 bytes spare,
22 bytes peak measured across 110 frames with fades 1..12, 18 bytes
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
| Held, NTSC | 96.2 / 828 / 1.27% | **77.3 / 812 / 1.04%** | 83.3 / 832 / 1.18% | 86.4 / 910 / 1.20% |
| Held, PAL | 94.5 / 828 / 1.29% | **74.2** / 903 / **0.94%** | 81.8 / 903 / 1.16% | 84.9 / 1,047 / 1.50% |
| Three, NTSC | 143.7 / 1,526 / 2.66% | 131.2 / 1,523 / 2.58% | **128.7** / 1,524 / 2.61% | 131.0 / 1,524 / 2.58% |
| Three, PAL | 173.7 / 4,302 / 5.83% | 133.9 / 1,523 / 2.67% | 132.3 / 1,524 / 2.69% | **132.8 / 1,524 / 2.56%** |
| Five, NTSC | 154.4 / 2,661 / 3.86% | 146.4 / 2,718 / 3.86% | **138.1** / 2,345 / 3.15% | 139.6 / **2,239 / 3.12%** |
| Five, PAL | 195.4 / 5,443 / 7.86% | 171.6 / 4,719 / 6.27% | **147.0 / 2,660 / 3.99%** | 158.5 / 4,189 / 5.90% |

Both merged PCM and merged DPCM beat PR #5 PCM on all four changing-chord
cases (`Three` and `Five`, NTSC and PAL), cutting PAL five-change worst
gap from `4,719 → 2,660` (PCM) and `4,189` (DPCM). The five-change PAL
case still exceeds the ordinary 3.5% short-term pitch budget; stagger
patch changes under an exposed pitched sample. On a held chord, phase-
locking Sample 0 to `VCOUNT + 1.50` leaves `Held` interval RMS 6–8 clocks
above #5 (`83.3/81.8` vs `77.3/74.2`, still 13 clocks below r6 and well
inside the 90-clock limit) in exchange for halving 512-tone mean RMS.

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
| `combined` PAL, fade at frame 1 | 3,3,4 | 92,303 (3 late) | 92,157 (3 late) | 78,773 (3 late) | 80,308 (3 late) |
| `combined` PAL, fade at frame 1 | 5 | 93,347 (3 late) | 93,422 (3 late) | 79,881 (3 late) | 81,611 (3 late) |
| `combined` PAL, `--fade-sweep` (frames 1..12) | 3,3,4 | 138 diffs across 12 fade frames | 136 diffs across 12 fade frames | 48 diffs across 12 fade frames | 48 diffs across 12 fade frames |
| `combined-hi-voices` (`120..123`) PAL, fade at frame 1 | 5 | 94,065 (3 late) | 93,994 (3 late) | 79,881 (3 late) | 81,611 (3 late) |
| `combined` (`voice_offset=64, extra=1`, rates `0Ch/01h`) PAL | 5 | 77,125 (3 late) | 77,082 (3 late) | 75,022 (3 late) | 76,410 (3 late) |
| `combined` (`voice_offset=64, extra=1`, rates `01h/01h`) PAL | 5 | 78,531 (3 late) | 78,304 (3 late) | 76,201 (3 late) | 78,144 (3 late) |
| `combined` + extra distinct `EF` on FM1 (IDs `124..127`) PAL | 5 | 82,665 (3 late) | 82,477 (3 late) | 80,045 (3 late) | 81,571 (3 late) |

### Design alternatives measured (DPCM fetch-side tables)

On the busiest PAL stress case (`dpcm-combined` / `dpcm-combined-hi-voices`,
71,364-clock frame budget) and rate `01` tones (NTSC, 3/3/4 waits):

| Fetch-side decode table | Cost / ROM byte | `dpcm-combined` PAL (3/3/4) | `dpcm-combined` PAL (wait 5) | Isolated Rate `01` NTSC | `Fast chords 01` NTSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Chosen: 2×256-byte (`DPCM_HI` + `DPCM_LO`, merged r7)** | `69 + W` T | **69,690 (+1,674, 0 late)** | **70,908 (+456, 0 late)** | **1.0016× (RMS 573)** | **1.0023× (gap 1,513)** |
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
| Held chord (`tone-steady`), NTSC | 158 / 1.33% | — / — | **145 / 1.17%** | 160 / **1.14%** | 828 / 838 / 858 / 858 |
| Held chord (`tone-steady`), PAL | 162 / 1.24% | — / — | **146 / 1.11%** | 149 / 1.54% | 828 / 903 / 956 / 956 |
| Changing chords (`tone-chords`), NTSC | 324 / 2.52% | 314 / 2.45% | **277 / 2.35%** | 321 / **2.41%** | 1,526 / 1,523 / 1,524 / 1,524 |
| Changing chords (`tone-chords`), PAL | 355 / 2.67% | **259** / 2.70% | 281 / 2.68% | 305 / **2.64%** | 1,526 / 1,523 / 1,524 / 1,524 |

| All-rate & high-load check | r6 PCM | #5 PCM (`ea65e4b`) | Merged PCM (`--dpcm off`) | Merged DPCM (`--dpcm all`) |
| --- | ---: | ---: | ---: | ---: |
| Isolated 512 tones (`00h`–`FFh`, NTSC & PAL) duration | 0.9981–1.0022× | 0.9981–1.0022× | 0.9981–1.0023× | 0.9981–1.0022× |
| Isolated 512 tones mean / max RMS error (clocks) | 208.67 / 689.2 | 204.33 / 650.0 | **110.18 / 557.6** | **116.79 / 606.5** |
| Isolated 512 tones mean / overall max gap (clocks) | 2,400.74 / 4,202 | 2,406.45 / 4,112 | 2,421.41 / 4,227 (PAL `FEh`) | 2,506.43 / 4,250 (PAL `00h`) |
| Isolated rate `0Ch` worst 20 ms (NTSC / PAL) | 0.98% / 0.89% | 0.96% / 0.92% | 0.94% / 0.96% | 1.44% / 1.53% |
| `Fast chords 01` NTSC (dur / RMS / gap / w20) | 1.0109× / 14,099 / 1,515 / 45.31% | — / — / — / 45.42% | 1.0019× / 14,572 / **1,513** / **43.83%** | 1.0023× / 18,345 / **1,513** / **43.63%** |
| `Fast chords 05` NTSC (dur / RMS / gap / w20) | 1.0034× / 7,844 / 1,515 / 27.87% | — | 0.9996× / **5,292** / **1,513** / **26.37%** | 0.9995× / **5,694** / **1,513** / **27.15%** |
| `Fast chords 09` NTSC (dur / RMS / gap / w20) | 1.0039× / 4,329 / 1,515 / 11.30% | — | 1.0018× / **1,292** / **1,512** / **9.30%** | 1.0018× / **1,361** / **1,513** / **9.73%** |
| `Fast chords 01` PAL (dur / RMS / gap / w20) | 1.0113× / 14,914 / 1,515 / 50.77% | — / — / — / 51.38% | 1.0114× / **14,852** / **1,513** / **50.05%** | 1.0119× / **14,038** / **1,513** / 50.91% |
| `Fast chords 05` PAL (dur / RMS / gap / w20) | 1.0052× / 10,860 / 1,515 / 29.87% | — | 0.9996× / **6,211** / **1,513** / **28.66%** | 0.9996× / **6,650** / **1,513** / **29.55%** |
| `Fast chords 09` PAL (dur / RMS / gap / w20) | 1.0048× / 5,882 / 1,515 / 15.82% | — | 1.0020× / **1,513** / **1,513** / **12.05%** | 1.0019× / **1,631** / **1,513** / **11.99%** |

### Honest per-metric comparison against r6 and #5 (better / worse / tie)

The full generated per-cell comparison across all 126 common stress
cells, 6 rate-`0A` cadence cases, 44 BlastEm PCM runs, all 512 isolated
PCM and DPCM tones, and the 7 overload probes lives in
[RESULTS-R6-COMPARISON.md](RESULTS-R6-COMPARISON.md) (generated by
`python3 -m standalone.tests.compare_r6 --chips "$CHIPS" --blastem "$BLASTEM"`).
Summary counts (r6 → Merged r7 and #5 → Merged r7):

| Suite & metric | Cells | vs r6 (B / W / T) | vs #5 (B / W / T) | Worst worse delta (vs #5) |
| --- | ---: | ---: | ---: | --- |
| Stress PCM (21 cases × 2 regions × 3 waits) — latest DAC start | 126 | 90 / 36 / 0 | 102 / 24 / 0 | `voices-3` PAL w5: `37,104→37,427` |
| Stress PCM — median within-hit gap | 126 | 41 / 85 / 0 | 47 / 77 / 2 | `spacing-1` NTSC w5: `651→823` |
| Stress PCM — p95 within-hit gap | 126 | 23 / 103 / 0 | 29 / 76 / 21 | `fast-snare` NTSC 3/3/4: `658→858` |
| Stress PCM — worst within-hit gap | 126 | 37 / 89 / 0 | 29 / 85 / 12 | `spacing-1` NTSC w5: `989→1,199` (`spacing-2` PAL crushed from `3,328/3,345/4,126` r6 → `1,130/1,081/1,000`) |
| Stress PCM — median hit duration error | 108 | 40 / 5 / 63 | 38 / 7 / 63 | `combined` PAL w0: `0.000→0.001` |
| Cadence `0Ah` PCM — interval RMS / gap / w20 | 6 | 6/0/0, 4/2/0, 6/0/0 | 4/2/0, 2/3/1, 2/4/0 | `Held` PAL RMS `74.2→81.8`, `Held` NTSC gap `812→832`, `Held` PAL w20 `0.94%→1.16%` |
| Cadence `0Ah` DPCM — interval RMS / gap / w20 | 6 | 6/0/0, 4/2/0, 5/1/0 | 4/2/0, 2/4/0, 3/3/0 | `Held` PAL RMS `74.2→84.9`, gap `903→1,047`, w20 `0.94%→1.50%` |
| Isolated 512 PCM — RMS (unrounded / rounded) | 512 | 472/40/0 / 472/40/0 | 484/28/0 / 484/27/1 | NTSC `92h`: `152.8→358.6` (mean `204.33→110.18`, max `650.0→557.6`) |
| Isolated 512 PCM — duration error | 512 | 272 / 239 / 1 | 272 / 239 / 1 | PAL `02h`: `0.00150→0.00180` (all within `0.9981–1.0023×`) |
| Isolated 512 PCM — max gap | 512 | 158 / 354 / 0 | 142 / 344 / 26 | NTSC `63h`: `1,727→2,142` (mean `2,406.45→2,421.41`, overall max `4,112→4,227` at PAL `FEh`) |
| Isolated 512 DPCM — RMS (unrounded / rounded) | 512 | 459/53/0 / 458/53/1 | 463/49/0 / 463/48/1 | NTSC `08h`: `131.5→417.1` (mean `116.79`, max `606.5` — beats pre-merge `121.30 / 639.3`) |
| Isolated 512 DPCM — duration error | 512 | 273 / 239 / 0 | 274 / 238 / 0 | PAL `02h`: `0.00150→0.00181` (all within `0.9981–1.0022×`) |
| Isolated 512 DPCM — max gap | 512 | 55 / 457 / 0 | 55 / 457 / 0 | NTSC `07h`: `710→1,305` (mean `2,506.43`, overall max `4,250` at PAL `00h`) |
| BlastEm (44 original PCM runs) — `fm_frame_misses` | 44 | 0 / 0 / 44 | 0 / 0 / 44 | 0 misses in r6, #5 and merged r7 (5,400/5,400 across 62 runs) |
| BlastEm — `peak_abs_drift` | 44 | 41 / 3 / 0 | 40 / 4 / 0 | PAL `moving-psg`: `0.267→0.279` |
| BlastEm — `worst_chord_span` | 44 | 35 / 7 / 2 | 35 / 8 / 1 | NTSC `voices-2`: `0.262→0.264` |
| BlastEm — `tone_max_t` (4 PCM tone runs) | 4 | 3 / 1 / 0 | **0 / 0 / 4** | exact 4/4 tie with #5 (`859.6`, `901.6`, `1,520.4`, `1,520.4`) |
| BlastEm — `|tone_duration - 1|` (4 PCM tone runs) | 4 | 1 / 0 / 3 | **1 / 0 / 3** | — (PAL `tone-chords` improved `0.9992→0.9993`) |

**Disclosed trade-offs vs r6, #5 (`ea65e4b`), and pre-merge (`cbb2908`) (full per-cell tables in [RESULTS-R6-COMPARISON.md](RESULTS-R6-COMPARISON.md)):**
- *Overall worst gap across the stress suite (`spacing-2` PAL) dropped by >3,000 clocks:* combining #5's `PcmFeed` + 7-byte read-ahead with four-way `MapDispatch` cut `spacing-2` PAL worst gap from `3,328 / 3,345 / 4,126` (r6) and `3,291 / 3,307 / 4,060` (pre-merge) down to `1,130 / 1,081 / 1,000` across waits `0`, `3/3/4` and `5`.
- *Isolated 512-tone max gap (`2,421.41` mean / `4,227` overall PCM at PAL `FEh`, `2,506.43` mean / `4,250` overall DPCM at PAL `00h`, vs #5 PCM `2,406.45 / 4,112` and pre-merge DPCM `2,452.07 / 4,169`):* `IRQ_PAD = 9` (from #5, holding `Irq` for 258 T vs 226 T) plus `PcmFeed` checkpoints on sustains and `StepSize` slow-rate setup shift `SlowPoll`'s V-blank alignment on slow rates by ~0.2–0.3 scanlines, raising per-tone max gaps by ~15 clocks (PCM) / ~54 clocks (DPCM) on average while cutting mean 512-tone RMS by nearly half (`204.33→110.18` PCM; `121.30→116.79` DPCM) and max RMS (`650.0→557.6` PCM; `639.3→606.5` DPCM).
- *Individual stress within-hit gaps (77/76/85 of 126 cells worse than #5 on median/p95/worst gap; worst delta `spacing-1` NTSC w5 `989→1,199`) and light-load PAL latest starts (`voices-3` PAL w5 `37,104→37,427`):* `PcmFeed` firing during sustains and `102`-clock uncached `FMLoadVoice` (no `VoiceIndex` RAM cache) shift when short 1-tick drum hits cross V-blank on light cases, in exchange for +1,796 clocks more PAL headroom on `combined` wait 5 (`71,202→69,406`), 0-late timing across all 128 voice IDs and all 256 rates, and 58 bytes of stack.
- *Rate `0A` `Held` cadence (`83.3/81.8` PCM and `86.4/84.9` DPCM vs #5 `77.3/74.2`):* phase-locking Sample 0 to `VCOUNT + 1.50` costs 6–8 clocks on `Held` (still well below r6 `96.2/94.5` and the 90-clock limit) while improving all four changing-chord cadence cases (`Three`/`Five`) and halving 512-tone mean RMS.
- *PAL wait-5 tightest DPCM kick-rate margin (`71,356 / 71,364`, +8 clocks spare at rate `05h`, vs pre-merge `71,138`, +226 clocks spare):* `PcmFeed` checkpoints on sustains, `IRQ_PAD = 9` (+32 T per V-blank) and `2×`-unrolled `DacPrime` (reclaiming 28 bytes for `PcmFeed` and `DpcmLong` inside `1900h`) use 218 clocks on the worst PAL wait-5 double-update frame while keeping all 12,288 rate-sweep runs at 0 late starts.

### Before and after: stress sweep (all 62 runs, three ROM wait settings)

All 62 runs of `stress.py --variants` (18 base + 4 PCM variants + 7 DPCM
variants + 2 uncached high-voice-ID variants `combined-hi-voices` and
`dpcm-combined-hi-voices` using voice IDs `120..123`, NTSC and PAL)
passed with zero late starts and zero skipped bytes at `--rom-wait 0`,
default 3/3/4 waits, and `--rom-wait 5` (186/186 runs matched). Latest
DAC start (clocks remaining out of 71,364 on PAL, 59,736 on NTSC):

| Case (PAL, 71,364 budget) | Wait | r6 PCM (left) | #5 PCM (left) | Merged PCM (left) | Merged DPCM (left) |
| --- | --- | ---: | ---: | ---: | ---: |
| `spacing-1` | 0 | 60,391 (+10,973) | 60,633 (+10,731) | 59,499 (+11,865) | 60,711 (+10,653) |
| `moving-psg` | 0 | 62,828 (+8,536) | 63,030 (+8,334) | 61,838 (+9,526) | 62,975 (+8,389) |
| `vary-attack` | 0 | 61,828 (+9,536) | 61,895 (+9,469) | 60,340 (+11,024) | 61,266 (+10,098) |
| `fast-snare` | 0 | 64,115 (+7,249) | 64,181 (+7,183) | 63,441 (+7,923) | 64,771 (+6,593) |
| `combined` | 0 | 67,745 (+3,619) | 68,012 (+3,352) | 66,256 (+5,108) | 67,605 (+3,759) |
| `combined-hi-voices` (`120..123`) | 0 | — | — | 66,256 (+5,108) | 67,605 (+3,759) |
| `spacing-1` | 3,3,4 | 62,529 (+8,835) | 62,802 (+8,562) | 61,557 (+9,807) | 62,709 (+8,655) |
| `moving-psg` | 3,3,4 | 64,664 (+6,700) | 65,055 (+6,309) | 63,968 (+7,396) | 64,933 (+6,431) |
| `vary-attack` | 3,3,4 | 64,320 (+7,044) | 64,127 (+7,237) | 62,236 (+9,128) | 63,158 (+8,206) |
| `fast-snare` | 3,3,4 | 66,490 (+4,874) | 66,349 (+5,015) | 65,590 (+5,774) | 66,959 (+4,405) |
| `combined` | 3,3,4 | 70,255 (+1,109) | 70,315 (+1,049) | 68,374 (+2,990) | 69,690 (+1,674) |
| `combined-hi-voices` (`120..123`) | 3,3,4 | — | — | 68,374 (+2,990) | 69,690 (+1,674) |
| `spacing-1` | 5 | 63,574 (+7,790) | 63,625 (+7,739) | 62,867 (+8,497) | 63,441 (+7,923) |
| `moving-psg` | 5 | 65,854 (+5,510) | 65,904 (+5,460) | 64,956 (+6,408) | 65,839 (+5,525) |
| `vary-attack` | 5 | 65,160 (+6,204) | 65,363 (+6,001) | 63,495 (+7,869) | 64,164 (+7,200) |
| `fast-snare` | 5 | 67,660 (+3,704) | 67,461 (+3,903) | 66,555 (+4,809) | 67,965 (+3,399) |
| `combined` | 5 | 71,183 (+181) | 71,202 (+162) | 69,406 (+1,958) | 70,908 (+456) |
| `combined-hi-voices` (`120..123`) | 5 | — | — | 69,406 (+1,958) | 70,908 (+456) |

On NTSC (59,736-clock budget), every drum variant finishes with over
26,300 clocks to spare: `combined` and `combined-hi-voices` are
cycle-for-cycle identical at 31,785 PCM / 32,155 DPCM (wait 0), 32,402
PCM / 32,772 DPCM (3/3/4 waits, vs 36,254 in r6 PCM), and 32,850 PCM /
33,350 DPCM (wait 5).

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
| NTSC | 0 | kick (`81h`) | 0 / 36,088 (`E4h`) | 0 / 32,550 (`52h`) | 0 / 32,547 (`B3h`) |
| NTSC | 0 | snare (`82h`) | 0 / 35,614 (`00h`) | 0 / 31,868 (`52h`) | 0 / 32,155 (`00h`) |
| PAL | 0 | kick (`81h`) | 0 / 68,316 (`02h`) | 0 / 66,527 (`02h`) | 0 / 68,159 (`04h`) |
| PAL | 0 | snare (`82h`) | 0 / 67,745 (`01h`) | 0 / 66,256 (`01h`) | 0 / 67,605 (`01h`) |
| NTSC | 3,3,4 | kick (`81h`) | 0 / 36,731 (`E4h`) | 0 / 33,202 (`FDh`) | 0 / 33,229 (`DBh`) |
| NTSC | 3,3,4 | snare (`82h`) | 0 / 36,254 (`00h`) | 0 / 32,755 (`C4h`) | 0 / 32,895 (`04h`) |
| PAL | 3,3,4 | kick (`81h`) | 0 / 70,572 (`01h`) | 0 / 68,843 (`01h`) | 0 / 70,292 (`04h`) |
| PAL | 3,3,4 | snare (`82h`) | 0 / 70,255 (`01h`) | 0 / 68,374 (`01h`) | 0 / 69,690 (`01h`) |
| NTSC | 5 | kick (`81h`) | 0 / 37,004 (`E4h`) | 0 / 33,693 (`ABh`) | 0 / 33,693 (`A0h`) |
| NTSC | 5 | snare (`82h`) | 0 / 36,525 (`00h`) | 0 / 33,009 (`EDh`) | 0 / 33,462 (`B3h`) |
| PAL | 5 | kick (`81h`) | **9 / 72,040 (`01h`)** | **0 / 69,990 (`01h`)** | **0 / 71,356 (`05h`)** |
| PAL | 5 | snare (`82h`) | 0 / 71,183 (`01h`) | 0 / 69,406 (`01h`) | 0 / 70,908 (`01h`) |

### Full-system emulators, conformance, stack depth and fuzzing

- **Whole cartridges in instrumented BlastEm** (`stress.py --variants
  --benchmark`, 62 runs: 46 PCM + 16 DPCM, with directory bit-15 flags
  verified on every ROM): **5,400 of 5,400 FM attacks** landed in their
  expected frames with **0 frame misses**. All four PCM tone runs match
  PR #5's `tone_max_t` exactly (`859.6` NTSC steady, `901.6` PAL steady,
  `1,520.4` both `tone-chords`, beating r6's `1,523.2`), and both DPCM
  `tone-chords` runs also achieve `1,520.4` (`910.0` / `1,044.4` on
  NTSC/PAL `dpcm-tone-steady`). All four PCM tone runs wrote 12,281
  bytes (`0.9991–0.9993×` nominal); all four DPCM tone runs wrote 12,282
  bytes (`0.9990–0.9992×` nominal). On PAL `combined` and
  `combined-hi-voices`, `worst_chord_span` improved from `0.325` (r6 and
  #5) to `0.316` for both PCM and DPCM (4,880 PCM / 4,833–4,834 DPCM DAC
  writes).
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
  `dpcm-tone-chords` (NTSC & PAL) gave peaks of **18 bytes** without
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
  passed 150/150 NTSC and 150/150 PAL; `unittest discover` passed 54/54
  tests including Z80 DPCM trace tests (`dpcm-walk.writes`, retrigger
  from `B0h`, PAL double hits, `FADE_DAC_CUT`, short DPCM lengths,
  `FFFFh` bank-end under five changing FM patches, deduplicated PCM/DPCM
  shared ROM bytes, high-voice-ID stress variants, ROM directory flag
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
  `cfUnsupported`, `CmdStop`/`SilenceStatus`) to `1C00h`–`1D32h`;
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
  (−64 B); shared `PcmOff` helper; looped `PSGDropCaches`; 2×-unrolled
  `IY`-indexed `DacPrime .dpcm_prime`; unified no-poll
  `FMWriteTLs`/`FMOutOneTL` (saving ~35 B code, 4 B stack and ~14,500 T
  during PAL `combined` fades); shared `FMApplyVol` and `VolEnvCmd`;
  trimmed duplicate `81h/83h` pre-checks in `ModEnvStep`/`FMVolEnvStep`/
  `PSGEnvStep`; `IxOffset` and `ClearModEnv`; `cfStackError → cfErrStop`;
  `FadeRefresh` `DE = TR_SIZE` reuse; consecutive `Playing`/`Fading`/
  `FadeLevel`; `InitPSGEntry` direct channel byte `C` (`80h`/`A0h`/`C0h`).
- **Cycle optimisations & timing symmetry.** Adopted #5's `service`
  macro sign-bit check, song-end DAC-lane fast check, `PcmFeed`
  checkpoints during sustains/envelopes/modulation, 7-byte PCM
  read-ahead (`0Ah`–`1Ah`) and `DacCheck` full-queue guard; added
  4-ROM-byte (8-sample) DPCM read-ahead (`DpcmLong` + `.top`) with
  zero-overhead `DpcmFullBranch` patching (`jr c` on `01h`–`09h`,
  `jr DpcmLong` on `0Ah`–`1Ah`), unconditional `DpcmCatchUp` across all
  pair rates `01h`–`1Ah`, and `DpcmTail` full-queue drain via
  `DpcmSecond`; four-way `MapDispatch` moving `SlowTickCmp+1` and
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
