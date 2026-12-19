# OpenSMPS-Deck jukebox front end

This page covers the S&K build. To use the same controls and note
display with the independent Z80 player, see the
[standalone guide](../standalone/README.md).

A small Mega Drive program that boots to a song list and plays songs on the
Sonic & Knuckles Z80 sound driver. While a song plays, a Mario Paint-style
note view scrolls the song's notes past a playhead. [OpenSMPS-Deck](https://github.com/raiscan/open-smps-deck)
uses it for its `rom-jukebox` export, which is a fast way to test songs on
hardware or a flash cart.

[`jukebox.asm`](jukebox.asm) is original code under the [MIT licence](../LICENSE).
It contains no retail code or data. The exporter completes the image from
the player's verified locked-on S3&K ROM.
The result is a personal-use image and must not be redistributed.

## Build

```sh
lua buildJukebox.lua
```

This writes `Jukebox/jukebox.bin` (the front end) and `Jukebox/jukebox.lst`.
OpenSMPS-Deck pins the front end by SHA-256 in `upstream/s3k-jukebox.lock.json`.

`font.bin` holds 95 tiles (ASCII 0x20–0x7E) converted from the public-domain
X11 misc-fixed 5x8 font by `tools/make_font.py`. `icons.bin` holds the note
view's original 8x8 icons and their masks, drawn in `tools/make_icons.py`.

## Controls

| Screen | Up/Down | A/C | Start | B | Left |
| --- | --- | --- | --- | --- | --- |
| Song list | Select | Play | Play | Stop | Fade out |
| Note view | Play the previous or next song | Replay | Back to the list; the song plays on | Stop and go back to the list | Fade out, then go back to the list |

Left sends the driver's fade command (`$E1`), as the retail game does. The
driver silences DAC and PSG at once, then lowers FM volume once every 6
updates, 40 times, and stops. That takes 241 driver updates, about 4 seconds.
The front end counts the same updates and then marks the song stopped.

## Image layout

| ROM range | Contents | Written by |
| --- | --- | --- |
| `000000–00FFFF` | Vectors, header and front end | this build |
| `010000–017FFF` | `JB_Manifest`: song list and Z80 RAM writes | exporter |
| `018000–019FFF` | `JB_Driver`: the decompressed 8 KB Z80 RAM image | exporter, from retail |
| `0E0000–0FFFFF` | SK music banks 1–2, DAC bank 1, SFX bank | exporter, copied from retail |
| `2C8000–2DFFFF` | S3 music banks 3–5 | exporter, copied from retail |
| `2E8000–2F7FFF` | S3 DAC banks 2–3 | exporter, copied from retail |
| anything else from `01A000` | Song banks, per-song DAC banks, then note view scores | exporter |

Every retail sound bank stays at its retail address. The Z80 RAM image then
equals what retail `SndDrvInit` loads, byte for byte, and stock songs, stock
DAC samples and SFX all resolve exactly as they do in the game.

The exporter also sets the header checksum (`$18E`) and ROM end (`$1A4`).

## Manifest

All values are big-endian.

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 4 | Magic `OSDJ` |
| 4 | 2 | Version, `3` |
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
| 44 | 4 | ROM address of the note view score, or 0 for none |

A write list is a run of `(Z80 address.w, value.w)` pairs. The low byte of the
value is written. The writes install the song's bank and pointer in its music
ID slot, plus any extra DAC samples or PSG envelopes the song needs.

## Note view score

The exporter plays each song through its sequencer one driver update at a time
and records when each note starts. All values are big-endian.

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 2 | Scroll pixels per driver update, 1–4 |
| 2 | 2 | Reserved, 0 |
| 4 | 2 | Event count |
| 6 | 2 | Song length in driver updates |
| 8 | 8 × count | Events, sorted by frame |

Each event:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 2 | Driver update that starts it |
| 2 | 2 | Driver updates it holds; 0 for a drum hit |
| 4 | 1 | Icon top row in the 168-pixel note area |
| 5 | 1 | Icon: 0–5 FM1–6, 6–8 PSG1–3, 9 noise, 10–13 kick, snare, cymbal, tom. Bit 7 marks a sharp. |
| 6 | 1 | MIDI note, for the legend |
| 7 | 1 | Channel: 0–5 FM, 6–8 PSG, 9 noise, 10 DAC |

A note at driver update F has its icon's left edge at pixel `F × speed + 8`
of the note area, with its sharp sign 6 pixels to the left. The scroll is a
whole number of pixels per update, so every frame moves the same distance,
and the icon is centred on the playhead on the update it sounds. The note
area is a row of 8-pixel tile columns. The front end draws each column in
RAM, shifting icons, sharps and masks by their pixel offset so an icon can
straddle two columns, and uploads it during VBlank to one of 44 tile slots.
At 4 pixels per update it needs a new column every other frame, and it
uploads at most two in a VBlank. Held notes draw a line in the channel's
colour from the icon to the pixel where the note ends.

VInt counts driver updates as the driver does. On a PAL console the driver
updates twice whenever its counter runs down from 5, and VInt does the same,
so the view stays in time without reading Z80 RAM. The count starts at
`-SYNC_UPDATES` when the front end writes `zMusicNumber`.

## Play sequence

1. Request the Z80 bus, release reset and wait for the grant.
2. Copy `JB_Driver` to Z80 RAM `0000–1FFF`.
3. Set `zPalFlag` on a 50 Hz console, as `SndDrvInit` does.
4. Apply the entry's writes.
5. Reset the Z80 and release the bus. The driver's own init silences the chips.
6. After 8 frames, write the music ID to `zMusicNumber`, as `Play_Music` does.

B reloads the driver with no song, which stops playback.
