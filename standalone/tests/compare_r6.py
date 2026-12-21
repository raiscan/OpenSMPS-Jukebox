# SPDX-License-Identifier: MIT
"""Generate a per-cell r6 vs r7 comparison appendix and documented overload probes."""

from argparse import ArgumentParser
from base64 import b64decode, b64encode
from contextlib import redirect_stdout
from dataclasses import replace
from io import StringIO
import json
from pathlib import Path
import re
from struct import unpack_from
import subprocess
import sys
from tempfile import TemporaryDirectory

from ..assemble import assemble, tools_dir
from ..dpcm import decode as dpcm_decode
from ..driver.tools.smpsbuild import Song as Bank, header
from ..image import cartridge, encode_samples, sample_banks
from ..music import prepare
from ..package import read_native
from . import conformance, pcm, stress
from .patch_changes import chord_project


def assemble_rev(rev, scratch):
    """Assemble standalone/driver/opensmps.asm at git revision `rev`."""
    asm = scratch / f"{rev}.asm"
    p_file = scratch / f"{rev}.p"
    out = scratch / f"{rev}.bin"
    root = Path(__file__).resolve().parents[2]
    src = subprocess.check_output(
        ["git", "-C", str(root), "show", f"{rev}:standalone/driver/opensmps.asm"]
    )
    asm.write_bytes(src)
    tools = tools_dir()
    subprocess.run(
        [tools / "asl", "-cpu", "z80", "-q", "-U", "-gnuerrors", "-o", p_file, asm],
        check=True,
    )
    subprocess.run([tools / "p2bin", "-p=0", p_file, out], check=True)
    return out.read_bytes()


def parse_trace_metrics(lines):
    m = {}
    for line in lines:
        x = re.search(r"Latest DAC start: clock (\d+) of (\d+), (\d+) late", line)
        if x:
            m["latest_start"] = int(x.group(1))
            m["budget"] = int(x.group(2))
            m["late"] = int(x.group(3))
        x = re.search(
            r"Longest gap per hit in Z80 clocks: median (\d+), p95 (\d+), worst (\d+)", line
        )
        if x:
            m["med_gap"] = int(x.group(1))
            m["p95_gap"] = int(x.group(2))
            m["worst_gap"] = int(x.group(3))
        x = re.search(r"median duration ([0-9.]+)x nominal", line)
        if x:
            m["med_dur"] = float(x.group(1))
            m["med_dur_err"] = round(abs(float(x.group(1)) - 1.0), 6)
    return m


def make_extra_ef_project(voice_offset=124):
    """Like combined, but FM1 loads one extra distinct EF per chord (IDs 124..127)."""
    source = Path(__file__).parent / "fixtures" / "groove-loop.native.smps.json"
    kit = read_native(source)
    voices = int.from_bytes(kit.data[:2], "little")
    bank = Bank()
    header(bank, "patches", [(i, 0, 0) for i in range(6)],
           [(i, 0, 0, 0, 1) for i in range(6, 9)], div=1, tempo=0)
    changes, ticks, chords = 5, 1, 24
    for lane in range(9):
        bank.label(lane)
        for i in range(chords):
            if lane == 0:
                bank.db(0x81 + i % 2, ticks)
            elif lane <= 5:
                if lane == 1:
                    bank.db(0xEF, voice_offset + (i + 2) % kit.voice_count)
                if not i or lane <= changes:
                    bank.db(0xEF, voice_offset + (i + lane) % kit.voice_count)
                bank.db(0xE4, 0x6A + i % 3,
                        0xE0, 0x80 if (lane + i) % 2 else 0x40, 0xED, 0x40,
                        0xE1, 0, 0xE8, 0, 0xFA)
                bank.db(0xB2 + lane + i % 7, ticks)
            else:
                if lane == 8:
                    bank.db(0xF3, 0xE7)
                pitch = 0x9C + lane + (i % 5)
                bank.db(0xE4, 0x78, 0xE1, 0, 0xE8, 0, 0xF5, 1, pitch, ticks)
        bank.db(0xF2)
    bank.label("patches")
    patches = bytearray(25 * voice_offset) + bytearray(kit.data[voices:voices + 25 * kit.voice_count])
    for voice in range(kit.voice_count):
        patches[25 * (voice_offset + voice) + 8] = 31 - voice
    bank.data.extend(patches)
    project = json.loads(source.read_bytes())
    project["name"] = "combined-extra-ef"
    project["ticksPerBeat"] = 24
    project["nativeProgram"].update(
        bankBase64=b64encode(bank.resolve()).decode(),
        localVoiceCount=kit.voice_count + voice_offset,
        previewFrames=ticks * chords + 16,
    )
    slot = next(s for s in project["nativeProgram"]["dacSlots"] if s["note"] == 0x82)
    sample = next(s for s in project["samples"] if s["id"] == slot["sampleId"])
    sample["rate"] = slot["rate"] = 1
    return project


def run_overload_probes(front, r6_drv, head_drv, traces, scratch):
    """Run documented overload probes beyond the supported workload (non-gating)."""
    rom = scratch / "ov.bin"
    proj = scratch / "ov.smps.json"
    rows = []

    def measure_one(label, song, wname, fade=None, fade_sweep=False):
        tr = traces[wname]
        entry_res = {"probe": label, "wait": wname}
        for col, drv, mode in (("r6_pcm", r6_drv, "off"), ("r7_pcm", head_drv, "off"), ("r7_dpcm", head_drv, "all")):
            enc = encode_samples([song], mode)
            locs, _ = sample_banks([song], dpcm=mode, encoded=enc)
            decoded = {raw: dpcm_decode(it.data) for raw, it in enc.items() if it.dpcm}
            rom.write_bytes(cartridge(front, drv, [song], autoplay=0, dpcm=mode, encoded=enc))
            music = prepare(song, passes=2)
            frames = min(65535, unpack_from(">H", music.score, 6)[0] + 5)
            _, _, _, drums, _ = conformance.reference(song, music, frames + 1)
            if fade_sweep:
                buf = StringIO()
                with redirect_stdout(buf):
                    errs = conformance.check(song, 1, locs, tr, rom, True, passes=2, fade_sweep=True)
                entry_res[col] = f"{errs} diffs across 12 fade frames"
            else:
                chips, _, _ = conformance.simulate(tr, rom, 1, frames, True, fade=fade)
                buf = StringIO()
                with redirect_stdout(buf):
                    conformance.check_pcm(song, locs, chips, drums, True, frames, decoded=decoded)
                m = parse_trace_metrics(buf.getvalue().splitlines())
                entry_res[col] = f"{m['latest_start']:,} ({m['late']} late)"
        rows.append(entry_res)

    # 1. Fade during combined (PAL, fade=1 and --fade-sweep)
    comb = next(c for c in stress.cases(True) if c.name == "combined")
    proj.write_text(json.dumps(comb.make()), encoding="utf-8")
    song_comb = read_native(proj)
    measure_one("`combined` PAL, fade at frame 1", song_comb, "def", fade=1)
    measure_one("`combined` PAL, fade at frame 1", song_comb, "w5", fade=1)
    measure_one("`combined` PAL, `--fade-sweep` (frames 1..12)", song_comb, "def", fade_sweep=True)

    comb_hi = next(c for c in stress.cases(True) if c.name == "combined-hi-voices")
    proj.write_text(json.dumps(comb_hi.make()), encoding="utf-8")
    song_hi = read_native(proj)
    measure_one("`combined-hi-voices` (`120..123`) PAL, fade at frame 1", song_hi, "w5", fade=1)

    # 2. Extra legal command on combined (voice_offset=64, extra=1)
    proj.write_text(json.dumps(chord_project(
        5, 1, 24, extra=1, moving_psg=True, vary_attack=True, fast_snare=True, voice_offset=64
    )), encoding="utf-8")
    song_ex = read_native(proj)
    measure_one("`combined` (`voice_offset=64, extra=1`, rates `0Ch/01h`) PAL", song_ex, "w5")
    song_ex01 = replace(song_ex, samples={**song_ex.samples, 0x81: replace(song_ex.samples[0x81], rate=1)})
    measure_one("`combined` (`voice_offset=64, extra=1`, rates `01h/01h`) PAL", song_ex01, "w5")

    # 3. Extra distinct EF per FM1 chord (IDs 124..127)
    proj.write_text(json.dumps(make_extra_ef_project(124)), encoding="utf-8")
    song_ef = read_native(proj)
    measure_one("`combined` + extra distinct `EF` on FM1 (IDs `124..127`) PAL", song_ef, "w5")

    return rows


def bwt(pairs):
    """Return (better, worse, tie, worst_delta_tuple) where smaller is better."""
    b = w = t = 0
    worst = None
    for key, va, vb in pairs:
        if vb < va:
            b += 1
        elif vb > va:
            w += 1
            d = vb - va
            if worst is None or d > worst[0]:
                worst = (d, key, va, vb)
        else:
            t += 1
    return b, w, t, worst


def generate_report(chips, r6_drv, head_drv, blastem=None, overloads_only=False):
    with TemporaryDirectory(prefix="opensmps-cmp-") as directory:
        scratch = Path(directory)
        front = assemble(False)
        traces = {}
        for wname, rw in (("w0", 0), ("def", None), ("w5", 5)):
            d = scratch / f"tr_{wname}"
            d.mkdir()
            traces[wname] = conformance.build_trace(chips, d, rom_wait=rw)

        overload_rows = run_overload_probes(front, r6_drv, head_drv, traces, scratch)
        if overloads_only:
            lines = [
                "## Documented overload probes (PAL, 71,364-clock frame budget)",
                "",
                "| Probe | Wait | r6 PCM | r7 PCM | r7 DPCM |",
                "| --- | --- | ---: | ---: | ---: |",
            ]
            wlabels = {"w0": "0", "def": "3,3,4", "w5": "5"}
            for r in overload_rows:
                lines.append(
                    f"| {r['probe']} | {wlabels[r['wait']]} | {r['r6_pcm']} | {r['r7_pcm']} | {r['r7_dpcm']} |"
                )
            return "\n".join(lines) + "\n"

        rom = scratch / "cmp.bin"
        proj = scratch / "cmp.smps.json"
        orig_pcm_cases = [c for c in stress.cases(True) if not c.dpcm and not c.voice_offset]

        # 1. All 126 PCM stress cells
        r6_cells, r7_cells = {}, {}
        for case in orig_pcm_cases:
            proj.write_text(json.dumps(case.make()), encoding="utf-8")
            song = read_native(proj)
            enc = encode_samples([song], "off")
            locs, _ = sample_banks([song], dpcm="off", encoded=enc)
            img_r6 = cartridge(front, r6_drv, [song], autoplay=0, dpcm="off", encoded=enc)
            img_r7 = cartridge(front, head_drv, [song], autoplay=0, dpcm="off", encoded=enc)
            for wname in ("w0", "def", "w5"):
                for pal in (False, True):
                    key = (case.name, "PAL" if pal else "NTSC", wname)
                    for store, img in ((r6_cells, img_r6), (r7_cells, img_r7)):
                        rom.write_bytes(img)
                        buf = StringIO()
                        with redirect_stdout(buf):
                            conformance.check(song, 1, locs, traces[wname], rom, pal, passes=2)
                        store[key] = parse_trace_metrics(buf.getvalue().splitlines())

        # 2. All 512 isolated tones (r6 PCM, r7 PCM, r7 DPCM)
        def run_512(drv, mode):
            all_songs = [pcm.probe(*stress.sine(r)) for r in range(256)]
            res = {}
            for off in range(0, 256, 32):
                songs = all_songs[off:off + 32]
                enc = encode_samples(songs, mode)
                locs, _ = sample_banks(songs, dpcm=mode, encoded=enc)
                dec = {raw: dpcm_decode(it.data) for raw, it in enc.items() if it.dpcm}
                rom.write_bytes(cartridge(front, drv, songs, dpcm=mode, encoded=enc))
                for pal in (False, True):
                    for entry, s in enumerate(songs, 1):
                        samp = s.samples[0x81]
                        chips_out, _, _ = conformance.simulate(traces["def"], rom, entry, 80, pal)
                        pcm.check(chips_out, samp, locs[samp.pcm], dec.get(samp.pcm))
                        ratio, rms = pcm.timing(chips_out.times, samp.rate)
                        gap = max(y - x for x, y in zip(chips_out.times, chips_out.times[1:]))
                        w20 = pcm.window_error(chips_out.times, samp.rate, pal) if samp.rate == 12 else None
                        res[(pal, samp.rate)] = (ratio, rms, gap, w20)
            return res

        t_r6 = run_512(r6_drv, "off")
        t_r7p = run_512(head_drv, "off")
        t_r7d = run_512(head_drv, "all")

        # 3. Optional BlastEm 44 PCM runs
        blast_r6, blast_r7 = {}, {}
        if blastem is not None:
            hdir, rdir = scratch / "blast_r7", scratch / "blast_r6"
            hdir.mkdir()
            rdir.mkdir()
            for case in orig_pcm_cases:
                proj.write_text(json.dumps(case.make()), encoding="utf-8")
                song = read_native(proj)
                enc = encode_samples([song], "off")
                (hdir / f"{case.name}.bin").write_bytes(
                    cartridge(front, head_drv, [song], autoplay=0, dpcm="off", encoded=enc)
                )
                (rdir / f"{case.name}.bin").write_bytes(
                    cartridge(front, r6_drv, [song], autoplay=0, dpcm="off", encoded=enc)
                )
                for pal in (False, True):
                    reg = "PAL" if pal else "NTSC"
                    for store, bdir in ((blast_r6, rdir), (blast_r7, hdir)):
                        cmd = [sys.executable, "-m", "standalone.tests.ports",
                               str(blastem), str(bdir / f"{case.name}.bin"), "--frames", "420"]
                        if pal:
                            cmd.append("--pal")
                        lines = subprocess.check_output(cmd).splitlines()
                        store[(case.name, reg)] = stress.measure(
                            case, (map(int, l.split()) for l in lines), pal
                        )

        # Build Markdown appendix
        wlabels = {"w0": "0", "def": "3,3,4", "w5": "5"}
        out = [
            "<!-- SPDX-License-Identifier: MIT -->",
            "# Per-Cell r6 vs r7 Comparison Appendix",
            "",
            "Generated by `python3 -m standalone.tests.compare_r6` comparing the r6",
            "baseline (`a5f81ce`) against the current r7 driver across every common",
            "stress cell, all 512 isolated tones (PCM and DPCM), BlastEm PCM runs,",
            "and documented overload probes.",
            "",
            "## 1. Documented overload probes (PAL, 71,364-clock frame budget)",
            "",
            "| Probe | Wait | r6 PCM | r7 PCM | r7 DPCM |",
            "| --- | --- | ---: | ---: | ---: |",
        ]
        for r in overload_rows:
            out.append(
                f"| {r['probe']} | {wlabels[r['wait']]} | {r['r6_pcm']} | {r['r7_pcm']} | {r['r7_dpcm']} |"
            )

        out.extend(["", "## 2. Per-metric better / worse / tie summary", "",
                    "| Metric | Cells | Better | Worse | Tie | Worst worse delta |",
                    "| --- | ---: | ---: | ---: | ---: | --- |"])

        for metric, label in (
            ("latest_start", "Stress PCM — latest DAC start"),
            ("med_gap", "Stress PCM — median within-hit gap"),
            ("p95_gap", "Stress PCM — p95 within-hit gap"),
            ("worst_gap", "Stress PCM — worst within-hit gap"),
            ("med_dur_err", "Stress PCM — median hit duration error"),
        ):
            pairs = [
                (k, r6_cells[k][metric], r7_cells[k][metric])
                for k in sorted(r6_cells)
                if metric in r6_cells[k] and metric in r7_cells[k]
            ]
            b, w, t, wd = bwt(pairs)
            wstr = f"{wd[1][0]} {wd[1][1]} w={wlabels[wd[1][2]]}: {wd[2]}→{wd[3]}" if wd else "—"
            out.append(f"| {label} | {len(pairs)} | {b} | {w} | {t} | {wstr} |")

        for label, cur in (("Isolated 512 PCM", t_r7p), ("Isolated 512 DPCM vs r6 PCM", t_r7d)):
            for idx, mname, fn in (
                (1, "RMS (unrounded)", lambda v: v[1]),
                (1, "RMS (rounded)", lambda v: round(v[1])),
                (0, "duration error", lambda v: abs(v[0] - 1.0)),
                (2, "max gap", lambda v: v[2]),
            ):
                pairs = [(k, fn(t_r6[k]), fn(cur[k])) for k in sorted(t_r6)]
                b, w, t, wd = bwt(pairs)
                if wd:
                    p, r = wd[1]
                    tv = "PAL" if p else "NTSC"
                    if mname == "duration error":
                        wstr = f"{tv} `{r:02X}h`: {wd[2]:.5f}→{wd[3]:.5f}"
                    elif mname == "RMS (unrounded)":
                        wstr = f"{tv} `{r:02X}h`: {wd[2]:.1f}→{wd[3]:.1f}"
                    else:
                        wstr = f"{tv} `{r:02X}h`: {wd[2]}→{wd[3]}"
                else:
                    wstr = "—"
                out.append(f"| {label} — {mname} | 512 | {b} | {w} | {t} | {wstr} |")

        if blast_r6:
            for metric, label in (
                ("peak_abs_drift", "BlastEm 44 PCM — `peak_abs_drift`"),
                ("worst_chord_span", "BlastEm 44 PCM — `worst_chord_span`"),
                ("tone_max_t", "BlastEm 4 PCM tones — `tone_max_t`"),
                ("tone_duration", "BlastEm 4 PCM tones — `|tone_duration - 1|`"),
            ):
                fn = (lambda v: round(abs(v - 1.0), 5)) if metric == "tone_duration" else (lambda v: v)
                pairs = [
                    (k, fn(blast_r6[k][metric]), fn(blast_r7[k][metric]))
                    for k in sorted(blast_r6)
                    if metric in blast_r6[k] and metric in blast_r7[k]
                ]
                b, w, t, wd = bwt(pairs)
                if wd:
                    if metric == "tone_duration":
                        k = wd[1]
                        wstr = f"{k[0]} {k[1]}: {blast_r6[k][metric]}→{blast_r7[k][metric]}"
                    else:
                        wstr = f"{wd[1][0]} {wd[1][1]}: {wd[2]}→{wd[3]}"
                else:
                    wstr = "—"
                out.append(f"| {label} | {len(pairs)} | {b} | {w} | {t} | {wstr} |")

        # Aggregate tone stats
        mean_r6 = sum(v[1] for v in t_r6.values()) / 512
        mean_p = sum(v[1] for v in t_r7p.values()) / 512
        mean_d = sum(v[1] for v in t_r7d.values()) / 512
        max_r6 = max(v[1] for v in t_r6.values())
        max_p = max(v[1] for v in t_r7p.values())
        max_d = max(v[1] for v in t_r7d.values())
        mgap_r6 = sum(v[2] for v in t_r6.values()) / 512
        mgap_p = sum(v[2] for v in t_r7p.values()) / 512
        mgap_d = sum(v[2] for v in t_r7d.values()) / 512
        wgap_r6_k, wgap_r6 = max(((k, v[2]) for k, v in t_r6.items()), key=lambda x: x[1])
        wgap_p_k, wgap_p = max(((k, v[2]) for k, v in t_r7p.items()), key=lambda x: x[1])
        wgap_d_k, wgap_d = max(((k, v[2]) for k, v in t_r7d.items()), key=lambda x: x[1])
        min_dp, max_dp = min(v[0] for v in t_r7p.values()), max(v[0] for v in t_r7p.values())
        min_dd, max_dd = min(v[0] for v in t_r7d.values()), max(v[0] for v in t_r7d.values())
        def _rk(k):
            return f"{'PAL' if k[0] else 'NTSC'} `{k[1]:02X}h`"
        out.extend([
            "",
            f"- Isolated 512 PCM duration range: `{min_dp:.4f}×–{max_dp:.4f}×` "
            f"(mean RMS `{mean_r6:.2f} → {mean_p:.2f}`, max RMS `{max_r6:.1f} → {max_p:.1f}`, "
            f"mean max-gap `{mgap_r6:.2f} → {mgap_p:.2f}`, "
            f"overall max gap `{wgap_r6}` at {_rk(wgap_r6_k)} → `{wgap_p}` at {_rk(wgap_p_k)}, "
            f"rate `0Ch` w20 NTSC `{t_r6[(False, 12)][3]:.2%} → {t_r7p[(False, 12)][3]:.2%}`, "
            f"PAL `{t_r6[(True, 12)][3]:.2%} → {t_r7p[(True, 12)][3]:.2%}`).",
            f"- Isolated 512 DPCM duration range: `{min_dd:.4f}×–{max_dd:.4f}×` "
            f"(mean RMS `{mean_d:.2f}`, max RMS `{max_d:.1f}`, "
            f"mean max-gap `{mgap_d:.2f}` vs r6 PCM `{mgap_r6:.2f}`, "
            f"overall max gap `{wgap_d}` at {_rk(wgap_d_k)}, "
            f"rate `0Ch` w20 NTSC `{t_r7d[(False, 12)][3]:.2%}`, PAL `{t_r7d[(True, 12)][3]:.2%}`).",
        ])

        # 3. Full 126-cell stress table
        out.extend([
            "",
            "## 3. Stress sweep — all 126 PCM cells (r6 → r7)",
            "",
            "| Case | Region | Wait | Latest start | Med gap | p95 gap | Worst gap | Med dur |",
            "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |",
        ])
        for case in orig_pcm_cases:
            if not case.drums and not case.tone:
                continue
            for pal in (False, True):
                reg = "PAL" if pal else "NTSC"
                for wname in ("w0", "def", "w5"):
                    a, b = r6_cells[(case.name, reg, wname)], r7_cells[(case.name, reg, wname)]
                    md = f"{a['med_dur']:.3f}→{b['med_dur']:.3f}" if "med_dur" in a else "—"
                    out.append(
                        f"| `{case.name}` | {reg} | {wlabels[wname]} | "
                        f"{a['latest_start']}→{b['latest_start']} | "
                        f"{a['med_gap']}→{b['med_gap']} | "
                        f"{a['p95_gap']}→{b['p95_gap']} | "
                        f"{a['worst_gap']}→{b['worst_gap']} | {md} |"
                    )

        # 4. Full BlastEm 44-run table
        if blast_r6:
            out.extend([
                "",
                "## 4. BlastEm — all 44 original PCM runs (r6 → r7)",
                "",
                "| Case | Region | `peak_abs_drift` | `worst_chord_span` | `tone_max_t` | `tone_duration` |",
                "| --- | --- | ---: | ---: | ---: | ---: |",
            ])
            for case in orig_pcm_cases:
                for pal in (False, True):
                    reg = "PAL" if pal else "NTSC"
                    a, b = blast_r6[(case.name, reg)], blast_r7[(case.name, reg)]
                    tm = f"{a['tone_max_t']}→{b['tone_max_t']}" if "tone_max_t" in a else "—"
                    td = f"{a['tone_duration']}→{b['tone_duration']}" if "tone_duration" in a else "—"
                    out.append(
                        f"| `{case.name}` | {reg} | "
                        f"{a['peak_abs_drift']}→{b['peak_abs_drift']} | "
                        f"{a['worst_chord_span']}→{b['worst_chord_span']} | {tm} | {td} |"
                    )

        # 5. Full 512 isolated tones table
        out.extend([
            "",
            "## 5. Isolated 512 tones — every rate and region (r6 PCM / r7 PCM / r7 DPCM)",
            "",
            "| Region | Rate | Duration (r6 / r7P / r7D) | RMS (r6 / r7P / r7D) | Max gap (r6 / r7P / r7D) |",
            "| --- | --- | ---: | ---: | ---: |",
        ])
        for pal in (False, True):
            reg = "PAL" if pal else "NTSC"
            for r in range(256):
                a, p_, d_ = t_r6[(pal, r)], t_r7p[(pal, r)], t_r7d[(pal, r)]
                out.append(
                    f"| {reg} | `{r:02X}h` | "
                    f"{a[0]:.4f} / {p_[0]:.4f} / {d_[0]:.4f} | "
                    f"{a[1]:.1f} / {p_[1]:.1f} / {d_[1]:.1f} | "
                    f"{a[2]} / {p_[2]} / {d_[2]} |"
                )

        return "\n".join(out) + "\n"


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--chips", type=Path, required=True, help="Directory containing z80.h")
    parser.add_argument("--r6-driver", type=Path, help="Prebuilt r6 opensmps.bin (default: assemble --r6-rev)")
    parser.add_argument("--r6-rev", default="a5f81ce", help="Git revision for r6 baseline (default: a5f81ce)")
    parser.add_argument("--blastem", type=Path, help="Instrumented BlastEm libretro core for 44-run PCM table")
    parser.add_argument("--out", type=Path, help="Write Markdown appendix to this file (default: stdout)")
    parser.add_argument("--overloads-only", action="store_true", help="Run only the documented overload probes")
    args = parser.parse_args()
    with TemporaryDirectory(prefix="opensmps-r6-") as d:
        r6_drv = args.r6_driver.read_bytes() if args.r6_driver else assemble_rev(args.r6_rev, Path(d))
    head_drv = assemble()
    report = generate_report(args.chips, r6_drv, head_drv, args.blastem, args.overloads_only)
    if args.out:
        args.out.write_text(report, encoding="utf-8")
        print(f"Wrote {args.out} ({len(report.splitlines())} lines)")
    else:
        print(report, end="")


if __name__ == "__main__":
    main()
