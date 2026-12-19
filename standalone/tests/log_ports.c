// SPDX-License-Identifier: MIT
// Optional test-only linker wrappers for BlastEm. Log just the sound ports.
// Build against an unmodified core (see README). No CPU or game memory reads.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "ym2612.h"
#include "psg.h"

void __real_ym_data_write(ym2612_context *, uint8_t);
void __real_psg_write(psg_context *, uint8_t);

static void record(uint32_t clock, uint16_t reg, uint16_t value) {
    static FILE *log;
    if (!log) {
        const char *fd = getenv("OPENSMPS_TRACE_FD");
        if (!fd) return;
        log = fdopen(atoi(fd), "wb");
        if (!log) abort();
    }
    uint32_t entry[2] = {clock, reg | ((uint32_t)value << 16)};
    if (fwrite(entry, sizeof(entry), 1, log) != 1) abort();
}

void __wrap_ym_data_write(ym2612_context *chip, uint8_t value) {
    record(chip->current_cycle, chip->selected_reg + (chip->selected_part ? 256 : 0), value);
    __real_ym_data_write(chip, value);
}

void __wrap_psg_write(psg_context *chip, uint8_t value) {
    record(chip->cycles, 512, value);
    __real_psg_write(chip, value);
}
