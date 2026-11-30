; ===========================================================================
; OpenSMPSDeck S3K jukebox front end
; ===========================================================================
; Boots to a song list and plays songs on the Sonic & Knuckles Z80 sound
; driver. This file holds original code and no retail code or data. The
; OpenSMPSDeck exporter completes the image from the player's verified
; retail ROM:
;
;   JB_Driver    the decompressed 8 KB Z80 driver image (Z80 RAM 0000-1FFF)
;   JB_Manifest  the song list and each song's Z80 RAM writes
;   sound banks  copied byte for byte to their retail ROM addresses
;   song banks   one 32 KB bank per song, in space the retail sound does not use
;
; Each play reloads the driver image, applies the song's Z80 RAM writes and
; releases the Z80. It then waits PLAY_DELAY frames and requests the song's
; music ID. This is the same sequence as retail SndDrvInit plus Play_Music.
;
; See Jukebox/README.md for the manifest layout. OpenSMPSDeck reads
; jukebox.lst to locate the labels marked "exporter contract".
; ===========================================================================

		cpu 68000
		include "sonic3k.macrosetup.asm"	; AS options and the FF-padding org macro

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

; Z80 driver variables (Sound/Z80 Sound Driver.asm, fix_sndbugs = 0)
zPalFlag =		$1C02
zMusicNumber =		$1C0A

; ---------------------------------------------------------------------------
; Exporter contract
; ---------------------------------------------------------------------------
JB_Manifest =		$10000	; manifest, at most JB_ManifestSize bytes
JB_ManifestSize =	$8000
JB_Driver =		$18000	; 8 KB Z80 RAM image
JB_DriverSize =		$2000
JB_ImageEnd =		$1A000	; first byte the exporter may use for other data

JB_Magic =		'OSDJ'
JB_Version =		1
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
EN_Size =		48

PLAY_DELAY =		8	; frames between driver release and the music request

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
System_stack =		$FFFFFE00

; Pad bits after ReadPad
PAD_Up =		0
PAD_Down =		1
PAD_B =			4

; Screen
LIST_X =		1
LIST_Y =		4
LIST_ROWS =		19
ATTR_TEXT =		0<<13
ATTR_CURSOR =		1<<13
ATTR_DIM =		2<<13
ATTR_ACCENT =		3<<13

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
		dc.b "OPENSMPSDECK JUKEBOX                            "
		dc.b "OPENSMPSDECK JUKEBOX                            "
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

VInt:
		addq.l	#1,(RAM_Frame).w
		st	(RAM_VFlag).w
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

MainLoop:
		bsr.w	WaitVBlank
		bsr.w	ReadPad
		bsr.w	HandleInput
		bsr.w	UpdatePlay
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
		rts
.tick:
		tst.w	(RAM_Playing).w
		bmi.s	.done
		addq.l	#1,(RAM_Ticks).w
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
		rts
.not_play:
		btst	#PAD_B,d2
		beq.s	.done
		moveq	#-1,d0
		bsr.w	PlayEntry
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
		rts

VDPRegisters:
		dc.w $8004	; HInt off
		dc.w $8124	; display off, VInt on, mode 5
		dc.w $8230	; plane A $C000
		dc.w $8334	; window $D000
		dc.w $8407	; plane B $E000
		dc.w $8578	; sprites $F000
		dc.w $8700	; backdrop palette 0 colour 0
		dc.w $8AFF
		dc.w $8B00	; full-screen scrolling
		dc.w $8C81	; 40 cells
		dc.w $8D3F	; HScroll $FC00
		dc.w $8F02	; auto-increment 2
		dc.w $9001	; 64x32 planes
		dc.w $9100
		dc.w $9200
VDPRegisters_End:

; 0BGR. Colour 1 is ink and colour 2 is the font's shadow.
Palette:
		dc.w $0400,$0EEE,$0200,0,0,0,0,0,0,0,0,0,0,0,0,0	; text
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

; ---------------------------------------------------------------------------
SilencePSG:
		lea	(PSG_input).l,a0
		move.b	#$9F,(a0)
		move.b	#$BF,(a0)
		move.b	#$DF,(a0)
		move.b	#$FF,(a0)
		rts

; ---------------------------------------------------------------------------
Text_Title:	dc.b "OPENSMPSDECK JUKEBOX",0
Text_Driver:	dc.b "S&K SOUND DRIVER  ",0
Text_Songs:	dc.b " SONGS",0
Text_Empty:	dc.b "NO SONGS. EXPORT WITH OPENSMPSDECK.",0
Text_Help:	dc.b "UP/DOWN SELECT  A/C/START PLAY  B STOP",0
Text_Playing:	dc.b "PLAYING ",0
Text_Stopped:	dc.b "STOPPED",0
Text_Blank:	dc.b 0
		even

; Public-domain X11 misc-fixed 5x8, converted by Jukebox/tools/make_font.py.
Font:		binclude "Jukebox/font.bin"
Font_End:
		even

FrontEndEnd:
	if FrontEndEnd > JB_Manifest
		fatal "The front end must end before JB_Manifest, but ends at $\{FrontEndEnd}"
	endif

		END
