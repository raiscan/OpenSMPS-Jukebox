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

You can also hear the same music through the Sonic & Knuckles Z80 sound
driver. For this version we supply the 68000 front end, with the song
list and scrolling note view. [OpenSMPS-Deck](https://github.com/raiscan/open-smps-deck)
completes the image from your own verified locked-on S3&K ROM. Keep
that build for personal use.

### Build the S&K front end

Requires Lua 5.1 or later.

```sh
lua buildJukebox.lua
```

This writes `Jukebox/jukebox.bin` and `Jukebox/jukebox.lst`. OpenSMPS-Deck pins
the front end by revision and SHA-256 in its
[`upstream/s3k-jukebox.lock.json`](https://github.com/raiscan/open-smps-deck/blob/86d4300d8f2e652805dd002ef524cb0c3cb2f234/upstream/s3k-jukebox.lock.json).

See [`Jukebox/README.md`](Jukebox/README.md) for the controls, the ROM layout,
the manifest and the note view score format.

## Licence

The [MIT licence](LICENSE) covers the original [68000 front end](Jukebox/jukebox.asm),
the note icons, the scripts in [Jukebox/tools](Jukebox/tools/), the
[build script](buildJukebox.lua) and the documentation. Keep the copyright
and licence notice with any copies or substantial portions you redistribute.

You can use the front end commercially and choose your own licence for
music you own. The S&K build also contains Sega's driver and sound banks.
The MIT licence here doesn't cover those, or anyone else's music. The
standalone build uses the [OpenSMPS player](standalone/LICENSE) and
includes the software notice in the cartridge.

The imported build tools and macros retain their own terms. The converted
font comes from the public-domain X11 misc-fixed font.

## Credits

- `build_tools/` and `sonic3k.macrosetup.asm` come unchanged from the
  [Sonic 3 & Knuckles disassembly](https://github.com/sonicretro/skdisasm).
  The assembler is Flamewing's modified
  [AS](https://github.com/Clownacy/asl-releases), under the GPL. See
  [`build_tools/AS.txt`](build_tools/AS.txt).
- The front end's history before this repository is on the `jukebox` branch
  of [raiscan/skdisasm](https://github.com/raiscan/skdisasm/tree/jukebox).
- The font is converted from the public-domain X11 misc-fixed 5x8 font.
