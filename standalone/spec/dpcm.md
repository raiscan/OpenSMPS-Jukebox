# 4-bit DPCM samples

Retail S3K stores drum samples as 4-bit DPCM, half the size of the 8-bit PCM
in a Deck package. This note gives the format as observed from the outside,
then what the OpenSMPS player and cartridge builder should do with it. It is
the only S3K-derived input to the DPCM work.

## How the facts were found

We didn't read the retail driver, a disassembly or another player's source.
[dpcm_observe.py](../tests/dpcm_observe.py) exports two synthetic songs
through Deck's retail-driver cartridge using a locally supplied game ROM. It
records the YM2612 writes in an instrumented BlastEm core (see
[the tests README](../tests/README.md#time-the-sound-ports-in-blastem)) and
compares them with the sample bytes Deck placed in the cartridge. We located
those bytes by comparing two builds that differ only in the sample.

1. **Table, order and start.** A 12,281-byte sample walks across the byte
   range using steps of 0, ±1, ±2, ±4, … ±80h. The cartridge stored it in
   6,141 bytes. The driver made 12,282 writes to register 2Ah. Every write
   is the previous one plus the table entry for one 4-bit code, with no
   exceptions.
2. **Restarts.** Both drums of a short song hold at B0h for longer than the
   gap between hits (`90 B0 B0 B0 …`). Every new hit, including one that
   cuts off a sample still playing at B0h, wrote 90h first. That's 80h plus
   the first code's step, not B0h plus the step.

The test vectors are in [fixtures](../tests/fixtures/): `dpcm-walk.pcm` (the
PCM given to Deck), `dpcm-walk.dpcm` (the 6,141 bytes in the cartridge) and
`dpcm-walk.writes` (the 12,282 values written to 2Ah, in order). Deck's
encoder isn't exact for this walk, so `.writes` differs from `.pcm` in places.
Decoding `.dpcm` must reproduce `.writes` exactly.

## The format

- Each byte holds two codes. **The high nibble plays first**, then the low.
- Each code adds a step to a running value, modulo 256:

  | Code | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | A | B | C | D | E | F |
  |---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
  | Step | 00 | 01 | 02 | 04 | 08 | 10 | 20 | 40 | 80 | FF | FE | FC | F8 | F0 | E0 | C0 |

- **The running value starts at 80h on every trigger**, including a
  retrigger that cuts off a playing sample. 80h itself isn't written. The
  first value written is 80h plus the step for the high nibble of byte 0.
- One value is written per code, so N bytes play as 2N samples.

The format is all we take from the observation. Timing stays with this
player: each decoded value is one sample at the rate in
[music.md 9.1](music.md#91-dac-sample-playback-and-rate-formula), exactly
like a PCM byte. We don't copy the retail driver's sample timing.

## What the builder does

Packages still carry 8-bit PCM. DPCM is a cartridge storage choice made per
sample, with three modes:

- **`exact` (default).** Store a sample as DPCM only when decoding gives back
  every PCM byte unchanged. Otherwise keep it as PCM. A sample that fits
  plays identically in half the space.
- **`all`.** Store every sample as DPCM, as retail S3K would. Samples that
  don't fit are encoded with the least total squared error over the whole
  sample (an exhaustive search over the 256 running values, not a greedy
  choice). Ties go to the lowest code, so builds are repeatable.
- **`off`.** Store everything as PCM, as today.

An odd-length sample gets a final code 0, which repeats the last value for
one extra sample. Report the choice for each sample: format, bytes saved and,
for a lossy encode, its signal-to-noise ratio against the PCM.

## What the player does

- A flag in each sample's directory record says PCM or DPCM. Existing PCM
  records keep working unchanged. Document the record in
  [host.md](host.md).
- Starts, cut-offs, double hits, the end of a sample, fades and the
  `FADE_DAC_CUT` stop behave the same for both formats.
- **Performance is the priority.** PCM songs must not get any worse than the
  r6 measurements in [RESULTS.md](../tests/RESULTS.md). DPCM songs must meet
  the same lateness and skipped-byte figures at every rate from 01h to FFh,
  including the stress cases and their variants. If the Z80 runs out of
  cycles or bytes, make room elsewhere in the driver rather than giving up a
  rate or a guarantee. Record what moved and why.
