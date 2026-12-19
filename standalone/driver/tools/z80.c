/* SPDX-License-Identifier: MIT */
/*
 * Minimal cycle-counting Z80 interpreter written for testing the OpenSMPS
 * driver. Documented instructions plus the IX/IY forms; undocumented
 * opcodes and I/O instructions are reported through bad_opcode.
 * Flag bits 3 and 5 are not modelled.
 */
#include "z80.h"
#include <string.h>

enum { FC = 0x01, FN = 0x02, FP = 0x04, FH = 0x10, FZ = 0x40, FS = 0x80 };

#define RD(a) z->rd(z, (uint16_t)(a))
#define WR(a, v) z->wr(z, (uint16_t)(a), (uint8_t)(v))
#define BC ((uint16_t)(z->b << 8 | z->c))
#define DE ((uint16_t)(z->d << 8 | z->e))
#define HL ((uint16_t)(z->h << 8 | z->l))
#define SETBC(v) do { uint16_t _v = (v); z->b = _v >> 8; z->c = (uint8_t)_v; } while (0)
#define SETDE(v) do { uint16_t _v = (v); z->d = _v >> 8; z->e = (uint8_t)_v; } while (0)
#define SETHL(v) do { uint16_t _v = (v); z->h = _v >> 8; z->l = (uint8_t)_v; } while (0)

static int parity(uint8_t v) {
	v ^= v >> 4; v ^= v >> 2; v ^= v >> 1;
	return !(v & 1);
}
static uint8_t szp(uint8_t v) {
	return (v & FS) | (v ? 0 : FZ) | (parity(v) ? FP : 0);
}

static uint8_t fetch(Z80 *z) { uint8_t v = RD(z->pc); z->pc++; return v; }
static uint16_t fetch16(Z80 *z) { uint8_t lo = fetch(z); uint8_t hi = fetch(z); return (uint16_t)(hi << 8 | lo); }
static uint16_t rd16(Z80 *z, uint16_t a) { return (uint16_t)(RD(a) | RD(a + 1) << 8); }
static void wr16(Z80 *z, uint16_t a, uint16_t v) { WR(a, v & 0xFF); WR(a + 1, v >> 8); }
static void push(Z80 *z, uint16_t v) { z->sp -= 2; wr16(z, z->sp, v); }
static uint16_t pop(Z80 *z) { uint16_t v = rd16(z, z->sp); z->sp += 2; return v; }

static void add8(Z80 *z, uint8_t v, int carry) {
	int c = carry ? (z->f & FC) : 0;
	int r = z->a + v + c;
	uint8_t res = (uint8_t)r;
	z->f = (res & FS) | (res ? 0 : FZ) | (((z->a & 0xF) + (v & 0xF) + c) & 0x10 ? FH : 0)
	     | ((~(z->a ^ v) & (z->a ^ res) & 0x80) ? FP : 0) | (r > 0xFF ? FC : 0);
	z->a = res;
}
static uint8_t sub8f(Z80 *z, uint8_t v, int carry) {
	int c = carry ? (z->f & FC) : 0;
	int r = z->a - v - c;
	uint8_t res = (uint8_t)r;
	z->f = (res & FS) | (res ? 0 : FZ) | (((z->a & 0xF) - (v & 0xF) - c) & 0x10 ? FH : 0)
	     | (((z->a ^ v) & (z->a ^ res) & 0x80) ? FP : 0) | (r < 0 ? FC : 0) | FN;
	return res;
}
static void alu(Z80 *z, int op, uint8_t v) {
	switch (op) {
	case 0: add8(z, v, 0); break;
	case 1: add8(z, v, 1); break;
	case 2: z->a = sub8f(z, v, 0); break;
	case 3: z->a = sub8f(z, v, 1); break;
	case 4: z->a &= v; z->f = szp(z->a) | FH; break;
	case 5: z->a ^= v; z->f = szp(z->a); break;
	case 6: z->a |= v; z->f = szp(z->a); break;
	case 7: sub8f(z, v, 0); break;
	}
}
static uint8_t inc8(Z80 *z, uint8_t v) {
	uint8_t r = v + 1;
	z->f = (z->f & FC) | (r & FS) | (r ? 0 : FZ) | ((v & 0xF) == 0xF ? FH : 0) | (v == 0x7F ? FP : 0);
	return r;
}
static uint8_t dec8(Z80 *z, uint8_t v) {
	uint8_t r = v - 1;
	z->f = (z->f & FC) | (r & FS) | (r ? 0 : FZ) | ((v & 0xF) == 0 ? FH : 0) | (v == 0x80 ? FP : 0) | FN;
	return r;
}
static uint16_t add16(Z80 *z, uint16_t a, uint16_t b) {
	uint32_t r = (uint32_t)a + b;
	z->f = (z->f & (FS | FZ | FP)) | (((a & 0xFFF) + (b & 0xFFF)) & 0x1000 ? FH : 0) | (r > 0xFFFF ? FC : 0);
	return (uint16_t)r;
}
static uint16_t adc16(Z80 *z, uint16_t a, uint16_t b) {
	int c = z->f & FC;
	uint32_t r = (uint32_t)a + b + c;
	uint16_t res = (uint16_t)r;
	z->f = ((res >> 8) & FS) | (res ? 0 : FZ) | (((a & 0xFFF) + (b & 0xFFF) + c) & 0x1000 ? FH : 0)
	     | ((~(a ^ b) & (a ^ res) & 0x8000) ? FP : 0) | (r > 0xFFFF ? FC : 0);
	return res;
}
static uint16_t sbc16(Z80 *z, uint16_t a, uint16_t b) {
	int c = z->f & FC;
	int32_t r = (int32_t)a - b - c;
	uint16_t res = (uint16_t)r;
	z->f = ((res >> 8) & FS) | (res ? 0 : FZ) | (((a & 0xFFF) - (b & 0xFFF) - c) & 0x1000 ? FH : 0)
	     | (((a ^ b) & (a ^ res) & 0x8000) ? FP : 0) | (r < 0 ? FC : 0) | FN;
	return res;
}

/* CB-prefix rotate/shift group */
static uint8_t rot(Z80 *z, int op, uint8_t v) {
	uint8_t r, c;
	switch (op) {
	case 0: c = v >> 7; r = (uint8_t)(v << 1 | c); break;          /* RLC */
	case 1: c = v & 1; r = (uint8_t)(v >> 1 | c << 7); break;       /* RRC */
	case 2: c = v >> 7; r = (uint8_t)(v << 1 | (z->f & FC)); break; /* RL */
	case 3: c = v & 1; r = (uint8_t)(v >> 1 | (z->f & FC) << 7); break; /* RR */
	case 4: c = v >> 7; r = (uint8_t)(v << 1); break;               /* SLA */
	case 5: c = v & 1; r = (uint8_t)((v >> 1) | (v & 0x80)); break; /* SRA */
	case 6: c = v >> 7; r = (uint8_t)(v << 1 | 1); break;           /* SLL */
	default: c = v & 1; r = v >> 1; break;                          /* SRL */
	}
	z->f = szp(r) | (c ? FC : 0);
	return r;
}

static uint8_t getr(Z80 *z, int r) {
	switch (r) {
	case 0: return z->b; case 1: return z->c; case 2: return z->d; case 3: return z->e;
	case 4: return z->h; case 5: return z->l; case 6: return RD(HL); default: return z->a;
	}
}
static void setr(Z80 *z, int r, uint8_t v) {
	switch (r) {
	case 0: z->b = v; break; case 1: z->c = v; break; case 2: z->d = v; break; case 3: z->e = v; break;
	case 4: z->h = v; break; case 5: z->l = v; break; case 6: WR(HL, v); break; default: z->a = v; break;
	}
}
static uint16_t getrp(Z80 *z, int p) {
	switch (p) { case 0: return BC; case 1: return DE; case 2: return HL; default: return z->sp; }
}
static void setrp(Z80 *z, int p, uint16_t v) {
	switch (p) { case 0: SETBC(v); break; case 1: SETDE(v); break; case 2: SETHL(v); break; default: z->sp = v; break; }
}
static int cond(Z80 *z, int cc) {
	switch (cc) {
	case 0: return !(z->f & FZ); case 1: return (z->f & FZ) != 0;
	case 2: return !(z->f & FC); case 3: return (z->f & FC) != 0;
	case 4: return !(z->f & FP); case 5: return (z->f & FP) != 0;
	case 6: return !(z->f & FS); default: return (z->f & FS) != 0;
	}
}

static void bad(Z80 *z, uint16_t pc) { if (!z->bad_opcode) { z->bad_opcode = 1; z->bad_pc = pc; } }

void z80_reset(Z80 *z) {
	void *u = z->user;
	uint8_t (*r)(Z80 *, uint16_t) = z->rd;
	void (*w)(Z80 *, uint16_t, uint8_t) = z->wr;
	memset(z, 0, sizeof *z);
	z->user = u; z->rd = r; z->wr = w;
	z->a = z->f = 0xFF; z->sp = 0xFFFF;
}

static int exec_cb(Z80 *z) {
	uint8_t op = fetch(z);
	int x = op >> 6, y = (op >> 3) & 7, r = op & 7;
	uint8_t v = getr(z, r);
	switch (x) {
	case 0: setr(z, r, rot(z, y, v)); return r == 6 ? 15 : 8;
	case 1: z->f = (z->f & FC) | FH | ((v >> y) & 1 ? 0 : (FZ | FP)) | (y == 7 && (v & 0x80) ? FS : 0);
		return r == 6 ? 12 : 8;
	case 2: setr(z, r, v & ~(1 << y)); return r == 6 ? 15 : 8;
	default: setr(z, r, v | (1 << y)); return r == 6 ? 15 : 8;
	}
}

static int exec_ed(Z80 *z, uint16_t pc0) {
	uint8_t op = fetch(z);
	switch (op) {
	case 0x44: case 0x4C: case 0x54: case 0x5C: case 0x64: case 0x6C: case 0x74: case 0x7C: {
		uint8_t a = z->a; z->a = 0; z->a = sub8f(z, a, 0); return 8; }
	case 0x46: case 0x66: z->im = 0; return 8;
	case 0x56: case 0x76: z->im = 1; return 8;
	case 0x5E: case 0x7E: z->im = 2; return 8;
	case 0x47: z->i = z->a; return 9;
	case 0x4F: z->r = z->a; return 9;
	case 0x57: z->a = z->i; z->f = (z->f & FC) | (z->a & FS) | (z->a ? 0 : FZ) | (z->iff2 ? FP : 0); return 9;
	case 0x5F: z->a = z->r; z->f = (z->f & FC) | (z->a & FS) | (z->a ? 0 : FZ) | (z->iff2 ? FP : 0); return 9;
	case 0x45: case 0x4D: case 0x55: case 0x5D: case 0x65: case 0x6D: case 0x75: case 0x7D:
		z->iff1 = z->iff2; z->pc = pop(z); return 14;
	case 0x42: case 0x52: case 0x62: case 0x72: SETHL(sbc16(z, HL, getrp(z, (op >> 4) & 3))); return 15;
	case 0x4A: case 0x5A: case 0x6A: case 0x7A: SETHL(adc16(z, HL, getrp(z, (op >> 4) & 3))); return 15;
	case 0x43: case 0x53: case 0x63: case 0x73: wr16(z, fetch16(z), getrp(z, (op >> 4) & 3)); return 20;
	case 0x4B: case 0x5B: case 0x6B: case 0x7B: setrp(z, (op >> 4) & 3, rd16(z, fetch16(z))); return 20;
	case 0xA0: case 0xB0: case 0xA8: case 0xB8: {
		uint8_t v = RD(HL);
		WR(DE, v);
		int dir = (op & 8) ? -1 : 1;
		SETHL(HL + dir); SETDE(DE + dir); SETBC(BC - 1);
		z->f = (z->f & (FS | FZ | FC)) | (BC ? FP : 0);
		if ((op & 0x10) && BC) { z->pc -= 2; return 21; }
		return 16; }
	case 0xA1: case 0xB1: case 0xA9: case 0xB9: {
		uint8_t v = RD(HL);
		uint8_t c = z->f & FC;
		uint8_t r = sub8f(z, v, 0);
		(void)r;
		int dir = (op & 8) ? -1 : 1;
		SETHL(HL + dir); SETBC(BC - 1);
		z->f = (z->f & ~(FP | FC)) | c | (BC ? FP : 0);
		if ((op & 0x10) && BC && !(z->f & FZ)) { z->pc -= 2; return 21; }
		return 16; }
	default:
		bad(z, pc0); return 8;
	}
}

/* DD/FD prefixed; xy points at IX or IY. */
static int exec_xy(Z80 *z, uint16_t *xy, uint16_t pc0) {
	uint8_t op = fetch(z);
	int8_t d;
	switch (op) {
	case 0x09: case 0x19: case 0x29: case 0x39: {
		int p = (op >> 4) & 3;
		uint16_t v = p == 2 ? *xy : getrp(z, p);
		*xy = add16(z, *xy, v); return 15; }
	case 0x21: *xy = fetch16(z); return 14;
	case 0x22: wr16(z, fetch16(z), *xy); return 20;
	case 0x2A: *xy = rd16(z, fetch16(z)); return 20;
	case 0x23: (*xy)++; return 10;
	case 0x2B: (*xy)--; return 10;
	case 0x34: d = (int8_t)fetch(z); WR(*xy + d, inc8(z, RD(*xy + d))); return 23;
	case 0x35: d = (int8_t)fetch(z); WR(*xy + d, dec8(z, RD(*xy + d))); return 23;
	case 0x36: { d = (int8_t)fetch(z); uint8_t n = fetch(z); WR(*xy + d, n); return 19; }
	case 0x46: case 0x4E: case 0x56: case 0x5E: case 0x66: case 0x6E: case 0x7E:
		d = (int8_t)fetch(z); setr(z, (op >> 3) & 7, RD(*xy + d)); return 19;
	case 0x70: case 0x71: case 0x72: case 0x73: case 0x74: case 0x75: case 0x77:
		d = (int8_t)fetch(z); WR(*xy + d, getr(z, op & 7)); return 19;
	case 0x86: case 0x8E: case 0x96: case 0x9E: case 0xA6: case 0xAE: case 0xB6: case 0xBE:
		d = (int8_t)fetch(z); alu(z, (op >> 3) & 7, RD(*xy + d)); return 19;
	case 0xE1: *xy = pop(z); return 14;
	case 0xE5: push(z, *xy); return 15;
	case 0xE3: { uint16_t v = rd16(z, z->sp); wr16(z, z->sp, *xy); *xy = v; return 23; }
	case 0xE9: z->pc = *xy; return 8;
	case 0xF9: z->sp = *xy; return 10;
	case 0xCB: {
		d = (int8_t)fetch(z);
		uint8_t op2 = fetch(z);
		uint16_t a = (uint16_t)(*xy + d);
		int x = op2 >> 6, y = (op2 >> 3) & 7;
		uint8_t v = RD(a);
		if ((op2 & 7) != 6) { bad(z, pc0); return 23; }
		switch (x) {
		case 0: WR(a, rot(z, y, v)); return 23;
		case 1: z->f = (z->f & FC) | FH | ((v >> y) & 1 ? 0 : (FZ | FP)) | (y == 7 && (v & 0x80) ? FS : 0); return 20;
		case 2: WR(a, v & ~(1 << y)); return 23;
		default: WR(a, v | (1 << y)); return 23;
		}
	}
	default:
		bad(z, pc0); return 8;
	}
}

static int exec(Z80 *z) {
	uint16_t pc0 = z->pc;
	uint8_t op = fetch(z);
	z->r = (uint8_t)((z->r & 0x80) | ((z->r + 1) & 0x7F));
	int x = op >> 6, y = (op >> 3) & 7, zz = op & 7, p = y >> 1, q = y & 1;
	switch (x) {
	case 0:
		switch (zz) {
		case 0:
			switch (y) {
			case 0: return 4;
			case 1: { uint8_t t; t = z->a; z->a = z->a2; z->a2 = t; t = z->f; z->f = z->f2; z->f2 = t; return 4; }
			case 2: { int8_t d = (int8_t)fetch(z); z->b--; if (z->b) { z->pc += d; return 13; } return 8; }
			case 3: { int8_t d = (int8_t)fetch(z); z->pc += d; return 12; }
			default: { int8_t d = (int8_t)fetch(z); if (cond(z, y - 4)) { z->pc += d; return 12; } return 7; }
			}
		case 1:
			if (!q) { setrp(z, p, fetch16(z)); return 10; }
			SETHL(add16(z, HL, getrp(z, p))); return 11;
		case 2:
			switch (y) {
			case 0: WR(BC, z->a); return 7;
			case 1: z->a = RD(BC); return 7;
			case 2: WR(DE, z->a); return 7;
			case 3: z->a = RD(DE); return 7;
			case 4: wr16(z, fetch16(z), HL); return 16;
			case 5: SETHL(rd16(z, fetch16(z))); return 16;
			case 6: WR(fetch16(z), z->a); return 13;
			default: z->a = RD(fetch16(z)); return 13;
			}
		case 3:
			setrp(z, p, getrp(z, p) + (q ? -1 : 1)); return 6;
		case 4: setr(z, y, inc8(z, getr(z, y))); return y == 6 ? 11 : 4;
		case 5: setr(z, y, dec8(z, getr(z, y))); return y == 6 ? 11 : 4;
		case 6: { uint8_t n = fetch(z); setr(z, y, n); return y == 6 ? 10 : 7; }
		default:
			switch (y) {
			case 0: { uint8_t c = z->a >> 7; z->a = (uint8_t)(z->a << 1 | c); z->f = (z->f & (FS | FZ | FP)) | c; return 4; }
			case 1: { uint8_t c = z->a & 1; z->a = (uint8_t)(z->a >> 1 | c << 7); z->f = (z->f & (FS | FZ | FP)) | c; return 4; }
			case 2: { uint8_t c = z->a >> 7; z->a = (uint8_t)(z->a << 1 | (z->f & FC)); z->f = (z->f & (FS | FZ | FP)) | c; return 4; }
			case 3: { uint8_t c = z->a & 1; z->a = (uint8_t)(z->a >> 1 | (z->f & FC) << 7); z->f = (z->f & (FS | FZ | FP)) | c; return 4; }
			case 4: { /* DAA */
				uint8_t a = z->a, corr = 0; int c = z->f & FC;
				if ((z->f & FH) || (a & 0xF) > 9) corr |= 0x06;
				if (c || a > 0x99) { corr |= 0x60; c = 1; }
				if (z->f & FN) { z->f = (z->f & FN) | (((a & 0xF) < (corr & 0xF)) && (z->f & FH) ? FH : 0); z->a = a - corr; }
				else { z->f = (((a & 0xF) + (corr & 0xF)) & 0x10 ? FH : 0); z->a = a + corr; }
				z->f = (z->f & (FH | FN)) | szp(z->a) | (c ? FC : 0);
				return 4; }
			case 5: z->a = ~z->a; z->f |= FH | FN; return 4;
			case 6: z->f = (z->f & (FS | FZ | FP)) | FC; return 4;
			default: z->f = (z->f & (FS | FZ | FP)) | ((z->f & FC) ? FH : FC); return 4;
			}
		}
	case 1:
		if (op == 0x76) { z->halted = 1; z->pc--; return 4; }
		setr(z, y, getr(z, zz));
		return (y == 6 || zz == 6) ? 7 : 4;
	case 2:
		alu(z, y, getr(z, zz)); return zz == 6 ? 7 : 4;
	default:
		switch (zz) {
		case 0: if (cond(z, y)) { z->pc = pop(z); return 11; } return 5;
		case 1:
			if (!q) {
				uint16_t v = pop(z);
				if (p == 3) { z->a = v >> 8; z->f = (uint8_t)v; } else setrp(z, p, v);
				return 10;
			}
			switch (p) {
			case 0: z->pc = pop(z); return 10;
			case 1: { uint8_t t;
				t = z->b; z->b = z->b2; z->b2 = t; t = z->c; z->c = z->c2; z->c2 = t;
				t = z->d; z->d = z->d2; z->d2 = t; t = z->e; z->e = z->e2; z->e2 = t;
				t = z->h; z->h = z->h2; z->h2 = t; t = z->l; z->l = z->l2; z->l2 = t; return 4; }
			case 2: z->pc = HL; return 4;
			default: z->sp = HL; return 6;
			}
		case 2: { uint16_t nn = fetch16(z); if (cond(z, y)) z->pc = nn; return 10; }
		case 3:
			switch (y) {
			case 0: z->pc = fetch16(z); return 10;
			case 1: return exec_cb(z);
			case 4: { uint16_t v = rd16(z, z->sp); wr16(z, z->sp, HL); SETHL(v); return 19; }
			case 5: { uint8_t t; t = z->d; z->d = z->h; z->h = t; t = z->e; z->e = z->l; z->l = t; return 4; }
			case 6: z->iff1 = z->iff2 = 0; return 4;
			case 7: z->iff1 = z->iff2 = 1; z->ei_pending = 1; return 4;
			default: bad(z, pc0); return 11; /* OUT/IN */
			}
		case 4: { uint16_t nn = fetch16(z); if (cond(z, y)) { push(z, z->pc); z->pc = nn; return 17; } return 10; }
		case 5:
			if (!q) {
				if (p == 3) push(z, (uint16_t)(z->a << 8 | z->f)); else push(z, getrp(z, p));
				return 11;
			}
			switch (p) {
			case 0: { uint16_t nn = fetch16(z); push(z, z->pc); z->pc = nn; return 17; }
			case 1: return exec_xy(z, &z->ix, pc0);
			case 2: return exec_ed(z, pc0);
			default: return exec_xy(z, &z->iy, pc0);
			}
		case 6: alu(z, y, fetch(z)); return 7;
		default: push(z, z->pc); z->pc = (uint16_t)(y * 8); return 11;
		}
	}
}

int z80_step(Z80 *z, int int_line) {
	int t;
	if (int_line && z->iff1 && !z->ei_pending) {
		if (z->halted) { z->halted = 0; z->pc++; }
		z->iff1 = z->iff2 = 0;
		push(z, z->pc);
		z->pc = 0x38;
		t = 13; /* IM 1 acknowledge */
		z->t += t;
		return t;
	}
	z->ei_pending = 0;
	t = exec(z);
	z->t += t;
	return t;
}
