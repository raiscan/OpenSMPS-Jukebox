; SPDX-License-Identifier: MIT
;
; OpenSMPS Z80 player
; ===================
;
; An independently written Mega Drive Z80 music driver that plays the
; S3K dialect of SMPS Z80 Type 2 music produced by OpenSMPS-Deck.
;
; Interfaces:
;   standalone/spec/host.md   mailbox, banks and directories
;   standalone/spec/music.md  song format and playback semantics
; Implemented subset and limits: standalone/driver/README.md
;
; Copyright (c) 2026 OpenSMPS contributors
;
; Build (from standalone/driver):  ./build.sh
;
; Register conventions:
;   IX   current track
;   HL   stream pointer while a track's byte stream is parsed
;   AF'  scratch for the YM write helpers only
;   B'   ParseUnit flag budget (EXX only in the parser)
;   IY   unused

	cpu	z80
	listing	purecode

; ---------------------------------------------------------------------------
; Tunables
; ---------------------------------------------------------------------------
IRQ_PAD		equ	20	; djnz passes that hold the V-blank handler past the INT pulse
FADE_RATE	equ	3	; music updates per fade step
FADE_STEPS	equ	72	; fade steps before silence (72*3 = 216 updates)
FADE_DAC_CUT	equ	24	; fade step at which DAC playback stops
MAX_DEPTH	equ	4	; F8 call nesting depth per track
PARSE_GUARD	equ	250	; coordination flags per stream unit before a track is stopped
DAC_COMPENSATE	equ	1	; 1: skip ahead in a sample by the time sequencing took
FRAME_NTSC	equ	262*228	; Z80 cycles per V-blank
FRAME_PAL	equ	313*228

; ---------------------------------------------------------------------------
; Hardware
; ---------------------------------------------------------------------------
YM_ST		equ	4000h	; YM2612 status (read)
YM_A0		equ	4000h	; part I address
YM_D0		equ	4001h	; part I data
YM_A1		equ	4002h	; part II address
YM_D1		equ	4003h	; part II data
BANK_REG	equ	6000h	; 68000 window bank shift register
PSG_PORT	equ	7F11h	; SN76489

; ---------------------------------------------------------------------------
; Mailbox (host.md) and telemetry
; ---------------------------------------------------------------------------
MB_CMD		equ	1FF0h	; 00 idle, 01 play, E1 fade, FF stop
MB_REGION	equ	1FF1h	; 0 NTSC, 1 PAL
MB_BANK		equ	1FF2h	; music bank (ROM offset >> 15)
MB_SONG		equ	1FF3h	; song header address in the window
MB_PSGENV	equ	1FF5h	; PSG volume envelope directory
MB_MODENV	equ	1FF7h	; modulation envelope directory
MB_DAC		equ	1FF9h	; DAC sample directory

ST_STATUS	equ	1FFBh	; driver state, see STAT_*
ST_UPDATES	equ	1FFCh	; music updates run (wraps)
ST_TICKS	equ	1FFDh	; V-blank interrupts seen (wraps)
ST_LATE		equ	1FFEh	; ticks serviced after the next one had arrived (wraps)
ST_ERROR	equ	1FFFh	; sticky error bits, see ERR_*

STACK_TOP	equ	1FF0h

STAT_IDLE	equ	00h	; waiting for a play command
STAT_PLAYING	equ	01h
STAT_FADING	equ	02h
STAT_ENDED	equ	03h	; every track reached F2/E3
STAT_STOPPED	equ	04h	; stop command
STAT_FADED	equ	05h	; fade finished and the chips were silenced

ERR_FLAG	equ	01h	; unsupported coordination flag or option (see README)
ERR_STACK	equ	02h	; F8 call stack overflow or F9 underflow (track stopped)
ERR_GUARD	equ	04h	; too many flags without a note (track stopped)
ERR_HEADER	equ	08h	; header declared more channels than supported

; ---------------------------------------------------------------------------
; Track record
; ---------------------------------------------------------------------------
TR_FLAGS	equ	0	; see F_* bits
TR_KIND		equ	1	; K_DAC, K_FM, K_PSG
TR_CHAN		equ	2	; FM key code 0,1,2,4,5,6 / PSG 80h,A0h,C0h / DAC 06h
TR_CHOFF	equ	3	; FM channel offset inside its port (0..2)
TR_PORT		equ	4	; FM port (0 = part I, 1 = part II)
TR_PTR		equ	5	; word: stream pointer
TR_DIV		equ	7	; dividing timing
TR_DUR		equ	8	; ticks left (0 = 256)
TR_SAVEDUR	equ	9	; last scaled duration (0 = 256)
TR_NOTE		equ	10	; last note byte (80h = rest)
TR_KEY		equ	11	; key offset (signed)
TR_VOL		equ	12	; volume offset (attenuation)
TR_PAN		equ	13	; FM B4h value (pan, AMS, FMS)
TR_DETUNE	equ	14	; signed detune
TR_FILL		equ	15	; note fill reload
TR_FILLCNT	equ	16	; note fill counter
TR_BASE		equ	17	; word: FM packed block/fnum or PSG period of the note
TR_ENVID	equ	19	; PSG volume envelope (0 = none)
TR_ENVPOS	equ	20
TR_ENVVAL	equ	21
TR_MODCTL	equ	22	; 0 none, 80h custom F0 modulation, 1..7Fh modulation envelope
TR_MDELAY	equ	23	; pending F0 parameters
TR_MRATE	equ	24
TR_MDELTA	equ	25
TR_MSTEPS	equ	26
TR_MDLYC	equ	27	; live F0 counters
TR_MRATEC	equ	28
TR_MSTEPC	equ	29
TR_MCURDELTA	equ	30
TR_MACC		equ	31	; word
TR_MENVPOS	equ	33	; modulation envelope state
TR_MENVMULT	equ	34
TR_MENVCACHE	equ	35	; word
TR_TL		equ	37	; 4 raw TL bytes of the current voice, stored slot order
TR_ALGO		equ	41	; feedback/algorithm byte of the current voice
TR_NOISE	equ	42	; PSG noise byte written by F3
TR_FVENV	equ	43	; FM volume envelope (FF 06), 0 = off
TR_FVMASK	equ	44
TR_FVPOS	equ	45
TR_FVVAL	equ	46
TR_SP		equ	47	; F8 call depth
TR_LOOP		equ	48	; 8 loop counters (F7 index & 7)
TR_STACK	equ	56	; MAX_DEPTH return addresses
TR_VOICEID	equ	64	; voice in the channel's registers (FFh = unknown)
TR_LASTFREQ	equ	65	; word: frequency/period last written
TR_LASTVOL	equ	67	; PSG: volume byte last written
TR_FADE		equ	68	; last fade level included in the FM TLs
TR_SIZE		equ	72

	if TR_STACK+2*MAX_DEPTH > TR_VOICEID
	error "track record overflow"
	endif

; TR_FLAGS bits
F_ACTIVE	equ	7
F_FCACHE	equ	6	; TR_LASTFREQ matches the chip
F_VCACHE	equ	5	; TR_LASTVOL matches the chip
F_TIE		equ	4	; E7: next unit does not attack
F_HOLD		equ	3	; modulation envelope parked on 81h/83h
F_VOICE		equ	2	; an FM voice has been uploaded
F_REST		equ	1
F_NOISE		equ	0	; PSG noise mode (F3)

K_DAC		equ	0
K_FM		equ	1
K_PSG		equ	2

NUM_TRACKS	equ	9	; DAC, FM1..FM5, PSG1..PSG3
SLOT_PSG	equ	6

; ---------------------------------------------------------------------------
; RAM (zero in the image; cleared again only before a second song)
; ---------------------------------------------------------------------------
RAM_START	equ	1C00h
_ram		set	RAM_START
rvar		macro	name,size
name		equ	_ram
_ram		set	_ram+size
		endm

	rvar	Tracks,NUM_TRACKS*TR_SIZE
	rvar	SongBase,2	; song header address
	rvar	VoiceTbl,2	; voice table address, 0 = none
	rvar	PsgEnvDir,2
	rvar	ModEnvDir,2
	rvar	DacDir,2
	rvar	DacPtr,2	; streaming state
	rvar	DacPairs,2	; sample pairs left
	rvar	DacResume,2	; DacPairs when streaming last resumed
	rvar	DacExpect,2	; sample pairs per frame, 8.7 fixed point
	rvar	DacFrac,1	; carried fraction of a pair (7 bits)
	rvar	DacPartial,1	; new hit started during a partial frame
	rvar	DacOdd,1
	rvar	DacRate,1
	rvar	DacBank,1
	rvar	DacActive,1
	rvar	MusicBank,1
	rvar	CurBank,1	; bank register shadow
	rvar	BankValid,1	; must follow CurBank
	rvar	Tempo,1
	rvar	TempoAcc,1
	rvar	Playing,1
	rvar	SongLoaded,1
	rvar	Preloaded,1	; boot uploaded leading voices for SongBase/MusicBank
	rvar	FirstFrame,1
	rvar	TicksDone,1
	rvar	Region,1
	rvar	PalCount,1
	rvar	Fading,1
	rvar	FadeLevel,1
	rvar	FadeTimer,1
	rvar	HdrFM,1
	rvar	HdrPSG,1
	rvar	HdrDiv,1
RAM_END		equ	_ram

	if RAM_END > STACK_TOP-100h
	error "RAM variables reach into the stack area"
	endif

; ===========================================================================
; Vectors
; ===========================================================================
	org	0
Reset:
	di
	im	1
	ld	sp,STACK_TOP
	jp	Init

	org	10h
	db	"OpenSMPS Z80 r3",0	; identification for the packager

; V-blank (IM 1). Counts the tick and stays in the handler long enough for
; the INT pulse to end before interrupts are re-enabled, so one V-blank is
; counted exactly once. All other work runs in the foreground.
	org	38h
Irq:
	push	af
	ld	a,(ST_TICKS)
	inc	a
	ld	(ST_TICKS),a
	push	bc
	ld	b,IRQ_PAD
.pad:	djnz	.pad
	pop	bc
	pop	af
	ei
	ret

; ===========================================================================
; Start-up and scheduler
; ===========================================================================
Init:
	xor	a
	ld	(ST_STATUS),a
	ld	(ST_UPDATES),a
	ld	(ST_TICKS),a
	ld	(ST_LATE),a
	ld	(ST_ERROR),a
	ld	hl,Tracks+NUM_TRACKS*TR_SIZE	; globals (the tracks are zero)
	ld	de,Tracks+NUM_TRACKS*TR_SIZE+1
	ld	bc,RAM_END-(Tracks+NUM_TRACKS*TR_SIZE)-1
	ld	(hl),a
	ldir
	call	InitChips
	call	Preload
	ei

; Commands are taken as soon as they appear; music runs once per V-blank.
MainLoop:
	ld	a,(MB_CMD)
	or	a
	call	nz,TakeCommand
	ld	a,(ST_TICKS)
	ld	hl,TicksDone
	cp	(hl)
	jr	z,.idle
	inc	(hl)
	sub	(hl)
	jr	z,.ontime
	ld	hl,ST_LATE
	inc	(hl)
.ontime:
	call	ServiceTick
	jr	MainLoop
.idle:
	ld	a,(DacActive)
	or	a
	jr	z,MainLoop
	call	DacRun
	jr	MainLoop

; One V-blank: the music update, twice on every fifth PAL frame.
ServiceTick:
	ld	a,(Playing)
	or	a
	ret	z
	if DAC_COMPENSATE
	call	DacCompensate
	endif
	call	MusicService
	ld	a,(Region)
	or	a
	ret	z
	ld	hl,PalCount
	dec	(hl)
	ret	nz
	ld	(hl),5
	ld	a,(Playing)
	or	a
	ret	z
	jp	MusicService

TakeCommand:
	ld	b,a
	xor	a
	ld	(MB_CMD),a
	ld	a,b
	cp	01h
	jr	z,.play
	cp	0E1h
	jp	z,CmdFade
	cp	0FFh
	jp	z,CmdStop
	ret
.play:	call	CmdPlay
	ld	a,(ST_TICKS)		; the next V-blank runs frame 1
	ld	(TicksDone),a
	jp	MusicService		; frame 0 runs now

; ---------------------------------------------------------------------------
; Commands
; ---------------------------------------------------------------------------
CmdStop:
	call	SilenceAll
	xor	a
	ld	(Playing),a
	ld	(Fading),a
	ld	(FadeLevel),a
	ld	a,STAT_STOPPED
	ld	(ST_STATUS),a
	ret

CmdFade:
	ld	a,(Playing)
	or	a
	ret	z
	ld	a,(Fading)
	or	a
	ret	nz
	inc	a
	ld	(Fading),a
	ld	a,FADE_RATE
	ld	(FadeTimer),a
	ld	a,STAT_FADING
	ld	(ST_STATUS),a
	ret

CmdPlay:
	ld	a,(SongLoaded)		; the boot already silenced a fresh image
	or	a
	jr	nz,.again
	ld	a,(Preloaded)
	or	a
	jr	z,.fresh
	ld	hl,(MB_SONG)		; keep the preloaded voices only for that song
	ld	de,(SongBase)
	or	a
	sbc	hl,de
	jr	nz,.clear
	ld	a,(MB_BANK)
	ld	hl,MusicBank
	cp	(hl)
	jr	z,.fresh
	jr	.clear
.again:	call	SilenceAll
	ld	a,0B6h			; FM6/DAC back to L+R (the boot set it on a fresh image)
	ld	c,0C0h
	call	WriteYM1
.clear:	ld	hl,Tracks
	ld	de,Tracks+1
	ld	bc,NUM_TRACKS*TR_SIZE-1
	ld	(hl),0
	ldir
.fresh:	ld	a,1
	ld	(SongLoaded),a
	xor	a
	ld	(Playing),a
	ld	(Fading),a
	ld	(FadeLevel),a
	ld	(DacActive),a
	ld	a,(MB_REGION)
	ld	(Region),a
	ld	a,5
	ld	(PalCount),a
	ld	hl,(MB_PSGENV)
	ld	(PsgEnvDir),hl
	ld	hl,(MB_MODENV)
	ld	(ModEnvDir),hl
	ld	hl,(MB_DAC)
	ld	(DacDir),hl
	ld	a,(MB_BANK)
	ld	(MusicBank),a
	call	SelectBank
	ld	hl,(MB_SONG)
	ld	(SongBase),hl
	ld	e,(hl)			; voice table
	inc	hl
	ld	d,(hl)
	inc	hl
	ld	a,d
	or	e
	jr	z,.novoice
	push	hl
	ld	hl,(SongBase)
	add	hl,de
	ex	de,hl
	pop	hl
.novoice:
	ld	(VoiceTbl),de
	ld	a,(hl)
	inc	hl
	ld	(HdrFM),a
	ld	a,(hl)
	inc	hl
	ld	(HdrPSG),a
	ld	a,(hl)
	inc	hl
	ld	(HdrDiv),a
	ld	a,(hl)
	inc	hl
	ld	(Tempo),a
	ld	(TempoAcc),a
	; DAC and FM entries: slot 0 is the DAC, 1..5 are FM1..FM5
	ld	ix,Tracks
	ld	a,(HdrFM)
	ld	b,a
	ld	c,0
.fm:	ld	a,b
	or	a
	jr	z,.fmdone
	ld	a,c
	cp	6
	jr	nc,.fmskip
	push	bc
	call	InitFMEntry
	pop	bc
	ld	de,TR_SIZE
	add	ix,de
	jr	.fmnext
.fmskip:
	ld	de,4
	add	hl,de
	ld	a,ERR_HEADER
	call	SetError
.fmnext:
	inc	c
	dec	b
	jr	.fm
.fmdone:
	ld	ix,Tracks+SLOT_PSG*TR_SIZE
	ld	a,(HdrPSG)
	cp	4
	jr	c,.psgn
	ld	a,ERR_HEADER
	call	SetError
	ld	a,3
.psgn:	or	a
	jr	z,.psgdone
	ld	b,a
	ld	c,0
.psg:	push	bc
	call	InitPSGEntry
	pop	bc
	ld	de,TR_SIZE
	add	ix,de
	inc	c
	djnz	.psg
.psgdone:
	ld	a,1
	ld	(Playing),a
	ld	(FirstFrame),a
	ld	a,STAT_PLAYING
	ld	(ST_STATUS),a
	ret

; IX = slot, HL = header entry, C = entry index (0 = DAC). HL advances by 4.
InitFMEntry:
	call	InitTrackCommon
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_KEY),a
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_VOL),a
	ld	(ix+TR_PORT),1
	ld	a,c
	or	a
	jr	nz,.fm
	ld	(ix+TR_KIND),K_DAC
	ld	(ix+TR_CHAN),06h
	ld	(ix+TR_CHOFF),2
	ret
.fm:	ld	(ix+TR_KIND),K_FM
	dec	a			; 0..4
	cp	3
	jr	c,.part1
	inc	a			; FM4 = 4, FM5 = 5
	ld	(ix+TR_CHAN),a
	sub	4
	ld	(ix+TR_CHOFF),a
	ret
.part1:	ld	(ix+TR_CHAN),a
	ld	(ix+TR_CHOFF),a
	ld	(ix+TR_PORT),0
	ret

; IX = slot, HL = header entry, C = PSG index. HL advances by 6.
InitPSGEntry:
	call	InitTrackCommon
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_KEY),a
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_VOL),a
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_MODCTL),a
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_ENVID),a
	ld	(ix+TR_KIND),K_PSG
	ld	a,c
	rrca
	rrca
	rrca
	or	80h
	ld	(ix+TR_CHAN),a
	ret

; Reads the stream pointer of a header entry and sets the per-track defaults.
InitTrackCommon:
	ld	e,(hl)
	inc	hl
	ld	d,(hl)
	inc	hl
	ld	a,(HdrDiv)
	ld	(ix+TR_DIV),a
	ld	(ix+TR_SAVEDUR),a	; scaled duration of 1
	ld	(ix+TR_DUR),1
	ld	(ix+TR_PAN),0C0h
	ld	(ix+TR_NOTE),80h
	bit	F_VOICE,(ix+TR_FLAGS)	; a voice preloaded at boot stays valid
	jr	nz,.voice
	ld	(ix+TR_VOICEID),0FFh
.voice:	ld	a,d
	or	e
	ret	z			; null pointer: track stays inactive
	bit	7,d
	ret	nz			; outside the 32 KiB song bank
	push	hl
	ld	hl,(SongBase)
	add	hl,de
	ld	(ix+TR_PTR),l
	ld	(ix+TR_PTR+1),h
	pop	hl
	ret	c			; wrapped past the window
	set	F_ACTIVE,(ix+TR_FLAGS)
	ret

; Boot: the host installs the mailbox before reset and starts the song some
; frames later. Each FM track whose stream opens with EF gets that voice now,
; so the song's first frame does not have to upload them all at once.
Preload:
	ld	hl,(MB_SONG)
	bit	7,h
	ret	z			; nothing in the window
	ld	(SongBase),hl
	ld	a,(MB_BANK)
	ld	(MusicBank),a
	call	SelectBank
	ld	hl,(SongBase)
	ld	e,(hl)
	inc	hl
	ld	d,(hl)
	inc	hl
	ld	a,d
	or	e
	ret	z			; no voice table
	push	hl
	ld	hl,(SongBase)
	add	hl,de
	ld	(VoiceTbl),hl
	pop	hl
	ld	a,(hl)			; FM entries including the DAC
	cp	7
	jr	c,.count
	ld	a,6
.count:	sub	1
	ret	c
	ret	z
	ld	b,a
	ld	de,8			; skip the counts, divider, tempo and DAC entry
	add	hl,de
	ld	ix,Tracks+TR_SIZE
	ld	c,1
.entry:	push	bc
	call	PreloadEntry
	pop	bc
	ld	de,TR_SIZE
	add	ix,de
	inc	c
	djnz	.entry
	ld	a,1
	ld	(Preloaded),a
	ret

; IX = FM slot, HL = header entry, C = entry index. HL advances by 4.
PreloadEntry:
	call	InitFMEntry
	push	hl
	call	.scan
	pop	hl
	ld	a,(ix+TR_FLAGS)		; only the voice survives until play
	and	1<<F_VOICE
	ld	(ix+TR_FLAGS),a
	ret
.scan:	bit	F_ACTIVE,(ix+TR_FLAGS)
	ret	z
	ld	l,(ix+TR_PTR)
	ld	h,(ix+TR_PTR+1)
	ld	b,16			; leading flags looked at
.flag:	ld	a,(hl)
	inc	hl
	cp	0EFh
	jr	z,.voice
	sub	0E0h
	ret	c			; a note or duration comes first
	ld	e,a
	ld	d,0
	push	hl
	ld	hl,PreloadSkip
	add	hl,de
	ld	a,(hl)
	pop	hl
	or	a
	jp	m,.special
	ld	e,a
	add	hl,de
	djnz	.flag
	ret
.special:
	inc	a
	ret	z			; FFh: stop looking
	ld	e,(hl)			; F6/F8: follow the pointer
	inc	hl
	ld	d,(hl)
	ld	hl,(SongBase)
	add	hl,de
	djnz	.flag
	ret
.voice:	ld	a,(hl)
	or	a
	ret	m			; global voices are not supported
	ld	(ix+TR_VOICEID),a
	call	SelectTrackPort
	ld	a,(ix+TR_VOICEID)
	jp	FMLoadVoice

; Operand bytes of E0..FF while looking for a leading EF; 80h follows a
; pointer, FFh stops.
PreloadSkip:
	db	1,1,1,0FFh,1,2,1,0	; E0..E7
	db	1,0,1,0FFh,1,1,0FFh,0FFh	; E8..EF
	db	4,2,0FFh,1,1,1,80h,0FFh	; F0..F7
	db	80h,0FFh,0,1,0FFh,0FFh,0FFh,0FFh	; F8..FF

; ===========================================================================
; Music update
; ===========================================================================
MusicService:
	ld	hl,ST_UPDATES
	inc	(hl)
	ld	a,(MusicBank)
	call	SelectBank
	ld	a,(FirstFrame)
	or	a
	jr	nz,.first
	; overflow tempo: a carry delays every track by one tick
	ld	a,(Tempo)
	ld	hl,TempoAcc
	add	a,(hl)
	ld	(hl),a
	jr	nc,.walk
	ld	ix,Tracks
	ld	b,NUM_TRACKS
	ld	de,TR_SIZE
.delay:	inc	(ix+TR_DUR)
	add	ix,de
	djnz	.delay
	jr	.walk
.first:	xor	a
	ld	(FirstFrame),a
.walk:
	ld	a,(Fading)
	or	a
	jr	z,.music
	call	FadeStep
	ld	a,(Playing)
	or	a
	ret	z
.music:
	; The hardware slots never change kind. Direct calls keep the hot
	; path short, leaving more of each V-blank period to feed the DAC.
service	macro	slot,routine
	ld	ix,Tracks+slot*TR_SIZE
	bit	F_ACTIVE,(ix+TR_FLAGS)
	call	nz,routine
	endm
	service	0,UpdateDAC
	service	1,UpdateFM
	service	2,UpdateFM
	service	3,UpdateFM
	service	4,UpdateFM
	service	5,UpdateFM
	service	6,UpdatePSG
	service	7,UpdatePSG
	service	8,UpdatePSG
	ld	a,(Fading)
	or	a
	call	nz,FadeRefresh
	; song end when every track has stopped
	ld	ix,Tracks
	ld	b,NUM_TRACKS
	ld	de,TR_SIZE
.alive:	bit	F_ACTIVE,(ix+TR_FLAGS)
	ret	nz
	add	ix,de
	djnz	.alive
	xor	a
	ld	(Playing),a
	ld	a,STAT_ENDED
	ld	(ST_STATUS),a
	ret

; ---------------------------------------------------------------------------
; DAC track
; ---------------------------------------------------------------------------
UpdateDAC:
	dec	(ix+TR_DUR)
	ret	nz
	call	SelectTrackPort
	call	ParseUnit
	bit	F_ACTIVE,(ix+TR_FLAGS)
	ret	z
	ld	a,(ix+TR_NOTE)		; a bare duration replays the last hit
	cp	81h
	ret	c			; rest: a playing sample continues
	jp	DacTrigger

; ---------------------------------------------------------------------------
; FM track
; ---------------------------------------------------------------------------
UpdateFM:
	dec	(ix+TR_DUR)
	jp	z,FMExpire
	bit	F_REST,(ix+TR_FLAGS)
	ret	nz
	ld	a,(ix+TR_FVENV)
	or	a
	jr	z,.fill
	call	SelectTrackPort
	ld	a,(ix+TR_FVENV)		; port selection uses A
	call	FMVolEnvStep
.fill:	ld	a,(ix+TR_FILLCNT)
	or	a
	jr	z,.nofill
	dec	(ix+TR_FILLCNT)
	jr	nz,.nofill
	bit	F_TIE,(ix+TR_FLAGS)
	ret	nz
	jp	FMKeyOff
.nofill:
	bit	F_HOLD,(ix+TR_FLAGS)
	ret	nz
	; Without modulation a sustain keeps its pitch. A direct YM
	; write can still invalidate the cached frequency.
	ld	a,(ix+TR_MODCTL)
	or	a
	jr	nz,.mod
	bit	F_FCACHE,(ix+TR_FLAGS)
	ret	nz
.mod:	call	ModStep
	ret	c
	call	SelectTrackPort
	jp	FMWriteFreq

FMExpire:
	call	SelectTrackPort
	res	F_TIE,(ix+TR_FLAGS)
	call	ParseUnit
	bit	F_ACTIVE,(ix+TR_FLAGS)
	ret	z
	ld	a,c
	or	a
	jr	z,.bare
	ld	a,(ix+TR_NOTE)
	cp	80h
	jr	z,.rest
	call	FMNoteFreq
.bare:	res	F_REST,(ix+TR_FLAGS)
	bit	F_TIE,(ix+TR_FLAGS)
	jr	nz,.tie
	call	AttackReset
	ld	a,(ix+TR_NOTE)		; no F0 reload when the last note byte was a
	cp	80h			; rest (a bare duration after a rest)
	call	nz,LoadModCounters
	call	ModStep
	jp	c,FMKeyOff		; a held modulation envelope: no new attack
	call	FMKeyOff
	call	FMWriteFreq
	call	FMKeyOn
	ld	a,(ix+TR_FVENV)		; FF 06: the attack restarts the level at 0
	or	a
	ret	z
	ld	a,(ix+TR_FVVAL)
	or	a
	ret	z
	ld	(ix+TR_FVVAL),0
	jp	FMWriteTLs
.tie:	call	ModStep			; a held modulation envelope keeps the old pitch
	ret	c
	jp	FMWriteFreq
.rest:	set	F_REST,(ix+TR_FLAGS)	; a rest keys off even after E7
	bit	F_TIE,(ix+TR_FLAGS)
	jp	nz,FMKeyOff
	ld	a,(ix+TR_FVPOS)		; the FF 06 position survives rests
	push	af
	call	AttackReset
	pop	af
	ld	(ix+TR_FVPOS),a
	jp	FMKeyOff

; TR_BASE = packed block/fnum for TR_NOTE + TR_KEY (8-bit wrap).
FMNoteFreq:
	ld	a,(ix+TR_NOTE)
	sub	81h
	add	a,(ix+TR_KEY)
	ld	b,-1
.div12:	inc	b
	sub	12
	jr	nc,.div12
	add	a,12
	add	a,a
	ld	e,a
	ld	d,0
	ld	hl,FMFnumTable
	add	hl,de
	ld	a,b
	and	7
	add	a,a
	add	a,a
	add	a,a
	inc	hl
	or	(hl)
	ld	(ix+TR_BASE+1),a
	dec	hl
	ld	a,(hl)
	ld	(ix+TR_BASE),a
	ret

FMKeyOff:
	push	bc
	ld	c,(ix+TR_CHAN)
	ld	a,28h
	call	WriteYM0
	pop	bc
	ret

FMKeyOn:
	push	bc
	ld	a,(ix+TR_CHAN)
	or	0F0h
	ld	c,a
	ld	a,28h
	call	WriteYM0
	pop	bc
	ret

; Writes A4h/A0h with base + detune + modulation when it changed.
FMWriteFreq:
	call	TrackFreq
	bit	F_FCACHE,(ix+TR_FLAGS)
	jr	z,.write
	ld	a,l
	cp	(ix+TR_LASTFREQ)
	jr	nz,.write
	ld	a,h
	cp	(ix+TR_LASTFREQ+1)
	ret	z
.write:	ld	(ix+TR_LASTFREQ),l
	ld	(ix+TR_LASTFREQ+1),h
	set	F_FCACHE,(ix+TR_FLAGS)
	ld	a,h			; block and F-number bits 10..8
	and	3Fh
	ld	c,a
	ld	a,0A4h
	call	WriteFMReg
	ld	c,l
	ld	a,0A0h
	jp	WriteFMReg

; HL = base + detune + modulation offset.
TrackFreq:
	ld	a,(ix+TR_MODCTL)
	or	a
	jr	z,.nomod
	jp	m,.custom
	ld	e,(ix+TR_MENVCACHE)
	ld	d,(ix+TR_MENVCACHE+1)
	jr	.add
.custom:
	ld	e,(ix+TR_MACC)
	ld	d,(ix+TR_MACC+1)
.add:	ld	l,(ix+TR_BASE)
	ld	h,(ix+TR_BASE+1)
	add	hl,de
	jr	.detune
.nomod:	ld	l,(ix+TR_BASE)
	ld	h,(ix+TR_BASE+1)
.detune:
	ld	a,(ix+TR_DETUNE)
	or	a
	ret	z
	ld	e,a
	add	a,a
	sbc	a,a
	ld	d,a
	add	hl,de
	ret

; Uploads voice A from the song's voice table (EF on FM).
FMLoadVoice:
	ld	hl,(VoiceTbl)
	ld	e,a
	ld	a,h
	or	l
	ret	z
	ld	d,0
	push	hl
	ld	l,e
	ld	h,d
	add	hl,hl
	add	hl,hl
	add	hl,hl
	push	hl			; 8n
	add	hl,hl			; 16n
	pop	bc
	add	hl,bc			; 24n
	add	hl,de			; 25n
	pop	de
	add	hl,de
	ld	c,0FFh			; fastest release before the change
	ld	a,80h
	call	WriteFMReg
	ld	a,84h
	call	WriteFMReg
	ld	a,88h
	call	WriteFMReg
	ld	a,8Ch
	call	WriteFMReg
	ld	c,(ix+TR_PAN)
	ld	a,0B4h
	call	WriteFMReg
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_ALGO),a
	ld	c,a
	ld	a,0B0h
	call	WriteFMReg
	ld	de,VoiceRegs
	ld	b,20
.group:	ld	a,(de)
	inc	de
	ld	c,(hl)
	inc	hl
	call	WriteFMReg
	djnz	.group
	ld	a,(hl)
	ld	(ix+TR_TL),a
	inc	hl
	ld	a,(hl)
	ld	(ix+TR_TL+1),a
	inc	hl
	ld	a,(hl)
	ld	(ix+TR_TL+2),a
	inc	hl
	ld	a,(hl)
	ld	(ix+TR_TL+3),a
	set	F_VOICE,(ix+TR_FLAGS)
	; fall through

; Rewrites the four TL registers. TL bit 7 marks an operator that takes the
; track volume (and the FM volume envelope). During a fade the algorithm's
; output operators are attenuated further. Preserves BC, DE, HL.
FMWriteTLs:
	bit	F_VOICE,(ix+TR_FLAGS)
	ret	z
	push	hl
	push	de
	push	bc
	ld	d,0
	ld	a,(FadeLevel)
	ld	(ix+TR_FADE),a
	or	a
	jr	z,.nofade
	ld	a,(ix+TR_ALGO)
	and	7
	ld	e,a
	ld	hl,AlgoCarriers
	add	hl,de
	ld	d,(hl)
.nofade:
	ld	e,0
	ld	a,(ix+TR_FVENV)
	or	a
	jr	z,.noenv
	ld	e,(ix+TR_FVMASK)
.noenv:
	push	ix
	pop	hl
	ld	bc,TR_TL
	add	hl,bc
	ld	b,40h
	call	TLSlot
	ld	b,48h
	call	TLSlot
	ld	b,44h
	call	TLSlot
	ld	b,4Ch
	call	TLSlot
	pop	bc
	pop	de
	pop	hl
	ret

; HL = raw TL, B = register, D = fade mask, E = FM envelope mask (bit 0 is
; this slot; both are shifted on).
TLSlot:
	ld	a,(hl)
	inc	hl
	or	a
	jp	p,.fixed
	and	7Fh
	add	a,(ix+TR_VOL)
	bit	0,e
	jr	z,.wrap
	add	a,(ix+TR_FVVAL)
.wrap:	and	7Fh
.fixed:	srl	e
	srl	d
	jr	nc,.write
	ld	c,a
	ld	a,(FadeLevel)
	add	a,c
	cp	80h
	jr	c,.write
	ld	a,7Fh
.write:	ld	c,a
	ld	a,b
	jp	WriteFMReg

; FF 06 envelope step on a sustained FM note.
FMVolEnvStep:
	ld	hl,(PsgEnvDir)
	call	EnvLookup
	ret	z
	ld	b,16
.read:	ld	e,(ix+TR_FVPOS)
	ld	d,0
	push	hl
	add	hl,de
	ld	a,(hl)
	inc	hl
	ld	c,(hl)
	pop	hl
	inc	(ix+TR_FVPOS)
	or	a
	jp	p,.value
	cp	80h
	jr	z,.reset
	cp	81h
	jr	z,.hold
	cp	82h
	jr	z,.jump
	cp	84h
	jr	z,.skip
	dec	(ix+TR_FVPOS)		; 83h and others: hold at full attenuation
	ld	a,7Fh
	cp	(ix+TR_FVVAL)
	ret	z
.value:	ld	(ix+TR_FVVAL),a
	jp	FMWriteTLs
.reset:	ld	(ix+TR_FVPOS),0
	djnz	.read
	ret
.hold:	dec	(ix+TR_FVPOS)
	ret
.jump:	ld	(ix+TR_FVPOS),c
	djnz	.read
	ret
.skip:	inc	(ix+TR_FVPOS)
	djnz	.read
	ret

; ---------------------------------------------------------------------------
; PSG track
; ---------------------------------------------------------------------------
UpdatePSG:
	dec	(ix+TR_DUR)
	jp	z,PSGExpire
	ld	a,(ix+TR_FILLCNT)
	or	a
	jr	z,.nofill
	dec	(ix+TR_FILLCNT)
	jr	nz,.nofill
	set	F_REST,(ix+TR_FLAGS)
	jp	PSGSilenceRest
.nofill:
	bit	F_REST,(ix+TR_FLAGS)	; E1 can change the period while resting
	jr	nz,.mod
	ld	a,(ix+TR_MODCTL)
	or	a
	jr	nz,.mod
	bit	F_FCACHE,(ix+TR_FLAGS)
	jr	nz,.vol
.mod:	call	ModStep
	ret	c
	call	PSGWriteFreq
.vol:	ld	a,(ix+TR_ENVID)
	or	a
	jp	z,PSGWriteVol
	jp	PSGEnvStep

PSGExpire:
	res	F_TIE,(ix+TR_FLAGS)
	call	ParseUnit
	bit	F_ACTIVE,(ix+TR_FLAGS)
	ret	z
	ld	a,c
	or	a
	jr	z,.bare
	ld	a,(ix+TR_NOTE)
	cp	80h
	jr	z,.rest
	call	PSGNoteFreq
.bare:	res	F_REST,(ix+TR_FLAGS)
	bit	F_TIE,(ix+TR_FLAGS)
	jr	nz,.tie
	call	AttackReset
	ld	a,(ix+TR_NOTE)		; no F0 reload when the last note byte was a
	cp	80h			; rest (a bare duration after a rest)
	call	nz,LoadModCounters
	call	ModStep
	ret	c			; a held modulation envelope: nothing is written
	call	PSGWriteFreq
	ld	a,(ix+TR_ENVID)		; attack: a plain first envelope value applies
	or	a			; now, a command byte waits for the next frame
	jp	z,PSGWriteVol
	ld	hl,(PsgEnvDir)
	call	EnvLookup
	jp	z,PSGWriteVol
	ld	a,(hl)
	or	a
	jp	m,PSGWriteVol
	ld	(ix+TR_ENVVAL),a
	ld	(ix+TR_ENVPOS),1
	jp	PSGWriteVol
.tie:	call	ModStep			; tied entry: the envelope steps, if any;
	jr	c,.held			; without one the volume is written only
	call	PSGWriteFreq		; while modulation is enabled
	ld	a,(ix+TR_ENVID)
	or	a
	jp	nz,PSGEnvStep
	ld	a,(ix+TR_MODCTL)
	or	a
	ret	z
	jp	PSGWriteVol
.held:	ld	a,(ix+TR_ENVID)		; held modulation: the pitch stays, the
	or	a			; volume envelope still steps
	ret	z
	jp	PSGEnvStep
.rest:	set	F_REST,(ix+TR_FLAGS)
	bit	F_TIE,(ix+TR_FLAGS)
	call	z,AttackReset
	jp	PSGSilenceRest

; TR_BASE = period for TR_NOTE + TR_KEY, clamped to the 84-entry table.
PSGNoteFreq:
	ld	a,(ix+TR_NOTE)
	sub	81h
	ld	l,a
	ld	h,0
	ld	a,(ix+TR_KEY)
	ld	e,a
	add	a,a
	sbc	a,a
	ld	d,a
	add	hl,de
	bit	7,h
	jr	nz,.low
	ld	a,h
	or	a
	jr	nz,.high
	ld	a,l
	cp	84
	jr	c,.index
.high:	ld	a,83
	jr	.index
.low:	xor	a
.index:	add	a,a
	ld	e,a
	ld	d,0
	ld	hl,PSGPeriodTable
	add	hl,de
	ld	a,(hl)
	ld	(ix+TR_BASE),a
	inc	hl
	ld	a,(hl)
	ld	(ix+TR_BASE+1),a
	ret

; Writes the tone period (base + detune + modulation) when it changed. In
; noise mode PSG3 writes its period only for tone-3-clocked noise.
PSGWriteFreq:
	bit	F_NOISE,(ix+TR_FLAGS)
	jr	z,.tone
	ld	a,(ix+TR_CHAN)
	cp	0C0h
	jr	nz,.tone
	ld	a,(ix+TR_NOISE)
	and	3
	cp	3
	ret	nz
.tone:	call	TrackFreq
	bit	F_FCACHE,(ix+TR_FLAGS)
	jr	z,.write
	ld	a,l
	cp	(ix+TR_LASTFREQ)
	jr	nz,.write
	ld	a,h
	cp	(ix+TR_LASTFREQ+1)
	ret	z
.write:	ld	(ix+TR_LASTFREQ),l
	ld	(ix+TR_LASTFREQ+1),h
	set	F_FCACHE,(ix+TR_FLAGS)
	ld	a,(ix+TR_CHAN)
	ld	b,a
	ld	a,l
	and	0Fh
	or	b
	ld	(PSG_PORT),a
	ld	a,l
	and	0F0h
	or	h
	rrca
	rrca
	rrca
	rrca
	ld	(PSG_PORT),a
	or	a
	ret	p
	jp	PSGDropCaches		; periods from 800h latch another register

; Writes the attenuation for TR_VOL (+ TR_ENVVAL with an envelope) unless
; the track rests.
PSGWriteVol:
	bit	F_REST,(ix+TR_FLAGS)
	ret	nz
	ld	a,(ix+TR_ENVID)
	or	a
	ld	a,(ix+TR_VOL)
	jr	z,.sum
	add	a,(ix+TR_ENVVAL)
.sum:	bit	4,a
	jr	z,.att
	ld	a,0Fh
.att:	ld	c,a
	ld	a,(FadeLevel)
	or	a
	jr	z,.out
	rrca
	rrca
	and	3Fh
	add	a,c
	cp	10h
	jr	c,.faded
	ld	a,0Fh
.faded:	ld	c,a
.out:	ld	a,(ix+TR_CHAN)
	or	c
	add	a,10h
	bit	F_NOISE,(ix+TR_FLAGS)
	jr	z,.own
	add	a,20h			; noise mode: PSG3 reaches the noise volume
	ld	b,a
	and	0F0h
	cp	0F0h
	jr	.check
.own:	ld	b,a			; sums of 20h and up reach other registers
	and	0F0h
	ld	c,a
	ld	a,(ix+TR_CHAN)
	add	a,10h
	cp	c
.check:	ld	a,b
	jr	z,PSGOutVol
	push	af			; another register: no caching
	call	PSGDropCaches
	pop	af
	ld	(PSG_PORT),a
	ret

; A = volume latch byte for this track; written when it changed.
PSGOutVol:
	bit	F_VCACHE,(ix+TR_FLAGS)
	jr	z,.write
	cp	(ix+TR_LASTVOL)
	ret	z
.write:	ld	(ix+TR_LASTVOL),a
	set	F_VCACHE,(ix+TR_FLAGS)
	ld	(PSG_PORT),a
	ret

; Rest / note fill / envelope 83h: tone off, and noise off in noise mode.
PSGSilenceRest:
	bit	F_NOISE,(ix+TR_FLAGS)
	jr	nz,.noise
	ld	a,(ix+TR_CHAN)
	or	1Fh
	jr	PSGOutVol
.noise:	ld	a,0FFh			; the cache follows the noise attenuation
	bit	F_VCACHE,(ix+TR_FLAGS)
	jr	z,.write
	cp	(ix+TR_LASTVOL)
	ret	z
.write:	ld	(ix+TR_LASTVOL),a
	set	F_VCACHE,(ix+TR_FLAGS)
	ld	a,(ix+TR_CHAN)
	or	1Fh
	ld	(PSG_PORT),a
	ld	a,0FFh
	ld	(PSG_PORT),a
	ret

; Track end: tone and noise off. Noise is shared, so every PSG volume cache
; is dropped.
PSGSilenceStop:
	ld	a,(ix+TR_CHAN)
	or	1Fh
	ld	(PSG_PORT),a
	ld	a,0FFh
	ld	(PSG_PORT),a
	; fall through

PSGDropCaches:
	push	hl
	ld	hl,Tracks+SLOT_PSG*TR_SIZE+TR_FLAGS
	ld	a,(hl)
	and	~((1<<F_VCACHE)|(1<<F_FCACHE))
	ld	(hl),a
	ld	hl,Tracks+(SLOT_PSG+1)*TR_SIZE+TR_FLAGS
	ld	a,(hl)
	and	~((1<<F_VCACHE)|(1<<F_FCACHE))
	ld	(hl),a
	ld	hl,Tracks+(SLOT_PSG+2)*TR_SIZE+TR_FLAGS
	ld	a,(hl)
	and	~((1<<F_VCACHE)|(1<<F_FCACHE))
	ld	(hl),a
	pop	hl
	ret

; One PSG volume envelope step (attack starts at position 0).
PSGEnvStep:
	ld	a,(ix+TR_ENVID)
	ld	hl,(PsgEnvDir)
	call	EnvLookup
	ret	z
	ld	b,16
.read:	ld	e,(ix+TR_ENVPOS)
	ld	d,0
	push	hl
	add	hl,de
	ld	a,(hl)
	inc	hl
	ld	c,(hl)
	pop	hl
	inc	(ix+TR_ENVPOS)
	or	a
	jp	p,.value
	cp	80h
	jr	z,.reset
	cp	81h
	jr	z,.rest
	cp	82h
	jr	z,.jump
	cp	83h
	jr	z,.silence
	cp	84h
	jr	z,.skip
	dec	(ix+TR_ENVPOS)		; unknown command: park
	ret
.value:	ld	(ix+TR_ENVVAL),a
	jp	PSGWriteVol
.reset:	ld	(ix+TR_ENVPOS),0
	djnz	.read
	ret
.rest:	dec	(ix+TR_ENVPOS)
	set	F_REST,(ix+TR_FLAGS)
	ret
.jump:	ld	(ix+TR_ENVPOS),c
	djnz	.read
	ret
.silence:
	dec	(ix+TR_ENVPOS)
	set	F_REST,(ix+TR_FLAGS)
	jp	PSGSilenceRest
.skip:	inc	(ix+TR_ENVPOS)
	djnz	.read
	ret

; ---------------------------------------------------------------------------
; Shared track helpers
; ---------------------------------------------------------------------------

; Reads coordination flags up to the next note, rest or duration.
; Returns C = 1 after a note/rest byte, C = 0 after a bare duration.
; The track may have been stopped (check F_ACTIVE).
ParseUnit:
	ld	l,(ix+TR_PTR)
	ld	h,(ix+TR_PTR+1)
	exx
	ld	b,PARSE_GUARD		; B' is reserved for the flag budget
	exx
.loop:	ld	a,(hl)
	inc	hl
	cp	0E0h
	jr	c,.event
	call	DoFlag
	exx
	dec	b
	exx
	jr	nz,.loop
	bit	F_ACTIVE,(ix+TR_FLAGS)
	jr	z,.save
	ld	a,ERR_GUARD
	call	SetError
	call	StopTrack
	jr	.save
.event:	or	a
	jp	p,.bare
	ld	(ix+TR_NOTE),a
	ld	a,(hl)
	or	a
	jp	m,.reuse
	inc	hl
	call	SetDuration
	ld	c,1
	jr	.save
.reuse:	ld	a,(ix+TR_SAVEDUR)
	ld	(ix+TR_DUR),a
	ld	c,1
	jr	.save
.bare:	call	SetDuration
	ld	c,0
.save:	ld	(ix+TR_PTR),l
	ld	(ix+TR_PTR+1),h
	ret

; A = duration byte. Duration = (d * dividing timing) & FFh, 0 meaning 256.
SetDuration:
	call	MulDiv
	ld	(ix+TR_DUR),a
	ld	(ix+TR_SAVEDUR),a
	ret

; A = A * TR_DIV mod 256. Clobbers B, C, E.
MulDiv:
	ld	e,a
	ld	a,(ix+TR_DIV)
	cp	1
	jr	nz,.mul
	ld	a,e
	ret
.mul:	ld	c,a
	xor	a
	ld	b,8
.bit:	add	a,a
	rl	c
	jr	nc,.next
	add	a,e
.next:	djnz	.bit
	ret

; Attack bookkeeping for notes and rests that are not tied.
AttackReset:
	ld	a,(ix+TR_FILL)
	ld	(ix+TR_FILLCNT),a
	xor	a
	ld	(ix+TR_ENVPOS),a
	ld	(ix+TR_MRATEC),a
	ld	(ix+TR_MACC),a
	ld	(ix+TR_MENVPOS),a
	ld	(ix+TR_MENVMULT),a
	ld	(ix+TR_MENVCACHE),a
	ld	(ix+TR_MENVCACHE+1),a
	ld	(ix+TR_FVPOS),a
	ret				; F_HOLD stays: an FM hold lasts for the track

; Loads the live F0 counters from the pending parameters (attacked notes,
; only while F0 modulation is enabled).
LoadModCounters:
	bit	7,(ix+TR_MODCTL)
	ret	z
	ld	a,(ix+TR_MDELAY)
	ld	(ix+TR_MDLYC),a
	ld	a,(ix+TR_MRATE)
	ld	(ix+TR_MRATEC),a
	ld	a,(ix+TR_MSTEPS)
	srl	a
	ld	(ix+TR_MSTEPC),a
	ld	a,(ix+TR_MDELTA)
	ld	(ix+TR_MCURDELTA),a
	xor	a
	ld	(ix+TR_MACC),a
	ld	(ix+TR_MACC+1),a
	ret

; One modulation step. Returns carry when a modulation envelope parks on
; 81h/83h, which ends the track's pass for this frame.
ModStep:
	ld	a,(ix+TR_MODCTL)
	or	a
	ret	z
	jp	p,ModEnvStep
	; custom F0 modulation (carry is clear here)
	dec	(ix+TR_MDLYC)
	ret	nz
	ld	(ix+TR_MDLYC),1
	dec	(ix+TR_MRATEC)
	jr	nz,.steps
	ld	a,(ix+TR_MRATE)
	ld	(ix+TR_MRATEC),a
	ld	a,(ix+TR_MCURDELTA)
	ld	e,a
	add	a,a
	sbc	a,a
	ld	d,a
	ld	l,(ix+TR_MACC)
	ld	h,(ix+TR_MACC+1)
	add	hl,de
	ld	(ix+TR_MACC),l
	ld	(ix+TR_MACC+1),h
.steps:	dec	(ix+TR_MSTEPC)
	jr	nz,.done
	ld	a,(ix+TR_MSTEPS)
	ld	(ix+TR_MSTEPC),a
	ld	a,(ix+TR_MCURDELTA)
	neg
	ld	(ix+TR_MCURDELTA),a
.done:	or	a
	ret

; A = modulation envelope ID (1..7Fh).
ModEnvStep:
	ld	hl,(ModEnvDir)
	call	EnvLookup
	ret	z
	ld	b,16
.read:	ld	e,(ix+TR_MENVPOS)
	ld	d,0
	push	hl
	add	hl,de
	ld	a,(hl)
	inc	hl
	ld	c,(hl)
	pop	hl
	inc	(ix+TR_MENVPOS)
	cp	80h
	jr	z,.reset
	cp	81h
	jr	z,.hold
	cp	82h
	jr	z,.jump
	cp	83h
	jr	z,.hold
	cp	84h
	jr	z,.mult
	ld	e,a			; signed step value
	add	a,a
	sbc	a,a
	ld	d,a
	ld	a,(ix+TR_MENVMULT)
	or	a
	jr	z,.store
	ld	c,a			; value * (mult + 1)
	ld	hl,0
	ld	b,8
.mul:	add	hl,hl
	sla	c
	jr	nc,.mnext
	add	hl,de
.mnext:	djnz	.mul
	add	hl,de
	ex	de,hl
.store:	ld	(ix+TR_MENVCACHE),e
	ld	(ix+TR_MENVCACHE+1),d
	or	a
	ret
.reset:	ld	(ix+TR_MENVPOS),0
	djnz	.read
	or	a
	ret
.hold:	dec	(ix+TR_MENVPOS)
	set	F_HOLD,(ix+TR_FLAGS)
	scf
	ret
.jump:	ld	(ix+TR_MENVPOS),c
	djnz	.read
	or	a
	ret
.mult:	inc	(ix+TR_MENVPOS)
	ld	a,(ix+TR_MENVMULT)
	add	a,c
	ld	(ix+TR_MENVMULT),a
	djnz	.read
	or	a
	ret

; HL = envelope directory, A = 1-based ID. Returns HL = envelope with NZ,
; or Z when there is no directory, ID or entry. Carry is clear.
EnvLookup:
	ld	e,a
	ld	a,h
	or	l
	ret	z
	ld	a,e
	or	a
	ret	z
	dec	e
	ld	d,0
	add	hl,de
	add	hl,de
	ld	a,(hl)
	inc	hl
	ld	h,(hl)
	ld	l,a
	or	h
	ret

; Ends the track (F2/E3 and error stops). Preserves HL.
StopTrack:
	exx
	ld	b,1			; finish ParseUnit at this flag
	exx
	res	F_ACTIVE,(ix+TR_FLAGS)
	ld	a,(ix+TR_KIND)
	cp	K_FM
	jp	z,FMKeyOff
	jp	nc,PSGSilenceStop
	bit	F_TIE,(ix+TR_FLAGS)
	ret	nz
	push	bc
	ld	a,28h
	ld	c,06h
	call	WriteYM0
	pop	bc
	ret

; A = error bit. Preserves HL.
SetError:
	push	hl
	ld	hl,ST_ERROR
	or	(hl)
	ld	(hl),a
	pop	hl
	ret

; ===========================================================================
; Coordination flags. Entered with A = flag, HL = first operand; each
; handler returns HL past its operands (or at the jump target).
; ===========================================================================
DoFlag:
	add	a,a
	add	a,a			; E0..FF -> 80..FC
	ld	e,a
	ld	d,FlagTable>>8
	ex	de,hl
	jp	(hl)

; The top half of a page. Each four-byte entry restores the stream
; pointer and jumps to its handler, which returns directly to ParseUnit.
flag	macro	target
	ex	de,hl
	jp	target
	endm
	org	(($+7Fh)&0FF00h)+80h
FlagTable:
	flag	cfPan		; E0 pp
	flag	cfDetune	; E1 dd
	flag	cfSkip1		; E2 xx (fade comms byte; no-op)
	flag	StopTrack	; E3
	flag	cfSetVol	; E4 vv
	flag	cfVol2		; E5 aa dd
	flag	cfVolAdd	; E6 dd
	flag	cfTie		; E7
	flag	cfFill		; E8 ff
	flag	cfNone		; E9 (spindash, no operands)
	flag	cfDacHit	; EA id
	flag	cfUnsupported	; EB
	flag	cfPsgVol	; EC dd
	flag	cfSetKey	; ED xx
	flag	cfYMWrite	; EE reg val
	flag	cfVoice		; EF id
	flag	cfModSetup	; F0 delay rate delta steps
	flag	cfModEnv2	; F1 psgId fmId
	flag	StopTrack	; F2
	flag	cfNoise		; F3 nn
	flag	cfModEnv	; F4 id
	flag	cfPsgEnv	; F5 id
	flag	cfJump		; F6 ptr
	flag	cfLoop		; F7 idx count ptr
	flag	cfCall		; F8 ptr
	flag	cfReturn	; F9
	flag	cfModOff	; FA
	flag	cfKeyAdd	; FB dd
	flag	cfUnsupported	; FC (SFX loop)
	flag	cfRawFreq	; FD mode
	flag	cfUnsupported	; FE (FM3 special)
	flag	cfMeta		; FF sub ...

cfUnsupported:
	ld	a,ERR_FLAG
	call	SetError
	jp	StopTrack

cfSkip1:
	inc	hl
cfNone:
	ret

cfPan:
	ld	c,(hl)
	inc	hl
	ld	a,(ix+TR_KIND)
	cp	K_PSG
	ret	z
	ld	a,(ix+TR_PAN)
	and	3Fh
	or	c
	cp	(ix+TR_PAN)
	jr	nz,.write
	ld	a,(ix+TR_VOICEID)	; an EE direct write invalidates the shadow
	inc	a
	ret	nz
	ld	a,(ix+TR_PAN)
.write:	ld	(ix+TR_PAN),a
	ld	c,a
	ld	a,0B4h
	jp	WriteFMReg		; the DAC slot maps to B6h on part II

cfDetune:
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_DETUNE),a
	ret

cfSetVol:
	ld	c,(hl)
	inc	hl
	ld	a,(ix+TR_KIND)
	cp	K_FM
	jr	z,.fm
	ret	c
	ld	a,c			; PSG: 0..7Fh loudness to 0..0Fh attenuation
	rrca
	rrca
	rrca
	and	0Fh
	xor	0Fh
	ld	(ix+TR_VOL),a
	ret
.fm:	ld	a,c
	cpl
	and	7Fh
	cp	(ix+TR_VOL)
	jr	nz,.write
	ld	a,(ix+TR_VOICEID)
	inc	a
	ret	nz
	jp	FMWriteTLs
.write:	ld	(ix+TR_VOL),a
	jp	FMWriteTLs

cfVol2:
	inc	hl			; the first operand is ignored
cfVolAdd:
	ld	c,(hl)
	inc	hl
	ld	a,(ix+TR_KIND)
	cp	K_FM
	ret	nz
	ld	a,(ix+TR_VOL)
	bit	7,c
	jr	nz,.down
	add	a,c
	jp	p,.set
	ld	a,7Fh
	jr	.set
.down:	add	a,c
	jr	c,.set
	xor	a
.set:	ld	(ix+TR_VOL),a
	jp	FMWriteTLs

cfTie:
	set	F_TIE,(ix+TR_FLAGS)
	ret

cfFill:
	ld	a,(hl)
	inc	hl
	call	MulDiv
	ld	(ix+TR_FILL),a
	ld	(ix+TR_FILLCNT),a
	ret

cfDacHit:
	ld	a,(hl)
	inc	hl
	cp	81h
	ret	c
	push	hl
	ld	c,(ix+TR_FLAGS)
	push	bc
	set	F_TIE,(ix+TR_FLAGS)	; EA never keys FM6 off
	call	DacTrigger
	pop	bc
	ld	(ix+TR_FLAGS),c
	pop	hl
	ret

cfPsgVol:
	ld	c,(hl)
	inc	hl
	ld	a,(ix+TR_KIND)
	cp	K_PSG
	ret	nz
	ld	a,(ix+TR_VOL)
	add	a,c
	cp	10h
	jr	c,.set
	ld	a,0Fh
.set:	ld	(ix+TR_VOL),a
	res	F_REST,(ix+TR_FLAGS)
	dec	(ix+TR_ENVPOS)
	ret

cfSetKey:
	ld	a,(hl)
	inc	hl
	sub	40h
	ld	(ix+TR_KEY),a
	ret

cfKeyAdd:
	ld	a,(hl)
	inc	hl
	add	a,(ix+TR_KEY)
	ld	(ix+TR_KEY),a
	ret

cfYMWrite:
	ld	a,(hl)
	inc	hl
	ld	c,(hl)
	inc	hl
	; the register may belong to any channel on the port: forget every
	; FM channel's known voice and frequency so later writes are not skipped
	push	ix
	ld	ix,Tracks+TR_SIZE	; FM1..FM5
	ld	de,TR_SIZE
	ld	b,5
.forget:
	ld	(ix+TR_VOICEID),0FFh
	res	F_FCACHE,(ix+TR_FLAGS)
	add	ix,de
	djnz	.forget
	pop	ix
	bit	0,(ix+TR_PORT)
	jp	z,WriteYM0
	jp	WriteYM1

cfVoice:
	ld	c,(hl)
	inc	hl
	ld	a,(ix+TR_KIND)
	cp	K_FM
	jr	z,.fm
	bit	7,c
	jr	z,.one
	inc	hl			; bank byte, discarded
.one:	cp	K_PSG
	ret	nz
	jp	PsgEnvSet
.fm:	bit	7,c
	jr	z,.load
	inc	hl			; global voice bank: not supported
	ld	a,ERR_FLAG
	jp	SetError
.load:	ld	a,c
	cp	(ix+TR_VOICEID)		; already in the registers (TLs are kept current)
	ret	z
	ld	(ix+TR_VOICEID),a
	; Many clips start EF patch, E4 level, E0 pan. Use both values
	; for the first upload instead of sending a second set of writes.
	; Leave the stream alone if we're close to the parser budget.
	exx
	ld	a,b
	exx
	cp	3
	jr	c,.upload
	ld	a,(hl)
	cp	0E4h
	jr	nz,.pan
	exx
	dec	b
	exx
	inc	hl
	ld	a,(hl)
	inc	hl
	cpl
	and	7Fh
	ld	(ix+TR_VOL),a
.pan:	ld	a,(hl)
	cp	0E0h
	jr	nz,.upload
	exx
	dec	b
	exx
	inc	hl
	ld	a,(ix+TR_PAN)
	and	3Fh
	or	(hl)
	inc	hl
	ld	(ix+TR_PAN),a
.upload:
	ld	a,c
	push	hl
	call	FMLoadVoice
	pop	hl
	ret

cfModSetup:
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_MDELAY),a
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_MRATE),a
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_MDELTA),a
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_MSTEPS),a
	ld	(ix+TR_MODCTL),80h
	ret

cfModEnv2:
	ld	c,(hl)
	inc	hl
	ld	b,(hl)
	inc	hl
	ld	a,(ix+TR_KIND)
	cp	K_FM
	ld	a,b
	jr	z,ModEnvSelect
	ret	c
	ld	a,c
	jr	ModEnvSelect

cfModEnv:
	ld	a,(hl)
	inc	hl
; A = modulation control; selecting an envelope restarts it, and 0 (no
; modulation) also clears the F0 accumulator.
ModEnvSelect:
	ld	(ix+TR_MODCTL),a
	or	a
	jr	nz,.env
	ld	(ix+TR_MACC),a
	ld	(ix+TR_MACC+1),a
.env:	xor	a
	ld	(ix+TR_MENVPOS),a
	ld	(ix+TR_MENVMULT),a
	ld	(ix+TR_MENVCACHE),a
	ld	(ix+TR_MENVCACHE+1),a
	ret

cfModOff:
	res	7,(ix+TR_MODCTL)
	ret

cfPsgEnv:
	ld	c,(hl)
	inc	hl
	ld	a,(ix+TR_KIND)
	cp	K_PSG
	ret	nz
; C = PSG volume envelope (F5, or EF on PSG); 0 also clears the level.
PsgEnvSet:
	ld	(ix+TR_ENVID),c
	ld	a,c
	or	a
	ret	nz
	ld	(ix+TR_ENVVAL),a
	ret

cfNoise:
	ld	c,(hl)
	inc	hl
	ld	a,(ix+TR_KIND)
	cp	K_PSG
	ret	nz			; FM3 special mode is not supported (no-op)
	call	PSGDropCaches
	ld	a,0DFh
	ld	(PSG_PORT),a
	ld	a,c
	or	a
	jr	nz,.on
	res	F_NOISE,(ix+TR_FLAGS)
	ld	a,0FFh
	ld	(PSG_PORT),a
	ret
.on:	and	0E0h
	cp	0E0h
	ld	a,c
	jr	z,.raw
	and	0Fh
	or	0E0h
.raw:	ld	(ix+TR_NOISE),a
	ld	(PSG_PORT),a
	set	F_NOISE,(ix+TR_FLAGS)
	ret

cfRawFreq:
	ld	a,(hl)
	inc	hl
	dec	a
	ret	nz			; anything but 01h keeps normal notes
	jp	cfUnsupported

cfJump:
	ld	e,(hl)
	inc	hl
	ld	d,(hl)
	ld	hl,(SongBase)
	add	hl,de
	ret

cfLoop:
	ld	a,(hl)
	inc	hl
	and	7
	add	a,TR_LOOP
	ld	e,a
	ld	d,0
	push	ix
	pop	bc
	ex	de,hl			; DE = stream, HL = counter offset
	add	hl,bc
	ld	a,(hl)
	or	a
	jr	nz,.count
	ld	a,(de)
	ld	(hl),a
.count:	inc	de
	dec	(hl)
	ex	de,hl
	jr	nz,cfJump
	inc	hl
	inc	hl
	ret

cfCall:
	ld	a,(ix+TR_SP)
	cp	MAX_DEPTH
	jr	nc,cfStackError
	inc	(ix+TR_SP)
	add	a,a
	add	a,TR_STACK
	ld	e,a
	ld	d,0
	push	hl
	push	ix
	pop	hl
	add	hl,de			; HL = stack slot
	pop	de			; DE = operand
	push	de
	inc	de
	inc	de
	ld	(hl),e
	inc	hl
	ld	(hl),d
	pop	hl
	jr	cfJump

cfReturn:
	ld	a,(ix+TR_SP)
	or	a
	jr	z,cfStackError
	dec	a
	ld	(ix+TR_SP),a
	add	a,a
	add	a,TR_STACK
	ld	e,a
	ld	d,0
	push	ix
	pop	hl
	add	hl,de
	ld	a,(hl)
	inc	hl
	ld	h,(hl)
	ld	l,a
	ret

cfStackError:
	ld	a,ERR_STACK
	call	SetError
	jp	StopTrack

cfMeta:
	ld	a,(hl)
	inc	hl
	or	a
	jr	z,.tempo
	dec	a
	jr	z,.skip1		; 01 sound command (not supported)
	dec	a
	jr	z,.skip1		; 02 pause (not supported)
	dec	a
	jr	z,.skip3		; 03 RAM poke (not supported)
	dec	a
	jr	z,.div			; 04
	dec	a
	jr	z,.ssg			; 05
	dec	a
	jr	z,.fmenv		; 06
	dec	a
	ret	z			; 07 spindash reset
	jp	cfUnsupported
.skip3:	inc	hl
	inc	hl
.skip1:	inc	hl
	ret
.tempo:	ld	a,(hl)
	inc	hl
	ld	(Tempo),a
	ret
.div:	ld	a,(hl)
	inc	hl
	push	ix
	ld	ix,Tracks
	ld	b,NUM_TRACKS
	ld	de,TR_SIZE
.dl:	ld	(ix+TR_DIV),a
	add	ix,de
	djnz	.dl
	pop	ix
	ret
.ssg:	ld	a,(ix+TR_KIND)
	cp	K_FM
	jr	z,.ssgw
	inc	hl
	jr	.skip3
.ssgw:	ld	c,(hl)
	inc	hl
	ld	a,90h
	call	WriteFMReg
	ld	c,(hl)
	inc	hl
	ld	a,98h
	call	WriteFMReg
	ld	c,(hl)
	inc	hl
	ld	a,94h
	call	WriteFMReg
	ld	c,(hl)
	inc	hl
	ld	a,9Ch
	jp	WriteFMReg
.fmenv:	ld	a,(hl)			; restarts the envelope at level 0 and
	inc	hl			; refreshes the TLs at once
	ld	(ix+TR_FVENV),a
	ld	a,(hl)
	inc	hl
	and	0Fh
	ld	(ix+TR_FVMASK),a
	xor	a
	ld	(ix+TR_FVVAL),a
	ld	(ix+TR_FVPOS),a
	ld	a,(ix+TR_KIND)
	cp	K_FM
	ret	nz
	jp	FMWriteTLs

; ===========================================================================
; Fade
; ===========================================================================
; Advance before walking the tracks so a voice or volume change
; already includes this step. Refresh untouched voices afterwards.
FadeStep:
	ld	hl,FadeTimer
	dec	(hl)
	ret	nz
	ld	(hl),FADE_RATE
	ld	hl,FadeLevel
	inc	(hl)
	ld	a,(hl)
	cp	FADE_STEPS
	jr	nc,.end
	cp	FADE_DAC_CUT
	ret	nz
	xor	a
	ld	(DacActive),a
	ret
.end:	call	SilenceAll
	xor	a
	ld	(Playing),a
	ld	(Fading),a
	ld	a,STAT_FADED
	ld	(ST_STATUS),a
	ret

FadeRefresh:
	ld	a,(FadeTimer)
	cp	FADE_RATE
	ret	nz
	ld	a,(FadeLevel)
	ld	c,a
	ld	ix,Tracks+TR_SIZE
	ld	de,TR_SIZE
	ld	b,5
.fm:	ld	a,c
	cp	(ix+TR_FADE)
	jr	z,.next
	bit	F_ACTIVE,(ix+TR_FLAGS)
	jr	z,.next
	call	SelectTrackPort
	call	FMWriteTLs
.next:	add	ix,de
	djnz	.fm
	ld	a,c
	and	3			; PSG steps at a quarter of the FM rate
	ret	nz
	ld	b,3
.psg:	push	bc
	bit	F_ACTIVE,(ix+TR_FLAGS)
	call	nz,PSGWriteVol
	pop	bc
	ld	de,TR_SIZE
	add	ix,de
	djnz	.psg
	ret

; ===========================================================================
; DAC
; ===========================================================================

; A = DAC note (81h = first record). Starts or restarts the sample.
DacTrigger:
	ld	c,a
	ld	a,(FadeLevel)
	cp	FADE_DAC_CUT
	ret	nc
	ld	hl,(DacDir)
	ld	a,h
	or	l
	ret	z
	ld	a,c
	sub	81h
	ld	e,a
	ld	d,0
	ex	de,hl
	ld	b,h
	ld	c,l
	add	hl,hl
	add	hl,bc
	add	hl,hl			; 6 * index
	add	hl,de
	bit	F_TIE,(ix+TR_FLAGS)
	jr	nz,.nokey
	ld	a,28h			; FM6 key off
	ld	c,06h
	call	WriteYM0
.nokey:	ld	a,27h			; FM3 normal mode
	ld	c,00h
	call	WriteYM0
	ld	a,2Bh			; DAC on
	ld	c,80h
	call	WriteYM0
	ld	a,(hl)
	ld	(DacBank),a
	inc	hl
	ld	e,(hl)
	inc	hl
	ld	d,(hl)
	inc	hl
	ld	(DacPtr),de
	ld	e,(hl)
	inc	hl
	ld	d,(hl)
	inc	hl
	ld	a,(hl)
	ld	(DacRate),a
	ld	a,e
	and	1
	ld	(DacOdd),a
	srl	d
	rr	e
	ld	(DacPairs),de
	ld	(DacResume),de
	xor	a
	ld	(DacFrac),a
	inc	a
	ld	(DacActive),a
	if DAC_COMPENSATE
	; Only a full frame measures how many samples the sequencer cost.
	; Charging a new drum for work *before* its first byte drops most
	; of its attack on the busiest chord changes.
	ld	(DacPartial),a
	jp	DacExpectFor
	else
	ret
	endif

	if DAC_COMPENSATE
; DacExpect = pairs per frame in 8.7 fixed point. Two 512-byte tables
; save a 24-bit divide when e.g. a snare at a new rate coincides with
; a chord change. Index zero is rate 256, just like the DAC delay loop.
DacExpectFor:
	ld	a,(DacRate)
	ld	l,a
	ld	h,0
	add	hl,hl
	ld	a,(Region)
	or	a
	ld	de,PairsNTSC
	jr	z,.got
	ld	de,PairsPAL
.got:	add	hl,de
	ld	e,(hl)
	inc	hl
	ld	d,(hl)
	ld	(DacExpect),de
	ret

; Estimate the pairs missed while the interrupt and sequencing held the
; DAC. On the first (partial) frame we don't know the exact start time.
; Cap that correction at one pair per eight played to protect transients.
DacCompensate:
	ld	a,(DacActive)
	or	a
	ret	z
	ld	hl,(DacResume)
	ld	de,(DacPairs)
	or	a
	sbc	hl,de			; pairs played since streaming resumed
	ld	a,h
	or	a
	jr	nz,.none
	ld	a,l
	or	a
	jr	z,.none			; never skip the attack after an overrun
	ld	c,a
	srl	a			; DE = played * 128
	ld	d,a
	ld	a,0
	rra
	ld	e,a
	ld	hl,(DacExpect)
	ld	a,(DacFrac)
	add	a,l
	ld	l,a
	jr	nc,.sum
	inc	h
.sum:	or	a
	sbc	hl,de
	jr	c,.none			; ahead of time: nothing owed
	ld	a,l
	and	7Fh
	ld	(DacFrac),a
	add	hl,hl
	ld	a,h			; whole pairs owed
	ld	hl,DacPartial
	bit	0,(hl)
	jr	z,.whole
	ld	(hl),0
	srl	c
	srl	c
	srl	c
	cp	c
	jr	c,.whole
	ld	a,c
.whole:	or	a
	ret	z
	ld	e,a
	ld	d,0
	ld	hl,(DacPairs)
	or	a
	sbc	hl,de
	jr	c,.end
	jr	z,.end
	ld	(DacPairs),hl
	ld	(DacResume),hl
	ld	hl,(DacPtr)
	add	hl,de
	add	hl,de
	ld	(DacPtr),hl
	ret
.end:	xor	a
	ld	(DacActive),a
	ret
.none:	xor	a
	ld	(DacFrac),a
	ret
	endif

; Streams the active sample until it ends or a V-blank tick is pending.
; Two samples take 297 + 26 * (rate - 1) cycles (rate 0 = 256), the
; nominal native S3K timing; reads from the 68000 window add bus waits.
DacRun:
	ld	a,(DacBank)
	call	SelectBank
.busy:	ld	a,(YM_ST)
	rlca
	jr	c,.busy
	ld	a,2Ah
	ld	(YM_A0),a
	ld	a,(TicksDone)
	ld	(DacTickCmp+1),a
	ld	hl,(DacPtr)
	ld	de,(DacPairs)
	ld	(DacResume),de
	ld	a,(DacRate)
	ld	c,a
	ld	a,d
	or	e
	jr	z,DacTail
DacLoop:
	ld	a,(hl)			; 7	first sample
	ld	(YM_D0),a		; 13
	inc	hl			; 6
	ld	b,c			; 4
	djnz	$			; 13 * rate - 5
	ld	b,8			; 7
	djnz	$			; 99
	nop				; 4
	ld	a,(hl)			; 7	second sample
	ld	(YM_D0),a		; 13	(135 + 13 * rate after the first)
	inc	hl			; 6
	ld	b,c			; 4
	djnz	$			; 13 * rate - 5
	dec	de			; 6
	ld	a,d			; 4
	or	e			; 4
	jr	z,DacTail		; 7
	ld	a,(ST_TICKS)		; 13
DacTickCmp:
	cp	0			; 7	operand patched with TicksDone
	jr	nz,DacBreak		; 7
	ld	b,3			; 7
	djnz	$			; 34
	nop				; 4
	nop				; 4
	nop				; 4
	jp	DacLoop			; 10	(136 + 13 * rate after the second)

DacBreak:
	ld	(DacPtr),hl
	ld	(DacPairs),de
	ret

DacTail:
	ld	(DacPairs),de
	ld	a,(DacOdd)
	or	a
	jr	z,.done
	ld	b,c
	djnz	$
	ld	a,(hl)
	ld	(YM_D0),a
.done:	xor	a
	ld	(DacActive),a
	ret

; ===========================================================================
; Chip access
; ===========================================================================

; A = bank (ROM address >> 15). Clobbers B, HL.
SelectBank:
	ld	hl,CurBank
	cp	(hl)
	jr	nz,.set
	inc	hl
	bit	0,(hl)
	ret	nz
	dec	hl
.set:	ld	(hl),a
	inc	hl
	ld	(hl),1
	ld	hl,BANK_REG
	ld	b,8
.bit:	ld	(hl),a
	rrca
	djnz	.bit
	ld	(hl),b			; A23 = 0
	ret

; Points WriteFMReg at the current track's port and channel.
SelectTrackPort:
	ld	a,(ix+TR_CHOFF)
	ld	(WFMChOff),a
	ld	a,(ix+TR_PORT)
	add	a,a
	ld	(WFMAddr),a
	inc	a
	ld	(WFMData),a
	ret

; A = register base, C = value for the track chosen by SelectTrackPort.
; Preserves BC, DE, HL; clobbers AF, AF'.
WriteFMReg:
	add	a,0
WFMChOff	equ	$-1
	ex	af,af'
.busy:	ld	a,(YM_ST)
	rlca
	jr	c,.busy
	ex	af,af'
	ld	(YM_A0),a
WFMAddr		equ	$-2
	ld	a,c
	ld	(YM_D0),a
WFMData		equ	$-2
	ret

; A = register, C = value. Preserve AF (flags included), BC, DE, HL.
WriteYM0:
	push	af
.busy:	ld	a,(YM_ST)
	rlca
	jr	c,.busy
	pop	af
	ld	(YM_A0),a
	ex	af,af'
	ld	a,c
	ld	(YM_D0),a
	ex	af,af'
	ret

WriteYM1:
	push	af
.busy:	ld	a,(YM_ST)
	rlca
	jr	c,.busy
	pop	af
	ld	(YM_A1),a
	ex	af,af'
	ld	a,c
	ld	(YM_D1),a
	ex	af,af'
	ret

InitChips:
	ld	a,22h			; LFO off
	ld	c,0
	call	WriteYM0
	ld	a,27h			; timers off, FM3 normal
	call	WriteYM0
	ld	a,0B4h			; L+R on all channels
	ld	c,0C0h
.pan:	call	WriteYM0
	call	WriteYM1
	inc	a
	cp	0B7h
	jr	nz,.pan
	; fall through

; Keys off and silences every FM operator, the DAC and the PSG.
SilenceAll:
	xor	a
	ld	(DacActive),a
	ld	hl,KeyCodes
	ld	b,6
.key:	ld	c,(hl)
	inc	hl
	ld	a,28h
	call	WriteYM0
	djnz	.key
	ld	a,80h
	ld	c,0FFh
.rr:	call	WriteYM0
	call	WriteYM1
	inc	a
	cp	90h
	jr	nz,.rr
	ld	a,40h
	ld	c,7Fh
.tl:	call	WriteYM0
	call	WriteYM1
	inc	a
	cp	50h
	jr	nz,.tl
	ld	a,2Bh
	ld	c,0
	call	WriteYM0
	ld	hl,PSG_PORT
	ld	(hl),9Fh
	ld	(hl),0BFh
	ld	(hl),0DFh
	ld	(hl),0FFh
	ret

; ===========================================================================
; Tables
; ===========================================================================

KeyCodes:
	db	0,1,2,4,5,6

; Voice bytes 1..20 in stored slot order go to operator offsets 0, 8, 4, C.
VoiceRegs:
	db	30h,38h,34h,3Ch
	db	50h,58h,54h,5Ch
	db	60h,68h,64h,6Ch
	db	70h,78h,74h,7Ch
	db	80h,88h,84h,8Ch

; Output operators per algorithm, as stored slot bits (slot 0 = OP1,
; 1 = OP2, 2 = OP3, 3 = OP4). Used only to fade.
AlgoCarriers:
	db	08h,08h,08h,08h,0Ah,0Eh,0Eh,0Fh

; F-numbers C..B (interface values, music.md 5.2).
FMFnumTable:
	dw	644,683,723,766,813,860,911,965,1023,1084,1148,1216

; PSG periods C2..B8 (interface values, music.md 5.3).
PSGPeriodTable:
	dw	3FFh,3FFh,3FFh,3FFh,3FFh,3FFh,3FFh,3FFh,3FFh,3F7h,3BEh,388h
	dw	356h,326h,2F9h,2CEh,2A5h,280h,25Ch,23Ah,21Ah,1FBh,1DFh,1C4h
	dw	1ABh,193h,17Dh,167h,153h,140h,12Eh,11Dh,10Dh,0FEh,0EFh,0E2h
	dw	0D6h,0C9h,0BEh,0B4h,0A9h,0A0h,097h,08Fh,087h,07Fh,078h,071h
	dw	06Bh,065h,05Fh,05Ah,055h,050h,04Bh,047h,043h,040h,03Ch,039h
	dw	036h,033h,030h,02Dh,02Bh,028h,026h,024h,022h,020h,01Fh,01Dh
	dw	01Bh,01Ah,018h,017h,016h,015h,013h,012h,011h,010h,000h,000h

	if DAC_COMPENSATE
paircounts	macro	length
	dw	(length*128)/(271+26*256)
_rate	set	1
	rept	255
	dw	(length*128)/(271+26*_rate)
_rate	set	_rate+1
	endm
	endm

PairsNTSC:
	paircounts	FRAME_NTSC
PairsPAL:
	paircounts	FRAME_PAL
	endif

CodeEnd:
	if CodeEnd > RAM_START
	error "code overlaps driver RAM"
	endif

; Pad the image to the full 8 KiB of Z80 RAM.
	org	1FFFh
	db	0
