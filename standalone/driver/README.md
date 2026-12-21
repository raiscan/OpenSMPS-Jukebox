<!-- SPDX-License-Identifier: MIT -->
# OpenSMPS Z80 player

An independently written Mega Drive Z80 music driver for the S3K dialect of
SMPS Z80 Type 2 music that OpenSMPS-Deck exports. It runs from an
8192-byte Z80 RAM image and follows the host contract in
[host.md](../spec/host.md) and the format in [music.md](../spec/music.md).
The image identifies itself as `OpenSMPS Z80 r7` at `0010h`.

It was written from those two documents, public YM2612, SN76489 and Z80
documentation, and black-box runs of the spec oracle. No other driver's
code, data or tables were used. The FM F-number and PSG period tables are
the interface values listed in music.md 5.2 and 5.3.

## Build

```sh
cd standalone/driver
./build.sh            # writes build/opensmps.bin (8192 bytes) and build/opensmps.lst
```

`build.sh` picks `../../build_tools/<platform>/` and runs

```sh
asl -cpu z80 -q -U -gnuerrors -L -olist build/opensmps.lst -o build/opensmps.p opensmps.asm
p2bin -p=0 build/opensmps.p build/opensmps.bin
```

then checks that the image is exactly 8192 bytes. Builds are reproducible.

## Memory map

| Range | Use |
| --- | --- |
| `0000h`–`00BFh` | Vectors (`PcmFeed` at `0020h`, `PcmSlot` at `0030h`, `Irq` at `0038h`), `KeyCodes`, quarter-frame divider (`CalcQuarterFrame`), `cfTie`/`cfNone`/`cfSkip1`, `SetError`, `ClampFMVol`, `cfSetKey`/`cfKeyAdd` |
| `00C0h`–`00FFh` | Coordination flag dispatch table (2-byte pointers for `E0h`–`FFh`) |
| `0100h`–`01A7h` | Page-aligned PSG period table (84 words) |
| `01A8h`–`18FFh` | Resident code, `ClockSteps` (57 low bytes + `StepSize`), PCM and 4-bit DPCM streaming loops (`CodeEnd = 18FCh`, 4 bytes spare) |
| `1900h`–`19FFh` | Boot initialisation (`Init`, `Preload`, `InitChips`), then `DPCM_HI` (256-byte high-nibble step table) |
| `1A00h`–`1AFFh` | `DPCM_LO` (256-byte low-nibble step table, built at boot) |
| `1B00h`–`1BFFh` | Boot table builder (`BuildRates`), then the page-aligned 256-byte decoded PCM ring (`PCM_CACHE`) |
| `1C00h`–`1CBFh` | Page-aligned FM pitch table (`FMNoteTable`, 96 words) |
| `1CC0h`–`1D3Bh` | `CatchUp`, `DpcmCatchUp`, `WriteYM0`/`WriteYM1`, `AlgoCarriers`, `cfUnsupported`, `CmdStop`/`SilenceStatus` (1 byte spare before `1D3Dh`) |
| `1D3Dh`–`1F85h` | Nine track records of 65 bytes each (mutually exclusive FM/PSG fields aliased) |
| `1F86h`–`1FA7h` | Globals, streaming state (`DacDpcm`, `DacAcc`, `DacEnd`) and bank shadow (`CurBank`) |
| `1FA8h`–`1FB5h` | `QuarterFrameBytes` fast-rate cache (`01h`–`0Eh`) |
| `1FB6h`–`1FEFh` | Stack from `1FF0h` down (58 bytes; static worst-case call+IRQ depth is 28 bytes — 30 bytes spare — and measured peak including fades is 22 bytes; assembly fails if work RAM passes `1FBEh`) |
| `1FF0h`–`1FFFh` | Mailbox and telemetry (host.md) |

Keep the image in writable Z80 RAM. `PcmSlot` and `PcmFeed` switch between
a return and a short service routine, `PcmDispatch` selects the pacing path
and the streaming loops patch their waits, `MapDispatch` (four-way
fast/slow PCM and DPCM entry), `Prefetch`/`Full`, `DpcmFullBranch` and
tick comparisons. `SetVoiceTable` patches `FMLoadVoice` with the song's
voice table pointer (or `RET` when there are no voices) so `25 × id`
computes in 102 clocks for any voice ID `00h`–`7Fh` with no voice cache in
RAM. `SetDivider` patches `ParseSetDur` between `ld (ix+TR_DUR),a` and
`jp ParseMulDur` so divider 1 has zero branch overhead. The interrupt
handler counts ticks without touching the YM address latch or the ring.

**Reload the whole image before a hardware reset.** The 68000 front end
already does this for each selection. During the eight quiet frames `Init`
runs from `1900h`, calls `InitChips` and `Preload`, and tail-jumps to
`BuildRates` in `1B00h`. `BuildRates` populates `QuarterFrameBytes` for
rates `01h`–`0Eh` (slower rates compute on demand with `CalcQuarterFrame`),
builds the two page-aligned 256-byte DPCM step tables (`DPCM_HI` at
`1900h` and `DPCM_LO` at `1A00h`, overwriting the boot routines in
`1900h`–`19FFh`), enables interrupts and jumps to `MainLoop`. The first
sample transfer can then overwrite `BuildRates` itself in `1B00h`–`1BFFh`.
An ordinary stop and play in the same region needs no reset.

## Host protocol

- **Boot.** Clears work RAM, initialises both chips (LFO off, timers off,
  `B4`–`B6` = `C0` on both parts, every key off, `80`–`8F` = `FF`, TL = `7F`,
  DAC off, PSG silent), then preloads voices, builds the rate table and
  enables interrupts.
- **Preload.** If `1FF3` holds a window address (bit 15 set), the driver
  selects the music bank and, for header FM entries FM1..FM5, follows leading
  coordination flags (at most 16, through `F6` jumps and `F8` calls) to the
  first `EF id` with `id < 80h` and uploads that voice. This runs before the play
  command, so update 0 does not upload those voices (the `EF` is skipped as
  "same voice"). If `1FF3` or `1FF2` changes before the play command, the
  preload is discarded.
- **`01` play.** Taken as soon as it is seen (the idle loop polls `1FF0`).
  Loads the song and runs update 0 at once; update 1 runs on the next
  V-blank. A fresh image is not silenced or cleared again. A second play on
  the same image silences the chips and reloads.
- **`E1` fade.** 72 steps of 3 updates. Each step adds 1 to the TL of the
  algorithm's output operators (0.75 dB); PSG attenuation rises one step
  (2 dB) every 4 fade steps. The DAC stops at step 24. After 216 updates the
  chips are silenced and the status becomes `05`.
- **Commands during PCM.** The DAC loop only watches for V-blanks, so a
  fade or stop sent while a sample plays is taken at the next V-blank.
- **`FF` stop.** Silences everything at once and sets status `04`.
- **NTSC/PAL.** One update per V-blank. On PAL, every fifth V-blank runs
  two updates; the first double is the fifth V-blank after play
  (updates 5 and 6).
- **Telemetry.** `1FFB` status `00` idle, `01` playing, `02` fading,
  `03` ended (every track stopped), `04` stopped, `05` faded. `1FFC` updates
  run, `1FFD` V-blanks seen, `1FFE` V-blanks serviced late, `1FFF` sticky
  errors: `01` unsupported flag or option, `02` call stack overflow or
  underflow, `04` more than 250 flags without a note, `08` header with more
  than 6 FM/DAC or 3 PSG entries (the extra entries are ignored). Errors
  `02` and `04` stop the track; for `01` see the flag table.

The V-blank handler only counts ticks; the main loop runs one update per
counted tick, so a long update is never lost, only late (`1FFE`).

## Supported music

**Header.** Base-zero song (offsets relative to the header in the music
bank); voice table pointer 0 means no voices. FM entries: slot 0 is the DAC
(FM6), then FM1..FM5 on key codes 0, 1, 2, 4, 5. Up to 3 PSG entries
(`80`, `A0`, `C0`), each with key, volume, modulation and envelope bytes.
Dividing timing and tempo use the S3K overflow tempo including tempo 0 and
divider 0.

**Notes.** `80` rest, `81`–`DF` notes, bare duration bytes (re-attack),
duration reuse, `E7` ties, note fill (`E8`), transpose (`ED`, `FB`), detune,
FM block wrap and the 84-entry PSG period table. DAC notes `81`… select
six-byte records in the DAC directory; `80` on the DAC lets a playing sample
continue. Every DAC note used must have a record (no bounds check).

**Coordination flags** (preflight list):

| Flag | Driver behaviour |
| --- | --- |
| `E0` | Pan/AMS/FMS on FM and DAC (`B6` part II) |
| `E1` | Detune |
| `E2 xx` | Consumed, no effect (`E2 FF` restore is not supported) |
| `E3` | Stop track |
| `E4` `E5` `E6` | Volume. FM TLs are rewritten at once; `E4` on PSG applies at the next volume write |
| `E7` | Tie |
| `E8` | Note fill |
| `E9`, `FF 07` | Consumed, no effect (spindash counter is always 0) |
| `EA` | DAC hit from any track |
| `EC` | PSG volume step (decrements the envelope position) |
| `ED`, `FB` | Transpose |
| `EE reg val` | Raw write to the track's YM part |
| `EF id` | FM voice `id < 80h`; PSG volume envelope (a bit-7 id consumes a second byte) |
| `F0`, `FA` | Custom modulation and its disable |
| `F1`, `F4` | Modulation envelopes (0 clears) |
| `F2` | Track end |
| `F3` | PSG noise control as music.md describes (meant for PSG3); no effect on FM |
| `F5` | PSG volume envelope (0 clears the level) |
| `F6`, `F7`, `F8`, `F9` | Jump, counted loop (index `& 7`), call (depth 4), return |
| `FD xx` | `xx ≠ 01` has no effect |
| `FF 00`, `FF 04`, `FF 05`, `FF 06` | Tempo, divider, SSG-EG, FM volume envelope |
| `FF 01`, `FF 02`, `FF 03` | Operands consumed, no effect (Deck stubs) |
| `EF id ≥ 80h` on FM | Bank byte consumed, error `01`, track continues |
| `EB`, `FC`, `FD 01`, `FE`, `FF 08`+ | Error `01` and the track stops |

**Assets.** PSG volume envelopes (also used by `FF 06`) and modulation
envelopes through 1-based directories; envelope commands `80`–`84` as in
music.md 9.2. DAC samples are either unsigned 8-bit PCM (directory
address bit 15 set: `8000h`–`FFFFh`) or 4-bit DPCM (bit 15 clear:
`0000h`–`7FFFh`, mapped at `address | 8000h`; see [dpcm.md](../spec/dpcm.md)),
each contained in one bank. The rate byte gives `297 + 26 × (rate − 1)`
cycles per two samples (rate 0 = 256), the target interval for both
formats. Actual pitch depends on cartridge waits, interrupts and how
much work each track does.

## Semantics checked against the oracle

These follow music.md and were confirmed with oracle probes:

- PSG attack applies only a plain `env[0]` and restores the attack level. A
  tie steps the envelope. With no envelope the level is not added.
  `F5 00` and PSG `EF 00` clear the level.
- A PSG volume sum of `20h` or more writes a byte that lands in another
  SN76489 register, as on the original driver. The driver then forgets its
  cached PSG state.
- A PSG period of `800h` or more latches another register; caches are
  dropped the same way.
- A modulation envelope parked on `81`/`83` aborts the attack (FM: key off
  only, PSG: no write) and freezes the frequency. FM hold stays for the track.
- `F0` counters reload on an attack unless the previous note byte was a rest.
  `F1`/`F4` restart the envelope; 0 also clears the accumulator.
- `FF 06` restarts its level and position and rewrites TLs. After a re-attack
  the level returns to 0 in the same update, after key-on. `84 xx` skips.
- An FM rest keys off even after `E7` and keeps the `FF 06` position.
- `EA` does not key off FM6. `A4` writes are masked to `3Fh`.

## Differences from Deck's write stream

The tests compare key events and effective chip state at update boundaries.
The raw write stream differs in a few places.

- The player can skip unchanged frequency, volume and pan writes. When a
  patch change is followed immediately by an absolute level or pan, the
  player uploads the voice with those settings already applied.
- `EF` with the voice already in the channel is skipped, including its four
  maximum-release writes. If the previous note is already releasing when such
  an `EF` runs, Deck shortens its tail for about 1 ms and this driver does
  not. `EE` makes every FM channel forget its voice and frequency, so later
  writes are not skipped.
- When changing voices on a channel that's still keyed on, the new
  release rates will be in place before key-off. The player omits the
  four temporary maximum-release writes in this case. After a rest,
  note fill or direct YM write it sends all four. Chip writes within a
  frame can be audible, particularly during a change of instrument.
- A fresh image is not cleared or silenced again on play.
- The DAC clock runs in software. Music commands can delay a write or the
  first byte of a new hit, even when every sample byte arrives in order.
  A DAC track retrigger can leave only a short attack of the first drum,
  particularly on PAL's double updates. Simultaneous `EA` commands on
  different parts can still replace one another before the first byte.

## Undefined input

- Reading past the end of an envelope (for example a tie after `EC` at
  position 0, or after switching envelopes) reads the following bytes in ROM.
  The oracle stops at the end of its data instead.
- DAC notes without a record, songs or assets that cross a bank boundary
  (except samples, each in its own bank), and `E4`/`E5`/`E6` before the
  first `EF` on a track.

## Timing

A full voice upload needs 30 YM writes. At boot the player prepares the
first voices. During play it combines adjacent volume and pan commands
with a patch upload. The four attack rate and key scale bytes often
match between instruments. Compare them in stored slot order and write
from the first difference onwards. The old address stays valid because
we're reading from the same music bank. `EE` invalidates it on every FM
channel. With four matching rates and a keyed channel, 22 writes suffice.

`ParseFM` and `ParsePSG` read common clip settings directly. At the first
unrecognised command they resume the full decoder with the remaining
flag budget. On PSG a one-tick note at divider 1 can reuse the previous
attack when its local settings match byte for byte. The pitch can still
change. A sustain, tie, fade, modulation, divider change or invalid cache
forces a fresh decode. A repeated `F3` still has to restart the noise
shift register. PSG3 can clock it even with the tone turned down.

For a run of four operator writes the Z80 spends a known number of
clocks between stores. Even with no cartridge waits, the release loop
leaves 94 clocks from one data byte to the next. `FMWrite4Ops` allows
at least 90. `FMWriteOp` takes 66 clocks, plus 17 for the call and
7 to change the register number. Inlining the call would make that
path too fast. Even the load via B on the key-off path contributes to
the 91 clocks after a DAC write. For the timing background,
see [Kabuto's hardware notes](https://plutiedev.com/mirror/kabuto-hardware-notes).
The [CPU test](../tests/chip_trace.c) checks for at least 90 clocks
between data writes, 38 from an operator write to a new register select
and 14 from a select to its data. These are test margins.

Consecutive `E1` flags set the same detune field before a single note.
We use the last value and count each flag towards the parser limit.
Long runs still give the DAC a turn every eight flags.

### Playing PCM while reading the music

There is only one cartridge window. During `DacRun` it points at the sample.
While sequencing, it usually points at the music. Switching banks for
every DAC byte would leave very little time to play it.

In r5 a one-second note could last almost exactly a second and still
sound out of tune. A chord held up the sample during the track walk,
then the player ran fast to make up for it. Correcting once per frame
left that pitch change in the recording.

**r7 combines native 4-bit DPCM on the fetch side with smoother DAC
pacing.** Two consecutive 256-byte page-aligned tables (`DPCM_HI` at
`1900h` for `Step[x >> 4]` and `DPCM_LO` at `1A00h` for `Step[x & 0Fh]`)
decode each ROM byte into two unsigned 8-bit samples directly into
`PCM_CACHE` (`1B00h`–`1BFFh`) in `69 + W` Z80 clocks (`34.5 + W/2`
clocks per sample) in the streaming loop, keeping the running
accumulator in `A'` and switching tables with `inc h` / `dec h`. Because
`PCM_CACHE` holds decoded 8-bit bytes for both formats, all send-side
paths (`PcmPaced`, `PcmBurst*`, `PcmFeed`/`FeedByte`, `PcmHead*`,
`DacDrain` and `SlowWrite`) remain completely shared and unchanged, and
the address trace tags both decoded ring bytes with their source DPCM
ROM byte. The running accumulator resets to `80h` on every trigger and
in `DacPrime` (without writing `80h`), so retriggers, PAL double hits,
fades and `FADE_DAC_CUT` behave identically for PCM and DPCM.

**The clock runs in scanlines.** Use the [224-line video mode and
free-running counter](../spec/host.md) the jukebox sets up. Each line
takes 228 Z80 clocks in both regions. A sample interval is
`(271 + 26 × rate) / 2` clocks. In 256ths of a line that comes to
`round((271 + 26 × rate) × 32 / 57)`. Every 57 rates add exactly 832
units. In r7 we store the 57 low bytes in `ClockSteps` and compute the
high byte in `StepSize` (which increments at remainders 8, 25 and 43),
making room for `PcmFeed` and the DPCM read-ahead without shrinking the
ring buffer.

- At rates `0A` to `1A`, both formats use the wait between writes for
  extra read-ahead: PCM fetches seven bytes per pair (+5 net), and DPCM
  decodes up to four ROM bytes (eight samples, +6 net) via `DpcmLong`
  (with a 1-decode `.top` top-up when 4–7 spaces remain) and uses
  `DpcmCatchUp` when three or more lines behind so heavy patch bursts
  recover promptly. Both `DacCheck` and `DpcmTail` guard against
  wrapping a full ring onto the read cursor before copying the final
  remainder.

- `HL'` holds the next deadline, with the line in H and the fraction
  in L. `DE'` holds the interval. Each byte advances the same deadline
  whether the sequencer or the streaming loop sent it. Subtract H from
  V in eight bits. Values 0 to 191 mean due or late. The other 64
  values cover an early read, including the jump backwards in blanking.
  Move the deadline back by six lines on NTSC (234 to 229) or 57 on
  PAL (258 to 202 before truncation). The ordinary wrap at 256 needs
  no adjustment.
- `DacRun` keeps the sample bank mapped between interrupts. E writes
  the ring and `C'` reads it. Both wrap within the page. The player
  fetches two bytes per pair of writes. With six or more free places it
  also fetches one extra byte at rates `01` to `09`, or five at `0A`
  to `1A`. The four extra reads use time we used to spend waiting.
  `InitClock` shortens the first wait and sets a matching delay for a
  full queue. The two targets of `Prefetch` must share a page.
- After a pair there's room for at least one more byte and a sentinel.
  When fewer than seven bytes remain in ROM, `DacCheck` adds that count
  to the queue length. A carry means a bulk copy would wrap the write
  cursor onto the read cursor. There must still be at least two bytes
  to read, so play another pair with no extra reads and check again.
  Once they fit, fetch the exact remainder and drain the queue. The
  sample can end on the last byte of a bank.
- The fast loop checks V after the second byte. If behind, skip the
  second wait. If ahead, stretch it slightly. At rates `01` to `09`,
  three or more lines late, `CatchUp` sends a third byte and, if the
  fetch count permits, reads two more and sends a fourth. At rates
  `1B` through `FF`, then `00`, there is time to check each byte.
  `SlowPoll` checks for an interrupt and bounds the wait to 60 attempts.
- The interrupt counts a tick and changes the branch at the end of a
  pair to return control to the sequencer. `MapStream` rechecks the
  tick after switching banks in case the interrupt already happened.
  `DacBreak` saves the fetch address, remaining length and end of the
  queue. The queued samples are now available during the track walk.
- Put `rst PcmSlot` **between complete YM writes**. It reselects
  register `2A` and can overwrite the address latch. Treat AF as dead
  at each slot. The slot leaves the alternate AF alone. The parser
  keeps its flag budget in I (interrupt mode 1). With PCM off the slot
  costs 21 clocks including the return. Otherwise `PcmPaced` takes a
  snapshot of V and sends queued bytes due at that instant. The loop
  in `PcmBurst` takes 90 clocks between data writes. At rates `01` to
  `09`, `SetPace` limits each slot to three bytes, or two if there
  are fewer than 64 bytes left after the second. Otherwise the first
  patches of a big chord can empty the buffer while the Z80 still
  needs the music bank to play the other parts.
- `PcmFeed` at `20h` fills the gaps between ordinary `PcmSlot` calls at
  `30h`. During FM and PSG sustains, envelope reads and modulation setup
  it can send one due byte. The regular slot still checks for the V
  counter jumping backwards and handles bursts. Keep a regular slot on
  either side of these short jobs. `PcmFeed` stays off at rates `01`
  to `09` and during the first of two pending hits. Both entry points
  must be disarmed when the queue runs dry or another hit replaces it.
- A second drum can arrive before the first has played a single byte,
  particularly on a PAL double update. `DacRetrigger` detects this and
  calls `DacPrime` to queue roughly an eighth of a frame of the first
  drum, up to 61 bytes or the end of the sample. The track walk plays
  from that queue at the outgoing rate. `HeadDelay` preserves the rate
  for any remainder before the next hit begins. Holds and rests leave
  the running sample alone.

The DAC has no hardware sample timer. Individual writes can still be
late, the buffer can run dry and a new drum cuts off the previous one.
The [load sweep](../tests/RESULTS.md) checks byte order, short-term
pitch stability and whether the rest of the music kept up.

## Tests

Tools in `tools/` (Python 3 and a C compiler):

- `zsim.c`, `z80.c`: a cycle-counted Z80 with the sound bus, mailbox and
  V-blank model. It writes a log and a VGM, and can profile cycles by
  address, dump RAM each V-blank and time each update.
- `diffcheck.py`: builds a test ROM, runs the image in zsim and the spec
  oracle on the same song, and compares key-ons (with frequency, pan and TLs),
  key-offs, DAC starts, and frequency, pan, TL, SSG-EG and PSG register state
  per update. `--pal` runs PAL and numbers by update.
- `fuzz.py`: random songs over the supported subset (groups listed in
  `--help`), checked with `diffcheck`.

```sh
work=$(mktemp -d)
python3 ../spec/oracle.py gen-stimuli "$work/stim"
python3 tools/diffcheck.py "$work"/stim/*.smps.json
python3 tools/diffcheck.py --pal "$work"/stim/*.smps.json
python3 tools/fuzz.py --seeds 0:300
python3 tools/fuzz.py --seeds 0:300 --pal
python3 tools/fuzz.py --seeds 0:300 \
  --groups pan,detune,vol,fill,key,mod,modenv,voice,fmenv,ssg,psgenv,noise,ea,tempo,div,misc,tie,loops,calls,dac,fm,psg
python3 tools/fuzz.py --seeds 0:300 --frames 4000
```

Use `--keep DIR` to keep the trace for a specific seed, e.g.
`--seeds 9:10 --keep "$work/seed9"`. This can use several gigabytes for a
full run. By default the fuzzer discards each trace after comparing it.

See [test results](../tests/RESULTS.md) for the runs on this revision.
The oracle's trace does not include `EE` writes, so `EE` is not fuzzed.
