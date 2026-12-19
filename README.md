# OpenSMPS Jukebox

A small Mega Drive front end that boots to a song list and plays songs on the
Sonic & Knuckles Z80 sound driver, with a scrolling note view while a song
plays. [OpenSMPS-Deck](https://github.com/raiscan/open-smps-deck) uses it for
its `rom-jukebox` export, a quick way to hear songs in an emulator, on a flash
cart or on hardware.

This repository holds only the front end. It contains no retail code or data.
OpenSMPS-Deck completes the image from the player's own verified locked-on
S3&K ROM, so a built jukebox ROM is for personal use and must not be
redistributed.

## Build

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
music you own. A finished ROM also contains Sega's driver and sound banks.
The MIT licence here doesn't cover those, or anyone else's music.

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
