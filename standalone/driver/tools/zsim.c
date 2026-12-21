/* SPDX-License-Identifier: MIT */
/*
 * zsim: runs the OpenSMPS Z80 image against a model of the Mega Drive
 * sound bus (Z80 RAM, YM2612 ports with a busy flag, bank register,
 * SN76489, VDP scanline counter, 68000 window) and the host mailbox protocol. Logs every chip
 * write with its cycle time and writes a VGM file.
 *
 *   zsim --driver opensmps.bin --rom rom.bin --bank 4 --frames 600 \
 *        [--song 8000] [--psgenv HEX] [--modenv HEX] [--dac HEX] [--pal] \
 *        [--start 8] [--fade F] [--stop F] [--busy 64] [--intlen 228] \
 *        [--waits 0] [--svc HEX --svcret HEX] [--log FILE] [--vgm FILE]
 */
#include "z80.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { uint64_t t; uint32_t vb; uint8_t kind, reg, val; } Ev; /* kind 0/1 YM port, 2 PSG, 3 update mark */

static uint8_t ram[0x2000];
static uint8_t *rom; static size_t romlen;
static uint16_t bankreg;
static uint8_t ym_latch[2];
static uint64_t ym_busy_until;
static int busy_cycles = 64;
static int waits = 0;
static uint64_t extra_t;
static uint32_t vblanks;
static uint64_t vgm_origin;
static Ev *evs; static size_t nev, cap;
static int bank_writes;
static uint64_t now(Z80 *z) { return z->t + extra_t; }

static void add_ev(uint64_t t, uint8_t kind, uint8_t reg, uint8_t val) {
	if (nev == cap) { cap = cap ? cap * 2 : 65536; evs = realloc(evs, cap * sizeof *evs); }
	evs[nev].t = t; evs[nev].vb = vblanks; evs[nev].kind = kind; evs[nev].reg = reg; evs[nev].val = val; nev++;
}

static uint8_t rd(Z80 *z, uint16_t a) {
	if (a < 0x4000) return ram[a & 0x1FFF];
	if (a < 0x6000) return now(z) < ym_busy_until ? 0x80 : 0x00;
	if (a == 0x7F08) {
		/* Same 224-line mode and VBlank origin as chip_trace.c. */
		int pal = ram[0x1FF1], lines = pal ? 313 : 262;
		int line = (now(z) / 228 + 224) % lines;
		extra_t += 3;
		return line > (pal ? 258 : 234) ? line - lines : line;
	}
	if (a >= 0x8000) {
		extra_t += waits;
		size_t off = ((size_t)bankreg << 15) | (a & 0x7FFF);
		return off < romlen ? rom[off] : 0xFF;
	}
	return 0xFF;
}

static void wr(Z80 *z, uint16_t a, uint8_t v) {
	if (a < 0x4000) {
		ram[a & 0x1FFF] = v;
		if ((a & 0x1FFF) == 0x1FFC) add_ev(now(z), 3, 0, v); /* update counter: marks each music update */
		return;
	}
	if (a < 0x6000) {
		int port = (a >> 1) & 1;
		if (!(a & 1)) { ym_latch[port] = v; return; }
		add_ev(now(z), (uint8_t)port, ym_latch[port], v);
		ym_busy_until = now(z) + busy_cycles;
		return;
	}
	if (a < 0x6100) { bankreg = (uint16_t)(((bankreg >> 1) | ((v & 1) << 8)) & 0x1FF); bank_writes++; return; }
	if (a == 0x7F11) { add_ev(now(z), 2, 0, v); return; }
}

static void put32(FILE *f, uint32_t v) { fputc(v & 0xFF, f); fputc(v >> 8 & 0xFF, f); fputc(v >> 16 & 0xFF, f); fputc(v >> 24, f); }

static void write_vgm(const char *path, double clock, uint64_t end_t) {
	FILE *f = fopen(path, "wb");
	if (!f) { perror(path); return; }
	uint8_t hdr[0x40] = {0};
	fwrite(hdr, 1, 0x40, f);
	uint64_t done = 0;
	for (size_t i = 0; i <= nev; i++) {
		/* writes before the play command (boot) are replayed at time 0 */
		uint64_t at = i < nev ? evs[i].t : end_t;
		uint64_t t = at < vgm_origin ? 0 : at - vgm_origin;
		uint64_t s = (uint64_t)((double)t * 44100.0 / clock);
		while (s > done) {
			uint64_t w = s - done; if (w > 65535) w = 65535;
			fputc(0x61, f); fputc((int)(w & 0xFF), f); fputc((int)(w >> 8), f); done += w;
		}
		if (i == nev) break;
		if (evs[i].kind == 3) continue;
		if (evs[i].kind == 2) { fputc(0x50, f); fputc(evs[i].val, f); }
		else { fputc(0x52 + evs[i].kind, f); fputc(evs[i].reg, f); fputc(evs[i].val, f); }
	}
	fputc(0x66, f);
	long len = ftell(f);
	fseek(f, 0, SEEK_SET);
	fwrite("Vgm ", 1, 4, f); put32(f, (uint32_t)(len - 4)); put32(f, 0x150);
	put32(f, 3579545); put32(f, 0); put32(f, 0); put32(f, (uint32_t)done); put32(f, 0); put32(f, 0); put32(f, 60);
	fputc(0x09, f); fputc(0x00, f); fputc(16, f); fputc(0, f); /* SN feedback, width, flags */
	put32(f, 7670453); put32(f, 0); put32(f, 0x0C);
	fclose(f);
}

static long hexarg(const char *s) { return strtol(s, NULL, 16); }

int main(int argc, char **argv) {
	const char *drv = NULL, *romp = NULL, *logp = NULL, *vgmp = NULL;
	long frames = 600, start = 8, fade = -1, stop = -1, bank = 4, song = 0x8000, psgenv = 0, modenv = 0, dac = 0;
	long svc = -1, svcret = -1, dump_at = -1, dump_len = 0, idle = -1;
	FILE *busyf = NULL;
	uint64_t vb_at = 0; int awaiting_idle = 0, arm_idle = 0;
	long prof_vb = -1; FILE *proff = NULL; static uint64_t prof[0x10000];
	uint64_t busy_max = 0, busy_sum = 0; uint32_t busy_n = 0, busy_vb = 0;
	FILE *dumpf = NULL;
	int pal = 0, intlen = 228;
	for (int i = 1; i < argc; i++) {
		const char *k = argv[i], *v = i + 1 < argc ? argv[i + 1] : "";
		if (!strcmp(k, "--driver")) drv = v, i++;
		else if (!strcmp(k, "--rom")) romp = v, i++;
		else if (!strcmp(k, "--log")) logp = v, i++;
		else if (!strcmp(k, "--vgm")) vgmp = v, i++;
		else if (!strcmp(k, "--frames")) frames = atol(v), i++;
		else if (!strcmp(k, "--start")) start = atol(v), i++;
		else if (!strcmp(k, "--fade")) fade = atol(v), i++;
		else if (!strcmp(k, "--stop")) stop = atol(v), i++;
		else if (!strcmp(k, "--bank")) bank = atol(v), i++;
		else if (!strcmp(k, "--song")) song = hexarg(v), i++;
		else if (!strcmp(k, "--psgenv")) psgenv = hexarg(v), i++;
		else if (!strcmp(k, "--modenv")) modenv = hexarg(v), i++;
		else if (!strcmp(k, "--dac")) dac = hexarg(v), i++;
		else if (!strcmp(k, "--svc")) svc = hexarg(v), i++;
		else if (!strcmp(k, "--svcret")) svcret = hexarg(v), i++;
		else if (!strcmp(k, "--busy")) busy_cycles = atoi(v), i++;
		else if (!strcmp(k, "--intlen")) intlen = atoi(v), i++;
		else if (!strcmp(k, "--waits")) waits = atoi(v), i++;
		else if (!strcmp(k, "--pal")) pal = 1;
		else if (!strcmp(k, "--idle")) idle = hexarg(v), i++;
		else if (!strcmp(k, "--busyfile")) { busyf = fopen(v, "w"); i++; }
		else if (!strcmp(k, "--prof")) { prof_vb = atol(v); i++; }
		else if (!strcmp(k, "--proffile")) { proff = fopen(v, "w"); i++; }
		else if (!strcmp(k, "--dump")) { dump_at = hexarg(v); dump_len = hexarg(strchr(v, ':') ? strchr(v, ':') + 1 : "100"); i++; }
		else if (!strcmp(k, "--dumpfile")) { dumpf = fopen(v, "w"); i++; }
		else { fprintf(stderr, "unknown option %s\n", k); return 2; }
	}
	if (!drv) { fprintf(stderr, "--driver required\n"); return 2; }
	FILE *f = fopen(drv, "rb");
	if (!f) { perror(drv); return 1; }
	if (fread(ram, 1, sizeof ram, f) != sizeof ram) { fprintf(stderr, "driver image must be 8192 bytes\n"); return 1; }
	fclose(f);
	if (romp) {
		f = fopen(romp, "rb");
		if (!f) { perror(romp); return 1; }
		fseek(f, 0, SEEK_END); romlen = (size_t)ftell(f); fseek(f, 0, SEEK_SET);
		rom = malloc(romlen);
		if (fread(rom, 1, romlen, f) != romlen) return 1;
		fclose(f);
	}
	/* host configuration */
	ram[0x1FF0] = 0; ram[0x1FF1] = (uint8_t)pal; ram[0x1FF2] = (uint8_t)bank;
	ram[0x1FF3] = song & 0xFF; ram[0x1FF4] = (uint8_t)(song >> 8);
	ram[0x1FF5] = psgenv & 0xFF; ram[0x1FF6] = (uint8_t)(psgenv >> 8);
	ram[0x1FF7] = modenv & 0xFF; ram[0x1FF8] = (uint8_t)(modenv >> 8);
	ram[0x1FF9] = dac & 0xFF; ram[0x1FFA] = (uint8_t)(dac >> 8);

	Z80 z; memset(&z, 0, sizeof z);
	z.rd = rd; z.wr = wr; z80_reset(&z);
	double clock = pal ? 53203424.0 / 15.0 : 53693175.0 / 15.0;
	uint64_t frame_t = pal ? 313 * 228 : 262 * 228;

	uint64_t svc_start = 0, svc_max = 0, svc_sum = 0; uint32_t svc_n = 0, svc_frame_max = 0;
	int in_svc = 0; uint16_t svc_sp = 0;
	uint32_t *svc_per_vb = calloc((size_t)frames + 2, sizeof *svc_per_vb);
	uint64_t next_vb = frame_t; /* first V-blank one frame after reset */
	uint64_t int_until = 0;
	int status = 0;
	while (vblanks < (uint32_t)frames) {
		uint64_t t = now(&z);
		if (t >= next_vb) {
			if (dumpf && dump_at >= 0) { /* RAM as the V-blank arrives (end of the previous frame) */
				fprintf(dumpf, "%u", vblanks);
				for (long j = 0; j < dump_len; j++) fprintf(dumpf, " %02X", ram[(dump_at + j) & 0x1FFF]);
				fputc('\n', dumpf);
			}
			vblanks++;
			int_until = next_vb + (uint64_t)intlen;
			next_vb += frame_t;
			if ((long)vblanks == start) { ram[0x1FF0] = 0x01; vgm_origin = next_vb - frame_t; }
			if ((long)vblanks == fade) ram[0x1FF0] = 0xE1;
			if ((long)vblanks == stop) ram[0x1FF0] = 0xFF;
			if (idle >= 0 && (long)vblanks >= start) { vb_at = next_vb - frame_t; arm_idle = 1; awaiting_idle = 0; }
		}
		/* service time: from the V-blank until the scheduler is idle again
		   (armed once the interrupt has been accepted) */
		if (arm_idle && z.pc == 0x0038) { arm_idle = 0; awaiting_idle = 1; }
		if (awaiting_idle && z.pc == (uint16_t)idle) {
			uint64_t d = t - vb_at; awaiting_idle = 0;
			busy_sum += d; busy_n++; if (d > busy_max) { busy_max = d; busy_vb = vblanks; }
			if (busyf) fprintf(busyf, "%u %llu\n", vblanks - (uint32_t)start, (unsigned long long)d);
		}
		if (svc >= 0) {
			if (!in_svc && z.pc == (uint16_t)svc) { in_svc = 1; svc_start = t; svc_sp = z.sp; }
			else if (in_svc && z.pc == (uint16_t)svcret && z.sp == (uint16_t)(svc_sp + 2)) {
				uint64_t d = t - svc_start; in_svc = 0;
				svc_sum += d; svc_n++; if (d > svc_max) { svc_max = d; svc_frame_max = vblanks; }
				svc_per_vb[vblanks] = (uint32_t)d;
			}
		}
		uint16_t pc0 = z.pc; uint64_t t0 = now(&z);
		z80_step(&z, t < int_until);
		if (prof_vb >= 0 && (long)vblanks == start + prof_vb) prof[pc0] += now(&z) - t0;
		if (z.bad_opcode) { fprintf(stderr, "unsupported opcode at %04X\n", z.bad_pc); status = 3; break; }
		/* The voice address index ends at 1EEFh. The stack gets the
		   256 bytes below the mailbox, as checked by the assembler. */
		if (z.sp < 0x1EF0 && z.sp > 0x0100) { fprintf(stderr, "stack overflow sp=%04X pc=%04X\n", z.sp, z.pc); status = 4; break; }
	}
	if (logp) {
		FILE *lf = fopen(logp, "w");
		for (size_t i = 0; i < nev; i++) {
			if (evs[i].kind == 3) fprintf(lf, "%u %llu U %02X\n", evs[i].vb, (unsigned long long)evs[i].t, evs[i].val);
			else if (evs[i].kind == 2) fprintf(lf, "%u %llu P %02X\n", evs[i].vb, (unsigned long long)evs[i].t, evs[i].val);
			else fprintf(lf, "%u %llu Y%d %02X %02X\n", evs[i].vb, (unsigned long long)evs[i].t, evs[i].kind, evs[i].reg, evs[i].val);
		}
		fprintf(lf, "# status %02X updates %02X ticks %02X late %02X error %02X\n",
			ram[0x1FFB], ram[0x1FFC], ram[0x1FFD], ram[0x1FFE], ram[0x1FFF]);
		if (svc >= 0) {
			fprintf(lf, "# service max %llu at vb %u, mean %.0f over %u\n", (unsigned long long)svc_max, svc_frame_max,
				svc_n ? (double)svc_sum / svc_n : 0.0, svc_n);
			for (uint32_t i = 0; i <= (uint32_t)frames; i++) if (svc_per_vb[i]) fprintf(lf, "# svc %u %u\n", i, svc_per_vb[i]);
		}
		fclose(lf);
	}
	if (vgmp) write_vgm(vgmp, clock, now(&z));
	printf("status=%02X updates=%02X ticks=%02X late=%02X error=%02X events=%zu bankwrites=%d",
		ram[0x1FFB], ram[0x1FFC], ram[0x1FFD], ram[0x1FFE], ram[0x1FFF], nev, bank_writes);
	if (svc >= 0) printf(" svc_max=%llu svc_mean=%.0f", (unsigned long long)svc_max, svc_n ? (double)svc_sum / svc_n : 0.0);
	if (idle >= 0) printf(" busy_max=%llu@%u busy_mean=%.0f", (unsigned long long)busy_max, busy_vb - (uint32_t)start, busy_n ? (double)busy_sum / busy_n : 0.0);
	if (busyf) fclose(busyf);
	if (proff) { for (int a = 0; a < 0x10000; a++) if (prof[a]) fprintf(proff, "%04X %llu\n", a, (unsigned long long)prof[a]); fclose(proff); }
	printf("\n");
	return status;
}
