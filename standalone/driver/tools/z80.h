/* SPDX-License-Identifier: MIT */
/* Minimal cycle-counting Z80 interpreter for driver testing. */
#ifndef OSMPS_Z80_H
#define OSMPS_Z80_H
#include <stdint.h>

typedef struct Z80 {
	uint8_t a, f, b, c, d, e, h, l;
	uint8_t a2, f2, b2, c2, d2, e2, h2, l2;
	uint16_t ix, iy, sp, pc;
	uint8_t i, r, iff1, iff2, im, halted;
	int ei_pending;          /* EI takes effect after the next instruction */
	uint64_t t;              /* T-states executed */
	void *user;
	uint8_t (*rd)(struct Z80 *, uint16_t);
	void (*wr)(struct Z80 *, uint16_t, uint8_t);
	int bad_opcode;          /* set when an unsupported opcode is fetched */
	uint16_t bad_pc;
} Z80;

void z80_reset(Z80 *z);
/* Executes one instruction (or interrupt acceptance); returns T-states. */
int z80_step(Z80 *z, int int_line);

#endif
