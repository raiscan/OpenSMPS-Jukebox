# How this player was made

The aim was to play the music OpenSMPS-Deck already exports on a Mega Drive,
with a driver we could supply as source. A .smps.zip is the boundary between
the projects. The new driver doesn't load OpenGGF, any game driver or a
recording of chip writes.

## Reference work

Gemini 4 Neon examined the public Deck examples, their compiled packages and
the chip writes in their VGM exports. It also checked format questions against
the pinned OpenGGF Java player. The resulting [format notes](spec/music.md)
distinguish observations from predictions. The [reference tool](spec/oracle.py)
lets us check those predictions against Deck and bring new examples into the
comparison. The tool runs on the development machine and isn't used to make
the ROM.

The reference comparison used the [OpenSMPS-Deck examples](https://github.com/raiscan/open-smps-deck/tree/3fd55b5f0b1b50423443b7881a9a36dde90329e2/examples)
and the [OpenGGF audio snapshot](https://github.com/OpenGGF/OpenGGF/tree/f3175b2225ad3b15be40d9075a7bb6a4dbeae4ca).
OpenGGF has its own [licence and notices](https://github.com/OpenGGF/OpenGGF/blob/f3175b2225ad3b15be40d9075a7bb6a4dbeae4ca/NOTICE.md).

## Implementation

Claude Opus 5.5 wrote the Z80 player in a separate session. Its inputs were
the music format, the [new host interface](spec/host.md), the assembly tools,
chip information and synthetic tests. It was instructed to work without the
Java implementation, commercial driver sources, game ROMs, disassemblies or
another sound driver's code. The player has its own memory layout, track
records, scheduling and interaction with the 68000.

A separate Opus session wrote the [test songs](tests/fixtures/README.md).
OpenAI Codex GPT-6.3 Astra integrated the 68000 front end, wrote the package
reader, cartridge layout, score generator and cross-checks, and ran the
resulting cartridges in emulators. Timing and chip behaviour from the
tests went back to the implementer. Astra then used the new assembly and
the timing traces to shorten the track walk, combine patch and volume
writes, adjust drum timing and avoid duplicate writes during fades.
Private music used for listening tests is excluded from this repository.

This was a separation of tasks and inputs by instruction. The sessions
shared a filesystem. This record describes our process and its limits.
There was no independently supervised clean room or legal audit.

## Measuring the drums

The first build kept time by advancing the sample pointer when the Z80
was busy with a new chord. The start of each drum could be on the right
frame even when quite a bit of the sound in between had disappeared.

Astra added a trace that follows individual bytes from cartridge reads
to YM2612 writes, then rewrote the sample player to read ahead and serve
the DAC between music operations. Gemini 4 Neon worked on the FM and PSG
paths in the new assembly. We checked the changes against the same music
and timed deliberate overloads. The [results](tests/RESULTS.md) include
where that still goes wrong.

In r4 the one-tick chord test still had nine late drum starts on PAL.
Astra profiled the two music updates that share every fifth V-blank.
The first drum was taking time away from the second chord. In r5 the
Z80 queues that first attack and feeds it to the DAC between instrument
writes. The player also prepares voice addresses and sample clocks at
boot and reuses unchanged operator and PSG settings. We kept the original
18 tests and added four variations, a count of actual noise restarts
and a way to vary the cost of cartridge reads. The [r5 results](tests/RESULTS.md#two-chords-in-one-pal-frame)
include the first late hit under the extra load.

A pitched sample then exposed a different problem. The note wavered
even when every byte arrived in order. In r6 we timed a synthetic sine
wave both alone and under changing chords. We replaced the frame-by-frame
speed correction with deadlines based on the VDP line counter. The two
CPU harnesses now supply the counter, and the [PCM test](tests/pcm.py)
checks how much a short part of the note can stretch or shrink.

We heard a rough edge on a cymbal wash. The timing of individual
writes varied even where the pitch test passed. For r7 Astra worked
from our r6 source, cartridge output and a new test of the intervals
between writes. We kept the same synthetic input on both sides of the
comparison. We changed when OpenSMPS can serve a byte and how far it
reads ahead, without using the implementation of another driver.
The [r7 results](tests/RESULTS.md#the-space-between-two-samples) include
the cases where the worst gap grew.

For a separate comparison we ran the same synthetic songs through the
existing jukebox exporter with a locally supplied game ROM. The
[emulator probe](tests/log_ports.c) observes sound writes and their times.
It doesn't inspect the game's implementation. That test is optional.
Neither the ROM, its driver, the comparison cartridges nor any recorded
game data are inputs to the standalone build.

## What goes into a build

- The 68000 front end, font and note icons come from this repository.
  The existing front end and the history of its tools are described in the
  [repository credits](../README.md#credits).
- The standalone build uses AS and p2bin as tools. It assembles the
  independent branch of `jukebox.asm` in a temporary directory containing
  the two graphics files. The legacy macro file isn't an input.
- The Z80 image comes from [opensmps.asm](driver/opensmps.asm).
- The music banks, instruments, envelopes, samples and screen titles come
  from the selected songs. The note view is calculated from their streams.
- The program's licence notice is included after the Z80 image.
  The package source JSON, VGM reference, tools and emulator are absent.

The [MIT licence](LICENSE) covers the new code and original fixtures.
A package can already contain material taken from a game. The absence of
a game ROM at build time tells you nothing about the provenance of those
assets.
