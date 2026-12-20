// SPDX-License-Identifier: MIT
// Run the actual Z80 machine code without the 68000 or a synthesiser.
// Provide floooh/chips' z80.h on the compiler include path (see README).
// Only the driver and its banked data come from the test ROM.
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHIPS_IMPL
#include "z80.h"

static uint8_t rom[4 * 1024 * 1024], ram[8192];
static size_t size;

static void require(bool ok, const char *message) {
    if (!ok) {
        fprintf(stderr, "chip_trace: %s\n", message);
        exit(1);
    }
}

static unsigned be(unsigned offset, unsigned bytes) {
    require(offset < size && bytes <= size - offset, "bad manifest offset");
    unsigned value = 0;
    while (bytes--) value = (value << 8) | rom[offset++];
    return value;
}

int main(int argc, char **argv) {
    require(argc >= 4 && argc <= 6, "usage: chip_trace ROM ENTRY FRAMES [PAL=0] [FADE_FRAME]");
    FILE *input = fopen(argv[1], "rb");
    require(input != NULL, "cannot read ROM");
    size = fread(rom, 1, sizeof rom, input);
    require(size >= 0x20000 && fgetc(input) == EOF && !ferror(input), "invalid image size");
    fclose(input);
    int index = atoi(argv[2]), frames = atoi(argv[3]);
    int pal = argc > 4 && atoi(argv[4]);
    int fade = argc > 5 ? atoi(argv[5]) : frames;
    require(frames > 0 && frames <= 65535, "bad frame count");
    require(be(0x10000, 4) == 0x4f53444a && be(0x10004, 2) == 3, "not a v3 jukebox");
    require(index > 0 && index <= (int)be(0x10006, 2), "invalid entry");
    unsigned entry = 0x10010 + (index - 1) * 48;
    memcpy(ram, rom + 0x18000, sizeof ram);
    ram[0x1ff1] = pal;
    unsigned pos = be(entry + 36, 4);
    for (int left = be(entry + 40, 2); left; --left, pos += 4) {
        unsigned addr = be(pos, 2);
        require(addr >= 0x1ff2 && addr <= 0x1ffa, "bad config write");
        ram[addr] = be(pos + 2, 2);
    }

    z80_t cpu;
    uint64_t pins = z80_init(&cpu);
    unsigned bank = 0, ym = 0, last_read = 0;
    // Each LDI copies one ROM byte into the lookahead buffer. Follow its
    // address through RAM even when the song bank has since been selected.
    unsigned cached_source[256] = {0};
    int period = 228 * (pal ? 313 : 262);
    int wait = 0, acks = 0;
#ifndef ROM_WAIT
    int reads = 0;
#endif
    int64_t busy = -1, address_safe = -1, data_safe = -1;
    // A scanline of INT per VBlank. Approximate the extra bus time of a
    // cartridge read with a sequence of 3, 3, 4 cycles. This is a timing
    // stress test, not a model of all bus arbitration and VDP stalls.
    for (int frame = -8; frame < frames; frame++) {
        if (frame == 0) ram[0x1ff0] = be(entry + 32, 1);
        if (frame == fade) ram[0x1ff0] = 0xe1;
        for (int cycle = 0; cycle < period; cycle++) {
            if (wait) {
                --wait;
                continue;
            }
            int64_t now = (int64_t)(frame + 8) * period + cycle;
            if (cycle < 228) pins |= Z80_INT;
            else pins &= ~Z80_INT;
            pins = z80_tick(&cpu, pins);
            if ((pins & (Z80_IORQ | Z80_M1)) == (Z80_IORQ | Z80_M1)) {
                if (frame >= 0) ++acks;
                Z80_SET_DATA(pins, 0xff);
                continue;
            }
            if (!(pins & Z80_MREQ)) continue;
            unsigned addr = Z80_GET_ADDR(pins);
            if (pins & Z80_RD) {
                uint8_t value = 0xff;
                if (addr < 0x4000) {
                    value = ram[addr & 8191];
                    if (addr >= 0x1b00 && addr < 0x1c00)
                        last_read = cached_source[addr - 0x1b00];
                }
                else if (addr < 0x4004) value = now < busy ? 0x80 : 0;
                else if (addr == 0x7f08) {
                    // 224-line, non-interlaced V counter. VBlank starts
                    // at 224. The low byte jumps back by 6 or 57 in
                    // blanking. Allow three clocks for the bus read.
                    int lines = pal ? 313 : 262;
                    int line = (224 + cycle / 228) % lines;
                    value = line > (pal ? 258 : 234) ? line - lines : line;
                    wait = 3;
                }
                else if (addr >= 0x8000) {
                    unsigned location = bank * 32768 + (addr & 32767);
                    require(location < size, "ROM read out of range");
                    value = rom[location];
                    last_read = location;
#ifdef ROM_WAIT
                    wait = ROM_WAIT;  // optional fixed-delay experiment
#else
                    wait = 3 + (++reads % 3 == 0);
#endif
                } else require(false, "unexpected Z80 read");
                Z80_SET_DATA(pins, value);
            } else if (pins & Z80_WR) {
                unsigned value = Z80_GET_DATA(pins);
                if (addr < 0x4000) {
                    ram[addr & 8191] = value;
                    if (addr >= 0x1b00 && addr < 0x1c00)
                        cached_source[addr - 0x1b00] = last_read;
                }
                else if (addr < 0x4004) {
                    unsigned port = (addr & 2) << 7;
                    if (!(addr & 1)) {
                        require(now >= address_safe, "YM register select too soon after data");
                        ym = port | value;
                        data_safe = now + 14;
                    } else {
                        require((ym & 256) == port, "data on wrong YM port");
                        require(now >= data_safe, "YM data too soon after register select");
                        require(now >= busy, "data written while YM2612 busy");
                        if ((ym & 255) >= 0x30) address_safe = now + 38;
                        busy = now + 90;
                        printf("%d %d %u %u %u\n", frame, cycle, ym, value, last_read);
                    }
                } else if (addr == 0x6000) bank = (bank >> 1) | ((value & 1) << 8);
                else if (addr == 0x7f11) {
                    printf("%d %d 512 %u 0\n", frame, cycle, value);
                } else require(false, "unexpected Z80 write");
            }
        }
    }
    fprintf(stderr, "%d/%d interrupts, status=%02X, backlog=%u, error=%02X\n",
            acks, frames, ram[0x1ffb], ram[0x1ffe], ram[0x1fff]);
    require(acks == frames, "unexpected VBlank count");
    require(!ram[0x1fff], "driver reported a stream or header error");
    require(!ram[0x1ffe], "driver fell behind");
    if (fade > 0 && fade + 1 < frames && frames - fade <= 60)
        require(ram[0x1ffb] == 2 || ram[0x1ffb] == 3, "driver did not begin fading");
    if (fade >= 0 && frames - fade > 217)
        require(ram[0x1ffb] == 5 || ram[0x1ffb] == 3, "driver did not finish fading");
    return 0;
}
