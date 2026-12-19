# SPDX-License-Identifier: MIT
"""Random S3K songs in the driver's supported subset, checked against the
spec oracle with diffcheck.

    python3 fuzz.py [--seeds 0:50] [--frames 1200] [--keep DIR]
"""

import argparse
from contextlib import nullcontext
import pathlib
import random
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import diffcheck  # noqa: E402
from smpsbuild import Song, header  # noqa: E402


GROUPS = ["pan", "detune", "vol", "fill", "key", "mod", "modenv", "voice", "fmenv", "ssg", "psgenv", "noise",
          "ea", "tempo", "div", "misc", "tie", "loops", "calls", "dac", "fm", "psg"]


def s8(v):
    return v & 0xFF


class Gen:
    def __init__(self, seed, opts):
        self.r = random.Random(seed)
        self.o = opts
        self.song = Song()
        self.subs = []
        self.n_voices = self.r.randint(1, 6)
        self.n_psg = self.r.randint(0, 4)
        self.n_mod = self.r.randint(0, 4)
        self.n_dac = self.r.randint(1, 3)
        self.loop_idx = 0

    def chance(self, p):
        return self.r.random() < p

    # ------------------------------------------------------------------ flags
    def flag(self, kind, stream, ch):
        r, c = self.r, self.chance
        opts = []
        add = lambda group, fn: opts.append(fn) if self.on(group) else None
        if kind in ("FM", "DAC"):
            add("pan", lambda: stream.db(0xE0, r.choice([0x40, 0x80, 0xC0]) | (r.randint(0, 0x3F) if c(0.2) else 0)))
        if kind in ("FM", "PSG"):
            add("detune", lambda: stream.db(0xE1, s8(r.randint(-8, 8))))
            add("vol", lambda: stream.db(0xE4, r.randint(0x40, 0x7F)))
            add("fill", lambda: stream.db(0xE8, r.randint(0, 4)))
            add("key", lambda: stream.db(0xED, 0x40 + r.randint(-6, 6)))
            add("key", lambda: stream.db(0xFB, s8(r.randint(-3, 3))))
            add("mod", lambda: stream.db(0xF0, r.randint(0, 4), r.randint(0, 3), s8(r.randint(-3, 3)), r.randint(0, 6)))
            add("mod", lambda: stream.db(0xFA))
            add("modenv", lambda: stream.db(0xF4, r.randint(0, self.n_mod)))
            add("modenv", lambda: stream.db(0xF1, r.randint(0, self.n_mod), r.randint(0, self.n_mod)))
        if kind == "FM":
            add("vol", lambda: stream.db(0xE6, s8(r.randint(-6, 6))))
            add("vol", lambda: stream.db(0xE5, r.randint(0, 255), s8(r.randint(-6, 6))))
            add("voice", lambda: stream.db(0xEF, r.randrange(self.n_voices)))
            add("fmenv", lambda: self.switch(stream, 0xFF, 0x06, r.randint(0, self.n_psg), r.randint(0, 15)))
            add("ssg", lambda: stream.db(0xFF, 0x05, *[r.choice([0, 0, 8, 9, 0xA, 0xB, 0xC, 0xD, 0xE, 0xF]) for _ in range(4)]))
        if kind == "PSG":
            # EC steps the envelope position back, so a tie after it could
            # read before the envelope (undefined input); see switch().
            add("vol", lambda: self.switch(stream, 0xEC, s8(r.randint(-2, 2))))
            add("psgenv", lambda: self.switch(stream, 0xF5, r.randint(0, self.n_psg)))
            add("psgenv", lambda: self.switch(stream, 0xEF, r.randint(0, self.n_psg)))
            if ch == 2:
                add("noise", lambda: stream.db(0xF3, r.choice([0, 0xE0, 0xE3, 0xE4, 0xE7, 0x05, 0x0F])))
        if kind != "DAC":
            add("ea", lambda: stream.db(0xEA, 0x81 + r.randrange(self.n_dac)))
        add("tempo", lambda: stream.db(0xFF, 0x00, r.choice([0, 32, 128, 146, 192, 220])) if c(0.15) else None)
        add("div", lambda: stream.db(0xFF, 0x04, r.randint(1, 2)) if c(0.1) else None)
        add("misc", lambda: stream.db(0xE9) if c(0.2) else None)
        add("misc", lambda: stream.db(0xFF, 0x07) if c(0.2) else None)
        if opts:
            r.choice(opts)()

    def switch(self, stream, *data):
        # A tie right after an envelope switch would carry the old position
        # into the new envelope, past its end (undefined input).
        stream.db(*data)
        self.no_tie = True

    def on(self, group):
        return group in self.o.groups

    # ------------------------------------------------------------------ units
    def unit(self, kind, stream, ch, started):
        r, c = self.r, self.chance
        self.no_tie = False
        while c(0.35):
            self.flag(kind, stream, ch)
        if kind != "DAC" and self.on("tie") and not self.no_tie and c(0.15):
            stream.db(0xE7)
        dur = lambda: r.choice([1, 2, 3, 4, 5, 6, 8, 12, 16]) if not c(0.03) else r.randint(17, 0x7F)
        if kind == "DAC":
            note = 0x80 if c(0.25) else 0x81 + r.randrange(self.n_dac)
        elif kind == "FM":
            note = 0x80 if c(0.15) else r.randint(0x99, 0xC9)
        else:
            note = 0x80 if c(0.15) else r.randint(0x8D, 0xC5)
        if started and c(0.12):
            stream.db(dur())  # bare duration
        elif started and c(0.2):
            stream.db(note)  # reuse the saved duration
        else:
            stream.db(note, dur())

    def body(self, kind, stream, ch, n, depth=0):
        for i in range(n):
            if depth < 2 and self.on("loops") and self.chance(0.06):
                idx = self.loop_idx % 8
                self.loop_idx += 1
                lab = f"L{len(stream.labels)}_{self.r.random()}"
                stream.label(lab)
                self.body(kind, stream, ch, self.r.randint(1, 4), depth + 1)
                stream.db(0xF7, idx, self.r.randint(2, 3))
                stream.ptr(lab)
            elif depth < 1 and self.on("calls") and self.chance(0.04):
                lab = f"S{len(self.subs)}"
                self.subs.append((lab, kind, ch))
                stream.db(0xF8)
                stream.ptr(lab)
            else:
                self.unit(kind, stream, ch, True)

    def track(self, kind, ch, lab):
        s, r = self.song, self.r
        s.label(lab)
        if kind == "FM":
            s.db(0xEF, r.randrange(self.n_voices))
            if self.chance(0.5):
                s.db(0xE4, r.randint(0x50, 0x7F))
        self.unit(kind, s, ch, False)
        loop = lab + "_loop"
        s.label(loop)
        self.body(kind, s, ch, r.randint(10, 40))
        if self.chance(0.75):
            s.db(0xF6)
            s.ptr(loop)
        else:
            s.db(0xF2)

    def build(self):
        s, r = self.song, self.r
        fm_n = r.randint(1, 5) if self.on("fm") else 0
        psg_n = r.randint(0, 3) if self.on("psg") else 0
        div = 1 if not self.chance(0.1) else r.randint(2, 3)
        tempo = r.choice([0, 0, 64, 128, 146, 192, 200])
        fm = [("T_DAC", 0, 0)] + [(f"T_FM{i}", s8(r.randint(-12, 12)), r.randint(0, 0x18)) for i in range(fm_n)]
        psg = [(f"T_PSG{i}", s8(r.randint(-12, 12)), r.randint(0, 6), 0, r.randint(0, self.n_psg)) for i in range(psg_n)]
        header(s, "VOICES", fm, psg, div, tempo)
        if self.on("dac"):
            self.track("DAC", 0, "T_DAC")
        else:
            s.label("T_DAC")
            s.db(0xF2)
        for i in range(fm_n):
            self.track("FM", i, f"T_FM{i}")
        for i in range(psg_n):
            self.track("PSG", i, f"T_PSG{i}")
        done = 0
        while done < len(self.subs):
            lab, kind, ch = self.subs[done]
            done += 1
            s.label(lab)
            self.body(kind, s, ch, r.randint(1, 5), depth=1)
            s.db(0xF9)
        s.label("VOICES")
        for _ in range(self.n_voices):
            s.db(r.randint(0, 0x3F))
            s.db([r.randint(0, 0x7F) for _ in range(4)])
            s.db([r.randint(0, 0xFF) & 0xDF for _ in range(4)])
            s.db([r.randint(0, 0x9F) for _ in range(4)])
            s.db([r.randint(0, 0x1F) for _ in range(4)])
            s.db([r.randint(0, 0xFF) for _ in range(4)])
            s.db([r.randint(0, 0x30) | (0x80 if self.chance(0.5) else 0) for _ in range(4)])
        psg_envs = {i + 1: self.psg_env() for i in range(self.n_psg)}
        mod_envs = {i + 1: self.mod_env() for i in range(self.n_mod)}
        dac = [(bytes(r.randint(0, 255) for _ in range(r.randint(40, 900))), r.choice([1, 4, 8, 12, 20]))
               for _ in range(self.n_dac)]
        return s.resolve(), psg_envs, mod_envs, dac

    def psg_env(self):
        r = self.r
        # Sums of 20h and more reach other PSG registers (handled); with noise
        # on they can become bare data bytes whose target depends on the last
        # latched register, which differs once redundant writes are skipped.
        top = 0x10 if self.on("noise") else 0x1F
        body = [r.randint(0, 15) if not self.chance(0.1) else r.randint(16, top) for _ in range(r.randint(1, 12))]
        if self.chance(0.15):
            body.insert(r.randint(0, len(body)), 0x84)
            body.insert(body.index(0x84) + 1, r.randint(0, 5))
        end = r.choice(["80", "81", "83", "82"])
        if end == "82":
            return bytes(body + [0x82, r.randrange(len(body))])
        return bytes(body + [int(end, 16)])

    def mod_env(self):
        r = self.r
        body = [s8(r.randint(-4, 4)) for _ in range(r.randint(1, 10))]
        if self.chance(0.2):
            body = [0x84, r.randint(1, 3)] + body
        end = r.choice(["80", "81", "83", "82"])
        if end == "82":
            return bytes(body + [0x82, r.randrange(len(body))])
        return bytes(body + [int(end, 16)])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", default="0:20")
    ap.add_argument("--frames", type=int, default=1200)
    ap.add_argument("--keep")
    ap.add_argument("--groups", default="all",
                    help="comma list of: " + ",".join(GROUPS) + " (default all but div)")
    ap.add_argument("--zsim-arg", action="append", default=[])
    ap.add_argument("--pal", action="store_true", help="run PAL and compare by music update")
    args = ap.parse_args()
    diffcheck.PAL = args.pal
    args.groups = set(GROUPS) - {"div"} if args.groups == "all" else set(args.groups.split(","))
    a, b = map(int, args.seeds.split(":"))
    bad = []
    with tempfile.TemporaryDirectory(prefix="fuzz-") as tmp:
        work = pathlib.Path(args.keep or tmp)
        work.mkdir(parents=True, exist_ok=True)
        zsim = diffcheck.build_zsim(work)
        for seed in range(a, b):
            bank, psg, mod, dac = Gen(seed, args).build()
            case = diffcheck.Case(f"fuzz{seed}", bank, psg, mod, dac, args.frames)
            # Keep one case on disk at a time unless we want the traces.
            with (nullcontext(work) if args.keep else tempfile.TemporaryDirectory(dir=tmp)) as out:
                if not diffcheck.check(case, pathlib.Path(out), zsim, args.zsim_arg):
                    bad.append(seed)
    print(f"{b - a - len(bad)}/{b - a} passed" + (f"; failing seeds {bad}" if bad else ""))
    return 1 if bad else 0


if __name__ == "__main__":
    raise SystemExit(main())
