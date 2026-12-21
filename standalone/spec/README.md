# OpenSMPS music format and reference player

These notes and tools describe the S3K Type 2 music that OpenSMPS-Deck
exports. Run the commands below from this directory.

- [music.md](music.md) covers the wire format, addresses, relocation, channel order, tempo
  and divider rules (including zero), FM/PSG pitch tables and detune signs,
  25-byte voice slot routing and TL bit-7 rules, coordination flags `E0`–`FF`
  (including `FF 00`–`07`), DAC/envelope/modulation semantics, and verified
  onsets for the five public editable examples.
- [host.md](host.md) describes our 68000 to Z80 interface.
- [dpcm.md](dpcm.md) gives the 4-bit DPCM sample format observed from retail S3K and what the player and builder should do with it.
- [oracle.py](oracle.py) is a Python 3.10+ reference
  interpreter, VGM trace extractor, synthetic edge-case generator, and
  cross-checker against the OpenSMPS-Deck headless CLI.

## Usage

### 1. Generate synthetic edge-case stimuli

```sh
python3 oracle.py gen-stimuli ./stimuli
```

Creates seven small `.smps.json` (version 5, base-zero) projects testing
`tempo = 0`, `dividingTiming = 0` (with `tempo = 0` and `tempo = 128`), `E7`
hold vs. bare-duration re-attack, duration reuse, FM/PSG detune sign, `F3`
PSG3 noise, `E8` note fill, `FB` transpose add, `FF 05` SSG-EG, `FF 06` FM
volume envelope, `E0` AMS/FMS bit-OR retention, `E5` FM volume, `F0` rate=0,
`FF 00` mid-song tempo change, `F1` signed modulation envelope, repeated
attacks, SSG-EG retention and the end of an FM volume envelope.

### 2. Verify against the Deck headless CLI

```sh
python3 oracle.py verify \
  --deck-jar /path/to/opensmpsdeck-headless.jar \
  /path/to/examples/*.smps.json ./stimuli/*.smps.json ../tests/fixtures/*.smps.json
```

For each project, `verify` runs `compile-package` and `export --format vgm` in
a temporary directory, simulates the compiled `.smps.zip` via the spec oracle,
extracts canonical frame-indexed YM2612 and SN76489 writes from the VGM, and
asserts exact equality across FM key-ons (frame, channel, F-num/block, pan,
patch, SSG-EG and all four TL registers), FM key-offs, FM frequency writes, FM pan writes, FM TL
writes, FM SSG-EG writes, DAC trigger frames, and SN76489 PSG byte streams.
For a looping VGM it uses the captured sample count to determine the number
of frames to compare. The native clock example keeps its FM patch in a
separate voice bank. The reference reads that bank from the package.

### 3. Dump a canonical JSON trace for driver testing

From a compiled `.smps.zip` or bare song bank (`.bin`), use

```sh
python3 oracle.py simulate song.smps.zip --frames 2000 > expected.json
python3 oracle.py simulate song.bin --bank-base 0x8000 --frames 2000 > expected.json
```

For a VGM exported by Deck use

```sh
python3 oracle.py extract-vgm deck-export.vgm > actual.json
```

The VGM reader recognises Deck's initialisation writes. For the actual
Z80 code use [the chip trace test](../tests/README.md#run-the-assembled-code).
