# OpenSMPS Jukebox

A small Mega Drive front end that boots to a song list and plays songs on the
Sonic & Knuckles Z80 sound driver, with a scrolling note view while a song
plays. [OpenSMPSDeck](https://github.com/raiscan/open-smps-deck) uses it for
its `rom-jukebox` export, a quick way to hear songs in an emulator, on a flash
cart or on hardware.

This repository holds only the front end. It contains no retail code or data.
OpenSMPSDeck completes the image from the player's own verified locked-on
S3&K ROM, so a built jukebox ROM is for personal use and must not be
redistributed.

## Build

Requires Lua 5.1 or later.

```sh
lua buildJukebox.lua
```

This writes `Jukebox/jukebox.bin` and `Jukebox/jukebox.lst`. OpenSMPSDeck pins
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
