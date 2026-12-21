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
`SlowWrite`) remain completely shared between PCM and DPCM. FM voice
addresses are computed directly in 102 clocks for any voice ID `00h`–`7Fh`
with no voice cache in RAM (`SetVoiceTable` + `FMLoadVoice`), so
deadlines hold identically regardless of voice IDs. The 8 KiB r7 image
has SHA-256
`f33cc81f11cbc8b9df17db79a506c5af5cf6e31043a7b466ca9920279e78ad57`
(`CodeEnd = 18E1h`, 31 bytes free before `1900h`; `RAM_END = 1FB6h`, 58
bytes stack: 28 bytes static worst-case call+IRQ depth leaving 30 bytes
spare, 22 bytes peak measured including fades and V-blank IRQ, 20 bytes
without fade).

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
  in both **r6** and **r7**. They are tracked below as non-gating probes
  via `python3 -m standalone.tests.compare_r6`.

### Documented overload probes (PAL, 71,364-clock budget)

Unifying `FMWriteTLs`/`FMOutOneTL` (no `(YM_ST)` polling or
`WriteTrackFMReg` calls; minimum 143 T data-to-data >= 90 T YM busy) and
dropping the redundant `FadeLevel` check in `PSGExpire` saved ~14,500
clocks on PAL `combined` during a fade (reducing `--fade-sweep` diffs
across FM attacks, PCM, and PSG state from 138 in r6 to 48 in r7), and
r7 beats r6 on every overload probe, though all seven remain above
71,364 clocks:

| Probe | Wait | r6 PCM | r7 PCM | r7 DPCM |
| --- | --- | ---: | ---: | ---: |
| `combined` PAL, fade at frame 1 | 3,3,4 | 92,303 (3 late) | 78,955 (3 late) | 80,187 (3 late) |
| `combined` PAL, fade at frame 1 | 5 | 93,347 (3 late) | 79,985 (3 late) | 81,407 (3 late) |
| `combined` PAL, `--fade-sweep` (frames 1..12) | 3,3,4 | 138 diffs across 12 fade frames | 48 diffs across 12 fade frames | 48 diffs across 12 fade frames |
| `combined-hi-voices` (`120..123`) PAL, fade at frame 1 | 5 | 94,065 (3 late) | 79,985 (3 late) | 81,407 (3 late) |
| `combined` (`voice_offset=64, extra=1`, rates `0Ch/01h`) PAL | 5 | 77,125 (3 late) | 75,119 (3 late) | 76,352 (3 late) |
| `combined` (`voice_offset=64, extra=1`, rates `01h/01h`) PAL | 5 | 78,531 (3 late) | 76,247 (3 late) | 77,908 (3 late) |
| `combined` + extra distinct `EF` on FM1 (IDs `124..127`) PAL | 5 | 82,665 (3 late) | 79,909 (3 late) | 81,193 (3 late) |

### Design alternatives measured

On the busiest PAL stress case (`dpcm-combined` / `dpcm-combined-hi-voices`,
71,364-clock frame budget) and rate `01` tones (NTSC, 3/3/4 waits):

| Fetch-side decode table | Cost / ROM byte | `dpcm-combined` PAL (3/3/4) | `dpcm-combined` PAL (wait 5) | Isolated Rate `01` NTSC | `Fast chords 01` NTSC |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Chosen: 2×256-byte (`DPCM_HI` + `DPCM_LO`)** | `69 + W` T | **69,380 (+1,984, 0 late)** | **70,562 (+802, 0 late)** | **1.0016× (RMS 535)** | **1.0018× (gap 1,516)** |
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
| Held chord (`tone-steady`), NTSC | 158 | **155** | 202 | 1.33% | **1.32%** | 1.37% | 828 / 828 / 900 |
| Held chord (`tone-steady`), PAL | 162 | **157** | 191 | 1.24% | **1.20%** | 1.26% | 828 / 843 / 838 |
| Changing chords (`tone-chords`), NTSC | 324 | **278** | 357 | 2.52% | **2.50%** | 2.56% | 1,526 / 1,527 / 1,527 |
| Changing chords (`tone-chords`), PAL | 355 | **255** | **298** | 2.67% | 2.74% | **2.61%** | 1,526 / 1,527 / 1,527 |

| All-rate & high-load check | r6 PCM | r7 PCM (`--dpcm off`) | r7 DPCM (`--dpcm all`) |
| --- | ---: | ---: | ---: |
| Isolated 512 tones (`00h`–`FFh`, NTSC & PAL) duration | 0.9981–1.0022× | 0.9981–1.0023× | 0.9981–1.0022× |
| Isolated 512 tones mean / max RMS error (clocks) | 208.67 / 689.2 | **107.26 / 577.9** | **121.30 / 639.3** |
| Isolated 512 tones mean / overall max gap (clocks) | 2,400.74 / 4,202 | **2,388.08 / 4,162** | 2,452.07 / **4,169** |
| Isolated rate `0Ch` worst 20 ms (NTSC / PAL) | 0.98% / 0.89% | 0.91% / 0.98% | 0.92% / 0.91% |
| `Fast chords 01` NTSC (dur / RMS / gap / w20) | 1.0109× / 14,099 / 1,515 / 45.31% | 1.0018× / **14,027** / 1,516 / **43.93%** | 1.0018× / 18,707 / 1,516 / **43.59%** |
| `Fast chords 05` NTSC (dur / RMS / gap / w20) | 1.0034× / 7,844 / 1,515 / 27.87% | 0.9996× / **5,204** / 1,516 / **26.35%** | 0.9995× / **5,668** / 1,516 / **27.06%** |
| `Fast chords 09` NTSC (dur / RMS / gap / w20) | 1.0039× / 4,329 / 1,515 / 11.30% | 1.0018× / **1,260** / 1,515 / **9.00%** | 1.0018× / **1,344** / 1,516 / **9.51%** |
| `Fast chords 01` PAL (dur / RMS / gap / w20) | 1.0113× / 14,914 / 1,515 / 50.77% | 1.0113× / 14,961 / 1,516 / **49.10%** | 1.0116× / **13,998** / 1,516 / **50.53%** |
| `Fast chords 05` PAL (dur / RMS / gap / w20) | 1.0052× / 10,860 / 1,515 / 29.87% | 0.9995× / **6,059** / 1,516 / **27.80%** | 0.9995× / **6,555** / 1,516 / **29.02%** |
| `Fast chords 09` PAL (dur / RMS / gap / w20) | 1.0048× / 5,882 / 1,515 / 15.82% | 1.0019× / **1,451** / 1,516 / **11.98%** | 1.0018× / **1,619** / 1,516 / **12.02%** |

### Honest per-metric comparison against r6 (better / worse / tie)

The full generated per-cell comparison across all 126 common stress
cells, 44 BlastEm PCM runs, all 512 isolated PCM and DPCM tones, and
the 7 overload probes lives in
[RESULTS-R6-COMPARISON.md](RESULTS-R6-COMPARISON.md) (generated by
`python3 -m standalone.tests.compare_r6`). Summary counts (r6 → r7):

| Suite & metric | Cells | Better | Worse | Tie | Worst worse delta |
| --- | ---: | ---: | ---: | ---: | --- |
| Stress PCM (21 cases × 2 regions × 3 waits) — latest DAC start | 126 | **126** | **0** | 0 | — |
| Stress PCM — median within-hit gap | 126 | 64 | 33 | 29 | `moving-psg` NTSC w0: `644→772` |
| Stress PCM — p95 within-hit gap | 126 | 63 | 23 | 40 | `combined` NTSC 3/3/4: `661→772` |
| Stress PCM — worst within-hit gap | 126 | 63 | 33 | 30 | `spacing-3` PAL w5: `973→1,076` (`spacing-2` PAL beat r6 on all 3 waits: `3,328→3,291`, `3,345→3,307`, `4,126→4,060`) |
| Stress PCM — median hit duration error (complete hits) | 108 | 45 | 7 | 56 | `combined` PAL 3/3/4: `0.000→0.001` |
| Isolated 512 PCM tones — RMS (unrounded / rounded) | 512 | 486 / 482 | 26 / 25 | 0 / 5 | NTSC `32h`: `153.7→318.7` (mean `208.67→107.26`, max `689.2→577.9`) |
| Isolated 512 PCM tones — duration error | 512 | 270 | 241 | 1 | PAL `02h`: `0.00144→0.00177` (all within `0.9981–1.0023×`, NTSC `04h` = `1.0022644`) |
| Isolated 512 PCM tones — max gap | 512 | 325 | 186 | 1 | NTSC `63h`: `1,756→2,104` (mean `2,400.74→2,388.08`, overall max `4,202→4,162` at NTSC `00h`) |
| Isolated 512 DPCM tones vs r6 PCM — RMS (unrounded / rounded) | 512 | 449 / 449 | 63 / 63 | 0 / 0 | NTSC `1Ah`: `129.2→405.6`; PAL `04h`: `145.0→318.0` (mean `121.30`, max `639.3`) |
| Isolated 512 DPCM tones vs r6 PCM — duration error | 512 | 274 | 238 | 0 | PAL `02h`: `0.00144→0.00183` (all within `0.9981–1.0022×`) |
| Isolated 512 DPCM tones vs r6 PCM — max gap | 512 | 90 | 422 | 0 | NTSC `ECh`: `3,607→4,012` (mean `2,452.07` vs r6 PCM `2,400.74`, overall max `4,202→4,169` at NTSC `00h`) |
| BlastEm (44 original PCM runs) — `fm_frame_misses` | 44 | 0 | 0 | 44 | 0 misses in both r6 and r7 (5,400/5,400 across 62 r7 runs) |
| BlastEm — `peak_abs_drift` | 44 | 41 | 3 | 0 | PAL `fast-snare` `0.264→0.271`, `moving-psg` `0.269→0.275`, `spacing-1` `0.255→0.260` |
| BlastEm — `worst_chord_span` | 44 | 34 | 7 | 3 | `voices-2` NTSC `0.262→0.265`, PAL `0.219→0.222` |
| BlastEm — `tone_max_t` (4 PCM tone runs) | 4 | 1 | **0** | 3 | NTSC steady `1,520.4→842.8`; PAL steady `828.8` and both `tone-chords` `1,523.2` tie r6 |
| BlastEm — `tone_duration` error (4 PCM tone runs) | 4 | 0 | 1 | 3 | NTSC steady `0.9991→0.9990`; PAL steady `0.9991` and both `tone-chords` `0.9992` tie r6 |

**Remaining individual trade-offs vs r6 (full cell list in [RESULTS-R6-COMPARISON.md](RESULTS-R6-COMPARISON.md)):**
- *Overall worst gap across the stress suite (`spacing-2` PAL) is recovered and beats r6 on all three waits:* moving `SlowTickCmp+1` and `TailTickCmp+1` out of `MapStream` into four-way `MapDispatch` saved 60 clocks on every fast-rate `StartStream`/`ResumeStream`, bringing `spacing-2` PAL worst gap to `3,291` (w0, r6 `3,328`), `3,307` (3/3/4, r6 `3,345`), and `4,060` (w5, r6 `4,126`).
- *Isolated DPCM mean per-tone maximum gap (`2,452.07` vs r6 PCM `2,400.74`, with 422/512 worse cells; worst delta NTSC `ECh` `3,607→4,012`):* DPCM decodes two samples per ROM byte in `69 + W` clocks inside `DpcmLoop`/`DpcmSlowFill` (vs `46 + 2W` for two PCM bytes) and waits an extra half-byte decode on slow-poll refills, raising the per-tone max gap by ~51 clocks on average (~0.22 scanlines), while overall max gap (`4,169` at NTSC `00h`), mean RMS (`121.30`) and peak RMS (`639.3`) all beat r6 PCM (`4,202`, `208.67`, `689.2`).
- *Isolated PCM RMS & gap tails (26/512 worse on unrounded RMS, 186/512 worse on max gap):* phase-locking Sample 0 to `VCOUNT + 1.50` (fast/pair rates `01h`–`1Ah`) and `VCOUNT + 3.50` (slow-poll rates `1Bh`–`FFh`, `00h`) and setting `DpcmWait2 = rate - 4` (`r >= 5`, `jr $+6` for `r <= 4`) halved mean 512-tone RMS (`208.67→107.26` PCM, `121.30` DPCM) and cut PAL `04h` DPCM from `394.9→318.0`. Remaining worse isolated cells (worst PCM RMS NTSC `32h` `153.7→318.7`, worst DPCM RMS NTSC `1Ah` `129.2→405.6`, worst PCM max gap NTSC `63h` `1,756→2,104`) come from single-scanline phase beat against V-blank; PCM mean max-gap (`2,400.74→2,388.08`), overall max RMS (`689.2→577.9` PCM / `639.3` DPCM) and overall max gap (`4,202→4,162` PCM / `4,169` DPCM) all improved.
- *Individual stress within-hit gaps (33/23/33 of 126 cells on median/p95/worst gap; worst stress gap delta is `spacing-3` PAL w5 `973→1,076`), 3 PAL BlastEm `peak_abs_drift` cells (`+0.005`–`0.007` frames) and 7 BlastEm `worst_chord_span` cells (`+0.001`–`0.003` frames):* faster chord updates shift where 1-tick drum hits cross V-blank, and replacing `VoiceIndex` with direct 102-clock `FMLoadVoice` adds +31 clocks per uncached upload on low voice IDs (`voices-2` `+0.003` frames) in exchange for identical 0-late timing across all 128 voice IDs and 58 bytes of stack.
- *Chord max gap (+1 clock on `chip_trace` `tone-chords` `1,526→1,527` and `Fast chords` `1,515→1,516`; `Fast chords 09` NTSC ties at `1,515`, and BlastEm `tone-chords` ties at `1,523.2` in both regions)* and *PAL `tone-chords` w20 (`2.67%→2.74%`, RMS improved `355→255`) / BlastEm NTSC `tone-steady` duration (`0.9991→0.9990`):* sub-scanline alignment of `ParseFM` above `ParseSettings` and faster boot (`BuildRates` builds 14 rates vs 256).

### Before and after: stress sweep (all 62 runs, three ROM wait settings)

All 62 runs of `stress.py --variants` (18 base + 4 PCM variants + 7 DPCM
variants + 2 uncached high-voice-ID variants `combined-hi-voices` and
`dpcm-combined-hi-voices` using voice IDs `120..123`, NTSC and PAL)
passed with zero late starts and zero skipped bytes at `--rom-wait 0`,
default 3/3/4 waits, and `--rom-wait 5` (186/186 runs matched). Latest
DAC start (clocks remaining out of 71,364 on PAL, 59,736 on NTSC):

| Case (PAL, 71,364 budget) | Wait | r6 PCM (left) | r7 PCM (left) | r7 DPCM (left) |
| --- | --- | ---: | ---: | ---: |
| `spacing-1` | 0 | 60,391 (+10,973) | 59,571 (+11,793) | 60,533 (+10,831) |
| `moving-psg` | 0 | 62,828 (+8,536) | 61,699 (+9,665) | 62,792 (+8,572) |
| `vary-attack` | 0 | 61,828 (+9,536) | 60,345 (+11,019) | 61,249 (+10,115) |
| `fast-snare` | 0 | 64,115 (+7,249) | 63,319 (+8,045) | 64,619 (+6,745) |
| `combined` | 0 | 67,745 (+3,619) | 66,162 (+5,202) | 67,604 (+3,760) |
| `combined-hi-voices` (`120..123`) | 0 | — | 66,162 (+5,202) | 67,604 (+3,760) |
| `spacing-1` | 3,3,4 | 62,529 (+8,835) | 61,626 (+9,738) | 62,151 (+9,213) |
| `moving-psg` | 3,3,4 | 64,664 (+6,700) | 64,156 (+7,208) | 64,535 (+6,829) |
| `vary-attack` | 3,3,4 | 64,320 (+7,044) | 62,222 (+9,142) | 63,280 (+8,084) |
| `fast-snare` | 3,3,4 | 66,490 (+4,874) | 65,487 (+5,877) | 66,654 (+4,710) |
| `combined` | 3,3,4 | 70,255 (+1,109) | 68,230 (+3,134) | 69,380 (+1,984) |
| `combined-hi-voices` (`120..123`) | 3,3,4 | — | 68,230 (+3,134) | 69,380 (+1,984) |
| `spacing-1` | 5 | 63,574 (+7,790) | 62,536 (+8,828) | 63,292 (+8,072) |
| `moving-psg` | 5 | 65,854 (+5,510) | 64,920 (+6,444) | 65,353 (+6,011) |
| `vary-attack` | 5 | 65,160 (+6,204) | 63,472 (+7,892) | 64,261 (+7,103) |
| `fast-snare` | 5 | 67,660 (+3,704) | 66,566 (+4,798) | 67,516 (+3,848) |
| `combined` | 5 | 71,183 (+181) | 69,256 (+2,108) | 70,562 (+802) |
| `combined-hi-voices` (`120..123`) | 5 | — | 69,256 (+2,108) | 70,562 (+802) |

On NTSC (59,736-clock budget), every drum variant finishes with over
26,500 clocks to spare: `combined` and `combined-hi-voices` are
cycle-for-cycle identical at 31,787 PCM / 32,116 DPCM (wait 0), 32,404
PCM / 32,733 DPCM (3/3/4 waits, vs 36,254 in r6 PCM), and 32,792 PCM /
33,153 DPCM (wait 5).

### Before and after: all 256 kick and snare rates under peak stress

`stress.py --rate-sweep` sweeps all 256 kick (`81h`) rates (with snare
fixed at `01h`) and all 256 snare (`82h`) rates (with kick fixed at `0Ch`)
on `combined`, `dpcm-combined`, `combined-hi-voices` and
`dpcm-combined-hi-voices` across NTSC, PAL and all three ROM wait
settings (12,288 simulations). Every single rate passes with 0 late
starts and 0 skipped bytes, and the uncached high-voice-ID (`120..123`)
sweeps match the low-voice-ID (`0..3`) sweeps to the exact clock:

| Region | Wait | Swept drum | r6 PCM (fails / worst) | r7 PCM `combined` & `hi-voices` | r7 DPCM `combined` & `hi-voices` |
| --- | --- | --- | ---: | ---: | ---: |
| NTSC | 0 | kick (`81h`) | 0 / 36,088 (`E4h`) | 0 / 32,524 (`ABh`) | 0 / 32,548 (`ABh`) |
| NTSC | 0 | snare (`82h`) | 0 / 35,614 (`00h`) | 0 / 31,787 (`00h`) | 0 / 32,116 (`00h`) |
| PAL | 0 | kick (`81h`) | 0 / 68,316 (`02h`) | 0 / 66,485 (`01h`) | 0 / 68,022 (`04h`) |
| PAL | 0 | snare (`82h`) | 0 / 67,745 (`01h`) | 0 / 66,162 (`01h`) | 0 / 67,604 (`01h`) |
| NTSC | 3,3,4 | kick (`81h`) | 0 / 36,731 (`E4h`) | 0 / 33,188 (`E4h`) | 0 / 33,227 (`DDh`) |
| NTSC | 3,3,4 | snare (`82h`) | 0 / 36,254 (`00h`) | 0 / 32,553 (`B6h`) | 0 / 32,789 (`05h`) |
| PAL | 3,3,4 | kick (`81h`) | 0 / 70,572 (`01h`) | 0 / 68,921 (`01h`) | 0 / 70,137 (`04h`) |
| PAL | 3,3,4 | snare (`82h`) | 0 / 70,255 (`01h`) | 0 / 68,230 (`01h`) | 0 / 69,380 (`01h`) |
| NTSC | 5 | kick (`81h`) | 0 / 37,004 (`E4h`) | 0 / 33,465 (`47h`) | 0 / 33,693 (`7Fh`) |
| NTSC | 5 | snare (`82h`) | 0 / 36,525 (`00h`) | 0 / 33,009 (`82h`) | 0 / 33,278 (`04h`) |
| PAL | 5 | kick (`81h`) | **9 / 72,040 (`01h`)** | **0 / 70,015 (`02h`)** | **0 / 71,138 (`05h`)** |
| PAL | 5 | snare (`82h`) | 0 / 71,183 (`01h`) | 0 / 69,256 (`01h`) | 0 / 70,562 (`01h`) |

### Full-system emulators, conformance, stack depth and fuzzing

- **Whole cartridges in instrumented BlastEm** (`stress.py --variants
  --benchmark`, 62 runs: 46 PCM + 16 DPCM, with directory bit-15 flags
  verified on every ROM): **5,400 of 5,400 FM attacks** landed in their
  expected frames with **0 frame misses**. Steady-tone max gap dropped
  from `1,520.4 → 842.8` clocks on NTSC PCM and tied r6 at `828.8` on
  PAL PCM; DPCM steady-tone max gap is `840.0` in both regions.
  Changing-chord max gap is `1,523.2` (exact tie with r6) for both PCM
  and DPCM in both regions. All four PCM tone runs wrote 12,281 bytes
  (`0.9990–0.9992×` nominal); all four DPCM tone runs wrote 12,282 bytes
  (`0.9990–0.9992×` nominal). On PAL `combined` and
  `combined-hi-voices`, `worst_chord_span` improved from `0.325` (r6) to
  `0.316` for both PCM and DPCM (4,880 PCM / 4,839 DPCM DAC writes vs
  4,787 in r6).
- **Stack depth (static and measured with fades):** the static
  worst-case call+IRQ depth is **28 bytes** (a new FM voice upload
  during a fade or `FF 06` volume envelope: `ServiceTick` 2 +
  `MusicService` 2 + `UpdateFM` 2 + `ParseFM` 2 + `ParseFM` `HL`/`BC` 4
  + `FMLoadVoice` 2 + `FMWriteTLs` `HL`/`DE`/`BC` 6 + `FMOutOneTL` 2 +
  `Irq` `PC`/`AF`/`BC` 6; removing the `WriteTrackFMReg` call and `DE`
  save inside `FMOutOneTL` saved 4 bytes), leaving **30 bytes spare** in
  the 58-byte stack (`1FB6h`–`1FEFh`). Recording `min(cpu.sp)` across
  110 frames both without fade and with fade requested at each frame
  `1..12` across `combined`, `dpcm-combined`, `combined-hi-voices`,
  `dpcm-combined-hi-voices`, `tone-chords` and `dpcm-tone-chords`
  (NTSC & PAL) gave peaks of **20 bytes** without fade and **22 bytes**
  with fade, leaving **36 bytes spare** above the measured peak.
- **Full-cartridge audio playback** (`playback.py`): the four-song demo
  passed in both **BlastEm** and **Genesis Plus GX**, NTSC and PAL, built
  with both `--dpcm exact` and `--dpcm all` (8/8 runs).
- **Conformance, fades and fuzzer:** all four fixtures and all 7 oracle
  stimuli passed `conformance.py` in NTSC and PAL with `--dpcm exact` and
  `--dpcm all`; the 12-frame `--fade-sweep` (now checking FM attacks,
  PCM, PSG state per frame, and exact fade completion) passed on
  `groove-loop` and `patch_changes` in `off`, `exact` and `all` modes
  and both regions; `diffcheck.py` passed 14/14; `fuzz.py --seeds 0:150`
  passed 150/150 NTSC and 150/150 PAL; `unittest discover` passed 52/52
  tests including Z80 DPCM trace tests (`dpcm-walk.writes`, retrigger
  from `B0h`, PAL double hits, `FADE_DAC_CUT`, short DPCM lengths,
  deduplicated PCM/DPCM shared ROM bytes, high-voice-ID stress variants,
  ROM directory flag verification, `compare_r6` helper tests, and
  96-case fade acceptance, completion and PSG-latch regression tests
  across `groove-loop` and `patch_changes`).

### Space and cycle optimisations made in r7

To fit the two 256-byte DPCM lookup tables (`1900h`–`1AFFh`), the 57-word
`ClockSteps` table and the DPCM streaming/priming/catch-up code inside the
8 KiB Z80 RAM image while keeping 0 late starts across all 256 rates and
all 128 local voice IDs:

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
  replaced `VoiceIndex` (60 B in r6) and `VoiceTbl` (2 B) with self-modifying
  `SetVoiceTable` + 102-clock uncached `FMLoadVoice` (−62 B RAM vs r6,
  raising stack headroom to 58 B = 30 B spare above the 28-byte static
  worst case) and dropped `BankValid`/`HdrFM`/`HdrPSG` (−3 B RAM).
- **Code compaction.** 2-byte `FlagTable` with `PUSH`/`RET` dispatch
  (−64 B); unified no-poll `FMWriteTLs`/`FMOutOneTL` (eliminating
  `DirectTL`/`FastOneTL`, the `WriteTrackFMReg` call and `push de`,
  saving ~35 B code, 4 B stack and ~5,500 T during fades on `combined`),
  shared `FMApplyVol` and unified `VolEnvCmd` (−276 B total); unified
  `cfLoop`/`cfCall`/`cfReturn`/`cfModSetup`/`FMUploadLevels` via
  `IxOffset` and `ClearModEnv` (−160 B); shared `ClockLookup` and
  `.vsnap` in `InitClock`, `FadeStep` tail jump to `DacDoneAfter`,
  compact `InitFMEntry` and `ModEnvStep` register pos (−53 B).
- **Cycle optimisations & timing symmetry.** Restored the 57-word
  `ClockSteps` table (−500 T per sample start at rates `0Dh`–`FFh`/`00h`);
  four-way `MapDispatch` (`PcmMap`/`PcmSlowMap`/`DpcmMap`/`DpcmSlowMap`)
  moving `SlowTickCmp+1` and `TailTickCmp+1` off the fast path (−60 T on
  every fast-rate `StartStream`/`ResumeStream`, recovering `spacing-2`
  PAL worst gap below r6 on all three waits); phase-locked Sample 0 via
  `VCOUNT + 1.50` on fast/pair rates (`01h`–`1Ah`) and `VCOUNT + 3.50`
  on slow-poll rates (`1Bh`–`FFh`, `00h`), cutting 512-tone mean RMS
  from `208.67→106.16` PCM and `119.59` DPCM; compensated `DpcmLoop`
  Half 2's check+decode overhead (`DpcmWait2 = rate - 4` for `r >= 5`,
  `jr $+6` for `r <= 4`) and balanced `DpcmFull` (`34 T` pad for
  `r >= 4`, direct `DpcmFullShort` 94 T at rate `01` for `r <= 3`),
  cutting fast-rate DPCM RMS (`PAL 04h 394.9→334.1`, `05h 399→218`);
  removed the redundant `FadeLevel` check in `PSGExpire` (−102 T on
  non-fade `combined`, −9,428 T during fades); replaced `FMExpire`'s
  two-branch rest/bare check with `sub 81h; jp c,.bare_or_rest` (−240 T
  on Frame 5); added `ParseFMSame` above `ParseFM` (−1,100+ T on update
  0, −90 T on Frame 5); placed `ParseFM` directly above `ParseSettings`
  (−120 T on Frame 5) and changed `ParsePSG` `jr ParseSettings` to
  `jp ParseSettings` (restoring BlastEm `tone-chords` max gap to
  `1,523.2`); self-modifying `ParseSetDur` (−120 T on Frame 5);
  4×-unrolled `IY`-indexed `DacPrime .dpcm_prime` (−150 T on PAL snare
  `01h` prime); 2×-unrolled `PSGExpire .same` (−284 T on Frame 5);
  single `TR_FLAGS` load in `FMExpire` (−80 T on Frame 5);
  `CurBank = FFh` eliminating `BankValid` (−115 T on Frame 5); inlined
  `.fourth` operator write in `UploadVoice` (−710 T on
  `vary-attack`/`combined`); unrolled `PSGDropCaches`; race-free
  `MainLoop` checking `ST_TICKS` before `MB_CMD` on the tick path with
  `sub (hl)` + `djnz .late` (−10 T per V-blank vs r6 and deterministic
  fade acceptance at every V-blank); and uncapped `PcmBurst` on
  `DacDrain` entry.

```sh
python3 -m standalone.tests.pcm --chips "$CHIPS" --all-rates --dpcm off
python3 -m standalone.tests.pcm --chips "$CHIPS" --all-rates --dpcm all
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match --rom-wait 0
python3 -m standalone.tests.stress --variants --sweep "$CHIPS" --require-match --rom-wait 5
python3 -m standalone.tests.stress --rate-sweep "$CHIPS" --require-match
python3 -m standalone.tests.stress --rate-sweep "$CHIPS" --require-match --rom-wait 0
python3 -m standalone.tests.stress --rate-sweep "$CHIPS" --require-match --rom-wait 5
python3 -m standalone.tests.compare_r6 --chips "$CHIPS" --r6-driver <r6.bin> --blastem "$BLASTEM" --out standalone/tests/RESULTS-R6-COMPARISON.md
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
