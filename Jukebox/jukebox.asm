; SPDX-License-Identifier: MIT
; ===========================================================================
; OpenSMPS-Deck S3K jukebox front end
; ===========================================================================
; Boots to a song list and plays songs on the Sonic & Knuckles Z80 sound
; driver. This file holds original code and no retail code or data. The
; OpenSMPS-Deck exporter completes the image from the player's verified
; retail ROM:
;
;   JB_Driver    the decompressed 8 KB Z80 driver image (Z80 RAM 0000-1FFF)
;   JB_Manifest  the song list and each song's Z80 RAM writes
;   sound banks  copied byte for byte to their retail ROM addresses
;   song banks   one 32 KB bank per song, in space the retail sound does not use
;   note views   one score per song: the song's notes, timed in driver updates
;
; Each play reloads the driver image, applies the song's Z80 RAM writes and
; releases the Z80. It then waits PLAY_DELAY frames and requests the song's
; music ID. This is the same sequence as retail SndDrvInit plus Play_Music.
;
; While a song plays, the note view scrolls the song's score past a playhead,
; Mario Paint style. The score comes from the exporter, which plays the song
; through its sequencer one driver update at a time. VInt counts driver
; updates the same way the driver does, including its PAL double updates, so
; the view needs no Z80 bus access while the song plays.
;
; See Jukebox/README.md for the manifest layout. OpenSMPS-Deck reads
; jukebox.lst to locate the labels marked "exporter contract".
; ===========================================================================

		cpu 68000
	ifdef OPENSMPS
		padding off
		supmode on
even macro
		if (* & 1)
			dc.b $FF
		endif
	endm
	else
		include "sonic3k.macrosetup.asm"	; AS options and the FF-padding org macro
	endif

; ---------------------------------------------------------------------------
; Hardware
; ---------------------------------------------------------------------------
Z80_RAM =		$A00000
Z80_bus_request =	$A11100
Z80_reset =		$A11200
HW_Version =		$A10001
HW_Port_1_Data =	$A10003
HW_Port_1_Control =	$A10009
Security_addr =		$A14000
VDP_data_port =		$C00000
VDP_control_port =	$C00004
PSG_input =		$C00011

	ifdef OPENSMPS
; Private interface for the independent player (standalone/spec/host.md).
zPalFlag =		$1FF1
zMusicNumber =		$1FF0
	else
; Z80 driver variables (Sound/Z80 Sound Driver.asm, fix_sndbugs = 0)
zPalFlag =		$1C02
zMusicNumber =		$1C0A
	endif
cmd_FadeOut =		$E1	; the driver's music fade, as retail uses it

; ---------------------------------------------------------------------------
; Exporter contract
; ---------------------------------------------------------------------------
JB_Manifest =		$10000	; manifest, at most JB_ManifestSize bytes
JB_ManifestSize =	$8000
JB_Driver =		$18000	; 8 KB Z80 RAM image
JB_DriverSize =		$2000
JB_ImageEnd =		$1A000	; first byte the exporter may use for other data

JB_Magic =		'OSDJ'
JB_Version =		3
JB_MaxSongs =		99

; Manifest header
MF_Magic =		0	; long 'OSDJ'
MF_Version =		4	; word
MF_Count =		6	; word, number of entries
MF_Autoplay =		8	; word, entry to play at boot, or $FFFF for none
MF_Entries =		$10

; Manifest entry
EN_Title =		0	; 32 bytes, printable ASCII, 0-padded
EN_Slot =		32	; byte, music ID to request
EN_Flags =		33	; byte, reserved
EN_Writes =		36	; long, ROM address of (z80 address.w, value.w) pairs
EN_WriteCount =		40	; word
EN_Score =		44	; long, ROM address of the note view score, or 0
EN_Size =		48

; Note view score
SC_Speed =		0	; word, scroll pixels per driver update, SPEED_MIN-SPEED_MAX
SC_Reserved =		2	; word, 0
SC_Count =		4	; word, events
SC_Frames =		6	; word, length in driver updates
SC_Events =		8
EV_Frame =		0	; word, driver update that starts the event
EV_Length =		2	; word, driver updates held; 0 for drum hits
EV_Y =			4	; byte, icon top row in the note area
EV_Icon =		5	; byte, icon; bit 7 marks a sharp
EV_Pitch =		6	; byte, MIDI note
EV_Channel =		7	; byte, 0-5 FM, 6-8 PSG, 9 noise, 10 DAC
EV_Size =		8
SPEED_MIN =		1
SPEED_MAX =		4

PLAY_DELAY =		8	; frames between driver release and the music request
	ifdef OPENSMPS
SYNC_UPDATES =		0	; the play command runs the first update immediately
PAL_DOUBLE_UPDATE =	5	; two music updates every fifth PAL VBlank
FADE_UPDATES =		72*3+1	; one update after the last step of FadeService
	else
; Driver updates from the music request to the update that plays the song's
; first notes. Measured in an emulator against the exporter's sequencer.
SYNC_UPDATES =		1
PAL_DOUBLE_UPDATE =	5	; zPalDblUpdCounter reload value in the S&K driver
; zFadeOutMusic lowers FM volume $28 times, once every 6 driver updates, then
; stops all sound. The jukebox counts the same updates and then shows the
; song as stopped.
FADE_UPDATES =		$28*6+1
	endif

; ---------------------------------------------------------------------------
; RAM
; ---------------------------------------------------------------------------
RAM_Start =		$FFFF8000
RAM_Frame =		RAM_Start+0	; long
RAM_Ticks =		RAM_Start+4	; long, frames since the song was requested
RAM_Cursor =		RAM_Start+8	; word
RAM_Top =		RAM_Start+10	; word, first visible entry
RAM_Playing =		RAM_Start+12	; word, entry, or $FFFF
RAM_Count =		RAM_Start+14	; word
RAM_Repeat =		RAM_Start+16	; word
RAM_PlayDelay =		RAM_Start+18	; word
RAM_Held =		RAM_Start+20	; byte, SACBRLDU
RAM_Press =		RAM_Start+21	; byte
RAM_VFlag =		RAM_Start+22	; byte
RAM_Dirty =		RAM_Start+23	; byte
RAM_PlaySlot =		RAM_Start+24	; byte
RAM_Pal =		RAM_Start+25	; byte, nonzero on a 50 Hz console
RAM_Screen =		RAM_Start+26	; byte, 0 song list, 1 note view
RAM_PalCount =		RAM_Start+27	; byte, mirrors zPalDblUpdCounter
RAM_SongFrame =		RAM_Start+28	; long, signed driver updates since the song's first
RAM_Score =		RAM_Start+32	; long, score, or 0
RAM_EvPtr =		RAM_Start+36	; long, next event to draw
RAM_EvLeft =		RAM_Start+40	; word
RAM_Composed =		RAM_Start+42	; word, next column to draw
RAM_NowPtr =		RAM_Start+44	; long, next event to reach the playhead
RAM_NowLeft =		RAM_Start+48	; word
RAM_Speed =		RAM_Start+52	; word, scroll pixels per driver update
RAM_Scroll =		RAM_Start+54	; word, plane A scroll for the note area
RAM_UpCount =		RAM_Start+56	; word, columns waiting for VBlank
RAM_UpColumn =		RAM_Start+58	; 2 words
RAM_ItemCount =		RAM_Start+62	; word, entries in RAM_Items
RAM_Tails =		RAM_Start+112	; CHANNELS x TL_Size
RAM_Now =		RAM_Start+200	; CHANNELS x NW_Size
RAM_FadeEnd =		RAM_Start+244	; long, song frame the fade finishes, or 0
RAM_TailPtr =		RAM_Start+248	; long, next event whose tail starts
RAM_TailLeft =		RAM_Start+252	; word
RAM_Items =		RAM_Start+$300	; MAX_ITEMS x (x.w, y.b, icon.b), icons near the column
RAM_ColumnBuffer =	RAM_Start+$400	; 2 x COLUMN_BYTES
System_stack =		$FFFFFE00

MAX_ITEMS =		64
CHANNELS =		11
NOISE_CHANNEL =		9
TL_Start =		0	; word, first pixel of the line (wraps at 64K)
TL_End =		2	; word, first pixel after it
TL_Y =			4	; byte, the note's icon row
TL_Size =		8
NW_End =		0	; word, driver update the legend entry goes dim
NW_Pitch =		2	; byte
NW_Size =		4

; Pad bits after ReadPad
PAD_Up =		0
PAD_Down =		1
PAD_Left =		2
PAD_B =			4

; Screen
LIST_X =		1
LIST_Y =		4
LIST_ROWS =		19
ATTR_TEXT =		0<<13
ATTR_CURSOR =		1<<13
ATTR_DIM =		2<<13
ATTR_ACCENT =		3<<13

; Note view. The note area is VIEW_ROWS cells from VIEW_TOP. It scrolls a
; whole number of pixels every driver update. Each 8-pixel column is drawn in
; RAM, with icons at their exact pixels, and uploaded to one of SLOTS tile slots.
VIEW_TOP =		2
VIEW_ROWS =		21
COLUMN_BYTES =		VIEW_ROWS*32
SLOTS =			44
SLOT_TILE =		128
ICON_TILE =		1	; icons occupy tiles 1-15
ICON_COUNT =		15
ICON_SHARP =		14
TILE_STAFF =		16
TILE_HEAD =		17
TILE_STAFF_HEAD =	18
PLAYHEAD_X =		64
; A note at driver update F has its icon's left edge at pixel F * speed +
; ICON_OFFSET of the note area, and its sharp 6 pixels left of that. The area
; scrolls so that the icon is centred on the playhead on the update it sounds.
ICON_OFFSET =		8
NOTE_ORIGIN =		PLAYHEAD_X-4-ICON_OFFSET	; screen x of note area pixel 0 at update 0
LEGEND_Y =		23
HELP_Y =		26

; ===========================================================================
StartOfROM:
Vectors:	dc.l	System_stack&$FFFFFF,	EntryPoint,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	HInt,		ErrorTrap,	VInt,		ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap
		dc.l	ErrorTrap,	ErrorTrap,	ErrorTrap,	ErrorTrap

Header:		dc.b "SEGA MEGA DRIVE "
		dc.b "(C)OSMD 2026.NOV"
	ifdef OPENSMPS
		dc.b "OPENSMPS-DECK JUKEBOX                           "
		dc.b "OPENSMPS-DECK JUKEBOX                           "
	else
		dc.b "OPENSMPSDECK JUKEBOX                            "
		dc.b "OPENSMPSDECK JUKEBOX                            "
	endif
		dc.b "GM 00000000-00"
Checksum:	dc.w 0			; exporter contract: fixed after songs are added
		dc.b "J               "
		dc.l StartOfROM
ROMEndLoc:	dc.l $3FFFFF		; exporter contract: last byte of the image
		dc.l $FF0000, $FFFFFF
		dc.b "            "	; no cartridge RAM
		dc.b "            "	; modem
		dc.b "                                        "
		dc.b "JUE             "
	if * <> $200
		fatal "Header must end at $200, but ends at $\{*}"
	endif

; ===========================================================================
ErrorTrap:
		move.w	#$2700,sr
		bra.s	*

HInt:
		rte

; The Z80 driver updates once per VInt. On a PAL console it updates twice
; whenever its counter has run down, then reloads it.
VInt:
		addq.l	#1,(RAM_Frame).w
		st	(RAM_VFlag).w
		addq.l	#1,(RAM_SongFrame).w
		tst.b	(RAM_Pal).w
		beq.s	.done
	ifdef OPENSMPS
		; The standalone player advances twice every fifth PAL VBlank.
		subq.b	#1,(RAM_PalCount).w
		bne.s	.done
		move.b	#PAL_DOUBLE_UPDATE,(RAM_PalCount).w
		addq.l	#1,(RAM_SongFrame).w
	else
		tst.b	(RAM_PalCount).w
		bne.s	.count
		move.b	#PAL_DOUBLE_UPDATE,(RAM_PalCount).w
		addq.l	#1,(RAM_SongFrame).w
		rte
.count:
		subq.b	#1,(RAM_PalCount).w
	endif
.done:
		rte

; ===========================================================================
EntryPoint:
		move.w	#$2700,sr
		lea	(System_stack).w,sp
		move.b	(HW_Version).l,d0
		andi.b	#$F,d0
		beq.s	.no_tmss
		move.l	#'SEGA',(Security_addr).l
.no_tmss:
		lea	($FF0000).l,a0		; clear all work RAM, including the stack
		moveq	#0,d0
		move.w	#$10000/4-1,d1
.clear_ram:
		move.l	d0,(a0)+
		dbf	d1,.clear_ram
		lea	(System_stack).w,sp

		btst	#6,(HW_Version).l
		sne	(RAM_Pal).w
		move.w	#-1,(RAM_Playing).w
		bsr.w	InitVDP
		bsr.w	SilencePSG
		move.b	#$40,(HW_Port_1_Control).l
		move.b	#$40,(HW_Port_1_Data).l

		bsr.w	ReadManifest
		moveq	#-1,d0
		bsr.w	PlayEntry		; start the driver with no song
		bsr.w	DrawStatic
		move.w	#$8164,(VDP_control_port).l	; display on, VInt on, mode 5
		move.w	#$2300,sr

		lea	(JB_Manifest).l,a0
		move.w	MF_Autoplay(a0),d0
		cmp.w	(RAM_Count).w,d0
		bhs.s	MainLoop
		move.w	d0,(RAM_Cursor).w
		bsr.w	ScrollToCursor
		bsr.w	PlayEntry
		bsr.w	ShowView

MainLoop:
		bsr.w	WaitVBlank
		bsr.w	VBlankWork
		bsr.w	ReadPad
		bsr.w	HandleInput
		bsr.w	UpdatePlay
		tst.b	(RAM_Screen).w
		beq.s	.list
		bsr.w	UpdateView
		bsr.w	DrawView
		bra.s	MainLoop
.list:
		bsr.w	DrawDynamic
		bra.s	MainLoop

; ---------------------------------------------------------------------------
WaitVBlank:
		sf	(RAM_VFlag).w
.wait:
		tst.b	(RAM_VFlag).w
		beq.s	.wait
		rts

; ---------------------------------------------------------------------------
; Validates the manifest and sets RAM_Count.
ReadManifest:
		lea	(JB_Manifest).l,a0
		moveq	#0,d0
		cmpi.l	#JB_Magic,MF_Magic(a0)
		bne.s	.done
		cmpi.w	#JB_Version,MF_Version(a0)
		bne.s	.done
		move.w	MF_Count(a0),d0
		cmpi.w	#JB_MaxSongs,d0
		bls.s	.done
		moveq	#0,d0
.done:
		move.w	d0,(RAM_Count).w
		rts

; ---------------------------------------------------------------------------
; d0.w = entry -> a2 = manifest entry
EntryAddress:
		moveq	#0,d1
		move.w	d0,d1
		mulu.w	#EN_Size,d1
		lea	(JB_Manifest+MF_Entries).l,a2
		adda.l	d1,a2
		rts

; ---------------------------------------------------------------------------
; d0.w = entry to play, or negative to stop.
; Reloads the driver exactly as SndDrvInit leaves it, applies the song's
; Z80 RAM writes, then schedules the music request.
PlayEntry:
		move.w	sr,-(sp)
		move.w	#$2700,sr
		move.w	d0,(RAM_Playing).w
		clr.w	(RAM_PlayDelay).w
		clr.l	(RAM_Ticks).w
		st	(RAM_Dirty).w
		move.b	#PAL_DOUBLE_UPDATE,(RAM_PalCount).w	; as zInitAudioDriver sets it
		move.l	#-$100000,(RAM_SongFrame).w		; no song yet
		clr.l	(RAM_FadeEnd).w

		move.w	#$100,(Z80_bus_request).l
		move.w	#$100,(Z80_reset).l	; the bus is granted only out of reset
.wait_bus:
		btst	#0,(Z80_bus_request).l
		bne.s	.wait_bus

		lea	(JB_Driver).l,a0
		lea	(Z80_RAM).l,a1
		move.w	#JB_DriverSize-1,d1
.copy_driver:
		move.b	(a0)+,(a1)+
		dbf	d1,.copy_driver

		tst.b	(RAM_Pal).w
		beq.s	.ntsc
		move.b	#1,(Z80_RAM+zPalFlag).l
.ntsc:
		tst.w	d0
		bmi.s	.release
		bsr.s	EntryAddress
		movea.l	EN_Writes(a2),a0
		move.w	EN_WriteCount(a2),d1
		lea	(Z80_RAM).l,a1
		bra.s	.next_write
.write:
		moveq	#0,d2
		move.w	(a0)+,d2
		move.w	(a0)+,d3
		andi.w	#JB_DriverSize-1,d2
		move.b	d3,(a1,d2.l)
.next_write:
		dbf	d1,.write
		move.b	EN_Slot(a2),(RAM_PlaySlot).w
		move.w	#PLAY_DELAY,(RAM_PlayDelay).w

.release:
		move.w	#0,(Z80_reset).l
		nop
		nop
		nop
		nop
		move.w	#$100,(Z80_reset).l
		move.w	#0,(Z80_bus_request).l
		move.w	(sp)+,sr
		rts

; ---------------------------------------------------------------------------
UpdatePlay:
		tst.w	(RAM_PlayDelay).w
		beq.s	.tick
		subq.w	#1,(RAM_PlayDelay).w
		bne.s	.done
		move.w	#$100,(Z80_bus_request).l
.wait_bus:
		btst	#0,(Z80_bus_request).l
		bne.s	.wait_bus
		move.b	(RAM_PlaySlot).w,(Z80_RAM+zMusicNumber).l
		move.w	#0,(Z80_bus_request).l
		move.l	#-SYNC_UPDATES,(RAM_SongFrame).w
	ifdef OPENSMPS
		; The play command runs update zero. Count from the next VBlank,
		; ignoring the silent frames while the Z80 was starting up.
		move.b	#PAL_DOUBLE_UPDATE,(RAM_PalCount).w
	endif
		rts
.tick:
		tst.w	(RAM_Playing).w
		bmi.s	.done
		addq.l	#1,(RAM_Ticks).w
		move.l	(RAM_FadeEnd).w,d0
		beq.s	.done
		cmp.l	(RAM_SongFrame).w,d0
		bgt.s	.done
		moveq	#-1,d0			; the driver has stopped all sound
		bsr.w	PlayEntry
		tst.b	(RAM_Screen).w
		bne.w	ShowList
.done:
		rts

; ---------------------------------------------------------------------------
; Left starts the selected driver's fade. The host leaves the Z80 running
; until FADE_UPDATES have elapsed.
FadeOut:
		tst.w	(RAM_Playing).w
		bmi.s	.done
		tst.w	(RAM_PlayDelay).w	; not requested yet
		bne.s	.done
		tst.l	(RAM_FadeEnd).w
		bne.s	.done
		move.w	#$100,(Z80_bus_request).l
.wait_bus:
		btst	#0,(Z80_bus_request).l
		bne.s	.wait_bus
		move.b	#cmd_FadeOut,(Z80_RAM+zMusicNumber).l
		move.w	#0,(Z80_bus_request).l
		move.l	(RAM_SongFrame).w,d0
		addi.l	#FADE_UPDATES,d0
		bne.s	.store
		moveq	#1,d0
.store:
		move.l	d0,(RAM_FadeEnd).w
.done:
		rts

; ---------------------------------------------------------------------------
; 3-button pad on port 1. RAM_Held and RAM_Press use SACBRLDU, active high.
ReadPad:
		lea	(HW_Port_1_Data).l,a0
		move.b	#$40,(a0)
		nop
		nop
		move.b	(a0),d0
		andi.b	#$3F,d0
		move.b	#0,(a0)
		nop
		nop
		move.b	(a0),d1
		move.b	#$40,(a0)
		andi.b	#$30,d1
		lsl.b	#2,d1
		or.b	d1,d0
		not.b	d0
		move.b	(RAM_Held).w,d1
		move.b	d0,(RAM_Held).w
		eor.b	d0,d1
		and.b	d0,d1
		move.b	d1,(RAM_Press).w
		rts

; ---------------------------------------------------------------------------
HandleInput:
		tst.b	(RAM_Screen).w
		bne.w	ViewInput
		move.b	(RAM_Press).w,d2
		andi.b	#3,d2
		beq.s	.held
		move.w	#20,(RAM_Repeat).w
		bra.s	.move
.held:
		move.b	(RAM_Held).w,d3
		andi.b	#3,d3
		beq.s	.move
		subq.w	#1,(RAM_Repeat).w
		bne.s	.move
		move.w	#5,(RAM_Repeat).w
		move.b	d3,d2
.move:
		btst	#PAD_Up,d2
		beq.s	.not_up
		move.w	(RAM_Cursor).w,d0
		beq.s	.not_up
		subq.w	#1,d0
		move.w	d0,(RAM_Cursor).w
		st	(RAM_Dirty).w
.not_up:
		btst	#PAD_Down,d2
		beq.s	.not_down
		move.w	(RAM_Cursor).w,d0
		addq.w	#1,d0
		cmp.w	(RAM_Count).w,d0
		bhs.s	.not_down
		move.w	d0,(RAM_Cursor).w
		st	(RAM_Dirty).w
.not_down:
		bsr.w	ScrollToCursor
		move.b	(RAM_Press).w,d2
		move.b	d2,d3
		andi.b	#$E0,d3			; A, C or Start
		beq.s	.not_play
		move.w	(RAM_Cursor).w,d0
		cmp.w	(RAM_Count).w,d0
		bhs.s	.not_play
		bsr.w	PlayEntry
		bra.w	ShowView
.not_play:
		btst	#PAD_Left,d2
		bne.w	FadeOut
		btst	#PAD_B,d2
		beq.s	.done
		moveq	#-1,d0
		bsr.w	PlayEntry
.done:
		rts

; ---------------------------------------------------------------------------
; Note view: Up/Down play the previous or next song, A/C replay, Left fades
; out, B stops and Start returns to the list while the song plays on.
ViewInput:
		move.b	(RAM_Press).w,d2
		move.w	(RAM_Playing).w,d0
		bmi.s	.list
		btst	#PAD_Up,d2
		beq.s	.not_up
		tst.w	d0
		beq.s	.done
		subq.w	#1,d0
		bra.s	.play
.not_up:
		btst	#PAD_Down,d2
		beq.s	.not_down
		addq.w	#1,d0
		cmp.w	(RAM_Count).w,d0
		bhs.s	.done
		bra.s	.play
.not_down:
		btst	#PAD_Left,d2
		bne.w	FadeOut
		move.b	d2,d3
		andi.b	#$60,d3			; A or C
		bne.s	.play
		btst	#PAD_B,d2
		beq.s	.not_b
		moveq	#-1,d0
		bsr.w	PlayEntry
		bra.w	ShowList
.not_b:
		tst.b	d2			; Start
		bpl.s	.done
.list:
		move.w	(RAM_Playing).w,d0
		bmi.w	ShowList
		move.w	d0,(RAM_Cursor).w
		bsr.w	ScrollToCursor
		bra.w	ShowList
.play:
		move.w	d0,(RAM_Cursor).w
		bsr.w	ScrollToCursor
		bsr.w	PlayEntry
		bra.w	ShowView
.done:
		rts

; ---------------------------------------------------------------------------
ScrollToCursor:
		move.w	(RAM_Cursor).w,d0
		move.w	(RAM_Top).w,d1
		cmp.w	d1,d0
		bhs.s	.not_above
		move.w	d0,d1
		bra.s	.store
.not_above:
		move.w	d0,d2
		subi.w	#LIST_ROWS-1,d2
		bls.s	.done
		cmp.w	d2,d1
		bhs.s	.done
		move.w	d2,d1
.store:
		move.w	d1,(RAM_Top).w
		st	(RAM_Dirty).w
.done:
		rts

; ===========================================================================
; Video
; ===========================================================================
InitVDP:
		lea	(VDP_control_port).l,a4
		lea	(VDP_data_port).l,a5
		tst.w	(a4)
		lea	VDPRegisters(pc),a0
		moveq	#(VDPRegisters_End-VDPRegisters)/2-1,d0
.registers:
		move.w	(a0)+,(a4)
		dbf	d0,.registers

		moveq	#0,d1
		move.l	#$40000000,(a4)		; VRAM 0000
		move.w	#$10000/2-1,d0
.vram:
		move.w	d1,(a5)
		dbf	d0,.vram
		move.l	#$40000010,(a4)		; VSRAM 00
		moveq	#40-1,d0
.vsram:
		move.w	d1,(a5)
		dbf	d0,.vsram

		move.l	#$C0000000,(a4)		; CRAM 00
		lea	Palette(pc),a0
		moveq	#64-1,d0
.cram:
		move.w	(a0)+,(a5)
		dbf	d0,.cram

		move.l	#$44000000,(a4)		; VRAM 0400 = tile $20, so tile index = ASCII code
		lea	Font(pc),a0
		move.w	#(Font_End-Font)/2-1,d0
.font:
		move.w	(a0)+,(a5)
		dbf	d0,.font

		move.l	#$40200000,(a4)		; VRAM 0020 = ICON_TILE
		lea	Icons(pc),a0
		move.w	#ICON_COUNT*32/4-1,d0
.icons:
		move.l	(a0)+,(a5)
		dbf	d0,.icons
		lea	StaffTiles(pc),a0	; TILE_STAFF follows the icons
		moveq	#StaffTiles_End-StaffTiles,d0
		lsr.w	#2,d0
		subq.w	#1,d0
.staff:
		move.l	(a0)+,(a5)
		dbf	d0,.staff
		rts

; Staff line, playhead, and the two crossed.
StaffTiles:
		dc.l $33333333,0,0,0,0,0,0,0
		dc.l $66000000,$66000000,$66000000,$66000000,$66000000,$66000000,$66000000,$66000000
		dc.l $66333333,$66000000,$66000000,$66000000,$66000000,$66000000,$66000000,$66000000
StaffTiles_End:

VDPRegisters:
		dc.w $8004	; HInt off
		dc.w $8124	; display off, VInt on, mode 5
		dc.w $8230	; plane A $C000
		dc.w $8334	; window $D000
		dc.w $8407	; plane B $E000
		dc.w $8578	; sprites $F000
		dc.w $8700	; backdrop palette 0 colour 0
		dc.w $8AFF
		dc.w $8B02	; scroll each 8-line cell row
		dc.w $8C81	; 40 cells
		dc.w $8D3F	; HScroll $FC00
		dc.w $8F02	; auto-increment 2
		dc.w $9001	; 64x32 planes
		dc.w $9100
		dc.w $9200
VDPRegisters_End:

; 0BGR. Colour 1 is ink and colour 2 is the font's shadow. Line 0 also holds
; the note view: 3 staff, then the icon fills in Jukebox/tools/make_icons.py.
Palette:
		dc.w $0400,$0EEE,$0200,$0864,$000E,$006E,$00EE,$0A6E	; text and note view
		dc.w $00C4,$0EE0,$0E62,$0C4A,$0ECC,$0888,$0248,$06AC
		dc.w $0400,$00EE,$0200,0,0,0,0,0,0,0,0,0,0,0,0,0	; cursor
		dc.w $0400,$0A88,$0200,0,0,0,0,0,0,0,0,0,0,0,0,0	; dim
		dc.w $0400,$0EE4,$0200,0,0,0,0,0,0,0,0,0,0,0,0,0	; accent

; ---------------------------------------------------------------------------
; d0 = x, d1 = y. Sets a plane A write address. Trashes d1-d2.
SetCursor:
		lsl.w	#6,d1
		add.w	d0,d1
		add.w	d1,d1
		addi.w	#$C000,d1

; d1.w = VRAM address. Sets a VRAM write address. Trashes d2.
SetVramWrite:
		move.w	d1,d2
		andi.w	#$3FFF,d2
		ori.w	#$4000,d2
		swap	d2
		move.w	d1,d2
		rol.w	#2,d2
		andi.w	#3,d2
		move.l	d2,(VDP_control_port).l
		rts

; a0 = zero-terminated string, d3 = attribute.
DrawString:
		moveq	#0,d0
		move.b	(a0)+,d0
		beq.s	.done
		or.w	d3,d0
		move.w	d0,(VDP_data_port).l
		bra.s	DrawString
.done:
		rts

; a0 = text, d4 = width, d3 = attribute. Pads with spaces after a 0 byte.
DrawFixed:
		subq.w	#1,d4
		bmi.s	.done
.loop:
		moveq	#0,d0
		move.b	(a0),d0
		beq.s	.space
		addq.l	#1,a0
		cmpi.b	#' ',d0
		blo.s	.space
		cmpi.b	#$7F,d0
		blo.s	.put
.space:
		moveq	#' ',d0
.put:
		or.w	d3,d0
		move.w	d0,(VDP_data_port).l
		dbf	d4,.loop
.done:
		rts

; d0.w = 0-99, d3 = attribute.
DrawDec2:
		andi.l	#$FFFF,d0
		divu.w	#10,d0
		move.w	d0,d1
		addi.w	#'0',d1
		or.w	d3,d1
		move.w	d1,(VDP_data_port).l
		swap	d0
		addi.w	#'0',d0
		or.w	d3,d0
		move.w	d0,(VDP_data_port).l
		rts

; d0.w = character, d3 = attribute.
DrawChar:
		or.w	d3,d0
		move.w	d0,(VDP_data_port).l
		rts

; ---------------------------------------------------------------------------
DrawStatic:
		moveq	#1,d0
		moveq	#1,d1
		bsr.w	SetCursor
		lea	Text_Title(pc),a0
		move.w	#ATTR_ACCENT,d3
		bsr.w	DrawString

		moveq	#1,d0
		moveq	#2,d1
		bsr.w	SetCursor
		move.w	#ATTR_DIM,d3
		tst.w	(RAM_Count).w
		bne.s	.songs
		lea	Text_Empty(pc),a0
		bsr.w	DrawString
		bra.s	.help
.songs:
		lea	Text_Driver(pc),a0
		bsr.w	DrawString
		move.w	(RAM_Count).w,d0
		bsr.w	DrawDec2
		lea	Text_Songs(pc),a0
		bsr.w	DrawString
.help:
		moveq	#1,d0
		moveq	#26,d1
		bsr.w	SetCursor
		lea	Text_Help(pc),a0
		move.w	#ATTR_DIM,d3
		bsr.w	DrawString
		rts

; ---------------------------------------------------------------------------
DrawDynamic:
		tst.b	(RAM_Dirty).w
		beq.w	DrawTime
		sf	(RAM_Dirty).w

		moveq	#0,d5			; row
.row:
		moveq	#LIST_X,d0
		moveq	#LIST_Y,d1
		add.w	d5,d1
		bsr.w	SetCursor
		move.w	(RAM_Top).w,d6
		add.w	d5,d6			; entry
		cmp.w	(RAM_Count).w,d6
		blo.s	.entry
		lea	Text_Blank(pc),a0
		moveq	#38,d4
		moveq	#0,d3
		bsr.w	DrawFixed
		bra.s	.next
.entry:
		move.w	#ATTR_TEXT,d3
		cmp.w	(RAM_Playing).w,d6
		bne.s	.not_playing
		move.w	#ATTR_ACCENT,d3
.not_playing:
		moveq	#' ',d0
		cmp.w	(RAM_Cursor).w,d6
		bne.s	.not_cursor
		move.w	#ATTR_CURSOR,d3
		moveq	#'>',d0
.not_cursor:
		bsr.w	DrawChar
		moveq	#' ',d0
		cmp.w	(RAM_Playing).w,d6
		bne.s	.marker
		moveq	#'*',d0
.marker:
		bsr.w	DrawChar
		move.w	d6,d0
		addq.w	#1,d0
		bsr.w	DrawDec2
		moveq	#' ',d0
		bsr.w	DrawChar
		move.w	d6,d0
		bsr.w	EntryAddress
		lea	EN_Title(a2),a0
		moveq	#32,d4
		bsr.w	DrawFixed
		moveq	#' ',d0
		bsr.w	DrawChar
.next:
		addq.w	#1,d5
		cmpi.w	#LIST_ROWS,d5
		blo.s	.row

		moveq	#1,d0
		moveq	#24,d1
		bsr.w	SetCursor
		move.w	(RAM_Playing).w,d0
		bmi.s	.stopped
		lea	Text_Playing(pc),a0
		move.w	#ATTR_DIM,d3
		bsr.w	DrawString
		move.w	(RAM_Playing).w,d0
		bsr.w	EntryAddress
		lea	EN_Title(a2),a0
		moveq	#32,d4
		move.w	#ATTR_ACCENT,d3
		bsr.w	DrawFixed
		bra.s	DrawTime
.stopped:
		lea	Text_Stopped(pc),a0
		moveq	#38,d4
		move.w	#ATTR_DIM,d3
		bsr.w	DrawFixed

; Elapsed time since the music request, mm:ss.
DrawTime:
		moveq	#33,d0
		moveq	#1,d1
		bsr.w	SetCursor
		move.l	(RAM_Ticks).w,d0
		moveq	#60,d1
		tst.b	(RAM_Pal).w
		beq.s	.rate
		moveq	#50,d1
.rate:
		cmpi.l	#$FFFF*50,d0
		blo.s	.divide
		move.l	#$FFFF*50-1,d0
.divide:
		divu.w	d1,d0			; seconds
		andi.l	#$FFFF,d0
		divu.w	#60,d0			; minutes : seconds
		move.l	d0,d7
		cmpi.w	#99,d0
		bls.s	.minutes
		moveq	#99,d0
.minutes:
		move.w	#ATTR_DIM,d3
		bsr.w	DrawDec2
		moveq	#':',d0
		bsr.w	DrawChar
		move.l	d7,d0
		swap	d0
		bsr.w	DrawDec2
		rts

; ===========================================================================
; Note view
; ===========================================================================
; Display off. Clears planes A and B, the sprite table and the scroll table.
ClearPlanes:
		move.w	#$8124,(VDP_control_port).l
		move.l	#$40000003,(VDP_control_port).l	; VRAM C000
		moveq	#0,d0
		move.w	#$4000/4-1,d1
.clear:
		move.l	d0,(VDP_data_port).l
		dbf	d1,.clear
		rts

ShowList:
		bsr.s	ClearPlanes
		sf	(RAM_Screen).w
		bsr.w	DrawStatic
		st	(RAM_Dirty).w
		move.w	#$8164,(VDP_control_port).l
		rts

; Opens the note view for RAM_Playing, which has just been requested.
ShowView:
		bsr.s	ClearPlanes
		move.b	#1,(RAM_Screen).w
		lea	(RAM_ItemCount).w,a0		; clear icons, tails and the legend
		moveq	#0,d0
		move.w	#(RAM_Now+CHANNELS*NW_Size-RAM_ItemCount)/2-1,d1
.clear_state:
		move.w	d0,(a0)+
		dbf	d1,.clear_state
		clr.w	(RAM_Composed).w
		clr.w	(RAM_UpCount).w
		clr.w	(RAM_EvLeft).w
		clr.w	(RAM_NowLeft).w
		clr.l	(RAM_Score).w
		clr.w	(RAM_TailLeft).w
		move.w	#2,(RAM_Speed).w
		move.w	#NOTE_ORIGIN,(RAM_Scroll).w

		move.w	(RAM_Playing).w,d0
		bmi.s	.no_score
		bsr.w	EntryAddress
		move.l	EN_Score(a2),d0
		beq.s	.no_score
		btst	#0,d0
		bne.s	.no_score
		cmpi.l	#JB_ImageEnd,d0
		blo.s	.no_score
		cmpi.l	#$400000-SC_Events,d0
		bhs.s	.no_score
		movea.l	d0,a0
		move.w	SC_Speed(a0),d1
		cmpi.w	#SPEED_MIN,d1
		blo.s	.no_score
		cmpi.w	#SPEED_MAX,d1
		bhi.s	.no_score
		move.l	a0,(RAM_Score).w
		move.w	d1,(RAM_Speed).w
		move.w	SC_Count(a0),(RAM_EvLeft).w
		move.w	SC_Count(a0),(RAM_NowLeft).w
		move.w	SC_Count(a0),(RAM_TailLeft).w
		lea	SC_Events(a0),a0
		move.l	a0,(RAM_EvPtr).w
		move.l	a0,(RAM_NowPtr).w
		move.l	a0,(RAM_TailPtr).w
.no_score:
		bsr.w	DrawStaff

		moveq	#1,d0
		moveq	#1,d1
		bsr.w	SetCursor
		move.w	(RAM_Playing).w,d0
		bmi.s	.help
		bsr.w	EntryAddress
		lea	EN_Title(a2),a0
		moveq	#30,d4
		move.w	#ATTR_ACCENT,d3
		bsr.w	DrawFixed
.help:
		moveq	#0,d0
		moveq	#HELP_Y,d1
		bsr.w	SetCursor
		lea	Text_ViewHelp(pc),a0
		move.w	#ATTR_DIM,d3
		bsr.w	DrawString
		move.w	#$8164,(VDP_control_port).l
		rts

; Plane B: the staff lines and the playhead.
DrawStaff:
		moveq	#0,d5			; note area row
.row:
		moveq	#0,d0
		moveq	#VIEW_TOP,d1
		add.w	d5,d1
		lsl.w	#6,d1
		add.w	d1,d1
		addi.w	#$E000,d1
		bsr.w	SetVramWrite
		lea	StaffRows(pc),a0
		moveq	#0,d3
		move.b	(a0,d5.w),d3
		moveq	#0,d6			; column
.column:
		moveq	#0,d0
		tst.b	d3
		beq.s	.space
		moveq	#TILE_STAFF,d0
.space:
		cmpi.w	#PLAYHEAD_X/8,d6
		bne.s	.put
		moveq	#TILE_HEAD,d0
		tst.b	d3
		beq.s	.put
		moveq	#TILE_STAFF_HEAD,d0
.put:
		move.w	d0,(VDP_data_port).l
		addq.w	#1,d6
		cmpi.w	#64,d6
		blo.s	.column
		addq.w	#1,d5
		cmpi.w	#VIEW_ROWS,d5
		blo.s	.row
		rts

; ---------------------------------------------------------------------------
; Runs at the start of VBlank: scrolls the note area and uploads the columns
; UpdateView drew last frame.
VBlankWork:
		tst.b	(RAM_Screen).w
		beq.s	.done
		move.w	#$8F20,(VDP_control_port).l	; one word per cell row
		move.w	#$FC00+VIEW_TOP*32,d1
		bsr.w	SetVramWrite
		move.w	(RAM_Scroll).w,d0
		moveq	#VIEW_ROWS-1,d1
.scroll:
		move.w	d0,(VDP_data_port).l
		dbf	d1,.scroll
		move.w	#$8F02,(VDP_control_port).l
		move.w	(RAM_UpCount).w,d7
		beq.s	.done
		lea	(RAM_ColumnBuffer).w,a0
		move.w	(RAM_UpColumn).w,d0
		bsr.s	UploadColumn
		cmpi.w	#2,d7
		bne.s	.uploaded
		lea	(RAM_ColumnBuffer+COLUMN_BYTES).w,a0
		move.w	(RAM_UpColumn+2).w,d0
		bsr.s	UploadColumn
.uploaded:
		clr.w	(RAM_UpCount).w
.done:
		rts

; d0.w = column, a0 = its tiles. Writes the slot and points plane A at it.
UploadColumn:
		moveq	#0,d1
		move.w	d0,d1
		divu.w	#SLOTS,d1
		swap	d1
		mulu.w	#VIEW_ROWS,d1
		addi.w	#SLOT_TILE,d1
		move.w	d1,d4			; first tile
		lsl.w	#5,d1
		bsr.w	SetVramWrite
		move.w	#COLUMN_BYTES/4-1,d3
.tiles:
		move.l	(a0)+,(VDP_data_port).l
		dbf	d3,.tiles
		move.w	#$8F80,(VDP_control_port).l	; down one plane row per word
		move.w	d0,d1
		andi.w	#63,d1
		add.w	d1,d1
		addi.w	#$C000+VIEW_TOP*128,d1
		bsr.w	SetVramWrite
		moveq	#VIEW_ROWS-1,d3
.names:
		move.w	d4,(VDP_data_port).l
		addq.w	#1,d4
		dbf	d3,.names
		move.w	#$8F02,(VDP_control_port).l
		rts

; ---------------------------------------------------------------------------
; Sets the scroll, draws up to two new columns at the right edge and moves
; the legend's cursor to the playhead.
UpdateView:
		; This scroll reaches the screen after the next VBlank, while the
		; driver plays the next update. Aim one update ahead to match it.
		move.l	(RAM_SongFrame).w,d0
		addq.l	#1,d0
		bpl.s	.started
		moveq	#0,d0
.started:
		cmpi.l	#$FFFF,d0
		bls.s	.in_range
		move.l	#$FFFF,d0
.in_range:
		mulu.w	(RAM_Speed).w,d0	; pixels scrolled: every update moves the same whole number
		move.w	#NOTE_ORIGIN,d1
		sub.w	d0,d1
		move.w	d1,(RAM_Scroll).w
		addi.l	#320-NOTE_ORIGIN,d0
		lsr.l	#3,d0
		addq.l	#1,d0
		cmpi.l	#$FFFF,d0
		bls.s	.limit
		move.l	#$FFFF,d0
.limit:
		move.w	d0,d5			; last column needed
		tst.w	(RAM_UpCount).w
		bne.s	.now
		lea	(RAM_ColumnBuffer).w,a1
		lea	(RAM_UpColumn).w,a3
		moveq	#2-1,d7
.compose:
		move.w	(RAM_Composed).w,d0
		cmp.w	d5,d0
		bhi.s	.now
		cmpi.w	#$FFFF,d0
		beq.s	.now
		move.w	d0,(a3)+
		movem.l	d5/d7/a1/a3,-(sp)
		bsr.w	ComposeColumn
		movem.l	(sp)+,d5/d7/a1/a3
		addq.w	#1,(RAM_Composed).w
		addq.w	#1,(RAM_UpCount).w
		lea	COLUMN_BYTES(a1),a1
		dbf	d7,.compose

.now:
		move.l	(RAM_SongFrame).w,d0
		move.w	(RAM_NowLeft).w,d1
		beq.s	.now_done
		movea.l	(RAM_NowPtr).w,a0
.now_event:
		moveq	#0,d2
		move.w	EV_Frame(a0),d2
		cmp.l	d0,d2
		bgt.s	.now_store
		moveq	#0,d3
		move.b	EV_Channel(a0),d3
		cmpi.w	#CHANNELS,d3
		bhs.s	.now_next
		lsl.w	#2,d3
		lea	(RAM_Now).w,a2
		adda.w	d3,a2
		move.w	EV_Length(a0),d4
		cmpi.w	#6,d4			; light drum hits and short notes for 6 updates
		bhs.s	.long
		moveq	#6,d4
.long:
		add.w	d2,d4
		bcc.s	.end
		move.w	#$FFFF,d4
.end:
		move.w	d4,NW_End(a2)
		move.b	EV_Pitch(a0),NW_Pitch(a2)
.now_next:
		addq.l	#EV_Size,a0
		subq.w	#1,d1
		bne.s	.now_event
.now_store:
		move.l	a0,(RAM_NowPtr).w
		move.w	d1,(RAM_NowLeft).w
.now_done:
		rts

; ---------------------------------------------------------------------------
; d0.w = column, a1 = 672-byte buffer. Column c covers note area pixels 8c to
; 8c+7. Icons, sharps and tails are drawn at their exact pixels, so an icon
; can straddle two columns. Pixel positions are words and wrap at 64K; every
; comparison takes the difference from the column's first pixel.
ComposeColumn:
		movea.l	a1,a0
		moveq	#0,d1
		move.w	#COLUMN_BYTES/4-1,d2
.clear:
		move.l	d1,(a0)+
		dbf	d2,.clear
		tst.l	(RAM_Score).w
		beq.w	.done
		move.w	d0,d7
		lsl.w	#3,d7			; first pixel of the column
		move.w	(RAM_Speed).w,d6

		; Start the tails of notes whose icon starts in this column or
		; earlier. A replaced tail first draws its last pixels here.
		movea.l	(RAM_TailPtr).w,a0
		move.w	(RAM_TailLeft).w,d4
		beq.s	.tails_started
.tail_event:
		move.w	EV_Frame(a0),d1
		mulu.w	d6,d1
		addq.w	#ICON_OFFSET,d1		; icon x
		move.w	d1,d2
		sub.w	d7,d2
		cmpi.w	#8,d2
		bge.s	.tails_started
		moveq	#0,d3
		move.w	EV_Length(a0),d3
		beq.s	.tail_next
		moveq	#0,d2
		move.b	EV_Channel(a0),d2
		cmpi.w	#CHANNELS,d2
		bhs.s	.tail_next
		lsl.w	#3,d2
		lea	(RAM_Tails).w,a3
		adda.w	d2,a3
		movem.l	d1/d3,-(sp)
		bsr.w	DrawTail
		movem.l	(sp)+,d1/d3
		mulu.w	d6,d3
		cmpi.l	#30000,d3
		bls.s	.tail_length
		move.l	#30000,d3
.tail_length:
		add.w	d1,d3
		move.w	d3,TL_End(a3)		; where the note ends
		addq.w	#4,d1
		move.w	d1,TL_Start(a3)		; from the icon's centre
		move.b	EV_Y(a0),TL_Y(a3)
.tail_next:
		addq.l	#EV_Size,a0
		subq.w	#1,d4
		bne.s	.tail_event
.tails_started:
		move.l	a0,(RAM_TailPtr).w
		move.w	d4,(RAM_TailLeft).w

		lea	(RAM_Tails).w,a3
		moveq	#CHANNELS-1,d5
.tails:
		bsr.w	DrawTail
		addq.l	#TL_Size,a3
		dbf	d5,.tails

		; Keep the icons that still reach this column, then add the ones
		; that start within the next 16 pixels: a sharp sits left of its icon.
		lea	(RAM_Items).w,a2
		movea.l	a2,a3
		move.w	(RAM_ItemCount).w,d4
		moveq	#0,d5
		bra.s	.keep_next
.keep:
		move.w	(a2),d1
		sub.w	d7,d1
		cmpi.w	#-8,d1
		ble.s	.drop
		move.l	(a2),(a3)+
		addq.w	#1,d5
.drop:
		addq.l	#4,a2
.keep_next:
		dbf	d4,.keep
		movea.l	(RAM_EvPtr).w,a0
		move.w	(RAM_EvLeft).w,d4
		beq.s	.entered
.enter:
		move.w	EV_Frame(a0),d1
		mulu.w	d6,d1
		addq.w	#ICON_OFFSET,d1
		move.w	d1,d2
		sub.w	d7,d2
		cmpi.w	#16,d2
		bge.s	.entered
		cmpi.w	#MAX_ITEMS,d5
		bhs.s	.enter_next
		move.w	d1,(a3)+
		move.b	EV_Y(a0),(a3)+
		move.b	EV_Icon(a0),(a3)+
		addq.w	#1,d5
.enter_next:
		addq.l	#EV_Size,a0
		subq.w	#1,d4
		bne.s	.enter
.entered:
		move.l	a0,(RAM_EvPtr).w
		move.w	d4,(RAM_EvLeft).w
		move.w	d5,(RAM_ItemCount).w

		lea	(RAM_Items).w,a2	; sharps, under the icons
		move.w	d5,d4
		bra.s	.sharp_next
.sharp:
		tst.b	3(a2)
		bpl.s	.sharp_skip
		move.w	(a2),d2
		sub.w	d7,d2
		subq.w	#6,d2
		moveq	#0,d1
		move.b	2(a2),d1
		moveq	#ICON_SHARP,d3
		bsr.s	BlitIcon
.sharp_skip:
		addq.l	#4,a2
.sharp_next:
		dbf	d4,.sharp

		lea	(RAM_Items).w,a2
		move.w	(RAM_ItemCount).w,d4
		bra.s	.icon_next
.icon:
		move.w	(a2),d2
		sub.w	d7,d2
		moveq	#0,d1
		move.b	2(a2),d1
		moveq	#0,d3
		move.b	3(a2),d3
		andi.b	#$7F,d3
		bsr.s	BlitIcon
		addq.l	#4,a2
.icon_next:
		dbf	d4,.icon
.done:
		rts

; d1.w = top row, d2.w = icon x minus the column's first pixel (-7 to 7),
; d3.w = icon, a1 = column buffer. Shifts each 8-pixel row of the icon and
; its mask into the column. Keeps d4, d7, a1 and a2.
BlitIcon:
		cmpi.w	#-8,d2
		ble.s	.done
		cmpi.w	#8,d2
		bge.s	.done
		cmpi.w	#COLUMN_BYTES/4-8,d1
		bhi.s	.done
		cmpi.w	#ICON_COUNT,d3
		bhs.s	.done
		lsl.w	#5,d3
		lea	Icons(pc),a3
		adda.w	d3,a3
		lea	ICON_COUNT*32(a3),a4	; its mask
		add.w	d1,d1
		add.w	d1,d1
		lea	(a1,d1.w),a0
		moveq	#-1,d1
		moveq	#8-1,d5
		tst.w	d2
		bmi.s	.left
		lsl.w	#2,d2			; 4 bits per pixel
		lsr.l	d2,d1
		not.l	d1			; keep the pixels left of the icon
.right_row:
		move.l	(a4)+,d6
		lsr.l	d2,d6
		or.l	d1,d6
		and.l	(a0),d6
		move.l	(a3)+,d0
		lsr.l	d2,d0
		or.l	d0,d6
		move.l	d6,(a0)+
		dbf	d5,.right_row
.done:
		rts
.left:
		neg.w	d2
		lsl.w	#2,d2
		lsl.l	d2,d1
		not.l	d1			; keep the pixels right of the icon
.left_row:
		move.l	(a4)+,d6
		lsl.l	d2,d6
		or.l	d1,d6
		and.l	(a0),d6
		move.l	(a3)+,d0
		lsl.l	d2,d0
		or.l	d0,d6
		move.l	d6,(a0)+
		dbf	d5,.left_row
		rts

; a3 = a channel's tail, d7.w = the column's first pixel, a1 = column buffer.
; Draws the tail's pixels in this column as a 2-pixel line through the
; icon's middle, and retires a tail that ends before the column.
; Keeps d4-d7, a0-a3.
DrawTail:
		move.w	TL_End(a3),d1
		sub.w	d7,d1
		bgt.s	.live
		move.w	TL_Start(a3),TL_End(a3)	; nothing left to draw
		rts
.live:
		cmpi.w	#8,d1
		ble.s	.end_in
		moveq	#8,d1
.end_in:
		move.w	TL_Start(a3),d0
		sub.w	d7,d0
		bpl.s	.start_in
		moveq	#0,d0
.start_in:
		cmp.w	d1,d0
		bge.s	.done
		moveq	#-1,d2
		lsl.w	#2,d0
		lsr.l	d0,d2
		moveq	#-1,d3
		lsl.w	#2,d1
		lsr.l	d1,d3
		not.l	d3
		and.l	d3,d2			; the line's pixels in this column
		moveq	#0,d0
		move.b	TL_Y(a3),d0
		cmpi.w	#COLUMN_BYTES/4-8,d0
		bhi.s	.done
		addq.w	#3,d0
		lsl.w	#2,d0
		move.l	a3,d1
		subi.l	#RAM_Tails,d1
		lsr.w	#1,d1			; channel * 4
		lea	ChannelInk(pc),a4
		move.l	(a4,d1.w),d3
		and.l	d2,d3
		not.l	d2
		move.l	(a1,d0.w),d1
		and.l	d2,d1
		or.l	d3,d1
		move.l	d1,(a1,d0.w)
		move.l	4(a1,d0.w),d1
		and.l	d2,d1
		or.l	d3,d1
		move.l	d1,4(a1,d0.w)
.done:
		rts

; ---------------------------------------------------------------------------
; Time, and a legend of every channel with the note it is playing.
DrawView:
		bsr.w	DrawTime
		moveq	#0,d5			; channel
.slot:
		move.w	d5,d0
		andi.w	#3,d0
		mulu.w	#9,d0
		addq.w	#2,d0
		move.w	d5,d1
		lsr.w	#2,d1
		addi.w	#LEGEND_Y,d1
		bsr.w	SetCursor
		move.w	d5,d0
		addq.w	#ICON_TILE,d0
		move.w	d0,(VDP_data_port).l

		lea	(RAM_Now).w,a2
		move.w	d5,d0
		lsl.w	#2,d0
		adda.w	d0,a2
		move.w	#ATTR_DIM,d3
		moveq	#0,d4			; sounding
		move.l	(RAM_SongFrame).w,d6
		bmi.s	.label
		moveq	#0,d0
		move.w	NW_End(a2),d0
		cmp.l	d0,d6
		bhs.s	.label
		move.w	#ATTR_TEXT,d3
		moveq	#1,d4
.label:
		lea	LegendNames(pc),a0
		move.w	d5,d0
		mulu.w	#3,d0
		adda.w	d0,a0
		bsr.s	.three
		moveq	#' ',d0
		bsr.w	DrawChar
		lea	Text_Rest(pc),a0
		tst.w	d4
		beq.s	.text
		lea	Text_Hit(pc),a0
		cmpi.w	#NOISE_CHANNEL,d5
		bhs.s	.text
		moveq	#0,d0
		move.b	NW_Pitch(a2),d0
		divu.w	#12,d0
		move.l	d0,d1
		swap	d1			; pitch class
		subq.w	#1,d0			; octave
		bpl.s	.octave
		moveq	#0,d0
.octave:
		cmpi.w	#9,d0
		bls.s	.digit
		moveq	#9,d0
.digit:
		addi.w	#'0',d0
		move.w	d0,d6
		lea	NoteNames(pc),a0
		add.w	d1,d1
		adda.w	d1,a0
		moveq	#0,d0
		move.b	(a0)+,d0
		bsr.w	DrawChar
		cmpi.b	#'#',(a0)
		bne.s	.natural
		moveq	#'#',d0
		bsr.w	DrawChar
		move.w	d6,d0
		bsr.w	DrawChar
		bra.s	.next
.natural:
		move.w	d6,d0
		bsr.w	DrawChar
		moveq	#' ',d0
		bsr.w	DrawChar
		bra.s	.next
.text:
		bsr.s	.three
.next:
		addq.w	#1,d5
		cmpi.w	#CHANNELS,d5
		blo.w	.slot
		rts
.three:
		moveq	#3-1,d2
.char:
		moveq	#0,d0
		move.b	(a0)+,d0
		bsr.w	DrawChar
		dbf	d2,.char
		rts

; ---------------------------------------------------------------------------
SilencePSG:
		lea	(PSG_input).l,a0
		move.b	#$9F,(a0)
		move.b	#$BF,(a0)
		move.b	#$DF,(a0)
		move.b	#$FF,(a0)
		rts

; ---------------------------------------------------------------------------
	ifdef OPENSMPS
Text_Title:	dc.b "OPENSMPS-DECK JUKEBOX",0
Text_Driver:	dc.b "OPENSMPS Z80  ",0
	else
Text_Title:	dc.b "OPENSMPSDECK JUKEBOX",0
Text_Driver:	dc.b "S&K SOUND DRIVER  ",0
	endif
Text_Songs:	dc.b " SONGS",0
	ifdef OPENSMPS
Text_Empty:	dc.b "NO SONGS. BUILD WITH OPENSMPS-DECK.",0
	else
Text_Empty:	dc.b "NO SONGS. EXPORT WITH OPENSMPSDECK.",0
	endif
Text_Help:	dc.b "U/D SELECT A/C/START PLAY B STOP < FADE",0
Text_Playing:	dc.b "PLAYING ",0
Text_Stopped:	dc.b "STOPPED",0
Text_Blank:	dc.b 0
Text_ViewHelp:	dc.b "U/D SONG A REDO B STOP < FADE START LIST",0
Text_Hit:	dc.b "HIT"
Text_Rest:	dc.b "---"
LegendNames:	dc.b "FM1FM2FM3FM4FM5FM6PS1PS2PS3NOIDAC"
NoteNames:	dc.b "C C#D D#E F F#G G#A A#B "
; Rows of the note area that carry a staff line: the treble and bass staves,
; then the line above the drum lane.
StaffRows:	dc.b 0,0,0,0,0,1,1,1,1,1,0,1,1,1,1,1,0,0,1,0,0
		even
; Held-note tails, one 8-pixel row per channel in its icon's fill colour.
ChannelInk:	dc.l $44444444,$55555555,$66666666,$77777777,$88888888,$99999999
		dc.l $AAAAAAAA,$BBBBBBBB,$CCCCCCCC,$DDDDDDDD,$EEEEEEEE

; Public-domain X11 misc-fixed 5x8, converted by Jukebox/tools/make_font.py.
Font:		binclude "Jukebox/font.bin"
Font_End:
		even

; Original 8x8 icons, then their AND masks, from Jukebox/tools/make_icons.py.
Icons:		binclude "Jukebox/icons.bin"
		even

FrontEndEnd:
	if FrontEndEnd > JB_Manifest
		fatal "The front end must end before JB_Manifest, but ends at $\{FrontEndEnd}"
	endif

		END
