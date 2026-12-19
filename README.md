# OpenSMPS Jukebox

## Try the OpenSMPS Z80 player

You can build a complete Mega Drive ROM here without a game cartridge.
The demo has five FM parts, two PSG melodies, noise hi-hats and a pair
of synthesised drums, all playing on a new Z80 music driver.

```sh
python3 -m standalone.build --autoplay 1 --passes 24 -o groove.bin standalone/tests/fixtures/groove-loop.native.smps.json
```

Open `groove.bin` in a Mega Drive emulator. Press Start for the song list,
A to replay, Left to fade out or B to stop. See the
[OpenSMPS guide](standalone/README.md) to add your own songs, run the
tests and check which parts of the music format the player supports.
The [timing tests](standalone/tests/RESULTS.md) cover what happens to the
drums during a five-part chord change and where each player starts to slip.

The [new driver, builder and original test songs](standalone/LICENSE)
are available under the MIT licence. The music and instruments you
supply have their own terms.

## Using the Sonic & Knuckles driver

A small Mega Drive front end that boots to a song list and plays songs on the
Sonic & Knuckles Z80 sound driver, with a scrolling note view while a song
plays. [OpenSMPS-Deck](https://github.com/raiscan/open-smps-deck) uses it for
its `rom-jukebox` export, a quick way to hear songs in an emulator, on a flash
cart or on hardware.

**Which parts does this repository supply for the S&K export?**

This repository holds only the front end. It contains no retail code or data.
OpenSMPS-Deck completes the image from the player's own verified locked-on
S3&K ROM, so a built jukebox ROM is for personal use and must not be
redistributed.

### Build the S&K front end

Requires Lua 5.1 or later.

```sh
lua buildJukebox.lua
```

This writes `Jukebox/jukebox.bin` and `Jukebox/jukebox.lst`. OpenSMPS-Deck pins
the front end by revision and SHA-256 in its
[`upstream/s3k-jukebox.lock.json`](https://github.com/raiscan/open-smps-deck/blob/master/upstream/s3k-jukebox.lock.json).

See [`Jukebox/README.md`](Jukebox/README.md) for the controls, the ROM layout,
the manifest and the note view score format.

## Credits

- `build_tools/` and `sonic3k.macrosetup.asm` come unchanged from the
  [Sonic 3 & Knuckles disassembly](https://github.com/sonicretro/skdisasm).
  The assembler is Flamewing's modified
  [AS](https://github.com/Clownacy/asl-releases), under the GPL; see
  [`build_tools/AS.txt`](build_tools/AS.txt).
- The front end's history before this repository is on the `jukebox` branch
  of [raiscan/skdisasm](https://github.com/raiscan/skdisasm/tree/jukebox).
- The font is converted from the public-domain X11 misc-fixed 5x8 font.
