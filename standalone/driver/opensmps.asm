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
DPCM_HI		equ	1900h	; page-aligned DPCM high-nibble step table (built at boot)
DPCM_LO		equ	1A00h	; page-aligned DPCM low-nibble step table (DPCM_HI + 100h)
PCM_CACHE	equ	1B00h	; page aligned, separate from track state
PCM_COUNT	equ	253	; SlowFill may fetch two bytes below this watermark
PAIR_READS	equ	7	; ordinary pair: two mandatory, five optional
DPCM_GAP	equ	6	; keep <= 253 queued (free >= 6 for 2 optional DPCM decodes)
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
TR_DUR		equ	7	; ticks left (0 = 256)
TR_SAVEDUR	equ	8	; last scaled duration (0 = 256)
TR_NOTE		equ	9	; last note byte (80h = rest)
TR_KEY		equ	10	; key offset (signed)
TR_VOL		equ	11	; volume offset (attenuation)
TR_PAN		equ	12	; FM B4h value (pan, AMS, FMS)
TR_DETUNE	equ	13	; signed detune
TR_FILL		equ	14	; note fill reload
TR_FILLCNT	equ	15	; note fill counter
TR_BASE		equ	16	; word: FM packed block/fnum or PSG period of the note
; FM volume envelope (FF 06) and PSG volume envelope (F5/EF) are mutually exclusive.
TR_ENVID	equ	18	; PSG volume envelope (0 = none)
TR_ENVPOS	equ	19
TR_ENVVAL	equ	20
TR_FVENV	equ	18	; FM volume envelope (FF 06), 0 = off
TR_FVPOS	equ	19
TR_FVVAL	equ	20
TR_FVMASK	equ	21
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
; FM voice registers/shadows and PSG noise/cache are mutually exclusive.
TR_TL		equ	37	; FM: 4 raw TL bytes of the current voice, stored slot order
TR_LASTVOL	equ	37	; PSG: volume byte last written
TR_REPEAT	equ	38	; PSG: length of the preceding repeatable attack
TR_ALGO		equ	41	; FM: feedback/algorithm byte of the current voice
TR_NOISE	equ	41	; PSG: noise byte written by F3
TR_VOICEID	equ	42	; FM: voice in the channel's registers (FFh = unknown)
TR_FADE		equ	43	; FM: last fade level included in the FM TLs
TR_AR		equ	44	; FM: word pointing at the last four attack rates
TR_LASTFREQ	equ	46	; word: frequency/period last written
TR_SP		equ	48	; F8 call depth
TR_LOOP		equ	49	; 8 loop counters (F7 index & 7)
TR_STACK	equ	57	; MAX_DEPTH return addresses
TR_SIZE		equ	65

	if TR_STACK+2*MAX_DEPTH > TR_SIZE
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
RAM_START	equ	1D3Dh
_ram		set	RAM_START
rvar		macro	name,size
name		equ	_ram
_ram		set	_ram+size
		endm

	rvar	Tracks,NUM_TRACKS*TR_SIZE
	rvar	SongBase,2	; song header address
	rvar	PsgEnvDir,2
	rvar	ModEnvDir,2
	rvar	DacDir,2
	rvar	DacPtr,2	; streaming state
	rvar	DacLeft,2	; bytes still to fetch from the cartridge
	rvar	DacRate,1
	rvar	DacBank,1
	rvar	DacActive,1	; 0 off, 1 pending, 2 streaming
	rvar	DacDpcm,1	; 0 = 8-bit PCM, 80h = 4-bit DPCM
	rvar	DacAcc,1	; running DPCM accumulator (resets to 80h on trigger)
	rvar	DacEnd,2	; end address (DacPtr + DacLeft) for DPCM streaming
	rvar	MusicBank,1
	rvar	CurBank,1	; bank register shadow (FFh = invalid)
	rvar	Tempo,1
	rvar	TempoAcc,1
	rvar	SongLoaded,1
	rvar	Preloaded,1	; boot uploaded leading voices for SongBase/MusicBank
	rvar	FirstFrame,1
	rvar	TicksDone,1
	rvar	Region,1
	rvar	PalCount,1
	rvar	Playing,1
	rvar	Fading,1
	rvar	FadeLevel,1
	rvar	FadeTimer,1
	rvar	HdrDiv,1
	; Leave >= 50 bytes for the stack (static worst-case call+IRQ depth is
	; 28 bytes during a fade/FF 06 voice upload; measured fade peak is 22 bytes).
QFRAME_SIZE	equ	14	; cached quarter-frame counts for fast rates (01h..0Eh)
	rvar	QuarterFrameBytes,QFRAME_SIZE
	if (QuarterFrameBytes>>8) <> ((_ram-1)>>8)
	error "QuarterFrameBytes crosses a page"
	endif
RAM_END		equ	_ram

	if RAM_END > STACK_TOP-32h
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
	; Redirect the short branch at the end of a PCM or DPCM pair. Let the
	; foreground finish both bytes before handing back the bank.
	ld	a,DacBreak-DacTickCmp-2
	ld	(DacTickCmp+1),a
	ld	a,DpcmBreak-DpcmTickCmp-2
	ld	(DpcmTickCmp+1),a
	push	bc
	ld	b,IRQ_PAD
.pad:	djnz	.pad
	pop	bc
	pop	af
	ei
	ret

; ===========================================================================
; Start-up helpers (Init itself lives in BootArea and runs once before
; BuildRates overwrites BootArea with DPCM_HI/DPCM_LO).
; ===========================================================================
sendPcm	macro
	ld	a,(bc)
	inc	c
	ld	(YM_D0),a
	endm

; Compute D = floor(frame_clocks / (2 * (271 + 26 * rate))) for rate A (0 = 256).
; Called by BuildRates at boot and by DacPrime for slow rates (> QFRAME_SIZE).
CalcQuarterFrame:
	ld	l,a
	ld	h,0
	or	a
	jr	nz,.nz
	inc	h			; 256
.nz:	add	hl,hl			; 2r
	ld	d,h
	ld	e,l
	add	hl,hl			; 4r
	add	hl,hl			; 8r
	add	hl,de			; 10r
	add	hl,hl			; 20r
	add	hl,de			; 22r
	add	hl,de			; 24r
	add	hl,de			; 26r
	ld	de,271
	add	hl,de
	ex	de,hl			; DE = 271 + 26r
CalcQuarterDiv:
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
	ld	d,b
	ret

cfTie:
	set	F_TIE,(ix+TR_FLAGS)
cfNone:
	ret

; A = error bit. Preserves HL.
SetError:
	push	hl
	ld	hl,ST_ERROR
	or	(hl)
	ld	(hl),a
	pop	hl
	ret

; A = clamp((ix+TR_VOL) + signed E, 0, 7Fh).
ClampFMVol:
	ld	a,(ix+TR_VOL)
	bit	7,e
	jr	nz,.down
	add	a,e
	ret	p
	ld	a,7Fh
	ret
.down:	add	a,e
	ret	c
	xor	a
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

cfSkip1:
	inc	hl
	ret

; The top quarter of page 0 holds the 2-byte dispatch pointers for E0..FF.
; DoFlag doubles the opcode (E0..FF -> C0..FE) and dispatches via PUSH/RET.
	if $ > 0C0h
	error "page 0 helpers overlap dispatch table"
	endif
	org	0C0h
FlagTable:
	dw	cfPan		; E0 pp
	dw	cfDetune	; E1 dd
	dw	cfSkip1		; E2 xx (fade comms byte; no-op)
	dw	StopTrack	; E3
	dw	cfSetVol	; E4 vv
	dw	cfVol2		; E5 aa dd
	dw	cfVolAdd	; E6 dd
	dw	cfTie		; E7
	dw	cfFill		; E8 ff
	dw	cfNone		; E9 (spindash, no operands)
	dw	cfDacHit	; EA id
	dw	cfUnsupported	; EB
	dw	cfPsgVol	; EC dd
	dw	cfSetKey	; ED xx
	dw	cfYMWrite	; EE reg val
	dw	cfVoice		; EF id
	dw	cfModSetup	; F0 delay rate delta steps
	dw	cfModEnv2	; F1 psgId fmId
	dw	StopTrack	; F2
	dw	cfNoise		; F3 nn
	dw	cfModEnv	; F4 id
	dw	cfPsgEnv	; F5 id
	dw	cfJump		; F6 ptr
	dw	cfLoop		; F7 idx count ptr
	dw	cfCall		; F8 ptr
	dw	cfReturn	; F9
	dw	cfModOff	; FA
	dw	cfKeyAdd	; FB dd
	dw	cfUnsupported	; FC (SFX loop)
	dw	cfRawFreq	; FD mode
	dw	cfUnsupported	; FE (FM3 special)
	dw	cfMeta		; FF sub ...

; PSG periods C2..B8 (interface values, music.md 5.3). Placed at 0100h so
; it fits cleanly inside one page with zero alignment padding.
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

; Commands are taken as soon as they appear; music runs once per V-blank.
; Check ST_TICKS first on the tick path and poll MB_CMD before ServiceTick,
; so a command written at V-blank (simultaneous with INT) cannot miss that
; frame's update.
MainLoop:
	ld	hl,TicksDone
	ld	a,(ST_TICKS)
	sub	(hl)
	jr	z,.idle
	ld	b,a
	ld	a,(MB_CMD)
	or	a
	jr	nz,.cmd
	inc	(hl)
	djnz	.late
.ontime:
	call	ServiceTick
	jr	MainLoop
.late:	ld	hl,ST_LATE
	inc	(hl)
	jr	.ontime
.idle:
	ld	a,(MB_CMD)
	or	a
	jr	z,.no_cmd
.cmd:
	call	TakeCommand
	jr	MainLoop
.no_cmd:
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
	jr	z,CmdFade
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
CmdFade:
	ld	hl,Playing
	ld	a,(hl)
	or	a
	ret	z
	inc	hl
	ld	a,(hl)
	or	a
	ret	nz
	inc	(hl)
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
.clear:	xor	a
	ld	(Preloaded),a
	ld	hl,Tracks
	ld	de,Tracks+1
	ld	bc,NUM_TRACKS*TR_SIZE-1
	ld	(hl),a
	ldir
	jr	.fresh
.again:	call	SilenceAll
	ld	a,0B6h			; FM6/DAC back to L+R (the boot set it on a fresh image)
	ld	c,0C0h
	call	WriteYM1
	jr	.clear
.fresh:	ld	a,1
	ld	(SongLoaded),a
	ld	a,(MB_REGION)
	ld	(Region),a
	or	a
	ld	a,6
	jr	z,.ntsc
	ld	a,57
.ntsc:	ld	(PcmBack+1),a
	ld	(IdleWrap+1),a
	ld	(DpcmIdleWrap+1),a
	ld	(SlowWrap+1),a
	ld	a,5
	ld	(PalCount),a
	ld	hl,MB_PSGENV
	ld	de,PsgEnvDir
	ld	bc,6
	ldir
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
	dec	hl
	dec	hl
	add	hl,de
	ex	de,hl
	pop	hl
.novoice:
	call	SetVoiceTable
	ld	b,(hl)			; FM entries (including DAC)
	inc	hl
	ld	c,(hl)			; PSG entries
	inc	hl
	push	bc
	ld	a,(hl)
	inc	hl
	call	SetDivider
	ld	a,(hl)
	inc	hl
	ld	(Tempo),a
	ld	(TempoAcc),a
	; DAC and FM entries: slot 0 is the DAC, 1..5 are FM1..FM5
	pop	bc
	push	bc
	ld	ix,Tracks
	ld	a,b
	or	a
	jr	z,.fmdone
	ld	c,0
.fm:	ld	a,c
	cp	6
	jr	nc,.fmskip
	call	InitFMEntry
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
	djnz	.fm
.fmdone:
	pop	bc
	ld	ix,Tracks+SLOT_PSG*TR_SIZE
	ld	a,c
	cp	4
	jr	c,.psgn
	ld	a,ERR_HEADER
	call	SetError
	ld	a,3
.psgn:	or	a
	jr	z,.psgdone
	ld	b,a
	ld	c,80h
.psg:	call	InitPSGEntry
	ld	de,TR_SIZE
	add	ix,de
	ld	a,c
	add	a,20h
	ld	c,a
	djnz	.psg
.psgdone:
	ld	a,STAT_PLAYING		; 1
	ld	(Playing),a
	ld	(FirstFrame),a
	ld	(ST_STATUS),a
	ret

; IX = slot, HL = header entry, C = entry index (0 = DAC). HL advances by 4.
InitFMEntry:
	call	InitTrackCommon
	ld	a,c
	or	a
	jr	nz,.fm
	ld	a,6			; TR_KIND is already 0 (K_DAC)
	jr	.chan
.fm:	ld	(ix+TR_KIND),K_FM
	dec	a
	cp	3
	jr	c,.chan
	inc	a
.chan:	ld	(ix+TR_CHAN),a
	ld	d,a
	and	3
	ld	(ix+TR_CHOFF),a
	ld	a,d
	and	4
	rrca
	ld	(ix+TR_PORT),a
	ret

; IX = slot, HL = header entry, C = PSG index. HL advances by 6.
InitPSGEntry:
	call	InitTrackCommon
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_MODCTL),a
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_ENVID),a
	ld	(ix+TR_KIND),K_PSG
	ld	(ix+TR_CHAN),c
	ret

; Reads stream pointer, key and volume of a header entry and sets track defaults.
InitTrackCommon:
	ld	e,(hl)
	inc	hl
	ld	d,(hl)
	inc	hl
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_KEY),a
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_VOL),a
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
	ld	a,(ix+TR_FLAGS)
	or	a
	ret	p			; bit 7 (F_ACTIVE) clear
	ld	b,a
	ld	a,c
	sub	81h
	jp	c,.bare_or_rest
; TR_BASE = packed block/fnum for TR_NOTE + TR_KEY (8-bit wrap).
; Since block = (n / 12) & 7, indices repeat every 96 semitones (8 octaves).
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
.pitch:	ld	a,b
	and	(1<<F_REST)|(1<<F_TIE)
	jr	nz,.pflags
.pnotie:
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
	call	ClearModEnv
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
.bare_or_rest:
	inc	a			; 80h - 81h = FFh -> 0 (rest); 00h - 81h = 7Fh -> 80h (bare)
	jr	z,.rest
.bare:	ld	l,(ix+TR_BASE)
	ld	h,(ix+TR_BASE+1)
	jp	.pitch
.pflags:
	res	F_REST,(ix+TR_FLAGS)
	bit	F_TIE,a
	jp	z,.pnotie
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

; Patch FMLoadVoice for the song's voice table (DE = address, or 0 if none).
; Preserves HL.
SetVoiceTable:
	ld	(VoiceTblImm+1),de
	ld	a,d
	or	e
	ld	a,69h			; ld l,c (voice table present)
	jr	nz,.set
	ld	a,0C9h			; ret (no voice table)
.set:	ld	(FMLoadVoice),a
	ret

; Uploads voice C (00h..7Fh) from the song's voice table (EF on FM).
; SetVoiceTable patches the first byte to RET when the song has no voices.
; Computes HL = VoiceTbl + 25 * C in 102 clocks for any voice ID 00h..FFh.
FMLoadVoice:
	ld	l,c			; 69h (patched to C9h RET when VoiceTbl == 0)
	ld	h,0
	ld	b,h
	add	hl,hl			; 2n
	add	hl,bc			; 3n
	add	hl,hl			; 6n
	add	hl,hl			; 12n
	add	hl,hl			; 24n
	add	hl,bc			; 25n
VoiceTblImm:
	ld	de,0			; patched by SetVoiceTable
	add	hl,de			; HL = &voice[C]
UploadVoice:
	rst	PcmSlot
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
	jr	.saved
.fourth:
	; Inline the single 4th-operator write (common when only OP4 differs).
	; Preserves >= 81 clocks to 60h select and >= 116 clocks to 60h data.
	ex	af,af'
	add	a,12
	ld	(de),a
	inc	e
	add	a,4			; 60h + ch for the next group
	ex	af,af'
	ld	a,(hl)
	inc	hl
	ld	(de),a
	dec	e
	ex	af,af'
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
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_TL+0),a
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_TL+1),a
	ld	a,(hl)
	inc	hl
	ld	(ix+TR_TL+2),a
	ld	a,(hl)
	ld	(ix+TR_TL+3),a
	jp	FMWriteTLsDirect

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

; Rewrites the four TL registers. TL bit 7 marks an operator that takes the
; track volume (and the FM volume envelope). During a fade the algorithm's
; output operators are attenuated further. Preserves BC, DE, HL.
FMWriteTLs:
	rst	PcmSlot
	bit	F_VOICE,(ix+TR_FLAGS)
	ret	z
FMWriteTLsDirect:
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
	jr	z,.nofv
	ld	e,(ix+TR_FVMASK)
.nofv:	ld	l,(ix+TR_PORT)
	ld	h,YM_A0>>8
	ld	a,(ix+TR_CHOFF)
	or	40h
	ld	c,a
	ld	a,(ix+TR_TL+0)
	call	FMOutOneTL
	ld	a,c
	add	a,8
	ld	c,a
	ld	a,(ix+TR_TL+1)
	call	FMOutOneTL
	rst	PcmSlot
	ld	a,c
	sub	4
	ld	c,a
	ld	a,(ix+TR_TL+2)
	call	FMOutOneTL
	ld	a,c
	add	a,8
	ld	c,a
	ld	a,(ix+TR_TL+3)
	call	FMOutOneTL
	pop	bc
	pop	de
	pop	hl
	ret

; A = raw TL, C = 40h+ch+offset, B = FadeLevel, D = carrier mask, E = FV mask,
; HL = YM_A0/YM_A2. Rotates D and E right by one bit per slot.
; Minimum data-to-data interval across calls (even at W=0 or after PcmSlot)
; is 143 clocks (>= 90 T YM busy; >= 124 T data-to-addr; 19 T addr-to-data).
FMOutOneTL:
	rrc	e
	bit	7,a
	jr	z,.fixed
	jr	nc,.nofv
	add	a,(ix+TR_FVVAL)
.nofv:	add	a,(ix+TR_VOL)
	and	7Fh
.fixed:	rrc	d
	jr	nc,.write
	add	a,b
	jp	p,.write
	ld	a,7Fh
.write:	ex	af,af'
	ld	(hl),c
	inc	l
	nop
	ex	af,af'
	ld	(hl),a
	dec	l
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
	jr	.tl
.write:	ld	(ix+TR_FVVAL),a
.tl:	jp	FMWriteTLs
.cmd:	call	VolEnvCmd
	ld	(ix+TR_FVPOS),e
	jr	nc,.setval
	or	a
	ret	z			; guard exhausted
	cp	81h
	ret	z
	ld	a,7Fh			; 83h and others: hold at full attenuation
	jr	.setval

; Shared volume-envelope command decoder (80h..84h) for FMVolEnvStep and PSGEnvStep.
; Entry: HL = base + E, DE = pos (D = 0), A = command byte (>= 80h).
; Exit:  E = updated pos.
;        NC: A = plain data value (00h..7Fh) and E is already incremented past it.
;        C:  A = parked command (81h, 83h, or unknown), or 0 if guard exhausted.
VolEnvCmd:
	inc	hl
	ld	c,(hl)
	dec	hl
	or	a
	sbc	hl,de			; recover envelope base
	ld	b,16
	jr	.exec
.read:	ld	d,0
	push	hl
	add	hl,de
	ld	a,(hl)
	inc	hl
	ld	c,(hl)
	pop	hl
	or	a
	jp	p,.val
.exec:	inc	e
	cp	80h
	jr	z,.reset
	cp	82h
	jr	z,.jump
	cp	84h
	jr	z,.skip
	dec	e			; 81h, 83h or unknown: park on command
	scf
	ret
.val:	inc	e
	or	a			; NC
	ret
.reset:	ld	e,0
	jr	.next
.jump:	ld	e,c
	jr	.next
.skip:	inc	e
.next:	djnz	.read
	xor	a
	scf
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
	jp	z,.decode
	ld	a,(ix+TR_FLAGS)
	and	(1<<F_REST)|(1<<F_VCACHE)|(1<<F_FCACHE)
	xor	(1<<F_VCACHE)|(1<<F_FCACHE)
	jp	nz,.miss
	ld	e,(ix+TR_PTR)
	ld	d,(ix+TR_PTR+1)
	ld	h,d
	ld	l,e
	ld	b,0
	sbc	hl,bc			; HL = last attack, DE = new stream
	rst	PcmSlot
	ld	b,c
	srl	b
	jr	nc,.pair
	ld	a,(de)
	cp	(hl)
	jr	nz,.miss
	inc	de
	inc	hl
	inc	b
	dec	b
	jr	z,.exact
.pair:	ld	a,(de)
	cp	(hl)
	jr	nz,.different
	inc	de
	inc	hl
	ld	a,(de)
	cp	(hl)
	jr	nz,.miss
	inc	de
	inc	hl
	djnz	.pair
.exact:	ld	c,0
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
	call	PSGNewPitch
	ld	a,(ix+TR_DETUNE)
	or	a
	call	nz,DetuneOffset
	jp	PSGWritePeriod
.different:
	dec	b			; mismatch must be at the note byte (2 bytes left)
	jr	nz,.miss
	cp	81h			; A = changed byte, must be a note
	jr	c,.miss
	cp	0E0h
	jr	nc,.miss
	ld	c,a
	inc	de
	ld	a,(de)
	dec	a
	jr	nz,.miss
	inc	de
	inc	hl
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
	call	ClearModEnv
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
.noisechk:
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
	jr	nz,.noisechk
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
.cmd:	cp	81h			; common parked rest: skip VolEnvCmd
	jr	z,.rest0
	cp	83h			; common parked silence: skip VolEnvCmd
	jr	z,.sil0
	call	VolEnvCmd
	ld	(ix+TR_ENVPOS),e
	jr	nc,.value
	cp	81h
	jr	z,.rest0
	cp	83h
	ret	nz			; unknown command or guard: stay parked
.sil0:	set	F_REST,(ix+TR_FLAGS)
	jp	PSGSilenceRest
.rest0:	set	F_REST,(ix+TR_FLAGS)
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
	jp	ParseSettings

ParseFMSame:
	inc	hl			; same voice: E4/E0 must reach the chip
	ld	b,PARSE_GUARD-1
	ld	a,(hl)
	cp	0E4h
	jr	nz,.span
	dec	b
	inc	hl
	call	cfSetVol		; preserves B and HL
	ld	a,(hl)
.span:	cp	0E0h
	jr	nz,ParseSettings
	dec	b
	inc	hl
	call	cfPan			; preserves B and HL
	jr	ParseSettings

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
	jr	z,ParseFMSame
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
.load:	push	hl
	push	bc
	call	FMLoadVoice		; C = voice ID
	pop	bc
	pop	hl
	rst	PcmSlot
	; fall through to ParseSettings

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
	cp	(ix+TR_DETUNE)
	jr	z,.detok
	ld	(ix+TR_DETUNE),a
	res	F_FCACHE,(ix+TR_FLAGS)
.detok:	ld	a,(hl)
	cp	0E8h
	jr	nz,.event
	inc	hl
	dec	b
	ld	a,(hl)
	inc	hl
	or	a
	jr	nz,.fillmul
	cp	(ix+TR_FILL)
	jr	z,.fillok
	jr	.fill
.fillmul:
	push	bc
	call	MulDiv
	pop	bc
.fill:	ld	(ix+TR_FILL),a
	ld	(ix+TR_FILLCNT),a
.fillok:
	ld	a,(hl)
	cp	0FAh
	jr	nz,.env
	inc	hl
	dec	b
	bit	7,(ix+TR_MODCTL)
	jr	z,.faok
	res	7,(ix+TR_MODCTL)
	res	F_FCACHE,(ix+TR_FLAGS)
.faok:	ld	a,(hl)
.env:	cp	0E0h
	jr	c,.event_note
	cp	0F5h
	jr	nz,.event
	inc	hl
	dec	b
	call	cfPsgEnv
	ld	a,(hl)
.event:	inc	hl
	cp	0E0h
	jr	nc,.more
	jr	.chkrep
.event_note:
	inc	hl
.chkrep:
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
	; SetDivider patches this 3-byte slot between ld (ix+TR_DUR),a and jp ParseMulDur.
	ld	(ix+TR_DUR),a
ParseStoreDur:
	ld	(ix+TR_SAVEDUR),a
ParseSave:
	ld	(ix+TR_PTR),l
	ld	(ix+TR_PTR+1),h
	ret
ParseMulDur:
	call	MulDiv
	ld	(ix+TR_DUR),a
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
	ld	a,0DDh			; ld (ix+TR_DUR),a
	ld	de,(TR_DUR<<8)|77h
	jr	z,.set
	ld	a,0C3h			; jp ParseMulDur
	ld	de,ParseMulDur
.set:	ld	(ParseSetDur),a
	ld	(ParseSetDur+1),de
	ret

; A = A * HdrDiv mod 256. Preserves C, HL; clobbers B, D, E.
MulDiv:
	ld	e,a
	ld	a,(HdrDiv)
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
ClearModEnv:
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
	call	.stepflip
	or	1			; NC, NZ (MACC updated)
	ret
.wait:	ld	(ix+TR_MDLYC),a
	xor	a			; NC, Z (unchanged, C preserved)
	ret
.steps_same:
	call	.stepflip
	xor	a			; NC, Z (unchanged, C preserved)
	ret
.stepflip:
	dec	(ix+TR_MSTEPC)
	ret	nz
	ld	a,(ix+TR_MSTEPS)
	ld	(ix+TR_MSTEPC),a
	ld	a,(ix+TR_MCURDELTA)
	neg
	ld	(ix+TR_MCURDELTA),a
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
.cmd:	or	a
	sbc	hl,de			; recover envelope base
	ld	b,16
.read:	ld	d,0
	push	hl
	add	hl,de
	ld	a,(hl)
	inc	hl
	ld	c,(hl)
	pop	hl
	inc	e
	cp	80h
	jr	z,.reset
	cp	81h
	jr	z,.hold
	cp	82h
	jr	z,.jump
	cp	83h
	jr	z,.hold
	cp	84h
	jr	nz,.valpos
.mult:	inc	e
	ld	a,(ix+TR_MENVMULT)
	add	a,c
	ld	(ix+TR_MENVMULT),a
.mnext2:
	djnz	.read
	ld	(ix+TR_MENVPOS),e
	or	1			; NC, NZ (C was clobbered)
	ret
.valpos:
	ld	(ix+TR_MENVPOS),e
	jr	.val
.reset:	ld	e,0
	jr	.mnext2
.hold:	dec	e
	ld	(ix+TR_MENVPOS),e
	set	F_HOLD,(ix+TR_FLAGS)
	scf
	ret
.jump:	ld	e,c
	jr	.mnext2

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
	jp	FMRelease

; ===========================================================================
; Coordination flags. Entered with A = flag, HL = first operand; each
; handler returns HL past its operands (or at the jump target).
; ===========================================================================
DoFlag:
	add	a,a			; E0..FF -> C0..FE
	ld	e,a
	ld	d,FlagTable>>8
	ex	de,hl
	ld	a,(hl)
	inc	l
	ld	h,(hl)
	ld	l,a
	ex	de,hl
	push	de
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
	ld	c,a
	cp	(ix+TR_PAN)
	jr	nz,.write
	ld	a,(ix+TR_VOICEID)	; an EE direct write invalidates the shadow
	inc	a
	ret	nz
.write:	ld	(ix+TR_PAN),c
	ld	a,0B4h
	add	a,(ix+TR_CHOFF)		; the DAC slot maps to B6h on part II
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
FMApplyVol:
	cp	(ix+TR_VOL)
	jr	nz,.write
	ld	a,(ix+TR_VOICEID)
	inc	a
	ret	nz
	jr	.tl
.write:	ld	(ix+TR_VOL),a
.tl:	jp	FMWriteTLs

cfVol2:
	inc	hl			; the first operand is ignored
cfVolAdd:
	ld	e,(hl)
	inc	hl
	ld	a,(ix+TR_KIND)
	cp	K_FM
	ret	nz
	call	ClampFMVol
	jr	FMApplyVol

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
	ld	b,a
	ld	a,(hl)
	cp	0E4h
	jr	z,.fe4
	cp	0E0h
	jr	z,.fe0
	cp	0E6h
	jr	nz,.upload
	inc	hl
	ld	e,(hl)
	call	ClampFMVol
	jr	.fvol
.fe4:	inc	hl
	ld	a,(hl)
	cpl
	and	7Fh
.fvol:	ld	(ix+TR_VOL),a
	jr	.fnext
.fe0:	inc	hl
	ld	a,(ix+TR_PAN)
	and	3Fh
	or	(hl)
	ld	(ix+TR_PAN),a
.fnext:	inc	hl
	ld	a,b
	dec	a
	ld	i,a
	jr	.fuse
.upload:
	push	hl
	call	FMLoadVoice		; C = voice ID
	pop	hl
	ret

cfModSetup:
	push	hl
	ld	a,TR_MDELAY
	call	IxOffset
	ex	de,hl
	pop	hl
	ld	bc,4
	ldir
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
	jr	nz,.clr
	ld	(ix+TR_MACC),a
	ld	(ix+TR_MACC+1),a
.clr:	jp	ClearModEnv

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
	add	a,TR_LOOP
	push	hl
	call	IxOffset
	pop	de			; DE = stream, HL = counter slot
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
	push	hl
	add	a,a
	add	a,TR_STACK
	call	IxOffset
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
	call	IxOffset
	ld	a,(hl)
	inc	hl
	ld	h,(hl)
	ld	l,a
	ret

IxOffset:
	ld	e,a
	ld	d,0
	push	ix
	pop	hl
	add	hl,de
	ret

cfStackError:
	ld	a,ERR_STACK
	jp	cfErrStop

cfMeta:
	ld	a,(hl)
	inc	hl
	or	a
	jr	z,.tempo
	cp	3
	jr	c,.skip1		; 01 sound command / 02 pause (not supported)
	sub	3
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
.skip2:	inc	hl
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
.fmenv:	ld	a,(ix+TR_KIND)
	cp	K_FM
	jr	nz,.skip2
	ld	a,(hl)			; restarts the envelope at level 0 and
	inc	hl			; refreshes the TLs at once
	ld	(ix+TR_FVENV),a
	ld	a,(hl)
	inc	hl
	and	0Fh
	ld	(ix+TR_FVMASK),a
	xor	a
	ld	(ix+TR_FVVAL),a
	ld	(ix+TR_FVPOS),a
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
	jp	z,DacDoneAfter
	ret
.end:	ld	a,STAT_FADED
	jp	SilenceStatus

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
	add	ix,de			; DE is still TR_SIZE (even across PSGDropCaches)
	djnz	.psg
	ret

; ===========================================================================
; DAC
; ===========================================================================

; Decode one DPCM byte from (IY+disp) into two PCM bytes at (DE) and (DE+1).
; Entry: IY = ROM ptr, DE = ring write ptr (D = PCM_CACHE>>8), H = DPCM_HI>>8, A = running acc.
; Exit:  E += 2, H restored to DPCM_HI>>8, A updated. Clobbers L.
decodeDpcmIy	macro	disp
	ld	l,(iy+disp)
	add	a,(hl)
	ld	(de),a
	inc	e
	inc	h
	add	a,(hl)
	ld	(de),a
	inc	e
	dec	h
	endm

; Decode one DPCM byte from (BC) into two PCM bytes at (DE) and (DE+1).
; Entry: BC = ROM ptr, DE = ring write ptr (D = PCM_CACHE>>8), H = DPCM_HI>>8, A' = running acc.
; Exit:  BC += 1, E += 2, H restored to DPCM_HI>>8, A' updated. Clobbers A, L.
decodeDpcm	macro
	ld	a,(bc)
	inc	bc
	ld	l,a
	ex	af,af'
	add	a,(hl)
	ld	(de),a
	inc	e
	inc	h
	add	a,(hl)
	ld	(de),a
	inc	e
	ex	af,af'
	dec	h
	endm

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
	cp	QFRAME_SIZE
	jr	nc,.calcqf
	add	a,QuarterFrameBytes&0FFh
	ld	l,a
	ld	h,QuarterFrameBytes>>8
	ld	d,(hl)			; whole bytes in a quarter frame
	jr	.gotqf
.calcqf:
	inc	a			; restore rate (0 = 256)
	call	CalcQuarterFrame
.gotqf:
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
	ld	hl,DacDpcm
	bit	7,(hl)
	jr	nz,.dpcm_prime
	and	0FEh
	inc	a			; PCM: odd sample count
	call	.clamp
	ld	b,0
	push	bc
	ld	hl,(DacPtr)
	; Queue at the end of the page. INC L sets Z on the last byte
	; and leaves both cursors at zero, ready for normal streaming.
	xor	a
	sub	c
	ld	e,a
	ld	d,PCM_CACHE>>8
	ldir
	jr	.primed
.clamp:	ld	hl,(DacLeft)
	ld	c,a
	ld	a,h
	or	a
	ret	nz
	ld	a,l
	cp	c
	ret	nc
	ld	c,a
	ret
.dpcm_prime:
	srl	a			; DPCM: k ROM bytes (2k samples)
	call	.clamp
	ld	a,c
	add	a,a			; 2k decoded samples
	ld	d,c			; save k across ring setup
	ld	c,a
	push	bc			; high byte is overwritten on pop de
	xor	a
	sub	c
	ld	e,a
	ld	a,d			; A = k (1..127)
	ld	d,PCM_CACHE>>8
	ld	iy,(DacPtr)
	ld	h,DPCM_HI>>8
	rrca
	ld	a,80h
	jr	nc,.dpair
	decodeDpcmIy 0
	inc	iy
	ld	b,a
	ld	a,e
	or	a
	jr	z,.primed
	ld	a,b
.dpair:	ld	bc,2
.dloop:	decodeDpcmIy 0
	ld	l,(iy+1)
	add	a,(hl)
	ld	(de),a
	inc	e
	inc	h
	add	a,(hl)
	ld	(de),a
	dec	h
	add	iy,bc
	inc	e
	jp	nz,.dloop
.primed:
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
	ld	a,(hl)			; bit 7: 1 = PCM (8000h..FFFFh), 0 = DPCM (0000h..7FFFh)
	inc	hl
	ld	d,a
	set	7,d
	ld	(DacPtr),de
	and	80h
	xor	80h			; 00h = PCM, 80h = DPCM
	ld	(DacDpcm),a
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
	exx
PcmOff:
	ld	a,PCM_OFF
	ld	(PcmSlot),a
	ld	(PcmFeed),a
	ret
PcmWrap:
	ld	a,h
PcmBack:
	sub	0
	ld	h,a
	ld	a,(VCOUNT)
	jr	PcmNow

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

InitClock:
	ld	a,(DacRate)
	ld	hl,PcmBurst
	ld	bc,Fast
	dec	a
	cp	BURST_RATES
	jr	nc,.paceset
	ld	hl,PcmBurst2
	ld	bc,CatchUp
.paceset:
	ld	(PcmRepeat+1),hl
	inc	a
	ld	(TailDelay+1),a
	ld	hl,DacDpcm
	bit	7,(hl)
	jr	nz,.dpcm
	ld	(DacLate+1),bc
	ld	(WaitLast+1),a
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
	ld	hl,PcmMap
	dec	a
	cp	PAIR_RATES
	inc	a
	jr	c,.pcm_map
	ld	hl,SlowFill
	ld	(SlowLoop+1),hl
	ld	hl,DacBreak
	ld	(SlowExit+1),hl
	ld	hl,PcmSlowMap
.pcm_map:
	ld	(MapDispatch+1),hl
	jp	.clock
.dpcm:	ld	hl,(DacPtr)
	ld	bc,(DacLeft)
	add	hl,bc
	ld	(DacEnd),hl
	dec	a
	cp	PAIR_RATES
	inc	a
	jr	c,.dpcm_fast
	ld	hl,DpcmSlowFill
	ld	(SlowLoop+1),hl
	ld	hl,DpcmBreak
	ld	(SlowExit+1),hl
	ld	hl,DpcmSlowMap
	jr	.pcm_map
.dpcm_fast:
	ld	de,-5
	add	hl,de
	ld	c,a
	ld	a,h
	ld	(DpcmEndHi+1),a
	ld	a,l
	ld	(DpcmEndLo+1),a
	ld	hl,DpcmMap
	ld	(MapDispatch+1),hl
	ld	a,c
	ld	hl,0418h		; jr $+6 for rate 1 and 0Ah..0Eh
	cp	1
	jr	z,.dw1
	cp	BURST_RATES+1
	jr	c,.dw1_2to9
	cp	15
	jr	c,.dw1			; 0Ah..0Eh: jr $+6 (3 optional decodes fill Wait1)
	sub	14			; 0Fh..1Ah: ld b, rate-14
	jr	.dw1_set
.dw1_2to9:
	dec	a			; 02h..09h: ld b, rate-1
.dw1_set:
	ld	h,a
	ld	l,06h
.dw1:	ld	(DpcmWait1),hl
	ld	a,c
	ld	d,4			; DPCM_GAP = 4 for 01h..09h (1 optional decode)
	ld	hl,((DpcmFullShort-DpcmFullBranch-2)<<8)|38h	; jr c,DpcmFullShort
	cp	4
	jr	c,.dw_br
	ld	b,2			; 34 T pad when full at rates 04h..09h
	ld	h,DpcmFull-DpcmFullBranch-2
	cp	BURST_RATES+1
	jr	c,.dw_pad
	ld	d,8			; DPCM_GAP = 8 for 0Ah..1Ah (3 optional decodes)
	ld	hl,((DpcmLong-DpcmFullBranch-2)<<8)|18h		; jr DpcmLong
	ld	b,a
	dec	b			; 0Ah..0Eh: L = 9..13 (146..210 T pad)
	cp	15
	jr	c,.dw_pad
	ld	b,13			; 0Fh..1Ah: 210 T pad when full
.dw_pad:
	ld	a,b
	ld	(DpcmFull+1),a
.dw_br:	ld	(DpcmFullBranch),hl
	ld	a,d
	ld	(DpcmGap+1),a
	ld	a,c
	cp	5
	jr	c,.dw2_4
	sub	4			; ld b, rate-4 for rates 5..26
	ld	h,a
	ld	l,06h
	jr	.dw2set
.dw2_4:	ld	hl,0418h		; jr $+6 for rates 1..4 (Half 2 has +49 T loop/decode overhead)
.dw2set:
	ld	(DpcmWait2),hl
	ld	a,c
.clock:	exx
	ld	bc,PCM_CACHE
	or	a
	jr	z,.slow
	cp	57
	jr	nc,.slow
	cp	PAIR_RATES+1
	jr	nc,.mid_slow
	call	StepSize
	; Setup + first fetch/decode to Sample 0 takes ~1.04 (PCM) / ~1.24 (DPCM)
	; scanlines, so Sample 0 lands near VCOUNT + 1.54..1.74 on average.
	ld	h,1			; H = VCOUNT + 1, L = 128 (V+1.50)
	jr	.vsnap
.mid_slow:
	call	StepSize
.start_slow:
	; Slow-poll rates (> PAIR_RATES) spend ~2 scanlines in setup and
	; SlowFill/DpcmSlowFill before entering SlowPoll. Setting H = VCOUNT + 3
	; lets SlowPoll phase-lock Sample 0 to the scanline edge like every
	; subsequent sample, eliminating rate-band phase drift for both formats.
	ld	h,3			; H = VCOUNT + 3, L = 128 (V+3.50)
.vsnap:
	ld	a,(VCOUNT)
	ld	(PcmLast+1),a
	add	a,h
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
	jr	.start_slow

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
	ld	a,80h
	ld	(DacAcc),a		; DPCM accumulator resets to 80h on every trigger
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
	ld	a,2Ah
	ld	(YM_A0),a
	ld	a,(TicksDone)
	ld	d,a
MapDispatch:
	jp	PcmMap			; InitClock patches to PcmMap/PcmSlowMap/DpcmMap/DpcmSlowMap
PcmMap:
	ld	hl,(DacPtr)
	ld	bc,(DacLeft)
	xor	a
	ld	(DacTickCmp+1),a
	ld	a,(ST_TICKS)
	cp	d
	jr	z,DacCheck
	ld	a,DacBreak-DacTickCmp-2
	ld	(DacTickCmp+1),a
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
	ld	a,(TicksDone)
	ld	(TailTickCmp+1),a
	ld	hl,PcmBurst
	ld	(PcmRepeat+1),hl
DacDrainLoop:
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
	jr	z,DacDrainLoop
	jr	DacBreak
DacDone:
	exx
DacDoneAfter:
	xor	a
	ld	(DacActive),a
	jp	PcmOff
DacBreak:
	ld	(DacPtr),hl
	ld	(DacLeft),bc
DacBreakSaved:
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
	jp	PcmOff
.read:	ld	a,224
	ld	(PcmLast+1),a
	ld	hl,PcmPaced
	ld	(PcmDispatch+1),hl
	ld	a,PCM_ON
	ld	(PcmSlot),a
	rst	PcmSlot
	; The fastest rates already spend much of the queue on each
	; patch. DacTrigger leaves their extra checkpoints disarmed.
	ld	a,(DacRate)
	dec	a
	cp	BURST_RATES
	ret	c
	ld	a,(PcmSlot)		; stays PCM_OFF if rst PcmSlot emptied the ring
	ld	(PcmFeed),a
	ret

; Beyond PAIR_RATES a variable wait makes corrections expensive.
; Poll for each deadline instead, yielding immediately at a V-blank.
; DJNZ bounds each wait even if the counter is latched by the host.
PcmSlowMap:
	ld	(SlowTickCmp+1),a
	ld	hl,(DacPtr)
	ld	bc,(DacLeft)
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
	jr	z,DacDone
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
SlowLoop:
	jp	SlowFill
SlowBreak:
	ld	b,PCM_CACHE>>8
	exx
SlowExit:
	jp	DacBreak

; ---------------------------------------------------------------------------
; 4-bit DPCM fetch-side streaming (decodes ROM bytes into PCM_CACHE)
; ---------------------------------------------------------------------------
DpcmMap:
	xor	a
	ld	(DpcmTickCmp+1),a
	ld	a,(ST_TICKS)
	cp	d
	jr	z,.dsynced
	ld	a,DpcmBreak-DpcmTickCmp-2
	ld	(DpcmTickCmp+1),a
.dsynced:
	ld	bc,(DacPtr)
	ld	d,PCM_CACHE>>8
	ld	a,(DacAcc)
	ex	af,af'
	ld	hl,(DacLeft)
	ld	a,h
	or	a
	jr	nz,.big
	ld	a,l
	cp	6
	jp	c,DpcmTailCount
.big:	ld	h,DPCM_HI>>8
	jr	DpcmLoop

DpcmSlowMap:
	ld	(SlowTickCmp+1),a
	ld	bc,(DacPtr)
	ld	d,PCM_CACHE>>8
	ld	a,(DacAcc)
	ex	af,af'
DpcmSlowEntry:
	ld	a,(PcmLast+1)
	ld	(SlowLast+1),a
DpcmSlowFill:
	ld	a,e
	exx
	sub	c
	exx
	cp	254
	jr	nc,.chk
	ld	hl,(DacEnd)
	or	a
	sbc	hl,bc
	jr	z,.chk
	ld	h,DPCM_HI>>8
	call	DecodeOneDpcm
.chk:	jp	SlowCheck

DecodeOneDpcm:
	decodeDpcm
	ret

DpcmFull:
	ld	l,2			; InitClock patches: 2 (rates 4..9), 9..13 (rates 0Ah..1Ah)
.pad:	dec	l
	jr	nz,.pad
DpcmFullShort:
	jr	DpcmSecond		; rates 1..3 land here (94 T at rate 01, >= 90 T YM busy)
DpcmLong:
	jr	c,.top			; free < 8: top up to 253 if free >= 4, else pad
	decodeDpcm			; 2nd optional decode
	decodeDpcm			; 3rd optional decode (total 4 ROM bytes = 8 samples / pair)
	jr	DpcmReadOne
.top:	cp	4
	jr	c,DpcmFull
	ld	l,5			; ~82 T + 1 optional decode (~72 T) fills ring to 253
.tpad:	dec	l
	jr	nz,.tpad
	jr	DpcmReadOne
DpcmLoop:
	decodeDpcm			; 69 + W clocks for 2 decoded samples
	exx
	sendPcm
	add	hl,de
DpcmWait1:
	ld	b,1			; InitClock patches: jr $+6 (r=1, 0Ah..0Eh), r-1 (2..9), r-14 (0Fh..1Ah)
	djnz	$
	ld	b,PCM_CACHE>>8
	ld	a,c
	exx
	sub	e
DpcmGap:
	cp	DPCM_GAP		; InitClock patches: 4 (01h..09h) or 8 (0Ah..1Ah)
DpcmFullBranch:
	jr	c,DpcmFull		; InitClock patches: jr c,DpcmFullShort/DpcmFull (1..9) or jr DpcmLong (0Ah..1Ah)
DpcmReadOne:
	decodeDpcm
DpcmSecond:
	exx
	sendPcm
	ld	a,(VCOUNT)
	sub	h
	jp	z,DpcmWait2
	cp	PCM_EARLY
DpcmLate:
	jp	c,DpcmCatchUp		; always DpcmCatchUp (all pair rates 01h..1Ah)
	cp	-4
	jr	nc,DpcmEarly
	ld	a,h
DpcmIdleWrap:
	sub	6
	ld	h,a
	jr	DpcmWait2
DpcmEarly:
	nop
	nop
	nop
DpcmWait2:
	ld	b,1			; InitClock patches to jr $+6 (r<=4) or ld b,r-4 (r>=5)
	djnz	$
	ld	b,PCM_CACHE>>8
DpcmFast:
	add	hl,de
	exx
DpcmTickCmp:
	jr	DpcmCheck		; IRQ patches this to JR DpcmBreak
DpcmCheck:
	ld	a,b
DpcmEndHi:
	cp	0
	jp	c,DpcmLoop
	jr	nz,DpcmTail
	ld	a,c
DpcmEndLo:
	cp	0
	jp	c,DpcmLoop
	jr	DpcmTail
DpcmBreak:
	ex	af,af'
	ld	(DacAcc),a
	ld	(DacPtr),bc
	ld	hl,(DacEnd)
	or	a
	sbc	hl,bc
	ld	(DacLeft),hl
	ld	b,h
	ld	c,l
	jp	DacBreakSaved
DpcmTail:
	ld	hl,(DacEnd)
	or	a
	sbc	hl,bc
	ld	a,l
DpcmTailCount:
	or	a
	jr	z,DpcmTailDrain
	; L = 1..5 unread ROM bytes (2..10 samples). If queued + 2*rem >= 256,
	; drain via DpcmSecond first (queued <= 253 implies rem >= 2, so even
	; DpcmCatchUp's single decode can never wrap BC past FFFFh).
	ld	l,a
	add	a,a
	ld	h,a
	ld	a,e
	exx
	sub	c
	exx
	add	a,h
	ld	h,DPCM_HI>>8
DpcmTailGuard:
	jp	c,DpcmSecond
	ld	a,l
	push	af
	call	DecodeOneDpcm
	pop	af
	dec	a
	jr	z,DpcmTailDrain		; rem was 1 -> drain
	dec	a
	jp	nz,DpcmSecond		; rem was 3..5 -> paced send, avoid multi-byte stall
	call	DecodeOneDpcm		; rem was 2 -> decode 2nd byte and drain
DpcmTailDrain:
	ld	bc,0
	jp	DacDrain

; ===========================================================================
; Chip access
; ===========================================================================

; A = bank (ROM address >> 15). Clobbers HL.
SelectBank:
	ld	hl,CurBank
	cp	(hl)
	ret	z
	ld	(hl),a
	ld	hl,BANK_REG
	rept	8
	ld	(hl),a
	rrca
	endm
	ld	(hl),0			; A23 = 0
	ret

; Keys off and silences every FM operator, the DAC and the PSG.
SilenceAll:
	call	DacDoneAfter
	xor	a
	ld	hl,Playing
	ld	(hl),a
	inc	hl
	ld	(hl),a
	inc	hl
	ld	(hl),a
	ld	hl,KeyCodes
	ld	b,6
.key:	ld	c,(hl)
	inc	hl
	ld	a,28h
	call	WriteYM0
	djnz	.key
	ld	a,80h
	ld	c,0FFh
	call	.fill16
	ld	a,40h
	ld	c,7Fh
	call	.fill16
	ld	a,2Bh
	ld	c,0
	call	WriteYM0
	ld	a,9Fh
.psg:	ld	(PSG_PORT),a
	add	a,20h
	jr	nc,.psg
	ret
.fill16:
	ld	b,16
.f16:	call	WriteYM0
	call	WriteYM1
	inc	a
	djnz	.f16
	ret

CodeEnd:
BootArea	equ	DPCM_HI
	if CodeEnd > BootArea
	error "resident code overlaps DPCM tables"
	endif

; This code is only reachable from Init, before BuildRates overwrites
; DPCM_HI and DPCM_LO with the 4-bit DPCM lookup tables. A hardware
; reset always gets a fresh copy of the Z80 image from the host.
	org	BootArea
Init:
	ld	a,PCM_OFF
	ld	(PcmSlot),a
	ld	(PcmFeed),a
	xor	a
	ld	hl,ST_STATUS
	ld	b,5
.clrst:	ld	(hl),a
	inc	hl
	djnz	.clrst
	ld	hl,Tracks+NUM_TRACKS*TR_SIZE	; globals (the tracks are zero)
	ld	de,Tracks+NUM_TRACKS*TR_SIZE+1
	ld	bc,RAM_END-(Tracks+NUM_TRACKS*TR_SIZE)-1
	ld	(hl),a
	ldir
	dec	a			; FFh = invalid bank shadow
	ld	(CurBank),a
	call	InitChips
	call	Preload
	jp	BuildRates		; BuildRates overwrites BootArea and jumps to MainLoop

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
	ex	de,hl
	call	SetVoiceTable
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
	ld	c,a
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
; Store the number of whole bytes in a quarter frame for fast rates 01h..0Ch,
; then build the two page-aligned 256-byte DPCM step tables (DPCM_HI, DPCM_LO),
; overwriting Preload and InitChips.
BuildRates:
	ld	ix,QuarterFrameBytes
	ld	de,271+26
	ld	c,QFRAME_SIZE
.rate:	push	bc
	push	de
	call	CalcQuarterDiv
	ld	(ix+0),d
	pop	de
	pop	bc
	ld	hl,26
	add	hl,de
	ex	de,hl
	inc	ix
	dec	c
	jr	nz,.rate
	; Build DPCM_HI[x] = DpcmSteps[x >> 4] and DPCM_LO[x] = DpcmSteps[x & 0Fh].
	ld	hl,DpcmSteps
	ld	d,DPCM_LO>>8
	ld	e,0
.dfill:	ld	a,e
	and	0Fh
	ld	c,a
	ld	b,0
	push	hl
	add	hl,bc
	ld	a,(hl)
	ld	(de),a
	pop	hl
	ld	a,e
	rrca
	rrca
	rrca
	rrca
	and	0Fh
	ld	c,a
	push	hl
	add	hl,bc
	ld	a,(hl)
	dec	d
	ld	(de),a
	inc	d
	pop	hl
	inc	e
	jr	nz,.dfill
	ei
	jp	MainLoop
DpcmSteps:
	db	00h,01h,02h,04h,08h,10h,20h,40h
	db	80h,0FFh,0FEh,0FCh,0F8h,0F0h,0E0h,0C0h

	if $ > 1C00h
	error "rate builder overlaps FMNoteTable"
	endif

	org	1C00h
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

; Keep the two catch-up streaming paths in the space after FMNoteTable.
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

DpcmCatchUp:
	cp	3
	jp	c,DpcmFast
	add	hl,de
	sendPcm
	add	hl,de
	exx
	decodeDpcm
	exx
	sendPcm
	jp	DpcmFast

WriteYM0:
	push	de
	ld	e,0
	jr	WriteYMPort
WriteYM1:
	push	de
	ld	e,2
WriteYMPort:
	push	af
	ld	d,YM_A0>>8
.busy:	ld	a,(YM_ST)
	rlca
	jr	c,.busy
	pop	af
	ld	(de),a
	inc	e
	ex	af,af'
	ld	a,c
	ld	(de),a
	ex	af,af'
	pop	de
	ret

; Output operators per algorithm, as stored slot bits (slot 0 = OP1,
; 1 = OP2, 2 = OP3, 3 = OP4). Used only to fade.
AlgoCarriers:
	db	08h,08h,08h,08h,0Ah,0Eh,0Eh,0Fh

cfUnsupported:
	ld	a,ERR_FLAG
cfErrStop:
	call	SetError
	jp	StopTrack

CmdStop:
	ld	a,STAT_STOPPED
SilenceStatus:
	push	af
	call	SilenceAll
	pop	af
	ld	(ST_STATUS),a
	ret

	if $ > RAM_START
	error "catch-up routines overlap work RAM"
	endif

; Pad the image to the full 8 KiB of Z80 RAM.
	org	1FFFh
	db	0
