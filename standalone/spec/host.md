# OpenSMPS host interface, revision 1

This is the private contract between this jukebox build and the new driver.
It does not describe the work RAM of any commercial game.

The 68000 copies a zero-padded 8192-byte image into Z80 RAM, writes the
configuration below and resets the Z80 at 0000h on every song change.
The driver initialises the sound chips, looks for the first FM patches and
loads them while the machine is quiet. After eight video frames the host
writes 01h. The driver takes it as soon as it sees it, runs update zero and
runs update one on the next VBlank. The list and note display can run
without further bus requests during normal playback. The host stops by
reloading the idle image. A frame is a VBlank interrupt. NTSC gets one
music update per frame. PAL gets one extra update every fifth frame.

**Video mode for PCM from r6 onwards.** Keep the VDP in non-interlaced
224-line mode with the H/V counter running freely, as in this jukebox.
The Z80 reads the vertical counter at `7F08h` to pace DAC writes. Allow
262 lines per NTSC frame or 313 per PAL frame, 228 Z80 clocks per line.
The region byte must match the display. Latching the counter, changing
the line count or using a host without a working V counter can change
the pitch. The mailbox and music data formats are unchanged.

| Address (hex) | Meaning |
| --- | --- |
| 1FF0 | Command. 00 idle, 01 play, E1 fade, FF stop. Clear after taking it. |
| 1FF1 | Zero for NTSC, one for PAL |
| 1FF2 | Music bank, the ROM offset shifted right by 15. Bank 4 starts at 020000h. |
| 1FF3 | Song address in the Z80 window, normally 8000h |
| 1FF5 | PSG volume envelope directory |
| 1FF7 | Modulation envelope directory |
| 1FF9 | DAC sample directory |
| 1FFB | Status. 00 idle, 01 playing, 02 fading, 03 ended, 04 stopped, 05 faded |
| 1FFC | Music updates run, including the first one |
| 1FFD | VBlank interrupts taken since initialisation |
| 1FFE | VBlanks serviced after a further VBlank had arrived |
| 1FFF | Error bits. 01 unsupported command, 02 call stack error, 04 too many flags, 08 invalid header |

The last five bytes belong to the driver. Counters wrap at 256. On PAL
the first doubled VBlank after play is number five (updates five and six).
The host uses the same rule for advancing the note display.

Words in the mailbox and directories are little-endian. Directory pointers
are absolute addresses within the current music window (8000h–FFFFh).
Zero means no directory. Envelope ID 1 is the first two-byte pointer.
DAC hit 81h is the first six-byte record. Each record gives a bank byte,
a two-byte address, a two-byte length in bytes and a rate byte. Bit 15 of
the address selects the sample format: `8000h`–`FFFFh` is unsigned 8-bit
mono PCM centred at `80h` (existing records are unchanged), while
`0000h`–`7FFFh` is 4-bit DPCM at window address `address | 8000h`
(see [dpcm.md](dpcm.md)), where `length` ROM bytes decode to `2 × length`
samples. Each sample is contained in one bank.
The high bank bit beyond the eight-bit index is always zero for this host.

**Song pointers follow the Deck export format.** The builder places
the music at the start of its own bank. Stream offsets are relative to the
start of the song. For a native project with a different bank base or
header position the builder moves the header to offset zero, adjusts the
reachable pointers and brings in any separate FM bank. The individual
instruments, envelopes and PCM are already present when the Z80 starts.

The fade command lowers the music over 72 steps of three updates each.
The host returns to the list and resets the player after 217 updates.

## Putting the player behind a different front end

The 68000 and Z80 have different jobs. For example, you can leave out
the note display completely. It makes no difference to playback. The
assembler command in [the guide](../README.md#wheres-the-driver) gives
you the Z80 program by itself. You'll still need the song data and the
nine configuration bytes returned by `music_page` in [image.py](../image.py).

1. Choose a 32 KiB boundary in the cartridge for each music bank. The
   bank number is the offset in bytes divided by 32768. If you move a
   sample, update its bank and address in the sample directory too.
2. On the 68000, follow `PlayEntry` in [jukebox.asm](../../Jukebox/jukebox.asm).
   Request the bus, take the Z80 out of reset and wait for the grant.
   Copy all 8192 bytes of the image to Z80 RAM using byte writes, set the
   region at `1FF1` and copy the configuration to `1FF2` through `1FFA`.
   Leave `1FF0` clear. Pulse reset and release the bus.
3. Allow eight VBlanks for initialisation. Request the bus again, wait
   for the grant, write `01` to `1FF0` and release it straight away.
   A prolonged bus request can interrupt the drum audio.
4. To change songs repeat the load with the new configuration. For a
   fade write `E1`, or use `FF` to stop immediately. The example front
   end also uses a fresh, unconfigured copy to reset to silence.

### Finding those bytes in a finished cartridge

The [manifest](../../Jukebox/README.md#manifest) is big-endian. In an
OpenSMPS build the 48-byte entry for song `n` (counting from zero) starts
at `0x10010 + 48*n`. The longword at entry offset 36 points at nine pairs
of words. Each pair holds a Z80 address and the byte to put there. All
songs use the same play command at entry offset 32. The configuration,
particularly the bank number, selects the music.

| Cartridge offset in hex | OpenSMPS build |
| --- | --- |
| 000000–00FFFF | Vectors, console header and 68000 program |
| 010000–017FFF | Version 3 song list and configuration writes |
| 018000–019FFF | Z80 image |
| 01A000–01FFFF | Software notice and unused space |
| 020000 onwards | Music banks, then shared sample banks, then note display scores |

The cartridge is padded to a power of two. The builder sets the ROM end
and checksum after laying out all of the data.
