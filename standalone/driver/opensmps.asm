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
;   I    ParseUnit flag budget (interrupt mode 1 never consults I)
;   AF'  scratch for YM writes, preserved across both PCM checkpoints
;   BC'  PCM ring reader, HL' deadline, DE' scanlines per byte
;        DacPrime borrows L', C' and D' for a pending double hit
;   AF   dead at both PCM checkpoints, even when PCM is off
;   IY   unused

	cpu	z80
	listing	purecode

; ---------------------------------------------------------------------------
; Tunables
; ---------------------------------------------------------------------------
IRQ_PAD		equ	9	; djnz passes that hold the V-blank handler past the INT pulse
FADE_RATE	equ	3	; music updates per fade step
FADE_STEPS	equ	72	; fade steps before silence (72*3 = 216 updates)
FADE_DAC_CUT	equ	24	; fade step at which DAC playback stops
MAX_DEPTH	equ	4	; F8 call nesting depth per track
PARSE_GUARD	equ	250	; coordination flags per stream unit before a track is stopped
PCM_CACHE	equ	1B00h	; page aligned, separate from track state
PCM_COUNT	equ	253	; SlowFill may fetch two bytes below this watermark
PAIR_READS	equ	7	; ordinary pair: two mandatory, five optional
; The fastest streams need a limit on what one track can spend
; before the other tracks get their turn and we can refill the ring.
BURST_RATES	equ	9	; rate codes 01h..09h
PCM_RESERVE	equ	64	; keep visits short in the last quarter page
PCM_EARLY	equ	192	; delta 0..191 late/due, -64..-1 early
PAIR_RATES	equ	26	; higher rates in the directory mean longer waits
PCM_ON		equ	0D9h	; EXX
PCM_OFF		equ	0C9h	; RET
FRAME_NTSC	equ	262*228	; Z80 cycles per V-blank
FRAME_PAL	equ	313*228

; ---------------------------------------------------------------------------
; Hardware
; ---------------------------------------------------------------------------
VCOUNT		equ	7F08h	; VDP V counter, 224 visible lines (see host.md)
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
TR_PORT		equ	4	; YM address port low byte (00 / 02)
TR_PTR		equ	5	; word: stream pointer
; Byte 7 spare. The divider is set globally by the header or FF 04.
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
TR_REPEAT	equ	69	; PSG: length of the preceding repeatable attack
TR_AR		equ	69	; FM: word pointing at the last four attack rates
TR_SIZE		equ	72

	if TR_STACK+2*MAX_DEPTH > TR_VOICEID
	error "track record overflow"
	endif

; TR_FLAGS bits
F_ACTIVE	equ	7
F_FCACHE	equ	6	; TR_LASTFREQ matches the chip
F_VCACHE	equ	5	; PSG: TR_LASTVOL matches the chip
F_KEYED	equ	5	; FM: all four operators were keyed on and none released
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
	rvar	DacLeft,2	; bytes still to fetch from the cartridge
	rvar	DacRate,1
	rvar	DacBank,1
	rvar	DacActive,1	; 0 off, 1 pending, 2 streaming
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
	; Leave at least 256 bytes for the stack. VoiceIndex is read with
	; one 8-bit index, so all its words must be on the same page.
VOICE_INDEX_SIZE equ	30
	rvar	VoiceIndex,2*VOICE_INDEX_SIZE
	if (VoiceIndex>>8) <> ((_ram-1)>>8)
	error "voice index crosses a page"
	endif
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

; Use the free space before the signature for the FM channel codes.
KeyCodes:
	db	0,1,2,4,5,6
	if $ > 10h
	error "reset and key codes overlap the signature"
	endif

	org	10h
	db	"OpenSMPS Z80 r7",0	; identification for the packager

; RST at safe boundaries between chip writes. The inactive slot is a
; single RET (21 clocks including RST). Dispatch through the shadow
; registers when active. The slot can change the YM address latch and
; clobbers AF. Never insert one between an address and its data byte.
; Use PcmFeed to split long sustains and envelope steps. It can send
; ONE due byte. Leave the counter wrap check and catch-up to the regular
; PcmSlot on either side. RET becomes EXX only during a buffered stream.
	org	20h
PcmFeed:
	ret
	ld	a,(VCOUNT)
	sub	h
	cp	PCM_EARLY
	jr	nc,PcmReturn
	ld	a,2Ah
	jp	FeedByte

	if $ > 30h
	error "single-byte feed overlaps the regular PCM slot"
	endif
	org	30h
PcmSlot:
	exx
PcmDispatch:
	jp	PcmPaced
PcmReturn:
	exx
	ret

	if $ > 38h
	error "PCM slot overlaps the IM 1 vector"
	endif

; V-blank (IM 1). Counts the tick and stays in the handler long enough for
; the INT pulse to end before interrupts are re-enabled, so one V-blank is
; counted exactly once. All other work runs in the foreground.
	org	38h
Irq:
	push	af
	ld	a,(ST_TICKS)
	inc	a
	ld	(ST_TICKS),a
	; Redirect the short branch at the end of a PCM pair. Let the
	; foreground finish both bytes before handing back the bank.
	ld	a,DacBreak-DacTickCmp-2
	ld	(DacTickCmp+1),a
	push	bc
	ld	b,IRQ_PAD
.pad:	djnz	.pad
	pop	bc
	pop	af
	ei
	ret

; ===========================================================================
; Helpers in the gap before the flag table
; ===========================================================================
; A = rate modulo 57. DE = scanlines per byte in Q8.8. Only the low
; bytes need a table. The high byte changes at rates 8, 25 and 43.
StepSize:
	ld	l,a
	ld	h,0
	ld	de,ClockSteps
	add	hl,de
	ld	e,(hl)
	ld	d,0
	cp	8
	ret	c
	inc	d
	cp	25
	ret	c
	inc	d
	cp	43
	ret	c
	inc	d
	ret

sendPcm	macro
	ld	a,(bc)
	inc	c
	ld	(YM_D0),a
	endm

; Entered from PcmFeed with the shadow registers selected.
FeedByte:
	ld	(YM_A0),a
	sendPcm
	add	hl,de
	ld	a,(PcmEnd+1)
	cp	c
	jp	z,PcmEmpty
	exx
	ret

; The top half of a page. Each four-byte entry restores the stream
; pointer and jumps to its handler, which returns directly to ParseUnit.
flag	macro	target
	ex	de,hl
	jp	target
	endm
	if $ > 80h
	error "PCM helpers overlap dispatch table"
	endif
	org	80h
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
.clear:	xor	a
	ld	(Preloaded),a
	ld	hl,Tracks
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
	ld	a,PCM_OFF
	ld	(PcmSlot),a
	ld	a,(MB_REGION)
	ld	(Region),a
	or	a
	ld	a,6
	jr	z,.ntsc
	ld	a,57
.ntsc:	ld	(PcmBack+1),a
	ld	(IdleWrap+1),a
	ld	(SlowWrap+1),a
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
	ld	a,(Preloaded)
	or	a
	call	z,IndexVoices
	ld	a,(hl)
	inc	hl
	ld	(HdrFM),a
	ld	a,(hl)
	inc	hl
	ld	(HdrPSG),a
	ld	a,(hl)
	inc	hl
	call	SetDivider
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
	ld	(ix+TR_PORT),2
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

; ===========================================================================
; Music update
; ===========================================================================
MusicService:
	ld	hl,ST_UPDATES
	inc	(hl)
	rst	PcmSlot
	ld	a,(MusicBank)
	call	SelectBank
	rst	PcmSlot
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
	if F_ACTIVE <> 7
	error "service uses the sign bit to test for an active track"
	endif
service	macro	slot,routine
	ld	ix,Tracks+slot*TR_SIZE
	ld	a,(Tracks+slot*TR_SIZE+TR_FLAGS)
	or	a
	call	m,routine
	rst	PcmSlot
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
	; The DAC lane often runs for the whole song. Test it directly
	; before walking the other tracks to check for the end.
	ld	a,(Tracks+TR_FLAGS)
	or	a
	ret	m
	ld	ix,Tracks+TR_SIZE
	ld	b,NUM_TRACKS-1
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
	call	ParseUnit
	rst	PcmSlot
	bit	F_ACTIVE,(ix+TR_FLAGS)
	ret	z
	ld	a,(ix+TR_NOTE)		; a bare duration replays the last hit
	cp	81h
	ret	c			; rest: a playing sample continues
	jp	DacRetrigger

; ---------------------------------------------------------------------------
; FM track
; ---------------------------------------------------------------------------
UpdateFM:
	dec	(ix+TR_DUR)
	jp	z,FMExpire
	ld	c,(ix+TR_FLAGS)		; cache flags for the sustain checks
	rst	PcmFeed
	bit	F_REST,c
	ret	nz
	ld	a,(ix+TR_FVENV)
	or	a
	jr	nz,.fvenv
.chkfill:
	ld	a,(ix+TR_FILLCNT)
	or	a
	jr	nz,.fill
.chkmod:
	ld	a,(ix+TR_MODCTL)
	or	a
	jr	nz,.mod
	; Without modulation a sustain keeps its pitch unless the frequency
	; cache was invalidated (e.g. by EE) or a mod-envelope hold is active.
	ld	a,c
	and	(1<<F_HOLD)|(1<<F_FCACHE)
	ret	nz
	jp	FMWriteFreq
.mod:	bit	F_HOLD,c
	ret	nz
	call	ModStep
	ret	c
	jr	nz,.wfreq
	bit	F_FCACHE,c		; ModStep NC+Z preserves C and left freq unchanged
	ret	nz
.wfreq:	jp	FMWriteFreq
.fvenv:	call	FMVolEnvStep
	ld	c,(ix+TR_FLAGS)		; FMVolEnvStep clobbers C
	jr	.chkfill
.fill:	dec	a
	ld	(ix+TR_FILLCNT),a
	jr	nz,.chkmod
	bit	F_TIE,c
	ret	nz
	jp	FMKeyOff

FMExpire:
	res	F_TIE,(ix+TR_FLAGS)
	call	ParseFM
	rst	PcmSlot
	bit	F_ACTIVE,(ix+TR_FLAGS)
	ret	z
	ld	a,c
	or	a
	jp	z,.bare
	cp	80h
	jp	z,.rest
; TR_BASE = packed block/fnum for TR_NOTE + TR_KEY (8-bit wrap).
; Since block = (n / 12) & 7, indices repeat every 96 semitones (8 octaves).
	sub	81h
	add	a,(ix+TR_KEY)
	cp	96
	jp	nc,.wrap
.lut:	add	a,a			; 0..190
	ld	l,a
	ld	h,FMNoteTable>>8
	ld	a,(hl)
	ld	(ix+TR_BASE),a
	inc	l
	ld	h,(hl)
	ld	(ix+TR_BASE+1),h
	ld	l,a
.pitch:	res	F_REST,(ix+TR_FLAGS)
	bit	F_TIE,(ix+TR_FLAGS)
	jp	nz,.tie
	; Non-tied FM attack: reset fill and F0 aliases.
	ld	a,(ix+TR_FILL)
	ld	(ix+TR_FILLCNT),a
	xor	a
	ld	(ix+TR_MRATEC),a
	ld	(ix+TR_MACC),a
	ld	a,(ix+TR_MODCTL)
	or	a
	jr	nz,.modulated
	ld	a,(ix+TR_DETUNE)
	or	a
	call	nz,DetuneOffset
.key:	; Key-off, pitch and key-on are four paced writes. On a fresh
	; attack it costs less to send both pitch bytes than to check
	; the cache first. Ties and sustains still use FMWriteFreq.
	rst	PcmSlot
	; PcmHead returns in 28 clocks. Keep the 63 clocks here
	; (including the load via B) before the key-off data write.
	ld	b,(ix+TR_CHAN)
	ld	a,28h
	ld	(YM_A0),a
	ld	d,YM_A0>>8
	ld	a,b
	ld	(YM_D0),a
	call	FMWritePair
	set	F_KEYED,(ix+TR_FLAGS)
	ld	a,28h
	ld	(YM_A0),a
	ld	a,(ix+TR_CHAN)
	or	0F0h
	ld	(YM_D0),a
	ld	a,(ix+TR_FVENV)		; FF 06: the attack restarts the level at 0
	or	a
	ret	z
	ld	(ix+TR_FVPOS),0
	ld	a,(ix+TR_FVVAL)
	or	a
	ret	z
	ld	(ix+TR_FVVAL),0
	jp	FMWriteTLs
.modulated:
	jp	m,.f0
	; Modulation envelope (1..7Fh): clear envelope state and step once.
	ld	c,a
	xor	a
	ld	(ix+TR_MENVPOS),a
	ld	(ix+TR_MENVMULT),a
	ld	(ix+TR_MENVCACHE),a
	ld	(ix+TR_MENVCACHE+1),a
	ld	a,c
	call	ModEnvStep
	jp	c,FMKeyOff		; a held modulation envelope: no new attack
	jr	.attack
.f0:	ld	a,(ix+TR_NOTE)		; no F0 reload when the last note byte was a
	cp	80h			; rest (a bare duration after a rest)
	call	nz,LoadModCounters
	call	ModStepF0
.attack:
	call	TrackFreq
	jr	.key
.bare:	ld	l,(ix+TR_BASE)
	ld	h,(ix+TR_BASE+1)
	jp	.pitch
.tie:	ld	a,(ix+TR_MODCTL)
	or	a
	jp	z,FMWriteFreq
	call	ModStep			; a held modulation envelope keeps the old pitch
	ret	c
	jp	FMWriteFreq
.rest:	set	F_REST,(ix+TR_FLAGS)	; a rest keys off even after E7
	bit	F_TIE,(ix+TR_FLAGS)
	jp	nz,FMKeyOff
	; The FF 06 position survives rests; AttackResetRest leaves TR_FVPOS alone.
	call	AttackResetRest
	jp	FMKeyOff

.wrap:	sub	96
	cp	96
	jp	c,.lut
	sub	96
	jp	.lut

; Preserves BC, DE, HL, AF'. Direct port 0 writes avoid WriteYM0 push/pop overhead.
FMKeyOff:
	res	F_KEYED,(ix+TR_FLAGS)
FMRelease:
	ld	a,(YM_ST)
	rlca
	jr	c,FMRelease
	ld	a,28h
	ld	(YM_A0),a
	ld	a,(ix+TR_CHAN)		; 19+ T-states satisfies addr->data settle
	ld	(YM_D0),a
	ret

; Writes A4h/A0h with base + detune + modulation when it changed.
FMWriteFreq:
	rst	PcmSlot
	call	TrackFreq
	bit	F_FCACHE,(ix+TR_FLAGS)
	jr	z,.write
	ld	a,l
	cp	(ix+TR_LASTFREQ)
	jr	nz,.write
	ld	a,h
	cp	(ix+TR_LASTFREQ+1)
	ret	z
.write:	ld	d,YM_A0>>8
; HL = pitch, D = 40h. Fetch the low register separately: the fixed
; high-to-low write interval including both cache stores is 94 clocks.
FMWritePair:
	ld	e,(ix+TR_PORT)
	ld	a,(ix+TR_CHOFF)
	or	0A4h
	ld	(de),a
	inc	e
	ld	(ix+TR_LASTFREQ+1),h
	ld	a,h
	and	3Fh
	ld	(de),a
	dec	e
	set	F_FCACHE,(ix+TR_FLAGS)
	ld	a,(ix+TR_CHOFF)
	or	0A0h
	ld	(de),a
	inc	e
	ld	(ix+TR_LASTFREQ),l
	ld	a,l
	ld	(de),a
	ret

; HL = base + detune + modulation offset.
TrackFreq:
	ld	l,(ix+TR_BASE)
	ld	h,(ix+TR_BASE+1)
	ld	a,(ix+TR_MODCTL)
	or	a
	jr	z,AddDetune
	jp	m,.custom
	ld	e,(ix+TR_MENVCACHE)
	ld	d,(ix+TR_MENVCACHE+1)
	add	hl,de
	jr	AddDetune
.custom:
	ld	e,(ix+TR_MACC)
	ld	d,(ix+TR_MACC+1)
	add	hl,de
AddDetune:
	ld	a,(ix+TR_DETUNE)
	or	a
	ret	z
DetuneOffset:
	ld	e,a
	add	a,a
	sbc	a,a
	ld	d,a
	add	hl,de
	ret

; The raw TL is also needed for later level changes. Store it during
; the chip's busy interval. Even a fixed modulator takes 91 clocks.
loadTL	macro	slot,offset
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_TL+slot),a
	or	a
	jp	p,fixed
	add	a,b
	and	7Fh
fixed:	ex	af,af'
	ld	a,c
	or	offset
	ld	(de),a
	inc	e
	nop
	ex	af,af'
	ld	(de),a
	dec	e
	endm

; Cache the most common voice addresses in the spare bytes between
; globals and stack. The full voice range remains available by multiply.
IndexVoices:
	push	hl
	ld	hl,(VoiceTbl)
	ld	de,25
	ld	a,h
	or	l
	jr	nz,.index
	ld	de,0			; clear stale pointers on a voice-less replay
.index:	ld	ix,VoiceIndex
	ld	b,VOICE_INDEX_SIZE
.next:	ld	(ix+0),l
	ld	(ix+1),h
	add	hl,de
	inc	ix
	inc	ix
	djnz	.next
	pop	hl
	ret

; For the remaining IDs compute the address on demand.
ComputeVoice:
	ld	de,(VoiceTbl)
	ld	l,a
	ld	a,d
	or	e
	ret	z
	ld	h,0
	ld	c,l
	ld	b,h
	add	hl,hl			; 2n
	add	hl,bc			; 3n
	add	hl,hl			; 6n
	add	hl,hl			; 12n
	add	hl,hl			; 24n
	add	hl,bc			; 25n
	add	hl,de			; HL = &voice[0]
	jr	UploadVoice

; Uploads voice A from the song's voice table (EF on FM).
; Use the chip's busy intervals to store the voice and track state.
; No status polls are needed in this fixed sequence of register writes.
FMLoadVoice:
	cp	VOICE_INDEX_SIZE
	jr	nc,ComputeVoice
	add	a,a
	add	a,VoiceIndex&0FFh
	ld	l,a
	ld	h,VoiceIndex>>8
	ld	a,(hl)
	inc	l
	ld	h,(hl)
	ld	l,a
	ld	a,h
	or	a
	ret	z
UploadVoice:
	ld	e,(ix+TR_PORT)
	ld	d,YM_A0>>8		; DE = 4000h (part I) or 4002h (part II)
	; The four maximum-rate writes only shorten a release in progress.
	; If the channel is still keyed, the new rates will replace them
	; before key-off. Keep the full release on rests, fills and after EE.
	ld	a,(ix+TR_CHOFF)
	bit	F_KEYED,(ix+TR_FLAGS)
	jr	nz,.pan
	or	80h
.rr:	call	FMForceRelease
	cp	90h
	jr	c,.rr
	rst	PcmSlot
	ld	a,(ix+TR_CHOFF)		; also spaces a PCM write from the pan write
.pan:	or	0B4h
	ld	(de),a
	inc	e
	sub	4			; 0B0h + ch for algorithm/feedback
	ex	af,af'
	ld	a,(ix+TR_PAN)
	ld	(de),a
	dec	e
	; Pan -> feedback/algorithm takes 92 clocks even without ROM waits.
	set	F_VOICE,(ix+TR_FLAGS)
	ld	(ix+TR_FADE),0		; FMWriteTLs updates it on the fade path
	ex	af,af'
	ld	(de),a
	inc	e
	sub	80h			; 30h + ch for the first operator group
	ex	af,af'
	ld	a,(hl)
	inc	hl
	ld	(de),a
	dec	e
	ld	(ix+TR_ALGO),a
	ld	b,(ix+TR_AR+1)		; hide a pointer read in the YM busy interval
	; Five 4-operator groups in stored slot order (+0, +8, +4, +C):
	; 30h, then 50h, 60h, 70h, 80h (skipping 40h TLs).
	call	FMWrite4Ops		; 30h..3Ch -> returns A = 40h + ch
	add	a,10h			; skip 40h -> 50h + ch
	; Equal attack-rate/key-scale bytes often start an operator group.
	; Compare the prefix at the last uploaded address, and start writing
	; at the first differing operator. An EE or a fresh channel makes
	; the old pointer invalid, forcing all four writes.
	ex	af,af'
	ld	c,(ix+TR_AR)
	push	hl
	bit	7,b
	jr	z,.rates
	ld	a,(bc)
	cp	(hl)
	jr	nz,.rates
	inc	bc
	inc	hl
	ld	a,(bc)
	cp	(hl)
	jr	nz,.second
	inc	bc
	inc	hl
	ld	a,(bc)
	cp	(hl)
	jr	nz,.third
	inc	bc
	inc	hl
	ld	a,(bc)
	cp	(hl)
	jr	nz,.fourth
	inc	bc
	inc	hl
	pop	bc
	ex	af,af'
	add	a,10h			; unchanged -> 60h + ch
	jr	.grp
.fourth:
	ex	af,af'
	add	a,12
	call	FMOp4
	jr	.saved
.third:	ex	af,af'
	add	a,4
	call	FMOp3
	jr	.saved
.second:
	ex	af,af'
	add	a,8
	call	FMOp2
	jr	.saved
.rates:	call	FMWrite4Ops
.saved:	pop	bc
	ld	(ix+TR_AR),c
	ld	(ix+TR_AR+1),b
.grp:
	rept	3			; 60h, 70h, 80h -> returns A = 90h+ch
	ex	af,af'
	call	FMWrite4Ops
	endm
	; Store TLs as we upload them. Keep B for the volume and C for the
	; base register. The slow path also accounts for fade and FF 06.
	sub	50h			; 40h + ch
	ld	c,a
	ld	a,(FadeLevel)
	or	(ix+TR_FVENV)
	jr	nz,FMUploadLevels
	ld	b,(ix+TR_VOL)
	rst	PcmSlot
	loadTL	0,0
	loadTL	1,8
	rst	PcmSlot
	loadTL	2,4
	loadTL	3,12
	ret
FMUploadLevels:
	push	ix
	pop	de
	ex	de,hl
	ld	bc,TR_TL
	add	hl,bc
	ex	de,hl
	ldi
	ldi
	ldi
	ldi
	jp	FMWriteTLs

	; In the loop above the return, compare, taken branch and next
	; call give 61 clocks from data to address. Allow another 33 to
	; the data write. A points at the next operator on return.
FMForceRelease:
	ld	(de),a
	inc	e
	add	a,4
	ex	af,af'
	ld	a,0FFh
	nop
	ld	(de),a
	dec	e
	ex	af,af'
	ret

; Write +0, +8, +4 and +C in slot order. HL advances over the four
; bytes. A' holds the first register on entry, A the next on return.
; Give the DAC the first busy interval. From the PcmHead write to
; the next operator's data byte takes 28 clocks to return, EX AF (4),
; ADD (7), CALL (17) and the first 42 clocks of FMWriteOp. The next
; slots take 66 clocks plus CALL and ADD. Keep PUSH/POP AF for timing.
FMWrite4Ops:
	ex	af,af'
	ld	(de),a
	inc	e
	ex	af,af'
	ld	a,(hl)
	inc	hl
	ld	(de),a
	dec	e
	rst	PcmSlot
	ex	af,af'
	add	a,8
FMOp2:	call	FMWriteOp
	sub	4
FMOp3:	call	FMWriteOp
	add	a,8
FMOp4:	call	FMWriteOp
	add	a,4
	ret
FMWriteOp:	ld	(de),a
	inc	e
	push	af
	ld	a,(hl)
	inc	hl
	ld	(de),a
	dec	e
	pop	af
	ret

; Most level changes have no fade or FF 06 envelope. In that case
; keep the port, volume and channel in registers for all four writes.
; H = attenuation, L = 40h + channel, DE = address port, BC = status.
fastTL	macro	slot,offset
	ld	a,(ix+TR_TL+slot)
	or	a
	jp	p,fixed
	add	a,h
	and	7Fh
fixed:	ex	af,af'
busy:	ld	a,(bc)
	rlca
	jr	c,busy
	ld	a,l
	or	offset
	ld	(de),a
	inc	e
	nop
	ex	af,af'
	ld	(de),a
	dec	e
	endm

; Rewrites the four TL registers. TL bit 7 marks an operator that takes the
; track volume (and the FM volume envelope). During a fade the algorithm's
; output operators are attenuated further. Preserves BC, DE, HL.
; Expanding four slots saves a call, a register load and two mask
; shifts per operator. B holds the fade level. The two masks stay
; intact, even when adjacent operators take different envelopes.
outputTL	macro	slot,regnum
	ld	a,(ix+TR_TL+slot)
	or	a
	jp	p,fixed
	add	a,(ix+TR_VOL)
	bit	slot,e
	jr	z,wrap
	add	a,(ix+TR_FVVAL)
wrap:	and	7Fh
fixed:	bit	slot,d
	jr	z,write
	add	a,b
	jp	p,write
	ld	a,7Fh
write:	ld	c,a
	ld	a,regnum
	push	de
	call	WriteTrackFMReg
	pop	de
	endm

FMWriteTLs:
	rst	PcmSlot
	bit	F_VOICE,(ix+TR_FLAGS)
	ret	z
	push	hl
	push	de
	push	bc
	ld	de,0
	ld	a,(FadeLevel)
	ld	(ix+TR_FADE),a
	ld	b,a
	or	a
	jr	z,.nofade
	ld	a,(ix+TR_ALGO)
	and	7
	ld	e,a
	ld	hl,AlgoCarriers
	add	hl,de
	ld	d,(hl)
	ld	e,0
.nofade:
	ld	a,(ix+TR_FVENV)
	or	a
	jp	nz,FMLevelEnvelope
	ld	a,b
	or	a
	jp	nz,FMLevelFade
	ld	e,(ix+TR_PORT)
	ld	d,YM_A0>>8
	ld	bc,YM_ST
	ld	a,(ix+TR_CHOFF)
	or	40h
	ld	l,a
	call	DirectTL
	jp	LevelDone
DirectTL:
	ld	h,(ix+TR_VOL)
	fastTL	0,0
	fastTL	1,8
	rst	PcmSlot
	fastTL	2,4
	fastTL	3,12
	ret
FMLevelEnvelope:
	ld	e,(ix+TR_FVMASK)
FMLevelFade:
	outputTL 0,40h
	outputTL 1,48h
	rst	PcmSlot
	outputTL 2,44h
	outputTL 3,4Ch
LevelDone:
	pop	bc
	pop	de
	pop	hl
	ret

; FF 06 envelope step on a sustained FM note.
FMVolEnvStep:
	ld	hl,(PsgEnvDir)
	call	EnvLookup
	ret	z
	ld	e,(ix+TR_FVPOS)
	ld	d,0
	add	hl,de
	ld	a,(hl)
	or	a
	jp	m,.cmd
	inc	e
	ld	(ix+TR_FVPOS),e
.setval:
	cp	(ix+TR_FVVAL)
	jr	nz,.write
	ld	a,(ix+TR_VOICEID)
	inc	a
	ret	nz
	jp	FMWriteTLs
.write:	ld	(ix+TR_FVVAL),a
	jp	FMWriteTLs
.cmd:	cp	81h			; common parked hold: no base recovery needed
	ret	z
	inc	hl
	ld	c,(hl)
	dec	hl
	or	a
	sbc	hl,de			; recover envelope base
	ld	b,16
	jr	.exec
.read:	ld	e,(ix+TR_FVPOS)
	ld	d,0
	push	hl
	add	hl,de
	ld	a,(hl)
	inc	hl
	ld	c,(hl)
	pop	hl
	or	a
	jp	p,.val_adv
.exec:	inc	(ix+TR_FVPOS)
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
	jr	.write
.val_adv:
	inc	(ix+TR_FVPOS)
	jr	.setval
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
	ld	(ix+TR_REPEAT),0	; even one sustain can advance the envelope
	ld	a,(ix+TR_FILLCNT)
	or	a
	jr	nz,.fill
.nofill:
	ld	c,(ix+TR_FLAGS)		; cache flags across freq and volume checks
	rst	PcmFeed
	ld	a,(ix+TR_MODCTL)
	or	a
	jr	nz,.mod
	; A rest may reset the F0 accumulator beneath a cached period.
	; PSG3 still clocks the noise generator with its tone turned down.
	bit	F_REST,c
	jr	nz,.wfreq
	bit	F_FCACHE,c
	jr	nz,.volc
	call	PSGWriteFreq
	jr	.vol
.mod:	call	ModStep
	ret	c
	jr	nz,.wfreq
	bit	F_REST,c
	jr	nz,.wfreq
	bit	F_FCACHE,c		; ModStep NC+Z preserves C and left period unchanged
	jr	nz,.volc
.wfreq:	call	PSGWriteFreq
.vol:	ld	c,(ix+TR_FLAGS)
.volc:	ld	a,(ix+TR_ENVID)
	or	a
	jp	nz,PSGEnvStep
	bit	F_REST,c
	ret	nz
	bit	F_VCACHE,c
	jp	z,PSGWriteVol
	ld	a,(FadeLevel)
	or	a
	ret	z			; sounding volume already cached and no fade
	jp	PSGWriteVol
.fill:	dec	a
	ld	(ix+TR_FILLCNT),a
	jr	nz,.nofill
	set	F_REST,(ix+TR_FLAGS)
	jp	PSGSilenceRest

; Consecutive one-tick attacks with the same local settings leave
; the envelope on the same first step. Compare the exact stream bytes
; and update only the pitch if it changed. Even a repeated F3 must
; restart the shift register. A jump, tie, modulation or changed
; setting takes the normal path, with the stream pointer untouched.
PSGExpire:
	ld	c,(ix+TR_REPEAT)
	ld	a,c
	or	a
	jr	z,.decode
	ld	a,(ix+TR_FLAGS)
	and	(1<<F_REST)|(1<<F_VCACHE)|(1<<F_FCACHE)
	xor	(1<<F_VCACHE)|(1<<F_FCACHE)
	ld	hl,FadeLevel
	or	(hl)
	jr	nz,.miss
	ld	e,(ix+TR_PTR)
	ld	d,(ix+TR_PTR+1)
	ld	h,d
	ld	l,e
	ld	b,0
	sbc	hl,bc			; HL = last attack, DE = new stream
	rst	PcmSlot
.same:	ld	a,(de)
	inc	de
	cpi
	jr	nz,.different
	jp	pe,.same
.restart:
	ld	a,(hl)			; first byte of the new attack
	cp	0F3h
	jr	nz,.again
	ld	a,(ix+TR_CHAN)
	cp	0C0h
	jr	nz,.miss
	ld	a,(ix+TR_NOISE)
	and	0F0h
	cp	0E0h
	jr	nz,.miss
	bit	F_NOISE,(ix+TR_FLAGS)
	jr	z,.miss
	ld	a,0DFh
	ld	(PSG_PORT),a
	ld	a,(ix+TR_NOISE)
	ld	(PSG_PORT),a
.again:	ld	(ix+TR_PTR),e
	ld	(ix+TR_PTR+1),d
	ld	(ix+TR_DUR),1
	ld	a,c			; zero on exact match
	or	a
	ret	z
	; Both caches are live, so tone output is enabled (including E7
	; noise). The attack can't have modulation. Send the new period.
	ld	(ix+TR_NOTE),c
	ld	a,c
	call	PSGNewPitch
	ld	a,(ix+TR_DETUNE)
	or	a
	call	nz,DetuneOffset
	jp	PSGWritePeriod
.different:
	dec	c			; CPI left one byte for the duration?
	jr	nz,.miss
	cp	81h			; A = changed byte, must be a note
	jr	c,.miss
	cp	0E0h
	jr	nc,.miss
	ld	c,a
	ld	a,(de)
	dec	a
	jr	nz,.miss
	inc	de
	inc	hl
	jr	.restart
.miss:	ld	(ix+TR_REPEAT),0
.decode:
	res	F_TIE,(ix+TR_FLAGS)
	call	ParsePSG
	rst	PcmSlot
	bit	F_ACTIVE,(ix+TR_FLAGS)
	ret	z
	ld	a,c
	or	a
	jr	z,.bare
	cp	80h
	jp	z,.rest
	call	PSGNoteFreq
.bare:	bit	F_REST,(ix+TR_FLAGS)
	jr	z,.notrest
	; Leaving rest: TR_LASTVOL held the silence byte, not sounding volume.
	res	F_REST,(ix+TR_FLAGS)
	res	F_VCACHE,(ix+TR_FLAGS)
.notrest:
	bit	F_TIE,(ix+TR_FLAGS)
	jp	nz,.tie
	; Non-tied PSG attack: reset fill, PSG env pos and F0 aliasing fields.
	ld	a,(ix+TR_FILL)
	ld	(ix+TR_FILLCNT),a
	xor	a
	ld	(ix+TR_ENVPOS),a
	ld	(ix+TR_MRATEC),a
	ld	(ix+TR_MACC),a
	ld	a,(ix+TR_MODCTL)
	or	a
	jr	z,.attack		; common case: no modulation active
	jp	m,.f0
	ld	c,a
	xor	a
	ld	(ix+TR_MENVPOS),a
	ld	(ix+TR_MENVMULT),a
	ld	(ix+TR_MENVCACHE),a
	ld	(ix+TR_MENVCACHE+1),a
	ld	a,c
	call	ModEnvStep
	ret	c			; a held modulation envelope: nothing is written
	jr	.attack
.f0:	ld	a,(ix+TR_NOTE)		; no F0 reload when the last note byte was a
	cp	80h			; rest (a bare duration after a rest)
	call	nz,LoadModCounters
	call	ModStepF0
.attack:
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
.tie:	ld	a,(ix+TR_MODCTL)
	or	a
	jr	z,.tienomod
	call	ModStep			; tied entry: the envelope steps, if any;
	jr	c,.held			; without one the volume is written only
	call	PSGWriteFreq		; while modulation is enabled
	ld	a,(ix+TR_ENVID)
	or	a
	jp	nz,PSGEnvStep
	jp	PSGWriteVol
.tienomod:
	call	PSGWriteFreq
	ld	a,(ix+TR_ENVID)
	or	a
	jp	nz,PSGEnvStep
	ret
.held:	ld	a,(ix+TR_ENVID)		; held modulation: the pitch stays, the
	or	a			; volume envelope still steps
	ret	z
	jp	PSGEnvStep
.rest:	set	F_REST,(ix+TR_FLAGS)
	bit	F_TIE,(ix+TR_FLAGS)
	jr	nz,.rsil
	ld	(ix+TR_ENVPOS),0
	call	AttackResetRest
.rsil:	jp	PSGSilenceRest

; TR_BASE = period for TR_NOTE + TR_KEY, clamped to the 84-entry table.
; n = TR_NOTE - 81h is in 0..94. With a signed key offset, n+key
; is in -128..221. Values in 0..83 always fit. At 128..255 only
; a negative key can indicate underflow, so consult it on overflow.
PSGNoteFreq:
	ld	a,(ix+TR_NOTE)
PSGNewPitch:
	sub	81h
	add	a,(ix+TR_KEY)
	cp	84
	jr	nc,.clamp
.index:	add	a,a
	add	a,PSGPeriodTable&0FFh
	ld	l,a
	ld	h,PSGPeriodTable>>8
	ld	a,(hl)
	ld	(ix+TR_BASE),a
	inc	l
	ld	h,(hl)
	ld	(ix+TR_BASE+1),h
	ld	l,a
	ret
.clamp:	or	a
	jp	p,.high
	bit	7,(ix+TR_KEY)
	jr	z,.high
	xor	a
	jr	.index
.high:	ld	a,83
	jr	.index

; Writes the tone period (base + detune + modulation) when it changed. In
; noise mode PSG3 writes its period only for tone-3-clocked noise.
PSGWriteFreq:
	rst	PcmSlot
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
.write:	set	F_FCACHE,(ix+TR_FLAGS)
PSGWritePeriod:
	ld	(ix+TR_LASTFREQ),l
	ld	(ix+TR_LASTFREQ+1),h
	ld	a,l
	and	0Fh
	or	(ix+TR_CHAN)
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
; the track rests. TR_ENVVAL is always 0 when TR_ENVID == 0.
PSGWriteVol:
	bit	F_REST,(ix+TR_FLAGS)
	ret	nz
	ld	a,(ix+TR_VOL)
	add	a,(ix+TR_ENVVAL)
	cp	20h
	jr	nc,.big			; unusual overflow (>= 20h)
	cp	10h
	jr	c,.att
	ld	a,0Fh
.att:	ld	c,a
	ld	a,(FadeLevel)
	or	a
	jr	nz,.fade
.ownok:	ld	a,(ix+TR_CHAN)		; C is 0..0Fh, so (CHAN|C)+10h stays own
	or	c
	add	a,10h
	bit	F_NOISE,(ix+TR_FLAGS)
	jr	z,PSGOutVol
	add	a,20h			; noise mode: PSG3 reaches the noise volume
	ld	b,a
	and	0F0h
	cp	0F0h
	ld	a,b
	jr	z,PSGOutVol
	jr	.other
.fade:	rrca
	rrca
	and	3Fh
	add	a,c
	cp	10h
	jr	c,.faded
	ld	a,0Fh
.faded:	ld	c,a
	jr	.ownok
.big:	bit	4,a
	jr	z,.rawatt
	ld	a,0Fh
	jr	.att
.rawatt:
	ld	c,a
	ld	a,(FadeLevel)
	or	a
	jr	nz,.fade
	ld	a,(ix+TR_CHAN)
	or	c
	add	a,10h
	bit	F_NOISE,(ix+TR_FLAGS)
	jr	z,.rawchk
	add	a,20h
	ld	b,a
	and	0F0h
	cp	0F0h
	ld	a,b
	jr	z,PSGOutVol
	jr	.other
.rawchk:
	ld	b,a			; sums of 20h and up reach other registers
	and	0F0h
	ld	c,a
	ld	a,(ix+TR_CHAN)
	add	a,10h
	cp	c
	ld	a,b
	jr	z,PSGOutVol
.other:	push	af			; another register: no caching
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
	rst	PcmSlot
	ld	a,(ix+TR_ENVID)
	ld	hl,(PsgEnvDir)
	call	EnvLookup
	ret	z
	ld	e,(ix+TR_ENVPOS)
	rst	PcmFeed
	ld	d,0
	add	hl,de
	ld	a,(hl)
	or	a
	jp	m,.cmd
	inc	e
	ld	(ix+TR_ENVPOS),e
.value:	ld	(ix+TR_ENVVAL),a
	jp	PSGWriteVol
.cmd:	cp	81h			; common parked rest: skip base recovery
	jr	z,.rest0
	cp	83h			; common parked silence: skip base recovery
	jr	z,.sil0
	inc	hl
	ld	c,(hl)
	dec	hl
	or	a
	sbc	hl,de			; recover envelope base
	ld	b,16
	jr	.exec
.read:	ld	e,(ix+TR_ENVPOS)
	ld	d,0
	push	hl
	add	hl,de
	ld	a,(hl)
	inc	hl
	ld	c,(hl)
	pop	hl
	or	a
	jp	p,.val_adv
.exec:	inc	(ix+TR_ENVPOS)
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
.val_adv:
	inc	(ix+TR_ENVPOS)
	jr	.value
.reset:	ld	(ix+TR_ENVPOS),0
	djnz	.read
	ret
.rest:	dec	(ix+TR_ENVPOS)
.rest0:	set	F_REST,(ix+TR_FLAGS)
	ret
.jump:	ld	(ix+TR_ENVPOS),c
	djnz	.read
	ret
.silence:
	dec	(ix+TR_ENVPOS)
.sil0:	set	F_REST,(ix+TR_FLAGS)
	jp	PSGSilenceRest
.skip:	inc	(ix+TR_ENVPOS)
	djnz	.read
	ret

; ---------------------------------------------------------------------------
; Shared track helpers
; ---------------------------------------------------------------------------

; Reads coordination flags up to the next note, rest or duration.
; Returns the note or rest byte in C, or C = 0 after a bare duration.
; The track may have been stopped (check F_ACTIVE).
; Walk the common clip settings directly. Stop at the first different
; command, continuing with the ordinary dispatcher and remaining budget.
; B counts down from the guard for FM. Clear its high bit on PSG so
; the end of the prefix can identify the channel without another IX
; read. Up to eight commands fit here (EF E4 E0 ED E1 E8 FA F5).
; Restore bit 7 before entering the normal parser.
	if PARSE_GUARD < 128+8
	error "prefix parser needs eight flags below its channel tag"
	endif
ParseFM:
	ld	l,(ix+TR_PTR)
	ld	h,(ix+TR_PTR+1)
	ld	a,(hl)
	inc	hl
	cp	0EFh
	jp	nz,ParseFirst
	ld	a,(hl)
	or	a
	jp	m,ParseUnit		; extended (banked) voice
	cp	(ix+TR_VOICEID)
	jr	z,.same			; same voice: E4/E0 must reach the chip
	ld	(ix+TR_VOICEID),a
	ld	c,a
	inc	hl
	ld	b,PARSE_GUARD-1
	ld	a,(hl)
	cp	0E4h
	jr	nz,.pan
	dec	b
	inc	hl
	ld	a,(hl)
	inc	hl
	cpl
	and	7Fh
	ld	(ix+TR_VOL),a
	ld	a,(hl)
.pan:	cp	0E0h
	jr	nz,.load
	dec	b
	inc	hl
	ld	a,(ix+TR_PAN)
	and	3Fh
	or	(hl)
	ld	(ix+TR_PAN),a
	inc	hl
.load:	rst	PcmSlot
	push	hl
	push	bc
	ld	a,c
	call	FMLoadVoice
	pop	bc
	pop	hl
	rst	PcmSlot
	jr	ParseSettings
.same:	inc	hl
	ld	a,PARSE_GUARD-1
	ld	i,a
	ld	a,(hl)
	inc	hl
	jp	ParseNext

ParsePSG:
	ld	l,(ix+TR_PTR)
	ld	h,(ix+TR_PTR+1)
	; Keep bit 7 clear until the PSG-only repeat check.
	ld	b,PARSE_GUARD-128
	ld	a,(hl)
	cp	0F3h
	jr	nz,.level
	inc	hl
	call	cfNoise
	ld	b,PARSE_GUARD-128-1
	ld	a,(hl)
.level:	cp	0E4h
	jr	nz,ParseSettings
	dec	b
	inc	hl
	ld	a,(hl)
	inc	hl
	rrca
	rrca
	rrca
	and	0Fh
	xor	0Fh
	ld	(ix+TR_VOL),a
	res	F_VCACHE,(ix+TR_FLAGS)

ParseSettings:
	ld	a,(hl)
	cp	0EDh
	jr	nz,.tune
	inc	hl
	dec	b
	ld	a,(hl)
	inc	hl
	sub	40h
	ld	(ix+TR_KEY),a
	ld	a,(hl)
.tune:	cp	0E1h
	jr	nz,.event
	inc	hl
	dec	b
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_DETUNE),a
	res	F_FCACHE,(ix+TR_FLAGS)
	ld	a,(hl)
	cp	0E8h
	jr	nz,.event
	inc	hl
	dec	b
	ld	a,(hl)
	inc	hl
	or	a
	jr	z,.fill
	push	bc
	call	MulDiv
	pop	bc
.fill:	ld	(ix+TR_FILL),a
	ld	(ix+TR_FILLCNT),a
	ld	a,(hl)
	cp	0FAh
	jr	nz,.env
	inc	hl
	dec	b
	res	7,(ix+TR_MODCTL)	; E1 above already invalidated the pitch
	ld	a,(hl)
.env:	cp	0F5h
	jr	nz,.event
	inc	hl
	dec	b
	call	cfPsgEnv
	ld	a,(hl)
.event:	inc	hl
	cp	0E0h
	jr	nc,.more
	; The prefix above contains only absolute, local settings (apart
	; from a possible initial F3). Include the note and its duration.
	bit	7,b			; B carries the FM/PSG distinction in bit 7
	jr	nz,ParseEvent
	cp	81h
	jr	c,ParseEvent
	ld	c,a
	ld	a,(hl)
	dec	a
	jr	nz,.note
	ld	a,(HdrDiv)
	dec	a
	jr	nz,.note
	ld	a,(ix+TR_MODCTL)
	or	a
	jr	nz,.note
	ld	a,l
	sub	(ix+TR_PTR)
	inc	a
	ld	(ix+TR_REPEAT),a
.note:	ld	a,c
	jr	ParseEvent
.more:
	set	7,b			; restore the full flag budget for DoFlag
	ld	c,a
	ld	a,b
	ld	i,a
	ld	a,c
	jr	ParseFlag

ParseUnit:
	ld	l,(ix+TR_PTR)
	ld	h,(ix+TR_PTR+1)
	ld	a,(hl)
	inc	hl
ParseFirst:
	cp	0E0h
	jr	c,ParseEvent		; no leading flags, skip guard setup
	ld	c,a
	ld	a,PARSE_GUARD
	ld	i,a
	ld	a,c
ParseFlag:	call	DoFlag
	rst	PcmSlot
	ld	a,i
	dec	a
	ld	i,a
	jr	z,ParseGuard
	ld	a,(hl)
	inc	hl
ParseNext:
	cp	0E0h
	jr	nc,ParseFlag
ParseEvent:
	or	a
	jp	p,ParseBare
	ld	c,a
	ld	(ix+TR_NOTE),a
	ld	a,(hl)
	or	a
	jp	m,ParseReuse
	inc	hl
ParseSetDur:
	; The header and FF 04 set one divider for all nine parts.
	; Bypass the multiply on every explicit note while it is 1.
	jp	ParseStoreDur
ParseStoreDur:	ld	(ix+TR_DUR),a
	ld	(ix+TR_SAVEDUR),a
ParseSave:
	ld	(ix+TR_PTR),l
	ld	(ix+TR_PTR+1),h
	ret
ParseMulDur:
	call	MulDiv
	jr	ParseStoreDur
ParseReuse:	ld	a,(ix+TR_SAVEDUR)
	ld	(ix+TR_DUR),a
	jr	ParseSave
ParseBare:	ld	c,0
	jr	ParseSetDur
ParseGuard:
	bit	F_ACTIVE,(ix+TR_FLAGS)
	jr	z,ParseSave
	ld	a,ERR_GUARD
	call	SetError
	call	StopTrack
	jr	ParseSave

SetDivider:
	ld	(HdrDiv),a
	dec	a
	ld	de,ParseStoreDur
	jr	z,.set
	ld	de,ParseMulDur
.set:	ld	(ParseSetDur+1),de
	ret

; A = A * HdrDiv mod 256. Preserves C, HL; clobbers B, D, E.
MulDiv:
	ld	e,a
	ld	a,(HdrDiv)
	dec	a
	jr	nz,.mul
	ld	a,e
	ret
.mul:	inc	a
	or	a
	ret	z			; HdrDiv == 0 wraps immediately to 0 (256)
	ld	d,a
	xor	a
	ld	b,8
.bit:	add	a,a
	rl	d
	jr	nc,.next
	add	a,e
.next:	djnz	.bit
	ret

; Rest bookkeeping when not tied: resets fill, F0 aliases, and mod env state
; (if a mod env is active). Leaves TR_FVPOS and TR_ENVPOS to the caller.
AttackResetRest:
	ld	a,(ix+TR_FILL)
	ld	(ix+TR_FILLCNT),a
	xor	a
	ld	(ix+TR_MRATEC),a
	ld	(ix+TR_MACC),a
	ld	a,(ix+TR_MODCTL)
	or	a
	ret	z
	ret	m
	xor	a
	ld	(ix+TR_MENVPOS),a
	ld	(ix+TR_MENVMULT),a
	ld	(ix+TR_MENVCACHE),a
	ld	(ix+TR_MENVCACHE+1),a
	ret				; F_HOLD stays: an FM hold lasts for the track

; Loads the live F0 counters from the pending parameters.
; Entered with F0 modulation active (bit 7 of TR_MODCTL set).
LoadModCounters:
	rst	PcmFeed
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

; One modulation step.
; Returns:
;   C      modulation envelope parked on 81h/83h (abort track pass)
;   NC, Z  modulation value did not change (preserves C register)
;   NC, NZ modulation value may have changed (C may be clobbered)
ModStep:
	ld	a,(ix+TR_MODCTL)
	or	a
	ret	z
	jp	p,ModEnvStep
; Direct entry when F0 modulation is already known active (bit 7 set).
ModStepF0:
	rst	PcmSlot
	ld	a,(ix+TR_MDLYC)
	dec	a
	jr	nz,.wait		; delay > 1 (or 0->FFh): still waiting
	; Delay already at 1: leave TR_MDLYC untouched (saves 19-T-state writeback).
	dec	(ix+TR_MRATEC)
	jr	nz,.steps_same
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
	dec	(ix+TR_MSTEPC)
	jr	nz,.changed
	ld	a,(ix+TR_MSTEPS)
	ld	(ix+TR_MSTEPC),a
	ld	a,(ix+TR_MCURDELTA)
	neg
	ld	(ix+TR_MCURDELTA),a
.changed:
	or	1			; NC, NZ (MACC updated)
	ret
.wait:	ld	(ix+TR_MDLYC),a
	xor	a			; NC, Z (unchanged, C preserved)
	ret
.steps_same:
	dec	(ix+TR_MSTEPC)
	jr	nz,.same
	ld	a,(ix+TR_MSTEPS)
	ld	(ix+TR_MSTEPC),a
	ld	a,(ix+TR_MCURDELTA)
	neg
	ld	(ix+TR_MCURDELTA),a
.same:	xor	a			; NC, Z (unchanged, C preserved)
	ret

; A = modulation envelope ID (1..7Fh).
ModEnvStep:
	ld	hl,(ModEnvDir)
	call	EnvLookup
	ret	z			; NC, Z (C preserved)
	ld	e,(ix+TR_MENVPOS)
	ld	d,0
	add	hl,de
	ld	a,(hl)
	ld	c,a
	sub	80h
	cp	5
	jr	c,.cmd			; 80h..84h are envelope commands
	inc	e
	ld	(ix+TR_MENVPOS),e
	ld	a,c
.val:	ld	e,a			; signed step value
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
	or	1			; NC, NZ (updated)
	ret
.cmd:	ld	a,c
	cp	81h
	jr	z,.hold0
	cp	83h
	jr	z,.hold0
	inc	hl
	ld	c,(hl)
	dec	hl
	or	a
	sbc	hl,de			; recover envelope base
	ld	b,16
	jr	.exec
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
	jr	.val
.exec:	inc	(ix+TR_MENVPOS)
	cp	80h
	jr	z,.reset
	cp	82h
	jr	z,.jump
.mult:	inc	(ix+TR_MENVPOS)
	ld	a,(ix+TR_MENVMULT)
	add	a,c
	ld	(ix+TR_MENVMULT),a
	djnz	.read
	or	1			; NC, NZ (C was clobbered)
	ret
.reset:	ld	(ix+TR_MENVPOS),0
	djnz	.read
	or	1
	ret
.hold:	dec	(ix+TR_MENVPOS)
.hold0:	set	F_HOLD,(ix+TR_FLAGS)
	scf
	ret
.jump:	ld	(ix+TR_MENVPOS),c
	djnz	.read
	or	1
	ret

; HL = envelope directory, A = 1-based ID. Returns HL = envelope with NZ,
; or Z when there is no directory, ID or entry. Carry is clear; preserves C.
EnvLookup:
	or	a
	ret	z
	dec	a
	ld	e,a
	ld	a,h
	or	l
	ret	z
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
	ld	a,1
	ld	i,a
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
	jp	WriteTrackFMReg		; the DAC slot maps to B6h on part II

cfDetune:
	; Adjacent absolute detunes set a single pitch for the next event.
	; Only the last value matters, but charge each flag and give the
	; DAC a slot at least once per eight even on a long run.
	ld	c,(hl)
	inc	hl
	ld	a,(hl)
	cp	0E1h
	jr	nz,.apply
	ld	a,i
	dec	a
	ld	i,a
	jr	z,.last
	inc	hl
	and	7
	jr	nz,cfDetune
	rst	PcmSlot
	jr	cfDetune
.last:	inc	a
	ld	i,a
.apply:	ld	(ix+TR_DETUNE),c
	res	F_FCACHE,(ix+TR_FLAGS)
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
	cp	(ix+TR_VOL)
	ret	z
	ld	(ix+TR_VOL),a
	res	F_VCACHE,(ix+TR_FLAGS)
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
.set:	cp	(ix+TR_VOL)
	jr	nz,.write
	ld	a,(ix+TR_VOICEID)
	inc	a
	ret	nz
	jp	FMWriteTLs
.write:	ld	(ix+TR_VOL),a
	jp	FMWriteTLs

cfTie:
	set	F_TIE,(ix+TR_FLAGS)
	ret

cfFill:
	ld	a,(hl)
	inc	hl
	or	a
	call	nz,MulDiv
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
	res	F_VCACHE,(ix+TR_FLAGS)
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
	res	F_KEYED,(ix+TR_FLAGS)
	ld	(ix+TR_VOICEID),0FFh
	ld	(ix+TR_AR+1),0
	res	F_FCACHE,(ix+TR_FLAGS)
	add	ix,de
	djnz	.forget
	pop	ix
	bit	1,(ix+TR_PORT)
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
	; Many clips open with EF patch followed by E4 level, E0 pan and/or
	; E6 delta. Fold any immediately following E4/E0/E6 into the first
	; upload instead of sending redundant YM writes, respecting the flag budget.
.fuse:	ld	a,i
	cp	2
	jr	c,.upload
	ld	a,(hl)
	cp	0E4h
	jr	z,.fe4
	cp	0E0h
	jr	z,.fe0
	cp	0E6h
	jr	nz,.upload
	ld	a,i
	dec	a
	ld	i,a
	inc	hl
	ld	e,(hl)
	inc	hl
	ld	a,(ix+TR_VOL)
	bit	7,e
	jr	nz,.fe6d
	add	a,e
	jp	p,.fe6s
	ld	a,7Fh
	jr	.fe6s
.fe6d:	add	a,e
	jr	c,.fe6s
	xor	a
.fe6s:	ld	(ix+TR_VOL),a
	jr	.fuse
.fe4:	ld	a,i
	dec	a
	ld	i,a
	inc	hl
	ld	a,(hl)
	inc	hl
	cpl
	and	7Fh
	ld	(ix+TR_VOL),a
	jr	.fuse
.fe0:	ld	a,i
	dec	a
	ld	i,a
	inc	hl
	ld	a,(ix+TR_PAN)
	and	3Fh
	or	(hl)
	inc	hl
	ld	(ix+TR_PAN),a
	jr	.fuse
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
	res	F_FCACHE,(ix+TR_FLAGS)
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
	res	F_FCACHE,(ix+TR_FLAGS)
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
	res	F_VCACHE,(ix+TR_FLAGS)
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
	; A noise change on PSG3 cannot affect PSG1 or PSG2. On either
	; of those tracks F3 can target a neighbour, so stay conservative.
	ld	a,(ix+TR_CHAN)
	cp	0C0h
	call	nz,PSGDropCaches
	res	F_FCACHE,(ix+TR_FLAGS)
	res	F_VCACHE,(ix+TR_FLAGS)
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
	jr	nz,.other
	; Fast path for loop counter 0 (the common case).
	ld	a,(ix+TR_LOOP)
	or	a
	jr	nz,.cnt0
	ld	a,(hl)
.cnt0:	inc	hl
	dec	a
	ld	(ix+TR_LOOP),a
	jr	nz,cfJump
	inc	hl
	inc	hl
	ret
.other:	add	a,TR_LOOP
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
	or	a
	jr	nz,.nested
	; Fast path for call depth 0 -> 1 (most songs use depth 1).
	ld	(ix+TR_SP),1
	ld	e,(hl)
	inc	hl
	ld	d,(hl)
	inc	hl
	ld	(ix+TR_STACK),l
	ld	(ix+TR_STACK+1),h
	ld	hl,(SongBase)
	add	hl,de
	ret
.nested:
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
	dec	a
	jr	nz,.nested
	; Fast path for call depth 1 -> 0.
	ld	(ix+TR_SP),a
	ld	l,(ix+TR_STACK)
	ld	h,(ix+TR_STACK+1)
	ret
.nested:
	cp	0FFh
	jr	z,cfStackError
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
.div:	; A global divider change invalidates one-tick repeats.
	xor	a
	ld	(Tracks+(SLOT_PSG+0)*TR_SIZE+TR_REPEAT),a
	ld	(Tracks+(SLOT_PSG+1)*TR_SIZE+TR_REPEAT),a
	ld	(Tracks+(SLOT_PSG+2)*TR_SIZE+TR_REPEAT),a
	ld	a,(hl)
	inc	hl
	jp	SetDivider
.ssg:	ld	a,(ix+TR_KIND)
	cp	K_FM
	jr	z,.ssgw
	inc	hl
	jr	.skip3
.ssgw:	ld	e,(ix+TR_PORT)
	ld	d,YM_A0>>8
	ld	a,(ix+TR_CHOFF)
	or	90h
	ex	af,af'
	jp	FMWrite4Ops		; writes 90h, 98h, 94h, 9Ch (+ch), HL += 4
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
	ld	a,PCM_OFF
	ld	(PcmSlot),a
	ld	(PcmFeed),a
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

; Two hits can fall in a single V-blank. Reserve the first eighth of
; a frame of the outgoing hit in the ring, bounded by the sample's end.
; The next track walk now plays from the head of that queue while
; processing the second chord. If any bytes remain, DacRun plays them
; before the replacement sample. C = replacement note.
DacPrime:
	ld	hl,(DacLeft)
	ld	a,h
	or	l
	ld	a,c
	jp	z,DacTrigger		; never pass a zero count to LDIR
	push	bc
	; Keep the outgoing rate. Slots use its phase increment. When
	; there are few active tracks the remaining bytes need a timed
	; drain, even if the replacement uses a much slower clock.
	ld	a,(DacRate)
	dec	a
	ld	l,a
	ld	h,QuarterFrameBytes>>8
	ld	d,(hl)			; whole bytes in a quarter frame
	ld	a,d
	cp	30h
	ld	a,255
	jr	nc,.paced
	ld	a,d
	add	a,a
	add	a,a
	cp	50h
	jr	c,.paced
	add	a,d
.paced:	exx
	ld	c,a
	exx
	ld	a,(DacBank)
	call	SelectBank
	ld	a,d
	srl	a
	inc	a
	and	0FEh
	inc	a
	ld	hl,(DacLeft)
	ld	c,a
	ld	a,h
	or	a
	jr	nz,.copy
	ld	a,l
	cp	c
	jr	nc,.copy
	ld	c,a
.copy:	ld	b,0
	push	bc
	ld	hl,(DacPtr)
	; Queue at the end of the page. INC L sets Z on the last byte
	; and leaves both cursors at zero, ready for normal streaming.
	xor	a
	sub	c
	ld	e,a
	ld	d,PCM_CACHE>>8
	ldir
	ld	a,(MusicBank)
	call	SelectBank
	pop	de
	pop	bc
	ld	a,(DacRate)
	ld	d,a			; D = outgoing rate, E = length
	push	de
	ld	a,c
	call	DacTrigger
	pop	de
	ld	a,d
	; HeadDelay has more loop overhead than normal streaming.
	; Subtract three DJNZ steps, keeping zero as the inactive marker.
	dec	a			; 00h = 256
	sub	3
	jr	nc,.delay
	xor	a
.delay:	inc	a
	ld	(HeadDelay+1),a
	xor	a
	sub	e
	exx
	ld	l,a
	ld	a,c
	exx
	ld	hl,PcmHead
	inc	a
	jr	z,.fast
	ld	hl,PcmHeadPaced
.fast:	ld	(PcmDispatch+1),hl
	ld	a,PCM_ON
	ld	(PcmSlot),a
	ret

; Between two hits the queue only contains the head of the first
; sample. Stop polling it as soon as the last byte has been sent.
PcmHeadPaced:
	ld	a,d
	add	a,c
	ld	d,a
	jp	nc,PcmReturn
PcmHead:
	; Pad by 17 clocks. DEC E after an operator write plus the RST,
	; dispatch and stores give 90 clocks between data bytes. The
	; read is padding, independent of the value of the busy flag.
	ld	a,(YM_ST)
	or	a
	ld	a,2Ah
	ld	(YM_A0),a
	ld	a,(hl)
	inc	l
	ld	(YM_D0),a
	jr	z,.done
	ld	a,0			; seven clocks for the next YM write
	exx
	ret
.done:	ld	a,PCM_OFF
	ld	(PcmSlot),a
	xor	a
	ld	(HeadDelay+1),a
	jp	PcmReturn

; Protect a pending hit only if the DAC track is actually replacing it.
; An uninterrupted sample gets the whole streaming loop as usual.
DacRetrigger:
	ld	c,a
	ld	a,(DacActive)
	dec	a
	jp	z,DacPrime
	ld	a,c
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
	; Directory arithmetic above leaves more than a full YM busy
	; interval. Read the record between the three writes, giving
	; at least 109 and 115 clocks between data bytes without waits.
	ld	a,28h			; FM6 key off
	ld	(YM_A0),a
	ld	a,06h
	ld	(YM_D0),a
.nokey:	ld	a,(hl)
	ld	(DacBank),a
	inc	hl
	ld	e,(hl)
	inc	hl
	ld	d,(hl)
	inc	hl
	ld	(DacPtr),de
	ld	a,27h			; FM3 normal mode
	ld	(YM_A0),a
	xor	a
	ld	(YM_D0),a
	ld	e,(hl)
	inc	hl
	ld	d,(hl)
	inc	hl
; A new hit replaces the previous sound, including any staged bytes.
	ld	(DacLeft),de
	exx
	ld	hl,PCM_CACHE
	ld	e,l
	ld	d,128
	exx
	ld	a,2Bh			; DAC on
	ld	(YM_A0),a
	ld	a,80h
	ld	(YM_D0),a
	ld	a,PCM_OFF
	ld	(PcmSlot),a
	ld	(PcmFeed),a
	xor	a
	ld	(HeadDelay+1),a
	ld	a,(hl)
	ld	(DacRate),a
	ld	a,1
	ld	(DacActive),a
	ret

fetchPcm	macro
	ld	d,PCM_CACHE/256
	ldi
	endm

; During sequencing HL' holds the next deadline, DE' the interval
; in unsigned Q8.8 scanlines and C' the next byte in the ring.
; A delta in 0..191 means due or late. Reserve the high 64 values for
; an early poll, including the worst blanking jump (57 lines on PAL)
; plus the lead of the pair loop (at most four). At the short count
; during blanking (234 -> 229 on NTSC, 258 -> 202 on PAL, before
; truncation), subtract the missing lines from the deadline as well.
; Use one snapshot per slot. Compare consecutive counter readings
; as signed differences to detect that jump, even at ordinary wrap.
PcmPaced:
	ld	a,(VCOUNT)
PcmLast:
	cp	224
	jp	m,PcmWrap
PcmNow:
	ld	(PcmLast+1),a
	sub	h
	cp	PCM_EARLY
	jp	nc,PcmReturn
	ld	a,2Ah
	ld	(YM_A0),a
; From the first data write to the next: 11 + 4 + 7 + 10 + 13 + 4
; + 7 + 10 + 24 = 90 clocks. Keep the conditional JP timings intact.
PcmBurst:
	sendPcm
	add	hl,de
	ld	a,c
PcmEnd:	cp	0
	jp	z,PcmEmpty
	ld	a,(PcmLast+1)
	sub	h
	cp	PCM_EARLY
PcmRepeat:
	jp	c,PcmBurst2	; SetPace loops back to PcmBurst at ordinary rates
	exx
	ret
; A fast stream can spend the entire page on just the first few FM
; patches. Serve at most three bytes per visit, or two when the queue
; falls below the reserve. Recheck the deadline before the third byte.
PcmBurst2:
	sendPcm
	add	hl,de
	ld	a,(PcmEnd+1)
	sub	c
	jp	z,PcmEmpty
	cp	PCM_RESERVE
	jp	c,PcmReturn
	ld	a,(PcmLast+1)
	sub	h
	cp	PCM_EARLY
	jp	c,PcmBurst3
	exx
	ret
PcmBurst3:
	sendPcm			; at least PCM_RESERVE were left
	add	hl,de
	jr	$+2			; 12 clocks for YM busy before returning
	jp	PcmReturn
PcmEmpty:
	ld	a,PCM_OFF
	ld	(PcmSlot),a
	ld	(PcmFeed),a
	exx
	ret
PcmWrap:
	ld	a,h
PcmBack:
	sub	0
	ld	h,a
	ld	a,(VCOUNT)
	jr	PcmNow

; Q8.8 scanlines per sample = (271 + 26r) * 32 / 57.
; Every 57 increments of the rate byte adds exactly 832 units.
; Round before taking the low byte. StepSize supplies the high byte.
; The slow initialiser adds 832 per complete group.
ClockSteps:
_rate	set	0
	rept	57
	db	(((271+26*_rate)*32+28)/57)&255
_rate	set	_rate+1
	endm

InitClock:
	ld	a,(DacRate)
	call	SetPace
	ld	(WaitLast+1),a
	ld	(TailDelay+1),a
	; Fast pairs read up to three bytes. For rates 0Ah..1Ah, spend
	; eight 13-clock waits on four more cartridge reads instead.
	; Move both the optional fetch and the matching full-ring delay.
	; Slower streams never use WaitFirst or the pair loop.
	ld	b,a
	ld	c,ReadOne&255
	ld	d,FullShort-Full-2
	cp	BURST_RATES+1
	jr	c,.short
	ld	c,ReadFive&255
	ld	d,0
	sub	8
.short:	ld	(WaitFirst+1),a
	ld	a,d
	ld	(Full+1),a
	ld	a,c
	ld	(Prefetch+1),a
	ld	a,b
	exx
	ld	bc,PCM_CACHE
	or	a
	jr	z,.slow
	cp	57
	jr	nc,.slow
	call	StepSize
.start:	ld	a,(VCOUNT)
	ld	(PcmLast+1),a
	inc	a
	ld	h,a
	ld	l,128
	exx
	ret
.slow:
	ld	hl,0
	ld	de,832
	or	a
	jr	nz,.test
	ld	hl,4*832
	ld	a,256-4*57
.test:	cp	57
	jr	c,.done
	sub	57
	add	hl,de
	jr	.test
.done:	push	hl
	call	StepSize
	pop	hl
	add	hl,de
	ex	de,hl
	jr	.start

; Keep the sample bank mapped between VBlanks. HL/BC address the
; unread part of the sample. E and C' are write and read positions
; in a 256-byte ring. LDI decrements BC and may advance D past the
; page, so restore D before every fetch. The low bytes wrap naturally.
DacRun:
	; Finish the first drum at its own rate before changing banks.
	; HeadDelay is zero if the track walk emptied the queue already.
	ld	a,(HeadDelay+1)
	or	a
	jr	z,StartStream
	ld	hl,PcmHead
	ld	(PcmDispatch+1),hl
HeadDelay:
	ld	b,0
	djnz	$
	rst	PcmSlot
	ld	a,(HeadDelay+1)
	or	a
	jr	nz,HeadDelay
StartStream:
	ld	a,(DacActive)
	dec	a
	jr	nz,ResumeStream
	ld	a,(DacBank)
	call	SelectBank
	call	InitClock
	ld	a,2
	ld	(DacActive),a
	ld	e,0
	jr	MapStream
ResumeStream:
	rst	PcmSlot
	ld	a,(DacBank)
	call	SelectBank
	rst	PcmSlot
	ld	a,(PcmEnd+1)
	ld	e,a
MapStream:
	ld	hl,(DacPtr)
	ld	bc,(DacLeft)
	ld	a,2Ah
	ld	(YM_A0),a
	xor	a
	ld	(DacTickCmp+1),a
	; The interrupt may have arrived while switching banks, before
	; we restored the fall-through. Check the counters once here.
	ld	a,(TicksDone)
	ld	(TailTickCmp+1),a
	ld	(SlowTickCmp+1),a
	ld	d,a
	ld	a,(ST_TICKS)
	cp	d
	jr	z,.synced
	ld	a,DacBreak-DacTickCmp-2
	ld	(DacTickCmp+1),a
.synced:
	ld	a,(DacRate)
	dec	a
	cp	PAIR_RATES
	jp	nc,SlowEntry
	jr	DacCheck

; Send a pair per pass. CatchUp can extend that pair to four.
; C' - E - 1 is the free space after the first write, modulo 256.
; With six spaces we can still read five extra bytes plus the second
; mandatory one. The second send leaves at most 254 queued. Otherwise
; replace the extra reads with a delay to keep the two writes spaced.
DacLoop:
	fetchPcm
	exx
	sendPcm
	add	hl,de
WaitFirst:
	ld	b,1
	djnz	$
	ld	b,PCM_CACHE>>8
	ld	a,c
	exx
	sub	e
	dec	a
	cp	PAIR_READS-1
Prefetch:
	jp	nc,ReadFive		; InitClock patches only the low byte
Full:	jr	FullShort		; or fall through with displacement zero
	ld	a,6			; 102 clocks in place of four extra reads
.pad:	dec	a
	jr	nz,.pad
	nop
FullShort:
	jr	DacSecond
ReadFive:
	rept	PAIR_READS-3
	fetchPcm
	endm
ReadOne:
	if (ReadFive>>8) <> (ReadOne>>8)
	error "prefetch targets must share a page"
	endif
	fetchPcm
DacSecond:
	fetchPcm
	exx
	sendPcm
	ld	a,(VCOUNT)
	sub	h
	; Correct once per pair. Skip the second wait when behind, or
	; stretch it slightly when ahead. More than four lines early
	; signals the discontinuity in V, even at the slowest pair rate.
	jp	z,WaitLast
	cp	PCM_EARLY
DacLate:
	jp	c,CatchUp	; SetPace selects Fast or CatchUp
	cp	-4
	jr	nc,Early
	ld	a,h
IdleWrap:
	sub	6
	ld	h,a
	jr	WaitLast
Early:
	nop
	nop
	nop
WaitLast:
	ld	b,1
	djnz	$
	ld	b,PCM_CACHE>>8
Fast:	add	hl,de
	exx
DacTickCmp:
	jr	DacCheck		; IRQ patches this to JR DacBreak
DacCheck:
	ld	a,c
	cp	PAIR_READS
	jp	nc,DacLoop
	ld	a,b
	or	a
	jp	nz,DacLoop
	ld	a,c
	or	a
	jr	z,DacDrain
	; BC = 1..6 unread. If queued + unread would reach 256, the ring
	; has 250..254 bytes. At least two reads remain and fewer than
	; six positions are free, so one normal pair is safe and skips
	; all optional reads. Recheck before copying the rest.
	ld	a,e
	exx
	sub	c
	exx
	add	a,c
	jp	c,DacLoop
.last:	fetchPcm
	jp	pe,.last		; LDI sets P/V while BC is nonzero
DacDrain:
	ld	a,e
	exx
	cp	c
	jr	z,DacDone
	sendPcm
	ld	a,(VCOUNT)
	sub	h
	jp	z,TailDelay
	cp	PCM_EARLY
	jp	c,TailFast
	cp	-4
	jr	nc,TailEarly
	ld	a,(IdleWrap+1)
	neg
	add	a,h
	ld	h,a
	jr	TailDelay
TailEarly:
	nop
	nop
TailDelay:
	ld	b,1
	djnz	$
	ld	b,PCM_CACHE>>8
TailFast:
	add	hl,de
	exx
	ld	a,(ST_TICKS)
TailTickCmp:
	cp	0
	jr	z,DacDrain
	jr	DacBreak
DacDone:
	exx
DacDoneAfter:
	xor	a
	ld	(DacActive),a
	ld	a,PCM_OFF
	ld	(PcmSlot),a
	ld	(PcmFeed),a
	ret
DacBreak:
	ld	(DacPtr),hl
	ld	(DacLeft),bc
	ld	a,e
	ld	(PcmEnd+1),a
	exx
	cp	c
	exx
	jr	nz,.read
	; CatchUp can use the last queued byte with more left to fetch.
	; Silence the slots in that case but resume the stream next time.
	ld	a,b
	or	c
	jr	z,DacDoneAfter
	ld	a,PCM_OFF
	ld	(PcmSlot),a
	ld	(PcmFeed),a
	ret
.read:	ld	a,224
	ld	(PcmLast+1),a
	ld	hl,PcmPaced
	ld	(PcmDispatch+1),hl
	ld	a,PCM_ON
	ld	(PcmSlot),a
	; The fastest rates already spend much of the queue on each
	; patch. DacTrigger leaves their extra checkpoints disarmed.
	ld	a,(DacRate)
	dec	a
	cp	BURST_RATES
	jr	c,.skip
	ld	a,PCM_ON
	ld	(PcmFeed),a
.skip:	rst	PcmSlot
	ret

; Beyond PAIR_RATES a variable wait makes corrections expensive.
; Poll for each deadline instead, yielding immediately at a V-blank.
; DJNZ bounds each wait even if the counter is latched by the host.
SlowEntry:
	ld	a,(PcmLast+1)
	ld	(SlowLast+1),a
SlowFill:
	ld	a,e
	exx
	sub	c
	exx
	cp	PCM_COUNT
	jr	nc,SlowCheck
	ld	a,c
	or	b
	jr	z,SlowCheck
	fetchPcm
	jp	po,SlowCheck
	fetchPcm
SlowCheck:
	ld	a,e
	exx
	cp	c
	jp	z,DacDone
	ld	b,60
SlowPoll:
	ld	a,(ST_TICKS)
SlowTickCmp:
	cp	0
	jr	nz,SlowBreak
	ld	a,(VCOUNT)
SlowLast:
	cp	224
	jp	p,SlowTest
	ld	a,h
SlowWrap:
	sub	6
	ld	h,a
	ld	a,(VCOUNT)
SlowTest:
	ld	(SlowLast+1),a
	sub	h
	jp	p,SlowWrite
	djnz	SlowPoll
SlowWrite:
	ld	b,PCM_CACHE>>8
	sendPcm
	add	hl,de
	exx
	jr	SlowFill
SlowBreak:
	ld	b,PCM_CACHE>>8
	exx
	jp	DacBreak

; ===========================================================================
; Chip access
; ===========================================================================

; A = bank (ROM address >> 15). Clobbers HL.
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
	rept	8
	ld	(hl),a
	rrca
	endm
	ld	(hl),0			; A23 = 0
	ret

; A = register base, C = value. Select IX's port at the write.
; Preserves BC and HL. Clobbers AF, AF' and DE.
WriteTrackFMReg:
	add	a,(ix+TR_CHOFF)
	ex	af,af'
	ld	e,(ix+TR_PORT)
	ld	d,YM_A0>>8
.busy:	ld	a,(YM_ST)
	rlca
	jr	c,.busy
	ex	af,af'
	ld	(de),a
	inc	e
	ld	a,c			; addr->data gap >= 15 T-states
	nop
	ld	(de),a
	ret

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

; Keys off and silences every FM operator, the DAC and the PSG.
SilenceAll:
	ld	a,PCM_OFF
	ld	(PcmSlot),a
	ld	(PcmFeed),a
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

; Output operators per algorithm, as stored slot bits (slot 0 = OP1,
; 1 = OP2, 2 = OP3, 3 = OP4). Used only to fade.
AlgoCarriers:
	db	08h,08h,08h,08h,0Ah,0Eh,0Eh,0Fh

; PSG periods C2..B8 (interface values, music.md 5.3).
PSGPeriodTable:
	dw	3FFh,3FFh,3FFh,3FFh,3FFh,3FFh,3FFh,3FFh,3FFh,3F7h,3BEh,388h
	dw	356h,326h,2F9h,2CEh,2A5h,280h,25Ch,23Ah,21Ah,1FBh,1DFh,1C4h
	dw	1ABh,193h,17Dh,167h,153h,140h,12Eh,11Dh,10Dh,0FEh,0EFh,0E2h
	dw	0D6h,0C9h,0BEh,0B4h,0A9h,0A0h,097h,08Fh,087h,07Fh,078h,071h
	dw	06Bh,065h,05Fh,05Ah,055h,050h,04Bh,047h,043h,040h,03Ch,039h
	dw	036h,033h,030h,02Dh,02Bh,028h,026h,024h,022h,020h,01Fh,01Dh
	dw	01Bh,01Ah,018h,017h,016h,015h,013h,012h,011h,010h,000h,000h
	if (PSGPeriodTable>>8) <> (($-1)>>8)
	error "PSGPeriodTable crosses a page"
	endif

	if $ > 1900h
	error "pitch tables exceed their page"
	endif
	org	1900h
; Packed block/fnum table for 8 octaves (96 semitones, C..B, music.md 5.2).
FMNoteTable:
_blk	set	0
	rept	8
	dw	(_blk<<11)|644,(_blk<<11)|683,(_blk<<11)|723,(_blk<<11)|766
	dw	(_blk<<11)|813,(_blk<<11)|860,(_blk<<11)|911,(_blk<<11)|965
	dw	(_blk<<11)|1023,(_blk<<11)|1084,(_blk<<11)|1148,(_blk<<11)|1216
_blk	set	_blk+1
	endm

	if (FMNoteTable>>8) <> (($-1)>>8)
	error "FMNoteTable must fit in one page"
	endif

; Keep the two less common streaming paths in the space after the
; pitch table. They share the pair loop's fetch and interrupt checks.
;
; Entered with shadow registers selected just after the second write.
; At three or more lines late we have time for two more bytes. There
; is always a third byte in the ring: the ordinary path fetched three
; and the full path started with a reserve. After that write at most
; 253 remain. Two fetches and one send bring us back to at most 254.
CatchUp:
	cp	3
	jp	c,Fast
	add	hl,de
	sendPcm
	add	hl,de
	exx
	ld	a,c
	cp	2			; low byte alone proves two safe reads
	jp	c,DacTickCmp		; otherwise recheck the full BC at the top
	fetchPcm
	fetchPcm
	exx
	sendPcm
	jp	Fast

; Called once per new sample. Pair a cap during sequencing with the
; extra reads/writes during streaming. Restore A for the delay loops.
SetPace:
	ld	hl,PcmBurst
	ld	bc,Fast
	dec	a
	cp	BURST_RATES
	jr	nc,.set
	ld	hl,PcmBurst2
	ld	bc,CatchUp
.set:	inc	a
	ld	(PcmRepeat+1),hl
	ld	(DacLate+1),bc
	ret
CodeEnd:
QuarterFrameBytes equ	PCM_CACHE-256
	if CodeEnd > QuarterFrameBytes
	error "code overlaps sample rate table"
	endif

; This code is only reachable from Init, before BuildRates overwrites
; its bytes. A later Play uses the normal voice loader. A hardware
; reset always gets a fresh copy of the Z80 image from the host.
	org	QuarterFrameBytes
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
	call	IndexVoices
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
	jp	FMLoadVoice

; Operand bytes of E0..FF while looking for a leading EF; 80h follows a
; pointer, FFh stops.
PreloadSkip:
	db	1,1,1,0FFh,1,2,1,0	; E0..E7
	db	1,0,1,0FFh,1,1,0FFh,0FFh	; E8..EF
	db	4,2,0FFh,1,1,1,80h,0FFh	; F0..F7
	db	80h,0FFh,0,1,0FFh,0FFh,0FFh,0FFh	; F8..FF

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
	jp	SilenceAll

	if $ > PCM_CACHE
	error "boot code overlaps the sample buffer"
	endif

; BuildRates runs once, after Preload. It lives in the PCM queue
; and replaces Preload with the PAL retrigger table.
	org	PCM_CACHE
; Store the number of whole bytes in a quarter frame for each rate.
; Divide half a frame by (271 + 26 * rate), with 00h = 256 last.
; HL is the remainder. B shifts out the low dividend bits and shifts
; in the quotient. A failed subtraction is undone with carry set.
BuildRates:
	ld	ix,QuarterFrameBytes
	ld	de,271+26
	xor	a			; 256 rates
.rate:	ex	af,af'
	ld	a,(MB_REGION)
	or	a
	ld	hl,FRAME_NTSC>>9
	ld	b,(FRAME_NTSC/2)&0FFh
	jr	z,.divide
	ld	hl,FRAME_PAL>>9
	ld	b,(FRAME_PAL/2)&0FFh
.divide:
	ld	a,8
.bit:	rl	b
	adc	hl,hl
	sbc	hl,de
	jr	nc,$+3
	add	hl,de
	ccf
	dec	a
	jr	nz,.bit
	rl	b
	ld	(ix+0),b
	ld	hl,26
	add	hl,de
	ex	de,hl
	inc	ix
	ex	af,af'
	dec	a
	jr	nz,.rate
	ret

; Run once from the as-yet unused ring, just like BuildRates.
Init:
	ld	a,PCM_OFF
	ld	(PcmSlot),a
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
	call	BuildRates
	ei
	jp	MainLoop

	if $ > RAM_START
	error "boot code in PCM page overlaps work RAM"
	endif

; Pad the image to the full 8 KiB of Z80 RAM.
	org	1FFFh
	db	0
