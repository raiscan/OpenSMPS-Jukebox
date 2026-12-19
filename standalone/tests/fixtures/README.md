# Player test songs

Three short original songs for checking the S3K Type 2 Z80 player against
the reference driver in OpenSMPS-Deck. They go beyond the six Deck example
songs: every FM and PSG channel, the noise channel, two DAC rates, an
endless native loop, slurs, vibrato, detune, patch switches and volume
changes.

Everything here is synthetic. `generate_fixtures.py` writes the three
editable projects from the numbers in it, including the FM patches, the
PSG envelopes and the two DAC drums (a swept sine kick and a noise snare
from a fixed pseudo-random generator). Nothing is taken from a game, a
ROM, a disassembly or a recording.

| File | What it is |
| --- | --- |
| `calibration-a4.smps.json` | Tempo 0. A4 alone on each channel, then pan and level steps. 21 s, ends. |
| `groove-loop.smps.json` | Tempo 0x33. Four bars on all channels with DAC drums. 8 s, ends. |
| `groove-loop.native.smps.json` | The same song as a v5 native bank that loops forever. |
| `expressive-lead.smps.json` | Tempo 0x80. Eight bars of lead line with slurs, vibrato, detune and two patches. 12.8 s, ends. |
| `expected/*.landmarks.json` | Key-on, attack and register landmarks from the reference driver. |
| `generate_fixtures.py` | Writes the three editable projects. Python 3.8+, standard library only. |
| `make_native_loop.py` | Writes the looping native copy from a Deck package. |
| `vgm_landmarks.py` | Prints landmarks from any VGM log, for comparing the ROM with the reference. |

## Validate and export

Use the Deck headless jar (`$DECK` below). Each command needs a new output
path, or `--force` where Deck accepts it.

```sh
DECK=path/to/opensmpsdeck-headless-0.1.0-SNAPSHOT.jar
mkdir -p out
for song in calibration-a4 groove-loop groove-loop.native expressive-lead; do
  java -jar "$DECK" validate-project $song.smps.json
  java -jar "$DECK" compile-package $song.smps.json out/$song.smps.zip
done
```

`compile-package` writes the files the jukebox packer reads: `track.bin`
(base-zero offsets, header at 0), `psg/*.bin`, `dac/*.pcm` and
`manifest.json`. `compile-project SONG.smps.json SONG.bin` also works for
the calibration song, which has no envelopes or samples.

To hear a song or capture reference logs:

```sh
java -jar "$DECK" render-project calibration-a4.smps.json out/cal.wav --frames 1290 --loudness off
java -jar "$DECK" render-project groove-loop.native.smps.json out/loop.wav --frames 1500 --loudness off
java -jar "$DECK" render-project expressive-lead.smps.json out/lead.wav --frames 800 --loudness off
java -jar "$DECK" export expressive-lead.smps.json out/lead.vgm --format vgm
python3 vgm_landmarks.py out/lead.vgm > out/lead.landmarks.json
```

Pass an explicit `--frames`. Without it this jar can stop after 120
frames. Add `--solo FM1` (or another lane) to hear one channel.

### Regenerate

```sh
python3 generate_fixtures.py .
java -jar "$DECK" compile-package groove-loop.smps.json out/groove.smps.zip
python3 make_native_loop.py out/groove.smps.zip groove-loop.smps.json groove-loop.native.smps.json
```

The generator's output is byte-stable. The native copy follows the rule
Deck's ROM export uses for `--loop`. Each channel's final `F2` becomes
`F6` back to that channel's first byte, and every pointer moves by the
bytes inserted before its target. The script refuses a song whose channels
differ in length. It knows only the flags Deck's arrangement compiler
emits.

## Comparing with the ROM

Times below are music updates from the song's first key-on or PSG attack.
The host starts a song after eight frames, so align on that first event.
On NTSC one update is one frame. On PAL the host adds an update every fifth
frame, so convert before comparing.

Two checks work well:

- **VGM.** Log the ROM run in an emulator, then run `vgm_landmarks.py`
  on it and diff against `expected/`. Key-on frames, PSG attacks, noise
  control bytes and the frequency word at each key-on should match
  exactly. Allow ±1 frame only if the emulator logs writes before VBlank.
- **Audio.** Use the times and levels in the tables. Deck renders through
  a modelled chip, so expect pitches about 0.13% above the register value,
  and pan crosstalk of about −33 dB.

A tick lands in update `floor(tick × 256 / (256 − tempo))`. At tempo 0 a
tick is an update. At 0x80 a tick is two updates.

## 1. Calibration: `calibration-a4.smps.json`

Tempo 0, divider 1. Each probe plays A4 (MIDI 69) for 60 updates, then
leaves 30 updates of silence. Probe *k* starts at update 90*k*. FM probes
use a single sine carrier (algorithm 0, three silent modulators, RR 15),
so the FM release takes one update. PSG probes use no envelope.

| k | Start | Channel | Setting | Reference level, L / R |
| --- | --- | --- | --- | --- |
| 0 | 0 | FM1 | centre, volume 7F | −23.4 / −23.4 dBFS |
| 1 | 90 | FM2 | centre, 7F | −23.4 / −23.4 |
| 2 | 180 | FM3 | centre, 7F | −23.4 / −23.4 |
| 3 | 270 | FM4 | centre, 7F | −23.4 / −23.4 |
| 4 | 360 | FM5 | centre, 7F | −23.4 / −23.4 |
| 5 | 450 | PSG1 | 7F | −32.6 / −32.6 |
| 6 | 540 | PSG2 | 7F | −32.6 / −32.6 |
| 7 | 630 | PSG3 (tone) | 7F | −32.6 / −32.6 |
| 8 | 720 | FM1 | pan left (`E0 80`) | −23.4 / −56.7 |
| 9 | 810 | FM1 | pan right (`E0 40`) | −56.7 / −23.4 |
| 10 | 900 | FM1 | volume 60 (96) | −44.9 / −44.9 |
| 11 | 990 | FM1 | volume 40 (64) | −56.2 / −56.2 |
| 12 | 1080 | PSG1 | volume 60 (96) | −38.6 / −38.6 |
| 13 | 1170 | PSG1 | volume 40 (64) | −46.6 / −46.6 |

Key-off for probe *k* is at 90*k* + 60. The last probe's silence ends at
update 1260.

Register landmarks:

- FM A4: frequency word `243C` (block 4, F-number 0x43C), 440.5 Hz.
- PSG A4: tone 0x0FE (254), 440.4 Hz.
- FM pan register `B4+ch`: `C0` for centre, `80` for left and `40` for right.
- FM1 carrier TL (`4C`): `00` at volume 7F, `1F` at 60 and `3F` at 40.
- PSG attenuation: 0 at 7F, 3 at 60 and 7 at 40.
- Key-ons: FM1 5, FM2–FM5 1 each. PSG attacks: PSG1 3, PSG2 1, PSG3 1.

## 2. Groove: `groove-loop.smps.json` and `groove-loop.native.smps.json`

An A minor groove (Am, F, C, G, one bar each) at about 120 BPM. Tempo 0x33
delays 51 of every 256 updates. A 16th note is 6 ticks, or 7.49 updates,
so step starts alternate 7 and 8 updates apart:

| Step | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Update | 0 | 7 | 14 | 22 | 29 | 37 | 44 | 52 | 59 | 67 | 74 | 82 | 89 | 97 | 104 | 112 |

Bars start at updates 0, 119, 239 and 359. One pass is 384 ticks, or
479.53 updates. The native copy loops forever, so passes start at updates
0, 479, 959, 1438 and 1918, alternating 479 and 480 updates apart. The
editable copy ends after one pass.

| Channel | Part | Attacks per pass |
| --- | --- | --- |
| DAC | kick `81` (rate 0C, 1473 bytes) and snare `82` (rate 0E, 1127 bytes) | 22: 12 kicks, 10 snares |
| FM1 | reed lead (algorithm 4) | 22 |
| FM2 | plucked bass, octave jumps | 40 |
| FM3 / FM4 | organ stabs, panned left / right | 16 each |
| FM5 | bell (algorithm 4) | 8 |
| PSG1 | 16th-note arpeggio with a pluck envelope | 64 |
| PSG2 | one held pad note per bar with a swell envelope | 4 |
| PSG3 | noise hats, `F3 E7`, short envelope | 36 |

The drums play kicks on steps 0, 8 and 11 and snares on 4 and 12. Bar 4
adds snares on 13 and 14. The hats play on even steps and step 15, and
switch to an open-hat envelope for step 6. The noise is white noise clocked
by PSG3's tone (tone value 54 for MIDI 96). The song writes noise control
`E7` at the start of each bar.

Busiest updates:

- Each bar start puts six attacks, a DAC kick and the noise control write
  in one update. The attacks are FM1, FM2, FM5, PSG1, PSG2 and the hat.
- Steps 4 and 12 (updates 29 and 89 in bar 1) put the snare with FM2,
  FM3, FM4, PSG1 and the hat.

The DAC samples are 8-bit unsigned PCM centred on 80h, from the formulas
in the generator. At Deck's nominal rates the kick plays at 12,280 Hz for
0.120 s and the snare at 11,274 Hz for 0.100 s. Each hit replaces the
previous sample.

Loop landmarks for the native copy:

- The bank is 1210 bytes. Each channel ends with `F6` to its own first
  byte. Deck's preflight accepts it.
- FM1 keys on again at update 479, and the DAC kick restarts there.
- Every landmark in `expected/groove-loop.landmarks.json` repeats in
  pass *n*, shifted to that pass's start.

## 3. Expressive lead: `expressive-lead.smps.json`

A D major ballad, eight bars long. FM1 plays the lead, FM2 the bass roots
and PSG1/PSG2 a soft two-note pad. Tempo 0x80 gives two updates per
tick. A beat is 12 ticks (24 updates) and a bar is 96 updates. The lead
starts with the flute patch (algorithm 4, feedback 3, `B0` = `1C`).

| Bar | Update | Lead event | Expected on FM1 |
| --- | --- | --- | --- |
| 1 | 0 | D5, then E5 and F♯5 slurred with `E7` | One key-on. Frequency `2AD3`, then `2B2D` at 24 and `2B8F` at 48 with no key-on |
| 1 | 72 | A5 attacked after a 1-tick rest | Key-off at 70, key-on at 72, `2C3C` |
| 2 | 96 | Long F♯5 with `F0 0C 01 03 06` | Key-on `2B8F`. Vibrato starts at 107, triangle `2B86`–`2B98` in steps of 3 |
| 2 | 156 | `FA` (modulation off) mid-note | Frequency returns to `2B8F`. No key-on. Key-off at 184 |
| 3 | 192, 216 | G5, then A5 directly after it | Key-ons at both. A5 keys off and on in update 216 |
| 3 | 240 | B5 scooped up with `E1 E8/F0/F8/00` | Key-on at `2CA8`, then `2CB0`, `2CB8` and `2CC0` at 244, 248 and 252. One key-on |
| 4 | 288 | Switch to the brass patch on the attack | `B0` = `3C`, then key-on A5 `2C3C`, carrier TL `07`/`09` |
| 4 | 312–360 | A4, A5, A3, E5, with volume set on each | `243C` TL `23`/`25`, `2C3C` `0B`/`0D`, `1C3C` `15`/`17`, `2B2D` `0F`/`11` |
| 5 | 384 | Quiet D5 swelling with nine `E6 FC` | Key-on `2AD3` TL `33`/`35`, then 4 less every 8 updates to `0F`/`11` at 456. No key-on |
| 6 | 480 | Back to the flute on the attack | `B0` = `1C`. B4 `24C0`, B5 `2CC0`, F♯5 `2B8F` and D6 `32D3` at 480, 504, 528 and 552 |
| 7 | 576 | E5, then a G5–F♯5–E5 turn under `E7` | Key-on `2B2D`. Then `2BC5`, `2B8F` and `2B2D` at 612, 624 and 636 with no key-on |
| 7 | 648 | C♯5 | Key-off at 646, key-on `2AAB` |
| 8 | 672 | Final D5 with `F0 06 01 02 04`, still on at the end | Key-on `2AD3`. Vibrato from 677, `2ACF`–`2AD7` in steps of 2. Key-off at 760 |

"Carrier TL" is registers `48+ch` and `4C+ch`. The lead's 24 notes produce
19 key-ons, at updates 0, 72, 96, 192, 216, 240, 288, 312, 336, 348, 360,
384, 480, 504, 528, 552, 576, 648 and 672. FM2 keys on 8 times and PSG1
and PSG2 attack 8 times each, every 96 updates. The song ends at update 768.

The reference driver advances vibrato on every update, including the
updates that tempo 0x80 skips for note timing. The vibrato steps in bars 2
and 8 land on consecutive updates, so they test that behaviour directly.

## Licence

These songs, patches, envelopes, samples and scripts are original work
made for this test suite. They're included under the [MIT licence](../../LICENSE).
