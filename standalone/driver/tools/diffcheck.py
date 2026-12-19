# SPDX-License-Identifier: MIT
"""Differential check of the Z80 driver against the spec oracle.

For each song: build a test ROM, run the driver in zsim, run the spec
oracle on the same song, build the canonical trace from zsim's write log
and compare. The driver skips register writes that would not change a
register, so frequency, pan, TL, SSG-EG and PSG writes are compared as
end-of-frame register states; key-ons, key-offs and DAC starts are
compared exactly.

NTSC runs number frames by V-blank. With --pal, writes are numbered by
music update (zsim marks each update counter increment), so the doubled
PAL V-blanks still line up with the oracle's update-indexed trace.

    python3 diffcheck.py [--frames N] [--pal] [--keep DIR] project.smps.json ...
"""

import argparse
import base64
import json
import pathlib
import subprocess
import sys
import tempfile
import zipfile

HERE = pathlib.Path(__file__).resolve().parent
DRIVER = HERE.parent / "build" / "opensmps.bin"
ORACLE = HERE.parent.parent / "spec" / "oracle.py"
sys.path.insert(0, str(HERE))
import smpsbuild  # noqa: E402

START = 8  # V-blank of the play command in zsim
PAL = False  # number frames by music update and run zsim with --pal


class Case:
    def __init__(self, name, bank, psg_envs=None, mod_envs=None, dac=None, frames=600):
        self.name = name
        self.bank = bytes(bank)
        self.psg_envs = psg_envs or {}  # slot -> bytes
        self.mod_envs = mod_envs or {}
        self.dac = dac or []  # list of (pcm bytes, rate), note 81h + index
        self.frames = frames

    @classmethod
    def from_project(cls, path, frames=None):
        d = json.loads(pathlib.Path(path).read_text())
        np_ = d["nativeProgram"]
        if np_.get("bankBase", 0) != 0 or np_.get("headerOffset", 0) != 0:
            raise SystemExit(f"{path}: only base-zero banks with the header at 0 are handled")
        bank = base64.b64decode(np_["bankBase64"])
        kinds = {e["id"]: e for e in d.get("envelopes", [])}
        psg, mod = {}, {}
        for b in np_.get("envelopeSlots", []):
            e = kinds[b["assetId"]]
            (mod if e["type"] == "MODULATION" else psg)[int(b["slot"])] = bytes(e["bytes"])
        if np_.get("dacSlots"):
            raise SystemExit(f"{path}: DAC slots in native projects are not handled here")
        return cls(pathlib.Path(path).stem, bank, psg, mod, [], frames or np_.get("previewFrames", 600))


def slots(envs):
    if not envs:
        return ()
    return [envs.get(i) for i in range(1, max(envs) + 1)]


def write_package(case, path):
    manifest = {"schemaVersion": 2 if case.dac else 1, "mode": "S3K", "bankBase": 0,
                "track": {"path": "track.bin"}, "envelopes": []}
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("track.bin", case.bank)
        for kind, envs, folder in (("PSG_VOLUME", case.psg_envs, "psg"), ("MODULATION", case.mod_envs, "mod")):
            for slot, raw in sorted(envs.items()):
                p = f"{folder}/{slot:03d}.bin"
                z.writestr(p, raw)
                manifest["envelopes"].append({"id": p, "kind": kind, "index": slot, "path": p})
        if case.dac:
            samples = []
            for i, (pcm, rate) in enumerate(case.dac):
                p = f"dac/{i:03d}.pcm"
                z.writestr(p, bytes(pcm))
                samples.append({"sampleId": i, "note": 0x81 + i, "rate": rate, "path": p})
            manifest["dac"] = {"baseCycles": 297, "samples": samples}
        z.writestr("manifest.json", json.dumps(manifest))


def run_driver(case, work, zsim, extra=()):
    rom, args = smpsbuild.build_rom(case.bank, bank=4, psg_envs=slots(case.psg_envs),
                                    mod_envs=slots(case.mod_envs), dac_samples=case.dac)
    rom_path = work / f"{case.name}.rom"
    rom_path.write_bytes(rom)
    vgm = work / f"{case.name}.vgm"
    log = work / f"{case.name}.log"
    cmd = [str(zsim), "--driver", str(DRIVER), "--rom", str(rom_path), "--frames", str(case.frames + START + 2),
           "--start", str(START), "--vgm", str(vgm), "--log", str(log), "--bank", str(args["bank"]),
           "--song", f"{args['song']:X}"]
    for k in ("psgenv", "modenv", "dac"):
        if k in args:
            cmd += [f"--{k}", f"{args[k]:X}"]
    if PAL:
        cmd.append("--pal")
    cmd += list(extra)
    (work / f"{case.name}.args").write_text(json.dumps(cmd))
    out = subprocess.run(cmd, capture_output=True, text=True)
    if out.returncode:
        raise RuntimeError(f"zsim failed: {out.stderr or out.stdout}")
    return vgm, out.stdout.strip()


def oracle(*args):
    out = subprocess.run([sys.executable, "-I", str(ORACLE), *map(str, args)], capture_output=True, text=True)
    if out.returncode:
        raise RuntimeError(f"oracle failed: {out.stderr}")
    return json.loads(out.stdout)


def log_trace(path, frames):
    """Canonical trace from zsim's write log. Writes before the play command
    (boot and preload) only set chip state; frame 0 is the play V-blank."""
    ev = {k: [] for k in ("fm_keyons", "fm_keyoffs", "fm_freq_writes", "fm_pan_writes", "fm_tl_writes",
                          "fm_ssgeg_writes", "psg_writes", "dac_triggers")}
    regs = [[0] * 256, [0] * 256]
    update = None
    for line in pathlib.Path(path).read_text().splitlines():
        if line.startswith("#"):
            continue
        f = line.split()
        if f[2] == "U":
            if int(f[0]) >= START:
                update = 0 if update is None else update + 1
            continue
        frame = int(f[0]) - START
        if PAL and frame >= 0:
            frame = update or 0
        live = 0 <= frame < frames
        if f[2] == "P":
            if live:
                ev["psg_writes"].append({"frame": frame, "val": int(f[3], 16)})
            continue
        port, reg, val = int(f[2][1]), int(f[3], 16), int(f[4], 16)
        regs[port][reg] = val
        if not live:
            continue
        ch = (reg & 3) + 4 * port
        if port == 0 and reg == 0x28:
            kc = val & 7
            p, c = (1, (kc & 3)) if kc & 4 else (0, kc)
            if val & 0xF0:
                ev["fm_keyons"].append({"frame": frame, "ch": kc, "freq": regs[p][0xA4 + c] << 8 | regs[p][0xA0 + c],
                                        "pan": regs[p][0xB4 + c],
                                        "tl": [regs[p][r + c] for r in (0x40, 0x48, 0x44, 0x4C)]})
            else:
                ev["fm_keyoffs"].append({"frame": frame, "ch": kc})
        elif port == 0 and reg == 0x2B and val & 0x80:
            ev["dac_triggers"].append({"frame": frame})
        elif reg < 0x30 or (reg & 3) == 3:
            continue
        elif 0xA0 <= reg < 0xA4:
            hi = regs[port][reg + 4]
            ev["fm_freq_writes"].append({"frame": frame, "ch": ch, "blk": (hi >> 3) & 7, "fnum": (hi & 7) << 8 | val})
        elif 0xB4 <= reg < 0xB8:
            ev["fm_pan_writes"].append({"frame": frame, "ch": ch, "pan": val})
        elif 0x40 <= reg < 0x50:
            ev["fm_tl_writes"].append({"frame": frame, "ch": ch, "reg": reg, "val": val})
        elif 0x90 <= reg < 0xA0:
            ev["fm_ssgeg_writes"].append({"frame": frame, "ch": ch, "reg": reg, "val": val})
        else:
            continue
    return ev


def boot_state(path):
    """FM registers and PSG registers as they stand when the play command arrives."""
    regs = [[0] * 256, [0] * 256]
    psg = []
    for line in pathlib.Path(path).read_text().splitlines():
        if line.startswith("#"):
            continue
        f = line.split()
        if int(f[0]) >= START:
            break
        if f[2] == "U":
            continue
        if f[2] == "P":
            psg.append(int(f[3], 16))
        else:
            regs[int(f[2][1])][int(f[3], 16)] = int(f[4], 16)
    base = {"freq": {}, "pan": {}, "tl": {}, "ssgeg": {}}
    for ch in (0, 1, 2, 4, 5, 6):
        p, c = ch >> 2, ch & 3
        hi = regs[p][0xA4 + c]
        base["freq"][ch] = ((hi >> 3) & 7, (hi & 7) << 8 | regs[p][0xA0 + c])
        base["pan"][ch] = regs[p][0xB4 + c]
        for r in (0x40, 0x44, 0x48, 0x4C):
            base["tl"][(ch, r + c)] = regs[p][r + c]
        for r in (0x90, 0x94, 0x98, 0x9C):
            base["ssgeg"][(ch, r + c)] = regs[p][r + c]
    base["psg"] = psg
    return base


def frame_states(items, key, value, base):
    """(frame, key, value) for every register whose end-of-frame value changed."""
    state, last, out = dict(base), dict(base), []
    by_frame = {}
    for it in items:
        by_frame.setdefault(it["frame"], []).append(it)
    for f in sorted(by_frame):
        for it in by_frame[f]:
            state[key(it)] = value(it)
        for k in sorted(state, key=repr):
            if state[k] != last.get(k):
                last[k] = state[k]
                out.append((f, k, state[k]))
    return out


def collapse(items, key, value):
    last, out = {}, []
    for it in items:
        k, v = key(it), value(it)
        if last.get(k) != v:
            last[k] = v
            out.append((it["frame"], k, v))
    return out


def psg_state(writes, frames, boot=()):
    """Register changes at the end of each frame; noise writes are kept (they reset the LFSR)."""
    regs = [0] * 8
    latched = 0
    out = []
    by_frame = {-1: list(boot)}
    for w in writes:
        by_frame.setdefault(w["frame"], []).append(w["val"])
    last = None
    for f in sorted(by_frame):
        if f >= frames:
            break
        for b in by_frame[f]:
            if b & 0x80:
                latched = (b >> 4) & 7
                if latched in (0, 2, 4):
                    regs[latched] = (regs[latched] & 0x3F0) | (b & 0x0F)
                else:
                    regs[latched] = b & 0x0F
                    if latched == 6:
                        out.append((f, "noise", b & 7))
            else:
                if latched in (0, 2, 4):
                    regs[latched] = (regs[latched] & 0x0F) | ((b & 0x3F) << 4)
                else:
                    regs[latched] = b & 0x0F
                    if latched == 6:
                        out.append((f, "noise", b & 7))
        if last is None:
            out = []
            last = list(regs)
            continue
        for r in range(8):
            if regs[r] != last[r] and r != 6:
                last[r] = regs[r]
                out.append((f, r, regs[r]))
    return out


def normalise(tr, frames, base):
    def lim(xs):
        return [x for x in xs if x["frame"] < frames]
    return {
        "keyon": [(x["frame"], x["ch"], x["freq"], x["pan"], tuple(x["tl"])) for x in lim(tr["fm_keyons"])],
        "keyoff": sorted((x["frame"], x["ch"]) for x in lim(tr["fm_keyoffs"])),
        "freq": frame_states(lim(tr["fm_freq_writes"]), lambda x: x["ch"], lambda x: (x["blk"], x["fnum"]), base["freq"]),
        "pan": frame_states(lim(tr["fm_pan_writes"]), lambda x: x["ch"], lambda x: x["pan"], base["pan"]),
        "tl": frame_states(lim(tr["fm_tl_writes"]), lambda x: (x["ch"], x["reg"]), lambda x: x["val"], base["tl"]),
        "ssgeg": frame_states(lim(tr["fm_ssgeg_writes"]), lambda x: (x["ch"], x["reg"]), lambda x: x["val"],
                              base["ssgeg"]),
        "psg": psg_state(tr["psg_writes"], frames, base["psg"]),
        "dac": [(x["frame"], x.get("note")) for x in lim(tr["dac_triggers"])],
    }


def compare(exp, act, limit=6):
    problems = []
    for k in exp:
        e, a = exp[k], act[k]
        if k == "dac":  # the VGM extractor reports frames only
            e = [f for f, _ in e]
            a = [f for f, _ in a]
        if e == a:
            continue
        n = next((i for i, (x, y) in enumerate(zip(e, a)) if x != y), min(len(e), len(a)))
        problems.append(f"  {k}: expected {len(e)} actual {len(a)}; first difference at #{n}:\n"
                        f"    expected {e[n:n + limit]}\n    actual   {a[n:n + limit]}")
    return problems


def check(case, work, zsim, extra=(), verbose=False):
    pkg = work / f"{case.name}.smps.zip"
    write_package(case, pkg)
    expected = oracle("simulate", pkg, "--frames", case.frames)
    vgm, status = run_driver(case, work, zsim, extra)
    log = work / f"{case.name}.log"
    base = boot_state(log)
    exp = normalise(expected, case.frames, base)
    act = normalise(log_trace(log, case.frames), case.frames, base)
    problems = compare(exp, act)
    counts = ", ".join(f"{k} {len(v)}" for k, v in exp.items() if v)
    print(f"{'FAIL' if problems else 'ok  '} {case.name}: {counts} | {status}")
    for p in problems:
        print(p)
    return not problems


def build_zsim(work):
    exe = work / "zsim"
    src = [HERE / "zsim.c", HERE / "z80.c"]
    if not exe.exists() or any(s.stat().st_mtime > exe.stat().st_mtime for s in src):
        subprocess.run(["gcc", "-O2", "-Wall", "-Wextra", "-o", str(exe), *map(str, src)], check=True)
    return exe


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("projects", nargs="*")
    ap.add_argument("--frames", type=int)
    ap.add_argument("--keep")
    ap.add_argument("--pal", action="store_true")
    args = ap.parse_args()
    global PAL
    PAL = args.pal
    with tempfile.TemporaryDirectory(prefix="diffcheck-") as tmp:
        work = pathlib.Path(args.keep or tmp)
        work.mkdir(parents=True, exist_ok=True)
        zsim = build_zsim(work)
        ok = all([check(Case.from_project(p, args.frames), work, zsim) for p in args.projects])
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
