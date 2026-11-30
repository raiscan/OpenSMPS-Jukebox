# OpenSMPSDeck jukebox front end

A small Mega Drive program that boots to a song list and plays songs on the
Sonic & Knuckles Z80 sound driver. [OpenSMPSDeck](https://github.com/raiscan/open-smps-deck)
uses it for its `rom jukebox` export, which is a fast way to test songs on
hardware or a flash cart.

`jukebox.asm` is original code. It contains no retail code or data. The
exporter completes the image from the player's verified locked-on S3&K ROM.
The result is a personal-use image and must not be redistributed.

## Build

```sh
lua buildJukebox.lua
```

This writes `Jukebox/jukebox.bin` (the front end) and `Jukebox/jukebox.lst`.
OpenSMPSDeck pins the front end by SHA-256 in `upstream/s3k-jukebox.lock.json`.

`font.bin` holds 95 tiles (ASCII 0x20–0x7E) converted from the public-domain
X11 misc-fixed 5x8 font by `tools/make_font.py`.

## Image layout

| ROM range | Contents | Written by |
| --- | --- | --- |
| `000000–00FFFF` | Vectors, header and front end | this build |
| `010000–017FFF` | `JB_Manifest`: song list and Z80 RAM writes | exporter |
| `018000–019FFF` | `JB_Driver`: the decompressed 8 KB Z80 RAM image | exporter, from retail |
| `0E0000–0FFFFF` | SK music banks 1–2, DAC bank 1, SFX bank | exporter, copied from retail |
| `2C8000–2DFFFF` | S3 music banks 3–5 | exporter, copied from retail |
| `2E8000–2F7FFF` | S3 DAC banks 2–3 | exporter, copied from retail |
| anything else from `01A000` | Song and per-song DAC banks | exporter |

Every retail sound bank stays at its retail address. The Z80 RAM image then
equals what retail `SndDrvInit` loads, byte for byte, and stock songs, stock
DAC samples and SFX all resolve exactly as they do in the game.

The exporter also sets the header checksum (`$18E`) and ROM end (`$1A4`).

## Manifest

All values are big-endian.

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 4 | Magic `OSDJ` |
| 4 | 2 | Version, `1` |
| 6 | 2 | Entry count, at most 99 |
| 8 | 2 | Entry to play at boot, or `$FFFF` |
| 16 | 48 × count | Entries |

Each entry:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 32 | Title, printable ASCII, 0-padded |
| 32 | 1 | Music ID to request |
| 33 | 1 | Reserved, 0 |
| 36 | 4 | ROM address of the Z80 RAM write list |
| 40 | 2 | Number of writes |

A write list is a run of `(Z80 address.w, value.w)` pairs. The low byte of the
value is written. The writes install the song's bank and pointer in its music
ID slot, plus any extra DAC samples or PSG envelopes the song needs.

## Play sequence

1. Request the Z80 bus, release reset and wait for the grant.
2. Copy `JB_Driver` to Z80 RAM `0000–1FFF`.
3. Set `zPalFlag` on a 50 Hz console, as `SndDrvInit` does.
4. Apply the entry's writes.
5. Reset the Z80 and release the bus. The driver's own init silences the chips.
6. After 8 frames, write the music ID to `zMusicNumber`, as `Play_Music` does.

B reloads the driver with no song, which stops playback.
