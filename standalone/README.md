# OpenSMPS on the Mega Drive

Can we play a song from OpenSMPS-Deck without having to bring Sonic & Knuckles
along for the ride?

The little test below uses the jukebox's 68000 front end and our own Z80
music driver. It plays a four-bar loop in A minor. There are five FM parts,
two PSG parts, hi-hats on the noise channel and two drum samples. The kick
is a sine wave that drops in pitch very quickly. The snare started life as
a bit of noise.

## Play it

From the root of this repository, with Python 3.10 or newer and the supplied
AS tools for your platform, run

```sh
python3 -m standalone.build --autoplay 1 --passes 24 -o groove.bin standalone/tests/fixtures/groove-loop.native.smps.json
```

Open `groove.bin` in a Mega Drive emulator. That's the complete cartridge.
You don't need a copy of a game, a Java installation or a separate set of
instruments. Give each build a new output filename.

- **Start** goes back to the song list. The song keeps playing.
- **Up / Down** chooses a song. In the note view it plays the next or
  previous song straight away.
- **A / C** starts the selected song again. **B** stops it.
- **Left** fades out and returns to the song list.

The coloured notes are a score the 68000 scrolls past the playhead. Their
height tells you the pitch. The drums and the noise channel are at the bottom.
The Z80 reads the music separately and drives the YM2612 and SN76489. You can
change the score without changing a single note you hear.

`--passes` controls how much of a looping song to draw. Here we've given
the display 24 passes (just over three minutes). The music keeps looping
after the display runs out. Leave out `--autoplay 1` to start on the song
list. The first song is number 1.

## Try your own song

In [OpenSMPS-Deck](https://github.com/raiscan/open-smps-deck) export an
**SMPS package**. You can also use **Portable SMPS package** if all the
data is in the file. This includes a separate FM bank stored in the same
package. The player needs the actual instruments, envelopes and PCM.
A portable package that asks you for stock assets won't work.

```sh
python3 -m standalone.build -o my-jukebox.bin first.smps.zip second.smps.zip
```

You can mix packages with native v5 projects. For an editable arrangement,
point `--deck` at the headless JAR. That step uses Deck to compile the
music, then the builder reads the same package you'd get from the export
dialog. For example, to make the test cartridge with the tuning exercise
last, run

```sh
DECK=/path/to/opensmpsdeck-headless-0.1.0-SNAPSHOT.jar
SONGS=standalone/tests/fixtures
python3 -m standalone.build --deck "$DECK" --autoplay 1 --passes 24 \
    -o test-songs.bin "$SONGS/groove-loop.native.smps.json" \
    "$SONGS/expressive-lead.smps.json" "$SONGS/groove-loop.smps.json" \
    "$SONGS/calibration-a4.smps.json"
```

If you hear the same A over and over again on the last song, that's the
idea. It takes each of the five FM channels and three PSG channels in turn,
then checks the left and right speakers and steps down the volume.

## What fits?

This is an experimental **music** player for the S3K dialect of SMPS Z80
Type 2. It has its own layout in RAM and its own commands for starting,
stopping and fading music. The existing [S&K export](../Jukebox/README.md)
still uses its original interface.

| Part | What the builder accepts |
| --- | --- |
| Music | Deck S3K packages (schemas 1–3), self-contained v5 native projects and embedded schema 4 S3K packages with no missing assets |
| Channels | FM1–5, a single DAC stream on FM6 and PSG1–3. Using noise takes PSG3 |
| FM | 25-byte patches, pan, levels, transposition, detune, slurs, note fill, modulation and SSG-EG writes |
| PSG | Tone, noise, volume and pitch envelopes |
| Timing | The overflow tempo counter, tempo and divider changes, counted loops, jumps and calls up to four deep |
| PCM / DPCM | Unsigned 8-bit PCM or 4-bit DPCM (`--dpcm exact\|all\|off`, default `exact`), up to 32 KiB per sample. A new hit replaces the previous one |
| Space | 32 KiB per song including its patches and directories, separate sample banks and a 4 MiB ceiling for the complete cartridge |
| Display | Up to 65,535 updates and 65,535 events per score. Reduce `--passes` for a very long loop |

The packer follows the actual branches in the music. A phrase can even
start **before** a native song header, as it does in Deck's *Evening clock*.
Only the header and affected addresses move. Ordinary zero-based Deck
banks go in unchanged. Unsupported flags, missing instruments and invalid
branches fail the build with the song name. Game sound effects, channel
stealing, FM3 special mode and cross-song patch references are outside
this build.

The Z80 has to play the drums and sequence the rest of the band at the
same time. It reads ahead into a small buffer so it can keep feeding the
DAC even while the cartridge window is showing the music bank. To
keep the pitch steady during a big chord the Z80 checks the video chip's
line counter as it plays. You can hear the difference most easily on a
long pitched sample. With a cymbal, listen for a rough patch in the
wash as the chord comes in. It's worth checking the end of the sample
too. Once it runs out, the driver has no more cymbal to play.

On PAL, every fifth frame has two music updates.
If both call for a drum, the Z80 can play the first attack while it sets
up the next chord.
You can still interrupt a drum by playing another one, and changing lots
of instruments together can push a note late. See the
[timing results and limits](tests/RESULTS.md) before designing a song
around the busiest cases. We've tested in emulators. We haven't tested
this on a physical Mega Drive.

## Where's the driver?

[opensmps.asm](driver/opensmps.asm) is the Z80 program. To build just its
8 KiB RAM image, use `python3 -m standalone.assemble opensmps.bin`.
Both commands take `--tools DIR` if your AS assembler and `p2bin` are in
another directory.

The [host interface](spec/host.md) gives the addresses and byte order.
The [music specification](spec/music.md) describes the broader format,
including commands outside the current player. The
[tests](tests/README.md) explain how to compare the two players and
[check a cartridge in an emulator](tests/README.md#run-the-whole-cartridge).

## What can I share?

The new player, builder and original test songs are under the
[MIT licence](LICENSE). The builder includes the software notice in the
cartridge. A song, an FM patch or a sample can have a different owner.
Check those separately before sharing a build, even if you wrote the tune
yourself. A package that declares game-derived assets triggers a warning.
An unmarked package is no guarantee of clearance.

For the development history and the boundaries between the reference
player, the new code and the tests, see [Provenance](PROVENANCE.md).
