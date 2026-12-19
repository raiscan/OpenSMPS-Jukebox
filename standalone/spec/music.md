# OpenSMPS S3K Type 2 Music Interoperability Specification

## 1. Scope, Provenance, and Separation of Claims

This document specifies the externally observable binary music format, asset
packaging, and playback semantics for **SMPS Z80 Type 2 (S3K dialect)** songs
compiled from editable **OpenSMPS-Deck** projects (project schema versions 1–4
and 6), plus the general S3K Z80 Type 2 control-flag and runtime conventions
needed by an independent Z80 driver prototype.

- **Goal:** Provide a self-contained interoperability specification for an
  independent driver implementation. This is **not** a claim of legal
  clean-room certification.
- **Provenance:** Derived from OpenSMPS-Deck's public example projects
  (`lantern-walk`, `native-controls`, `voices-and-envelopes`, `dac-percussion`,
  and `signal-garden`), black-box inspection of their compiled `.smps.zip`
  packages and exported VGM register traces produced by the Deck headless CLI,
  and cross-checking parameter lengths and edge-case semantics against Deck's
  pinned OpenGGF sequencer and coordination-flag contracts. No retail cartridge
  ROMs, disassemblies, third-party sound drivers, or private arrangements were
  consulted.
- **Separation of claims:** Throughout this document:
  - **Deck compiler output** states what OpenSMPS-Deck actually emits when
    compiling editable arrangements.
  - **Observed Deck/VGM behavior** states register writes and timings directly
    verified against Deck's headless CLI exports.
  - **Hardware / Z80 driver predictions** state expected real-console or
    general Z80 Type 2 behavior where editable arrangements do not emit a
    feature or where Deck's emulator pin intentionally differs from hardware.
- **Out of scope / unknowns:** Sound effects (SFX) priority/contention,
  continuous SFX (`FC`), spindash state (`E9`/`FF 07`), 1-Up save/restore
  fades (`E2 FF`), cross-song/global FM voice tables (`EF` with bit 7 set on
  FM), FM3 special/raw-frequency modes (`FD`/`FE`), unimplemented meta
  subcommands (`FF 01`/`02`/`03`), and conditional loop exit (`EB`) are
  documented for byte-length framing and known caveats, but are **not** emitted
  by editable arrangements and are not required for playing the five public
  examples.

---

## 2. Container, Addressing, and Relocation (File vs. Z80 Bank)

### 2.1 Binary Package Layout (`.smps.zip`)

Deck exports editable projects with `compile-project` (bare binary, only when
no external envelopes or DAC samples are declared) or `compile-package`
(deterministic uncompressed ZIP):

- `track.bin`: Compiled S3K Type 2 music binary (at most **32,768 bytes** /
  `0x8000`).
- `manifest.json`: Schema version (`1` without DAC samples, `2` with DAC
  samples), `"mode": "S3K"`, `"bankBase": 0`, hashes, 0-based local FM voice
  list, 1-based envelope paths (`psg/001.bin`…, `mod/001.bin`…), and optional
  `dac` object (`baseCycles: 297`, `samples` list with `sampleId`, `note`,
  `rate`, `path: "dac/000.pcm"`…).
- `psg/NNN.bin`, `mod/NNN.bin`: Raw envelope bytecode streams.
- `dac/NNN.pcm`: Raw **unsigned 8-bit mono PCM** bytes (midpoint `0x80`).

### 2.2 File-Level Offsets vs. Z80 ROM Bank Addressing

All 16-bit pointers in the header and track streams (`F6`, `F7`, `F8`, `FC`)
are **unsigned 16-bit little-endian** (`lo, hi`) absolute addresses within a
32 KiB bank address space (not PC-relative):

| Context | `bankBase` | Pointer encoding | Effective byte offset |
| --- | --- | --- | --- |
| Deck editable `track.bin` | `0x0000` | Base-zero file offset (`0x0000..0x7FFF`) | `ptr` |
| Z80 ROM-mapped bank window | `0x8000` | Z80 bank address (`0x8000..0xFFFF`) | `ptr - 0x8000` |

- **Relocation rule:** To load a base-zero `track.bin` into the Z80's 32 KiB
  ROM bank window (`0x8000..0xFFFF`), either:
  1. Relocate every 16-bit pointer (header voice pointer, every header track
     pointer, and every `F6`/`F7`/`F8` target operand) by adding `0x8000`
     (masking/verifying fit within `0x8000..0xFFFF`), **or**
  2. In a prototype driver that maps song data at `baseAddr`, resolve any
     pointer `p` as `p` if `baseAddr == 0` (or `p < songLength`), else
     `p - baseAddr`.
- **Null pointer (`0x0000`):** In the header voice pointer, `0x0000` means no
  local voice table is present in `track.bin`. As a track or jump pointer, an
  out-of-range or zero track pointer makes that track inactive (note: offset 0
  is the header itself and never a valid track entry).
- **Pre-header targets (native banks only):** In general Z80 banks, pointers
  may target shared phrases or voice tables located at addresses *before* the
  song header within the same 32 KiB bank. Deck's editable compiler always
  starts the header at offset `0x0000`, emits tracks sequentially after the
  header, and places the local FM voice table at the very end of `track.bin`.

---

## 3. Music Header and Channel Slot Order

### 3.1 Header Byte Layout

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| `0x00` | 2 (LE) | `voicePtr` | Pointer to local FM voice table (`0x0000` if no local voices) |
| `0x02` | 1 | `fmCount` | Number of DAC + FM track entries (`1..6` in Deck; slot 0 is always DAC) |
| `0x03` | 1 | `psgCount` | Number of PSG track entries (`0..3`) |
| `0x04` | 1 | `dividingTiming` | Initial tick duration multiplier (Deck editable compiler always emits `1`) |
| `0x05` | 1 | `tempo` | Initial overflow tempo byte (`0..255`) |

Immediately following byte `0x05`:

- **`fmCount` DAC/FM entries (4 bytes each, starting at offset `0x06`):**
  - `+0..+1` (uint16 LE): Track data pointer
  - `+2` (int8): Initial signed semitone transpose (`keyOffset`)
  - `+3` (uint8): Initial volume attenuation offset (`volumeOffset`)
- **`psgCount` PSG entries (6 bytes each, starting at `0x06 + 4 * fmCount`):**
  - `+0..+1` (uint16 LE): Track data pointer
  - `+2` (int8): Initial signed semitone transpose (`keyOffset`)
  - `+3` (uint8): Initial volume attenuation offset (`volumeOffset`)
  - `+4` (uint8): Initial modulation envelope ID (`0` = none)
  - `+5` (uint8): Initial PSG volume envelope ID (`0` = none)

Deck's editable compiler always sets all header per-track transpose, volume,
and envelope fields to `0` and initializes track state via opening coordination
flags inside each track stream.

### 3.2 Hardware Channel Assignment Order

Header entries map positionally to hardware channels in this fixed order:

| Header group & index | Logical lane | Hardware channel ID | Chip port & channel | YM `0x28` key-on/off channel code |
| --- | --- | --- | --- | --- |
| FM entry `0` | **DAC** (shares FM6) | `0x16` (DAC on FM6) | YM2612 Port 1 ch 2 (pan `0xB6`) / Port 0 `0x2A`,`0x2B` | `0x06` |
| FM entry `1` | **FM1** | `0x00` | YM2612 Port 0 ch 0 | `0x00` |
| FM entry `2` | **FM2** | `0x01` | YM2612 Port 0 ch 1 | `0x01` |
| FM entry `3` | **FM3** | `0x02` | YM2612 Port 0 ch 2 | `0x02` |
| FM entry `4` | **FM4** | `0x04` | YM2612 Port 1 ch 0 | `0x04` |
| FM entry `5` | **FM5** | `0x05` | YM2612 Port 1 ch 1 | `0x05` |
| FM entry `6` *(unused by Deck)* | **FM6** *(tonal)* | `0x06` | YM2612 Port 1 ch 2 | `0x06` |
| PSG entry `0` | **PSG1** | `0x80` | SN76489 tone ch 0 | — |
| PSG entry `1` | **PSG2** | `0xA0` | SN76489 tone ch 1 | — |
| PSG entry `2` | **PSG3** | `0xC0` | SN76489 tone ch 2 (and noise ch 3 when `F3` active) | — |

- **Deck compiler behavior:** Slot 0 is always DAC (even if empty, pointing to a
  single `F2` byte). `fmCount` is sized to cover the highest used FM lane
  (`FM1..FM5`, so `fmCount` is `1..6`); unused intermediate FM lanes (e.g., FM2
  in `lantern-walk`) still occupy header entries pointing to a bare `F2` stop.
- **Hardware quirk for 7th FM entry:** If a native bank declares `fmCount == 7`
  and `psgCount >= 1`, the retail S3K Z80 loader overwrites the 7th FM slot in
  RAM when initializing PSG1; effectively at most 6 DAC/FM slots coexist with
  PSG.

### 3.3 Initial Runtime State on Song Load

- **Hardware writes on song load (observed in Deck VGM):** After silencing all
  channels on boot, song activation writes YM2612 Port 1 `0xB6 = 0xC0` (default
  L+R stereo pan on FM6/DAC). No FM voices are uploaded on song load; voice
  writes happen only when a track executes `EF`.
- **Per-track defaults:**
  - `active = true`, `duration = 1` (expires on the very first service frame so
    opening flags and tick-0 events execute immediately on frame 0).
  - `pan = 0xC0` (L+R), `ams = 0`, `fms = 0`, `detune = 0`, `fill = 0`,
    `fillCounter = 0`, `tieNext = false`, `resting = false`.
  - `dividingTiming = header[4]`.
  - `voiceId = 0` selected in RAM only (TL pointer remains uninitialized until
    `EF` executes).
  - Track walk order each frame: **DAC, FM1..FM5 (in header order), then
    PSG1..PSG3 (in header order)**.

---

## 4. Tempo, Frame Cadence, and Duration Divider (Including Zero)

### 4.1 Service Frame Cadence

- **Observed Deck behavior:**
  - WAV renderer (`S3kRenderer`): exactly **60 Hz** presentations (800 stereo
    samples per presentation at 48 kHz).
  - VGM export (`export --format vgm`): NTSC Mega Drive V-blank hardware timing
    (~59.9227 Hz, ~735.95 VGM samples per service frame at 44.1 kHz).
- **Hardware prediction:** NTSC runs one driver service per V-blank (~59.92 Hz).
  PAL (~49.70 Hz) runs an extra full service every 5th frame (`6/5` scaling) to
  match NTSC playback speed.

### 4.2 Overflow Tempo Algorithm (Including `tempo = 0`)

S3K uses **carry-causes-delay** (`OVERFLOW`) tempo gating:

1. **Initialization on song load:** `tempoAccumulator = tempo` (0..255).
2. **Frame 0 (load service):** The track walk runs **immediately without
   running `TempoWait` first**. All tick-0 commands and notes execute on service
   frame 0.
3. **Each subsequent service frame `f >= 1`:**
   ```text
   tempoAccumulator = tempoAccumulator + tempo
   if tempoAccumulator >= 256:
       tempoAccumulator = tempoAccumulator - 256
       // DELAY FRAME: postpone duration expiry for every music track
       for each music track:
           track.duration = (track.duration & 0xFF) + 1
   // Always walk all active music tracks on BOTH normal and delay frames:
   walk_all_tracks()
   ```
4. **Consequences:**
   - **Higher `tempo` = slower song** (more carry/delay frames). Average music
     ticks per service frame = `(256 - tempo) / 256`.
   - **`tempo = 0`:** `0 + 0` never carries (`< 256`), so **every frame is a
     normal frame** (fastest possible tempo: 1 tick per service frame).
   - **`tempo = 255`:** 255 of every 256 frames are delay frames (1 tick per
     256 frames).
   - **Effects keep running on delay frames:** Because `walk_all_tracks()` still
     runs on delay frames (the pre-increment merely cancels the per-frame
     decrement of `track.duration`), FM/PSG envelopes, custom modulation,
     modulation envelopes, note-fill countdowns, and per-frame frequency writes
     all advance at the full **60 Hz service rate**, independent of `tempo`.
   - **256-tick wrap on delay frame:** Because a 256-tick duration is stored as
     `0x00` in Z80 8-bit track RAM, incrementing `(duration & 0xFF) + 1` turns
     a saved 256 (`0x00`) into `1`, which then decrements to `0` and expires on
     that same delay frame!
   - **Mid-song tempo change (`FF 00 tt`):** Updates `tempo` without resetting
     `tempoAccumulator`.

### 4.3 Duration Scaling and Divider (Including `dividingTiming = 0`)

When a track reads an explicit duration byte `d` (`0x00..0x7F`):

```text
raw = (d * track.dividingTiming) & 0xFF
scaledDuration = (raw == 0) ? 256 : raw
track.duration = scaledDuration
```

- **`d = 0x00`:** In S3K, `0x00` is a valid duration byte (not a stop marker);
  it scales to `0 -> 256` ticks.
- **`dividingTiming = 0`:** Every explicit duration byte multiplies to `0` and
  wraps to **256 ticks**! Meanwhile `E8` note fill computes
  `(param * dividingTiming) & 0xFF = 0`, disabling note fill.
- **Duration reuse:** When a note byte (`0x80..0xDF`) is NOT followed by a byte
  `< 0x80`, the track reuses its saved `scaledDuration` verbatim (without
  re-multiplying by any subsequent `FF 04` change). If no duration has been set
  yet (`scaledDuration == 0`), Deck's sequencer defaults to `scaleDuration(1)`.
- **Deck compiler behavior:** Editable arrangements always write
  `dividingTiming = 1` in the header and emit explicit durations in
  `0x01..0x7F` (`1..127`).

---

## 5. Pitch Encoding, Octaves, Detune Sign, and Frequency Units

### 5.1 Note Bytes and Semitone Indexing

In tonal (FM and PSG) streams:

- `0x80`: **Rest** (stops/silences note on FM/PSG; leaves sample playing on DAC).
- `0x81..0xDF`: **Note** (95 values, semitone offset `0..94`).
- Effective semitone index: `n = (noteByte - 0x81) + int8(track.keyOffset)`.
  Both FM and PSG use **base note C** (offset `0`).

Deck's editable arrangement compiler maps MIDI note numbers (`pitch`) to SMPS
note bytes as:

| Track type | Formula | `0x81` note | Middle C (MIDI 60, C4) | C5 (MIDI 72) | C6 (MIDI 84) |
| --- | --- | --- | --- | --- | --- |
| **FM** | `0x81 + (midi - 12)` | C0 (MIDI 12) | `0xB1` | `0xBD` | `0xC9` |
| **PSG** | `0x81 + (midi - 36)` | C2 (MIDI 36) | `0x99` | `0xA5` | `0xB1` |

### 5.2 FM Pitch Units and Register Mapping (YM2612)

- Index computation: `fmNote = n & 0xFF` (unsigned 8-bit wrap), `block = (fmNote / 12) & 7`, `semitone = fmNote % 12`.
- 12-semitone F-number table (C through B, NTSC YM2612 standard tuning, where
  `f_out = (fnum * 7,670,454) / (144 * 2^(21 - block))`):

| Semitone | C | C# | D | D# | E | F | F# | G | G# | A | A# | B |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **F-num (dec)** | `644` | `683` | `723` | `766` | `813` | `860` | `911` | `965` | `1023` | `1084` | `1148` | `1216` |
| **F-num (hex)** | `0x284` | `0x2AB` | `0x2D3` | `0x2FE` | `0x32D` | `0x35C` | `0x38F` | `0x3C5` | `0x3FF` | `0x43C` | `0x47C` | `0x4C0` |

- Base packed frequency: `basePacked = (block << 11) | fnum` (14-bit value:
  bits 13..11 = block, bits 10..0 = F-number).
- **Detune and modulation addition:**
  `packed = basePacked + int8(detune) + modDelta`
  No octave-carry normalization is performed; `block = (packed >> 11) & 7`,
  `fnum = packed & 0x7FF`.
- **FM detune/modulation sign:** **Positive = higher pitch** (larger F-number).
- **YM2612 register write order (mandatory on hardware):**
  1. High byte first: `0xA4 + ch = (block << 3) | ((fnum >> 8) & 0x07)`
  2. Low byte second: `0xA0 + ch = fnum & 0xFF`
  (Port 0 for FM1–FM3, Port 1 for FM4–FM6).

### 5.3 PSG Pitch Units and Register Mapping (SN76489)

- Index computation: `psgIdx = clamp(n, 0, 83)` (84-entry table covering C2
  through B8, 7 octaves).
- **PSG period table (SN76489 10-bit half-period divider at NTSC 3,579,545 Hz,
  `f_out = 3,579,545 / (32 * period)`):**
  - Indices `0..8` (C2..G#2): saturate at `0x3FF` (1023, ~109.3 Hz).
  - Indices `9..11` (A2..B2): `0x3F7, 0x3BE, 0x388`.
  - Indices `12..23` (C3..B3): `0x356, 0x326, 0x2F9, 0x2CE, 0x2A5, 0x280, 0x25C, 0x23A, 0x21A, 0x1FB, 0x1DF, 0x1C4`.
  - Indices `24..35` (C4..B4): `0x1AB, 0x193, 0x17D, 0x167, 0x153, 0x140, 0x12E, 0x11D, 0x10D, 0x0FE, 0x0EF, 0x0E2`.
  - Indices `36..47` (C5..B5): `0x0D6, 0x0C9, 0x0BE, 0x0B4, 0x0A9, 0x0A0, 0x097, 0x08F, 0x087, 0x07F, 0x078, 0x071`.
  - Indices `48..59` (C6..B6): `0x06B, 0x065, 0x05F, 0x05A, 0x055, 0x050, 0x04B, 0x047, 0x043, 0x040, 0x03C, 0x039`.
  - Indices `60..71` (C7..B7): `0x036, 0x033, 0x030, 0x02D, 0x02B, 0x028, 0x026, 0x024, 0x022, 0x020, 0x01F, 0x01D`.
  - Indices `72..83` (C8..B8): `0x01B, 0x01A, 0x018, 0x017, 0x016, 0x015, 0x013, 0x012, 0x011, 0x010, 0x000, 0x000`.
- **Detune and modulation addition:**
  `reg = (basePeriod + int8(detune) + modDelta) & 0xFFFF`
- **PSG detune/modulation sign:** **Positive = lower pitch** (larger period
  divider). This is the **opposite pitch direction** from FM!
- **SN76489 tone register pair:**
  - Byte 1 (latch + low 4 bits): `0x80 | (ch << 5) | (reg & 0x0F)`
  - Byte 2 (high 6 bits): for `0 <= reg <= 0x3FF`, `(reg >> 4) & 0x3F`. Note
    that S3K computes Byte 2 by OR-ing `(reg & 0xF0)` with `((reg >> 8) & 0xFF)`
    and rotating right by 4 without masking, so overflow above `0x3FF` leaks
    into bit 6.
  - Tone frequency writes are skipped on PSG3 (`ch = 2`) when noise mode (`F3`)
    is active **unless** the low 2 bits of the noise parameter equal `0x03`
    (tone-3-clocked noise).

---

## 6. FM Voices, Slot Routing, TL Bit-7 Flags, and Panning

### 6.1 25-Byte FM Voice Layout and Operator Routing

Each FM voice occupies exactly **25 bytes** in parameter-group order:

| Byte offsets | Parameter | YM2612 base register | Bit fields |
| --- | --- | --- | --- |
| `0` | Feedback / Algorithm | `0xB0 + ch` | bits 5..3 = FB (`0..7`), bits 2..0 = ALG (`0..7`) |
| `1..4` | Detune / Multiple | `0x30 + opOff + ch` | bits 6..4 = DT1, bits 3..0 = MUL |
| `5..8` | Rate Scale / Attack Rate | `0x50 + opOff + ch` | bits 7..6 = RS, bits 4..0 = AR |
| `9..12` | AM Enable / Decay 1 Rate | `0x60 + opOff + ch` | bit 7 = AM, bits 4..0 = D1R |
| `13..16` | Decay 2 Rate | `0x70 + opOff + ch` | bits 4..0 = D2R |
| `17..20` | Sustain Level / Release Rate | `0x80 + opOff + ch` | bits 7..4 = D1L/SL, bits 3..0 = RR |
| `21..24` | Track-Volume Flag / Total Level | `0x40 + opOff + ch` | **bit 7 = volume-scaling flag**, bits 6..0 = base TL (`0..127`) |

**Critical S3K operator register routing:** Within each 4-byte group, stored
indices `0, 1, 2, 3` write to YM2612 operator register offsets **`+0x00, +0x08,
+0x04, +0x0C`**:

| Stored slot index | YM2612 register offset | YM2612 operator |
| --- | --- | --- |
| `0` | `+0x00` (`0x30, 0x40, ..., 0x90`) | Operator 1 (S1) |
| `1` | `+0x08` (`0x38, 0x48, ..., 0x98`) | Operator 2 (S2) |
| `2` | `+0x04` (`0x34, 0x44, ..., 0x94`) | Operator 3 (S3) |
| `3` | `+0x0C` (`0x3C, 0x4C, ..., 0x9C`) | Operator 4 (S4) |

*(Note: on YM2612 hardware, `+0x04` is Operator 3 and `+0x08` is Operator 2, so
S3K's stored order `0, 1, 2, 3` corresponds to logical operators OP1, OP2, OP3,
OP4 written to register offsets `+0, +8, +4, +C`.)*

### 6.2 TL Bit-7 Rule (`VolMode = BIT7`)

Unlike S1/S2 (which derive carrier operators from the algorithm number), S3K
decides whether an operator receives track attenuation **solely from bit 7
(`0x80`) of that operator's stored TL byte (`voice[21 + storedSlot]`)**:

- **Bit 7 == 0:** Operator is treated as fixed-level (modulator). Register
  receives `rawTL & 0x7F` unchanged; `E4`, `E5`, `E6`, and `FF 06` do **not**
  affect it.
- **Bit 7 == 1:** Operator is volume-scaled (carrier). Register receives:
  ```text
  tl = (rawTL & 0x7F) + track.volumeOffset
  if fmVolEnvActive and (fmVolEnvOpMask & (1 << storedSlot)) != 0:
      tl = tl + fmVolEnvValue
  write_value = tl & 0x7F   // 7-bit wrap; bit 7 stripped before YM2612 write
  ```
- **All four TL registers** (`+0x00, +0x08, +0x04, +0x0C`) are written on every
  voice upload (`EF`) and every FM volume refresh (`E4`, `E5`, `E6`, `FF 06`).
- **Important observed pitfall in Deck's public examples:**
  - In `lantern-walk`, `native-controls`, and `signal-garden`, all voice TL
    bytes are `< 128` (bit 7 clear on all 4 slots). Therefore `E4` and `E6`
    produce **no attenuation change** on YM2612 for those voices.
  - In `voices-and-envelopes` and `dac-percussion`, `voice-lead` (`[34, 8, 168,
    136]`) and `voice-bass` (`[32, 12, 168, 140]`) have bit 7 set on stored
    slots `2` (`+0x04`, OP3) and `3` (`+0x0C`, OP4). A driver that mistakenly
    used Algorithm 4's carrier mask (`OP2` and `OP4`) instead of TL bit 7 would
    attenuate the wrong operator (`+0x08` instead of `+0x04`) and diverge from
    Deck's output.

### 6.3 S3K Voice Upload Sequence (`EF`) and Local Voice Constraints

When an FM track executes `EF id`:

1. Unless overridden by SFX, writes `0xFF` (SL=15, RR=15 max release) to
   `0x80 + ch, 0x84 + ch, 0x88 + ch, 0x8C + ch`.
2. Loads the 25-byte voice from `voicePtr + id * 25` (for `id < 128`).
3. Leaves the chip's SSG-EG registers in their previous state. Deck's VGM
   contains no `90` group writes on `EF`. Use `FF 05 00 00 00 00` to clear them.
4. Writes in exact order:
   - Pan/AMS/FMS (`0xB4 + ch`)
   - Algorithm/Feedback (`0xB0 + ch`)
   - Groups `0x30`, `0x50`, `0x60`, `0x70`, `0x80`, each across stored slots
     `0, 1, 2, 3` -> offsets `+0x00, +0x08, +0x04, +0x0C`
   - Group `0x40` (TL) across stored slots `0, 1, 2, 3` -> offsets `+0x00,
     +0x08, +0x04, +0x0C` using the TL bit-7 formula above.
5. Note: in S3K, `EF` uploads the instrument **even if `E7` (HOLD) is active**.
6. **Uninitialized TL pointer quirk:** Executing `E4`/`E5`/`E6` on an FM track
   *before* any `EF` has uploaded a voice reads garbage memory on retail Z80
   (modeled specifically in Deck's handler). Deck's editable compiler always
   emits `EF` before `E4` on every FM clip start.

### 6.4 Panning, AMS, and FMS (`E0 pp`)

`E0 pp` updates `0xB4 + ch` (on FM1–FM5, and Port 1 `0xB6` on DAC):

```text
newVal = ((oldPan & 0x08) | (oldAms << 4) | oldFms) | pp
pan = newVal & 0xC8
ams = (newVal >> 4) & 0x03
fms = newVal & 0x07
```

- Bits 7..6 (`0x80` = Left, `0x40` = Right, `0xC0` = Stereo) are **replaced**
  by `pp & 0xC0`.
- Bits 5..0 (AMS bits 5..4, unused bit 3, FMS bits 2..0) are **bitwise-ORed**
  with their prior values (retained across pan changes).

---

## 7. Stream Grammar, Repeated/Held Notes, and Note Fill

### 7.1 Per-Frame Track Execution Order

On each service frame, for each active track:

1. Decrement `track.duration` by `1`.
2. **If `track.duration > 0` (continuing note/rest):**
   - **FM:**
     - If `track.resting`: return immediately (nothing advances while resting).
     - Step FM volume envelope (`FF 06`), if active.
     - Decrement `fillCounter` if `> 0`; if it reaches `0`, key off (unless
       `tieNext` or overridden) and return immediately. *(Unlike PSG, FM fill
       expiry does **not** set `resting = true`, so later sustain frames before
       duration expiry still write frequency.)*
     - If `sustainFmFrequency` is set (from mod-envelope `81`/`83`): return.
     - Step modulation (custom `F0` and/or mod envelope `F1`/`F4`); if mod
       envelope hits `81`/`83`, abort pass.
     - Write FM frequency (`0xA4`/`0xA0`) **every pass** of a sounding note
       (even if frequency did not change).
   - **PSG:**
     - Decrement `fillCounter` if `> 0`; if it reaches `0`, set `resting = true`,
       silence PSG channel (`0x80 | (ch<<5) | 0x1F`, plus `0xFF` if noise), and
       return immediately.
     - Step modulation (custom `F0` and/or mod envelope `F1`/`F4`); if mod
       envelope hits `81`/`83`, abort pass.
     - Write PSG frequency pair **every pass** (including while resting, as the
       rest check follows the frequency latch in S3K).
     - If `instrumentId == 0` (no PSG volume envelope): write PSG volume byte
       (unless resting/overridden).
     - Otherwise, step PSG volume envelope (`F5`/`EF`) and write PSG volume.
   - **DAC:** No per-frame track work during sustain; PCM streaming runs
     asynchronously at its sample rate.
3. **If `track.duration == 0` (note/rest expired):**
   - On FM/PSG (not DAC), clear `tieNext = false` **before** parsing the next
     stream unit.
   - Loop while `track.duration == 0 && track.active`:
     - Read byte `b`.
     - If `b >= 0xE0`: execute coordination flag `b` (may consume operands,
       jump/loop/call/return, set `tieNext`, or stop track).
     - Else if `b >= 0x80` (note or rest):
       - Store `track.note = b`.
       - Peek next byte: if `< 0x80`, consume it as explicit duration
         (`setDuration`); else reuse saved `scaledDuration`.
       - Execute `playNote(noteByteRead = true)` and exit loop.
     - Else (`0x00..0x7F`, bare duration byte):
       - Consume as explicit duration (`setDuration`).
       - Execute `playNote(noteByteRead = false)` and exit loop.

### 7.2 Repeated Notes, Bare Durations, Rests, and `E7` (HOLD)

- **Attack vs. Hold (`E7`):**
  - When `tieNext == false` (normal attack): resets `fillCounter = fill`,
    resets PSG `envPos = 0`, zeroes `modRateCounter` and low byte of
    `modAccumulator` (S3K RAM aliasing), prepares pending `F0` custom
    modulation counters (for non-rest notes), resets modulation envelope cursor
    to `0`, and on FM issues **Key Off (`0x28 = chVal`) -> Frequency write ->
    Key On (`0x28 = 0xF0 | chVal`)**.
  - When `tieNext == true` (`E7` preceded this unit): suppresses FM Key Off and
    Key On, preserves `fillCounter`, preserves PSG `envPos`, and preserves
    running `F0` / mod-envelope counters. Pitch changes still take effect if a
    new note byte is supplied (`E7 <newNote> <dur>`).
  - **Mid-note commands in Deck:** Commands only execute at duration
    boundaries, so Deck splits sounding notes as:
    `<note> <dur1> <commands...> E7 <dur2>` (a bare duration with `E7`). This
    keeps pitch, key-on, fill, modulation, and envelopes continuous without
    re-reading or re-transposing the note.
- **Bare duration without `E7`:** Clears `resting`, keeps the track's existing
  `baseFnum`/`baseBlock` (FM) or `basePeriod` (PSG) — does **not** re-read
  transpose — and **re-attacks** that pitch! On DAC, a bare duration replays
  the last DAC note byte, except if the previous DAC unit was a rest (`0x80`),
  in which case it remains a rest with no FM writes.
- **Rest (`0x80`):**
  - On FM: keys off (`0x28 = chVal`), sets `resting = true`, keeps prior
    `baseFnum`/`baseBlock` (`DelayFreq = KEEP`).
  - On PSG: silences channel (`0x80 | (ch<<5) | 0x1F`, plus `0xFF` if noise),
    sets `resting = true`, keeps prior `basePeriod`.
  - On DAC: does **not** stop the currently playing sample and emits no YM2612
    writes.
- **Long notes (`> 127` ticks):** Deck emits `<note> 7F` followed by one or
  more `E7 <dur>` (v2+) or `E7 <note> <dur>` (v1) segments.

---

## 8. Coordination Flags `E0`–`FF` (Parameter Lengths and Semantics)

Every flag byte is `0xE0..0xFF`. Operand bytes listed below **exclude** the
flag opcode byte itself.

| Flag | Param bytes | Operands | Tracks | Emitted in 5 examples? | Semantics & Notes |
| --- | :---: | --- | --- | :---: | --- |
| `E0` | `1` | `pp` | FM, DAC | **Yes** | Replace pan bits 7..6 (`80` L, `40` R, `C0` L+R); OR low 6 bits (AMS/bit3/FMS) into prior state; write YM `0xB4+ch` (Port 1 `0xB6` on DAC). |
| `E1` | `1` | `dd` (int8) | FM, PSG | **Yes** | Set signed track detune (`+` = sharper on FM, flatter on PSG). |
| `E2` | `1` | `xx` | Any | No | Fade/restore comms byte. `0xFF` triggers restore of backed-up music with fade-in; other values no-op in music playback. |
| `E3` | `0` | — | Any | No | Stop and mute track (`active = false`, key-off/silence). *(NOT Return; Return is `F9` in S3K.)* |
| `E4` | `1` | `vv` | FM, PSG | **Yes** | Absolute loudness (`0x00` silent .. `0x7F` loudest; bit 7 ignored). FM: `volumeOffset = (~vv) & 0x7F`, writes all 4 TLs immediately. PSG: `volumeOffset = ((vv >> 3) & 0x0F) ^ 0x0F`, applied on track's volume tail (no immediate chip write). |
| `E5` | `2` | `aa, dd` | FM | No | Two-byte FM volume change: S3K ignores first operand `aa`, applies `dd` as signed attenuation delta clamped `0..127`, writes TLs immediately. |
| `E6` | `1` | `dd` (int8) | FM | **Yes** | Signed FM attenuation delta (`volumeOffset = clamp(volumeOffset + dd, 0, 127)`). Positive = quieter; `0xFF` = `-1` (louder). Writes TLs immediately. |
| `E7` | `0` | — | FM, PSG | **Yes** | HOLD / prevent attack on the immediately following note or bare-duration unit. |
| `E8` | `1` | `ff` | FM, PSG | **Yes** | Note fill / early cut: `fill = fillCounter = (ff * dividingTiming) & 0xFF`. `0` disables fill. |
| `E9` | `0` | — | Any | No | Spindash rev increment (**0 parameters** in S3K, unlike S2). Adds global spindash counter to `keyOffset`. |
| `EA` | `1` | `id` | Any | No | Trigger DAC sample `id` directly from any track. |
| `EB` | `3` *(hw)* / `4` *(Deck)* | *see note* | Any | No | Conditional loop exit. **Divergence:** retail S3K takes 3 bytes (`index, ptr16`), whereas Deck's pinned handler consumes 4 bytes (`index, targetCount, ptr16`). Rejected by Deck preflight; do not rely on `EB`. |
| `EC` | `1` | `dd` (int8) | PSG | **Yes** | PSG attenuation delta: `u = (volumeOffset + dd) & 0xFF; volumeOffset = min(u, 0x0F)`. Also clears `resting` and decrements `envPos = (envPos - 1) & 0xFF`. Applied on track's volume tail. |
| `ED` | `1` | `xx` | FM, PSG | **Yes** | Set absolute transpose: `keyOffset = int8((xx - 0x40) & 0xFF)`. `0x40` = 0 semitones, `0x4C` = +12. Affects subsequent note bytes only. |
| `EE` | `2` | `reg, val` | FM | No | Direct FM register write. **Caveat:** Deck writes to current track's FM port; retail S3K always writes Port 0. |
| `EF` | `1` *(or `2`)* | `id` *(+ `bank` if bit 7)* | FM, PSG | **Yes** (FM `id<128`) | Load instrument. FM (`id < 128`): set max release on `0x80..0x8C`, upload 25-byte local voice `id`. *(Hardware caveat: on retail Z80, FM `id >= 128` consumes a 2nd song-bank byte; Deck's editable compiler rejects `id >= 128`.)* PSG: selects PSG volume envelope `id` without resetting `envPos`; if bit 7 of `id` is set, consumes and discards a 2nd byte. |
| `F0` | `4` | `delay, rate, delta, steps` | FM, PSG | **Yes** | Pending custom vibrato/modulation setup (see §9.3). `rate = 0` means `256`; `delta` is signed int8; initial `steps` is halved (`steps >> 1`). Clears any mod envelope. |
| `F1` | `2` | `psgId, fmId` | FM, PSG | No | Select modulation envelope (`psgId` on PSG tracks, `fmId` on FM tracks; `0` clears modulation). |
| `F2` | `0` | — | Any | **Yes** | Standard track end (`active = false`). FM: key off. PSG: silence tone + noise `0xFF`. DAC: key off FM6 (`0x28 = 0x06`, unless `tieNext`/overridden); running PCM sample continues independently. |
| `F3` | `1` | `nn` | PSG3 *(FM3)* | No | PSG noise control: writes `0xDF` (silence PSG3 tone). If `nn == 0`: disable noise mode and write `0xFF` (silence noise). Else: enable noise mode and write `(nn & 0xE0) == 0xE0 ? nn : (0xE0 | (nn & 0x0F))`. Volume writes add `+0x20` to the track's channel latch, which targets SN76489 noise (`0xF0`) only on **PSG3** (`0xD0 + 0x20 = 0xF0`). *(On FM3, sets `fm3SpecialMode = (nn != 0)` with no chip write.)* |
| `F4` | `1` | `id` | FM, PSG | **Yes** | Select modulation envelope `id` (`1..127`; `0` clears modulation; `128` reserved for custom `F0`). |
| `F5` | `1` | `id` | PSG | **Yes** | Select PSG volume envelope `id` (`1..255`; `0` disables envelope and sets `envValue = 0`). Does not reset `envPos` until next attacked note. |
| `F6` | `2` | `ptr16` (LE) | Any | No *(only with song loop)* | Unconditional jump to `ptr16`. |
| `F7` | `4` | `idx, count, ptr16` | Any | **Yes** | Counted loop. If `loopCounters[idx] == 0`, load `count`; decrement; if `> 0`, jump to `ptr16`. **Zero-count caveat:** Deck treats `count = 0` as unconditional jump; retail Z80 wraps 8-bit counter to 256 iterations. Deck emits `idx = 0`, `count in 2..255`. |
| `F8` | `2` | `ptr16` (LE) | Any | **Yes** | Call subroutine: push return address (byte after `ptr16`), jump to `ptr16`. Deck uses call depth 1 (no nested calls). |
| `F9` | `0` | — | Any | **Yes** | Return from subroutine (pop return address). *(NOT S2's `SND_OFF`.)* |
| `FA` | `0` | — | FM, PSG | **Yes** | Disable custom `F0` modulation only. *(Modulation envelope survives `FA`; Deck emits `FA F4 00` when clearing a source-level modulation envelope.)* |
| `FB` | `1` | `dd` (int8) | FM, PSG | No | Add signed semitone offset to `keyOffset` with 8-bit wrap (`keyOffset = int8(keyOffset + dd)`). |
| `FC` | `2` | `ptr16` (LE) | Any | No | Continuous SFX loop (SFX context only). |
| `FD` | `1` | `mode` | FM, PSG | No | Raw 16-bit frequency mode (`0x01` enables, other disables). Rejected by Deck editable/preflight. |
| `FE` | `4` | `b0, b1, b2, b3` | FM3 | No | FM3 special mode (consumes 4 bytes; broken in retail Z80, rejected by Deck preflight). |
| `FF` | `1 + sub` | `sub, ...` | Various | No | Extended meta-command prefix (see table below). |

### 8.1 Extended `FF` Meta-Commands (`FF <subOpcode> ...`)

| Subcommand | Extra param bytes *(after `sub`)* | Operands | Tracks | Emitted in 5 examples? | Semantics & Notes |
| --- | :---: | --- | --- | :---: | --- |
| `FF 00` | `1` | `tt` | Any | No | Set song tempo to `tt` (does not reset `tempoAccumulator`). |
| `FF 01` | `1` | `id` | Any | No | Sound command dispatch (stubbed in Deck; rejected by preflight). |
| `FF 02` | `1` | `flag` | Any | No | Music pause/halt (stubbed in Deck; rejected by preflight). |
| `FF 03` | `3` | `addr16, val` | Any | No | Copy byte to Z80 RAM (stubbed in Deck; rejected by preflight). |
| `FF 04` | `1` | `div` | Any | No | Set `dividingTiming = div` on all music tracks (affects future explicit durations only). |
| `FF 05` | `4` | `s0, s1, s2, s3` | FM | No | Write SSG-EG registers (`0x90, 0x98, 0x94, 0x9C + ch`) in stored operator order. |
| `FF 06` | `2` | `envId, opMask` | FM | No | FM volume envelope: selects PSG volume envelope `envId` (`0` disables) applied to stored operators selected by low 4 bits `opMask & 0x0F` (only on operators whose TL bit 7 is also set). |
| `FF 07` | `0` | — | Any | No | Reset global spindash rev counter to `0`. |

---

## 9. DAC Playback, Envelopes, and Custom Modulation

### 9.1 DAC Sample Playback and Rate Formula

- **Note mapping:** In editable arrangements, declared samples `0..N-1` (up to
  95) map to DAC track note bytes `0x81 + sampleIndex` (`0x81..0xDF`).
- **PCM encoding:** Deck packages store decoded **unsigned 8-bit mono PCM**
  (range `0x00..0xFF`, silence `0x80`). *(Hardware note: retail S3K stores
  4-bit DPCM nibbles decoded into unsigned 8-bit PCM before writing `0x2A`;
  a Z80 prototype playing Deck `.smps.zip` assets directly streams the unsigned
  8-bit PCM bytes or converts them to its own sample format.)*
- **On DAC trigger (`note >= 0x81`):**
  1. Key off FM6: write YM2612 Port 0 `0x28 = 0x06` (unless `tieNext` or
     overridden).
  2. Set FM3 normal mode: write YM2612 Port 0 `0x27 = 0x00`.
  3. Enable DAC mode on FM6: write YM2612 Port 0 `0x2B = 0x80`.
  4. Stream sample bytes to YM2612 Port 0 `0x2A` at the sample's rate,
     replacing any previously playing sample. When the sample ends, stop
     streaming (leaving the last written byte or disabling DAC on idle).
- **Rate formula (NTSC Z80 clock `f_Z80 = 53,693,175 / 15 = 3,579,545 Hz`):**
  ```text
  loops = (rate == 0) ? 256 : rate          // Z80 DJNZ 8-bit wrap
  cycles_per_two_samples = 297 + 26 * (loops - 1)
  sample_rate_hz = (2 * f_Z80) / cycles_per_two_samples
  ```
  - Example (`rate = 12`, used by both `kick` and `snare` in `dac-percussion`):
    `cycles = 297 + 26 * 11 = 583` -> **`12,279.74 Hz`** (~3.59 VGM samples per
    PCM byte at 44.1 kHz, empirically verified against `dac-percussion.vgm`).
  - Example (`rate = 1`): `cycles = 297` -> `24,104.68 Hz` (fastest rate).
  - Example (`rate = 0`): `loops = 256`, `cycles = 6927` -> `1,033.51 Hz`
    (slowest rate).

### 9.2 PSG Volume, FM Volume, and Modulation Envelopes

Indices are **1-based** (`0` = none/off). PSG volume envelopes use IDs
`1..255`; modulation envelopes use IDs `1..127` (`128` reserved for `F0`).

- **PSG volume envelope (`F5`/`EF` on PSG):**
  - On attacked note start: reset `envPos = 0`; if `env[0] < 0x80`, apply
    `envValue = env[0]`, set `envPos = 1`, and write volume immediately.
  - On each subsequent frame (and on tied note entry): read `v = env[envPos++]`:
    - `0x00..0x7F`: `envValue = v`, emit PSG volume byte:
      `sum = (track.volumeOffset + envValue) & 0xFF`;
      `att = (sum & 0x10) ? 0x0F : (sum & 0xFF)`;
      latch `(0x80 | (ch << 5) | att) + 0x10` (plus `0x20` if noise mode).
      *(For normal sums `0..15`, this is `0x90 | (ch << 5) | sum`; sums `16..31`
      clamp to `0x0F` = silence.)*
    - `0x80`: **Reset** `envPos = 0` and immediately continue reading byte 0.
    - `0x81`: **Rest (hold level)** — decrement `envPos` (park on `0x81`), set
      `resting = true`, do **not** silence.
    - `0x82 xx`: **Loop/jump** — set `envPos = xx` and continue reading.
    - `0x83`: **Rest and silence** — decrement `envPos` (park on `0x83`), set
      `resting = true`, and silence channel on every pass it runs.
    - `0x84 xx`: Skip operand byte `xx` and continue reading.
- **FM volume envelope (`FF 06 envId opMask`):**
  - Uses the PSG volume envelope table. Resets `fmVolEnvPos = 0` on attacked
    note start. Steps on continuing FM frames (`duration > 0` before note fill):
    `0x00..0x7F` updates `fmVolEnvValue` and refreshes FM TLs; `0x80` resets to
    0; `0x81` holds; `0x82 xx` jumps to `xx`; `0x83`/other holds at max
    attenuation `0x7F`.
- **Modulation envelope (`F1`/`F4`):**
  - Resets `modEnvPos = 0, modEnvMult = 0, modEnvCache = 0, modEnvHold = false`
    on attacked note start.
  - Steps on note start (before key-on) and on every continuing frame:
    - `0x00..0x7F` or `0x85..0xFF`: signed int8 `s = int8(v)`;
      `modEnvCache = int16(s * (modEnvMult + 1))`; added to frequency.
    - `0x80`: Reset `modEnvPos = 0` and continue.
    - `0x81` or `0x83`: Hold (park cursor on command, set `modEnvHold = true`;
      on FM sets `sustainFmFrequency = true` and aborts remaining track pass).
    - `0x82 xx`: Jump `modEnvPos = xx` and continue.
    - `0x84 xx`: `modEnvMult = (modEnvMult + xx) & 0xFF` and continue.

### 9.3 Custom Modulation (`F0 delay rate delta steps`)

S3K uses the Z80 modulation algorithm (`MOD_Z80`, `applyModOnNote = true`,
`halveModSteps = true`):

1. **`F0` stores pending parameters** (`delay`, `rate = (r == 0 ? 256 : r)`,
   `delta = int8(d)`, `stepsFull = s`, `stepsInit = s >> 1`) and enables custom
   modulation, clearing any modulation envelope. It does **not** overwrite live
   counters immediately.
2. **On an attacked note (not tied by `E7`, not a rest):** Live counters copy
   from pending: `modDelay = delay`, `modRateCounter = rate`,
   `modStepCounter = stepsInit`, `modCurrentDelta = delta`, `modAccumulator = 0`.
3. **Stepping (runs on note start BEFORE FM key-on, and on every continuing
   service frame, including TempoWait delay frames):**
   ```text
   modDelay = (modDelay - 1) & 0xFF
   if modDelay != 0:
       return modAccumulator          // still waiting; delay=0 wraps to 255
   modDelay = 1                       // delay expires; run every frame after

   modRateCounter = (modRateCounter - 1) & 0xFF
   if modRateCounter == 0:
       modRateCounter = pendingRate
       modAccumulator = int16(modAccumulator + modCurrentDelta)

   modStepCounter = (modStepCounter - 1) & 0xFF
   if modStepCounter == 0:
       modStepCounter = pendingStepsFull
       modCurrentDelta = -modCurrentDelta

   return modAccumulator
   ```
   - Note: `modStepCounter` decrements on **every post-delay service frame**
     (not only when `modRateCounter == 0`).
   - Because stepping runs on note start, `F0 01 01 01 04` (used in
     `native-controls`, `voices-and-envelopes`, `dac-percussion`) already
     applies `+1` to the very first key-on frequency (`644 -> 645` on frame 0),
     then `+2` on frame 1 (reversing delta to `-1` with 4 steps), then
     `+1, 0, -1, -2, -1, 0, +1, +2...` on successive frames.

---

## 10. Public Editable Examples: Emitted Features and Verified Onsets

All five public editable arrangements compile cleanly via Deck's CLI and were
verified by inspecting both `.smps.zip` packages and `.vgm` register traces.
(A sixth example, `native-evening-clock.smps.json`, is a version 5 raw native
bank at `bankBase = 0x8000`, outside the editable-arrangement compiler.)

### 10.1 Compiled Header & Feature Matrix

| Example | Ver | `track.bin` bytes | `voicePtr` | `fm` / `psg` | `div` / `tempo` | Active lanes | Flags emitted | Assets |
| --- | :---: | ---: | :---: | :---: | :---: | --- | --- | --- |
| `lantern-walk` | 1 | `231` | `0x00B5` | `4` / `1` | `1` / `192` | FM1, FM3, PSG1 | `E0 E4 ED EF F2 F7` | 2 FM voices (TL bit7 = 0) |
| `native-controls` | 2 | `358` | `0x0134` | `4` / `1` | `1` / `192` | FM1, FM3, PSG1 | `E0 E1 E4 E6 E7 E8 EC ED EF F0 F2 F7 F8 F9 FA` | 2 FM voices (TL bit7 = 0) |
| `voices-and-envelopes` | 3 | `368` | `0x013E` | `4` / `1` | `1` / `192` | FM1, FM3, PSG1 | `E0 E1 E4 E6 E7 E8 EC ED EF F0 F2 F4 F5 F7 F8 F9 FA` | 2 FM voices (TL bit7 on slots 2,3), 1 PSG env (`psg/001.bin`), 1 Mod env (`mod/001.bin`) |
| `dac-percussion` | 4 | `383` | `0x014D` | `4` / `1` | `1` / `192` | DAC, FM1, FM3, PSG1 | `E0 E1 E4 E6 E7 E8 EC ED EF F0 F2 F4 F5 F7 F8 F9 FA` | Same as above + 2 DAC samples (`0x81` kick 2947 B, `0x82` snare 1842 B, both `rate = 12`) |
| `signal-garden` | 6 | `424` | `0x015D` | `4` / `1` | `1` / `146` | FM1, FM2, FM3, PSG1 | `E0 E4 ED EF F2 F7 F8 F9` | 3 FM voices (TL bit7 = 0) |

**Total emitted flags across all 5 editable examples (17 opcodes):**
`E0, E1, E4, E6, E7, E8, EC, ED, EF, F0, F2, F4, F5, F7, F8, F9, FA`.

**Flags NOT emitted by any of the 5 editable examples:**
`E2, E3, E5, E9, EA, EB, EE, F1, F3, F6, FB, FC, FD, FE, FF 00..07`.

### 10.2 Verified Onset Service Frames and Register Values

Service frame numbers below are 0-based V-blank/presentation indices (exact for
both 60 Hz WAV rendering and NTSC VGM frame boundaries).

#### A. `lantern-walk` (`tempo = 192`: 1 tick per 4 service frames, total 40 FM key-ons, 15 PSG note starts)

- **FM1 (`chVal = 0`):**
  - Frame `0` (tick 0, C5): `A4/A0 = 0x2A84` (blk 5, fn `644`), `pan = 0xC0`, `TL[+0,+8,+4,+C] = (34, 8, 40, 8)`
  - Frame `48` (tick 12, E5): `0x2B2D` (blk 5, fn `813`)
  - Frame `96` (tick 24, G5): `0x2BC5` (blk 5, fn `965`)
  - Frame `192` (tick 48, E5): `0x2B2D` (blk 5, fn `813`)
  - Frame `240` (tick 60, D5): `0x2AD3` (blk 5, fn `723`)
  - Frame `288` (tick 72, C5): `0x2A84` (blk 5, fn `644`)
- **FM3 (`chVal = 2`):**
  - Frame `0` (tick 0, C3): `0x1A84` (blk 3, fn `644`), `TL = (32, 12, 40, 12)`
  - Frame `96` (tick 24, G3): `0x1BC5` (blk 3, fn `965`)
  - Frame `192` (tick 48, A2): `0x143C` (blk 2, fn `1084`)
  - Frame `288` (tick 72, E3): `0x1B2D` (blk 3, fn `813`)
- **PSG1 (`ch = 0`):**
  - Frame `240` (tick 60, C6): `period = 0x06B`, `att = 6` (`0x96`)
  - Frame `288` (tick 72, E6): `period = 0x055`, `att = 6` (`0x96`)
  - Frame `336` (tick 84, G6): `period = 0x047`, `att = 6` (`0x96`)
  - Next clip at frames `624, 672, 720` (ticks `156, 168, 180`).

#### B. `native-controls` (same notes/tempo as `lantern-walk`, adding `E0/E1/E6/E7/EC/ED/F0/FA`)

- **FM1 frame `0`:** `F0 01 01 01 04` steps on note start -> `0x2A85` (blk 5, fn `645`), then frames `1..6` trace `646, 645, 644, 643, 642, 643`.
- **FM1 frame `24` (tick 6, mid-note):** `E0 80 E7 03` writes `0xB4 = 0x80` (Left) with **no key-off/key-on**; vibrato continues unbroken; key-off at frame `36` (tick 9).
- **FM1 frame `108` (tick 27, mid-note):** `E4 64 E7 0F` runs with **no key-off/key-on** (TL unchanged here because voice TL bit 7 = 0).
- **FM1 frame `384` (tick 96, clip B):** `pan = 0x40` (Right); frame `480` (tick 120): `detune = +1`; frame `576` (tick 144): `ED 4C` (+12 semitones transpose).
- **PSG1 frames `240, 288, 336`:** `E1 01` shifts periods by `+1` (`0x06C, 0x056, 0x048`, slightly flatter); `EC 01` at tick 24 of clip raises attenuation `6 -> 7` (`0x97`) on frames `288` and `336`.

#### C. `voices-and-envelopes` (same notes/controls as `native-controls`, plus TL bit 7 and envelopes)

- **FM1 TL scaling (slots 2 and 3 have bit 7 set):**
  - Frame `0` (`E4 70` -> `volOff = 15`): `TL[+0,+8,+4,+C] = (34, 8, 55, 23)` (`40+15=55`, `8+15=23`).
  - Frame `108` (tick 27, `E4 64` -> `volOff = 27`, mid-note): `TL` updates live to `(34, 8, 67, 35)`.
- **FM3 TL scaling (`CARRY` + `E6 03` each 96-tick cycle):**
  - Cycle 1 (frame `0`, `E4 73` -> `volOff = 12`, then `E6 03` -> `volOff = 15`): `TL = (32, 12, 55, 27)`.
  - Cycle 2 (frame `384`, `volOff = 18`): `TL = (32, 12, 58, 30)`.
  - Cycle 3 (frame `768`, `volOff = 21`): `TL = (32, 12, 61, 33)`.
  - Cycle 4 (frame `1152`, `volOff = 24`): `TL = (32, 12, 64, 36)`.
- **FM1 modulation envelope (`mod/001.bin` = `[0,1,2,3,2,1,0,0x80]`) on clip B (frame `384`+):** loops 7-step positive pitch lift at 60 Hz.
- **PSG1 volume envelope (`psg/001.bin` = `[0,0,1,2,3,5,7,10,15,0x83]`):** starting at frame `240` (`volOff = 6`), emits `0x96, 0x96, 0x97, 0x98, 0x99, 0x9B, 0x9D, 0x9F` (frames `240..247`), then `0x9F` every frame through rest at frame `264`.

#### D. `dac-percussion` (identical tonal tracks to `voices-and-envelopes` + 40 DAC hits)

- **DAC hits (`48`-tick pattern repeated 8 times, ticks `0, 12, 24, 33, 36` per cycle):**
  - First 10 trigger service frames: `0` (kick `0x81`), `48` (snare `0x82`), `96` (kick), `132` (kick), `144` (snare), `192` (kick), `240` (snare), `288` (kick), `324` (kick), `336` (snare).
  - Each hit writes YM Port 0 `0x28 = 0x06`, `0x27 = 0x00`, ensures `0x2B = 0x80`, and streams raw unsigned 8-bit PCM to `0x2A` at `12,279.74 Hz` (`rate = 12`).

#### E. `signal-garden` (`tempo = 146`: non-integer ~2.327 frames/tick, 80 FM key-ons, 13 PSG starts)

- **FM1 (`chVal = 0`, `chime` `TL = (34, 8, 40, 8)`):**
  - Frame `0` (tick 0, C4): `0x2284` (blk 4, fn `644`)
  - Frame `13` (tick 6, F4): `0x235C` (blk 4, fn `860`)
  - Frame `27` (tick 12, A4): `0x243C` (blk 4, fn `1084`)
  - Frame `48` (tick 21, C5): `0x2A84` (blk 5, fn `644`)
  - Frame `55` (tick 24, D5): `0x2AD3` (blk 5, fn `723`)
- **FM2 (`chVal = 1`, `root` `TL = (32, 12, 40, 12)`):**
  - Frame `55` (tick 24, D2): `0x12D3` (blk 2, fn `723`)
- **FM3 (`chVal = 2`, `tap` `TL = (15, 32, 37, 38)`):**
  - Frame `55` (tick 24, A#1): `0x0C7C` (blk 1, fn `1148`)
  - Frame `76` (tick 33, G#3): `0x1BFF` (blk 3, fn `1023`)
- **PSG1 (`ch = 0`, `volume = 66` -> `att = 7`, `0x97`):**
  - Frame `97` (tick 42, A5): `period = 0x07F`, `att = 7`
  - Frame `128` (tick 55, F5): `period = 0x0A0`, `att = 7`
  - Frame `153` (tick 66, D5): `period = 0x0BE`, `att = 7`

---

## 11. Conformance Verification Tooling

An independent MIT-licensed black-box oracle and synthetic stimulus generator
is provided alongside this specification in `oracle.py` (see `README.md` for
usage). It implements this specification without any Deck or OpenGGF code and
cross-checks frame-indexed YM2612 key-ons, key-offs, frequency writes, pan
writes, TL writes, SSG-EG writes, DAC trigger frames, and SN76489 PSG writes
against VGM exports produced by the Deck headless CLI.

The following pass the register comparisons above
- All **5 public editable examples** (`lantern-walk`, `native-controls`,
  `voices-and-envelopes`, `dac-percussion`, `signal-garden`).
- The **native Evening clock example**, including its non-zero bank base,
  external voice bank and loop.
- All **4 jukebox fixtures** in [the test guide](../tests/fixtures/README.md).
- **7 synthetic edge-case fixtures** (`gen-stimuli`) covering
  1. `tempo = 0`, duration reuse, bare-duration re-attack ignoring transpose,
     `E7` hold, FM/PSG detune sign, and PSG3 `F3` noise on/off.
  2. `dividingTiming = 0` with `tempo = 0` (exact 256-frame duration wrap).
  3. `dividingTiming = 0` with `tempo = 128` (delay-frame 8-bit wrap expiring
     on frame 1, followed by 511-frame duration).
  4. `E8` FM note fill, `FB` additive transpose, `FF 05` SSG-EG writes, and
     `FF 06` FM volume envelope scaling.
  5. `E0` low-6-bit AMS/FMS retention, `E5` two-byte FM volume, `F0`
     zero-rate (`256`) wrap, `FF 00` mid-song tempo change, and `F1`
     modulation envelope with negative signed bytes (`0xFE`).
  6. SSG-EG retention on `EF` and single-update repeated attacks.
  7. Ending an FM level envelope on an attack and on a held note.
