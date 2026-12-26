#!/usr/bin/env python3
"""Phase 11 (SOLO_FLAGS=8356593575) verification: regression, equality of all execution paths,
boundaries, 4-point BD-rate on tuned and unseen clips, speed and 60 Hz pipe latency.

  python tools/solo_phase11.py --baseline DIR       every section, then comparison.json
  python tools/solo_phase11.py edges quality        only those sections
  python tools/solo_phase11.py merge                combine finished sections

--baseline DIR names a checkout whose build/ holds the Phase 10 release. The regression of the
oldest flags and the before/after speed comparison need it.
Timing sections (speed0, speed1, pipe) need an otherwise idle machine; the rest may run side by side.
"""
import argparse
import concurrent.futures as futures
import json
import os
import pathlib
import re
import shutil
import statistics
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import pattern
import solo_phase10 as base
from solo_common import evaluate, save, sha
from solo_phase9 import bd_rate
from solo_phase10 import CLIPS, GPU, P7B, P8A, P8B, P9, P10, RATES, clean_env, clip_path, encode, expect, per_gpu, run

OUT = ROOT / "results" / "solo-phase11"
P11 = (1 << 32) | P10
SVT = ROOT / "build/A/bin/SvtAv1EncApp.exe"
UNSEEN = ("motion", "pattern", "zoom")
METRICS = ("vmaf", "psnr_y", "ssim")


def published(phase, clip):
    data = json.loads((ROOT / f"results/solo-phase{phase}/comparison.json").read_text(encoding="utf-8"))
    return data["quality"][clip]


def regression():
    """Every older flag keeps its published bytes, or those of the previous release."""
    p8b = json.loads((ROOT / "results/solo-phase8b/comparison.json").read_text(encoding="utf-8"))

    def job(dev):
        out, work = {}, OUT / f"tmp-reg{dev}"
        for clip in CLIPS:
            for flags in (P7B, P8A, P8B, P9, P10):
                want = (p8b["regression"][f"{clip}/{flags}/dev{dev}"]["sha"] if flags in (P7B, P8A) else
                        published({P8B: "8b", P9: "9", P10: "10"}[flags], clip)["8000"]["ivf"])[:16]
                got = sha(encode(work, clip_path(clip, 1080), 1920, 1080, 180, dev, 8000, flags)[3])[:16]
                expect(got == want, f"{clip}/{flags}/{GPU[dev]} published {got}")
                out[f"{clip}/{flags}/{GPU[dev]}"] = {"reference": "published, 180 frames at 8 Mbps", "sha": got, "match": True}
            for flags in (0, 423, 951, 1447, P7B, P8A, P8B, P9, P10) if base.BASELINE else ():
                args = (work, clip_path(clip, 1080), 1920, 1080, 48, dev, 0, flags)
                want, got = [sha(encode(*args, baseline=b)[3])[:16] for b in (True, False)]
                expect(got == want, f"{clip}/{flags}/{GPU[dev]} baseline {got}")
                out[f"{clip}/{flags}/{GPU[dev]}/fixed-q"] = {"reference": "Phase 10 build, 48 frames", "sha": got, "match": True}
        shutil.rmtree(work)
        return out
    return per_gpu(job)


def acceleration():
    """Accelerated and scalar shaders, both range coders, one or two frames in flight and both GPUs agree."""
    layers = {"VK_INSTANCE_LAYERS": "VK_LAYER_KHRONOS_validation",
              "VK_LAYER_ENABLES": "VK_VALIDATION_FEATURE_ENABLE_SYNCHRONIZATION_VALIDATION_EXT"}
    cases = {"auto": {}, "scalar": {"SOLO_DP4A": 0}, "dp4a": {"SOLO_DP4A": 1},
             "one_in_flight": {"SOLO_INFLIGHT": 1}, "scalar_coder": {"SOLO_RANGE_COOP": 0}}

    def job(dev):
        out, work = {}, OUT / f"tmp-acc{dev}"
        for h, kbps in ((1080, 8000), (720, 5000)):
            for clip in CLIPS:
                shas, active = {}, {}
                for name, env in cases.items():
                    _, _, err, ivf = encode(work, clip_path(clip, h), h * 16 // 9, h, 130, dev, kbps, P11, **env)
                    shas[name] = sha(ivf)[:16]
                    active[name] = re.search(r"dp4a=\d", err).group(0)
                expect(len(set(shas.values())) == 1 and active["scalar"] == "dp4a=0" and active["dp4a"] == "dp4a=1",
                       f"{clip}/{h}p/{GPU[dev]} {shas['auto']}")
                out[f"{clip}/{h}p/{GPU[dev]}"] = {"sha": shas["auto"], "cases": list(cases), "match": True}
        # The traced boundary suite never has two frames in flight, so validate them here.
        for name, env in (("validation", {}), ("validation_scalar", cases["scalar"])):
            _, _, err, ivf = encode(work, clip_path("captureB", 720), 1280, 720, 20, dev, 5000, P11, **layers, **env)
            bad = [s for s in ("SYNC-HAZARD", "VUID-", "Validation Error") if s in err]
            expect(not bad, f"{name}/{GPU[dev]} {sha(ivf)[:16]} {bad}")
            out[f"{name}/{GPU[dev]}"] = {"sha": sha(ivf)[:16], "messages": 0}
        shutil.rmtree(work)
        return out
    out = per_gpu(job)
    for key in [k for k in out if k.endswith("/rtx")]:
        expect(out[key]["sha"] == out[key[:-3] + "radeon"]["sha"], f"{key[:-4]} RTX = Radeon")
    return out


def edges():
    """10 geometries x fixed Q and 8 Mbps x 2 GPUs: validation layer, GPU recon = libdav1d = libaom.

    Phase 11 omits tools up to 720 rows, so three tall geometries cover the full set."""
    def job(case):
        kbps, tall = case
        folder = OUT / f"tmp-edges{kbps}{'-tall' * tall}"
        shutil.rmtree(folder, ignore_errors=True)
        run([sys.executable, ROOT / "tools/check_solo_edges.py", "--devices", 0, 1,
             "--flags", P11, "--kbps", kbps, "--out", folder, *(["--heights", 728, 1080, 1088] if tall else [])])
        proof = json.loads((folder / "boundary.json").read_text(encoding="utf-8"))
        shutil.rmtree(folder)
        count = 6 if tall else 20
        expect(len(proof) == count, f"boundary kbps={kbps} tall={tall} {len(proof)}/{count}")
        return {f"{kbps}{'-tall' * tall}": len(proof)}
    with futures.ThreadPoolExecutor(2) as pool:
        parts = list(pool.map(job, ((0, False), (8000, False), (0, True), (8000, True))))
    return {k: v for part in parts for k, v in part.items()}


def score(ivf, yuv, work, frames, h=1080):
    ev = evaluate(ivf, yuv, work, frames, h * 16 // 9, h)
    row = {"mbps": round((ivf.stat().st_size - 32 - 12 * frames) * 480 / frames / 1e6, 6), "ivf": sha(ivf)}
    for name, key in (("vmaf", "vmaf"), ("psnr_y", "psnr_y"), ("ssim", "float_ssim"), ("psnr_cb", "psnr_cb"), ("psnr_cr", "psnr_cr")):
        if key in ev:
            row[name] = round(ev[key]["mean"], 6)
    return row


def svt(work, yuv, frames, kbps):
    """SVT-AV1 preset 11, real-time low delay, single-pass CBR: the settings of compare_solo.py."""
    ivf = work / "svt.ivf"
    run([SVT, "-i", yuv, "-w", 1920, "-h", 1080, "-n", frames, "-b", ivf, "--fps-num", 60, "--fps-denom", 1,
         "--preset", 11, "--rtc", 1, "--pred-struct", 1, "--keyint", 120, "--irefresh-type", 2,
         "--hierarchical-levels", 2, "--enable-tf", 0, "--lookahead", 0, "--tune", 1, "--rc", 2,
         "--tbr", kbps, "--color-primaries", 1, "--transfer-characteristics", 1, "--matrix-coefficients", 1, "--progress", 0])
    return ivf


def curves(label, clips, frames, encoders, h=1080, rates=RATES):
    """Four rates per clip and encoder. Returns {clip: {encoder: {rate: row}}}."""
    def job(case):
        clip, name, kbps = case
        work = OUT / f"tmp-{label}-{clip}-{name}-{kbps}"
        work.mkdir(parents=True, exist_ok=True)
        yuv = clips[clip]
        ivf = svt(work, yuv, frames, kbps) if name == "svt" else \
            encode(work, yuv, h * 16 // 9, h, frames, 0, kbps, encoders[name], warmup=4)[3]
        row = score(ivf, yuv, work, frames, h)
        shutil.rmtree(work)
        print(f"  {clip:9s} {name:4s} {kbps:5d}k: {row['mbps']:6.3f} Mbps VMAF={row['vmaf']:7.3f} "
              f"Y={row['psnr_y']:6.3f} SSIM={row['ssim']:.6f}", flush=True)
        return row
    cases = [(c, n, k) for c in clips for n in encoders for k in rates]
    with futures.ThreadPoolExecutor(4) as pool:
        rows = dict(zip(cases, pool.map(job, cases)))
    return {c: {n: {str(k): rows[c, n, k] for k in rates} for n in encoders} for c in clips}


def compare(points, name="p11"):
    out = {}
    for clip, rows in points.items():
        for ref in rows:
            if ref == name:
                continue
            bd = {m: bd_rate([(v["mbps"], v[m]) for v in rows[ref].values()],
                             [(v["mbps"], v[m]) for v in rows[name].values()]) for m in METRICS}
            out.setdefault(f"vs_{ref}", {})[clip] = bd
            print(f"  BD-rate {clip} vs {ref}: " + " / ".join(
                f"{m} n/a (curves do not overlap)" if v["percent"] is None else f"{m} {v['percent']:+.2f}%"
                for m, v in bd.items()), flush=True)
    return out


def quality():
    points = curves("q", {c: clip_path(c, 1080) for c in CLIPS}, 180, {"p11": P11, "p10": P10, "svt": None})
    for clip in CLIPS:
        expect(points[clip]["p10"]["8000"]["ivf"] == published("10", clip)["8000"]["ivf"], f"{clip} Phase 10 reference is the published stream")
    return {"points": points, "bd": compare(points)}


def quality720():
    """720p60 for small GPUs, where Phase 11 omits its costliest tools."""
    points = curves("q720", {c: clip_path(c, 720) for c in CLIPS}, 180, {"p11": P11, "p10": P10}, 720, (3000, 4000, 5000, 7000))
    return {"points": points, "bd": compare(points)}


def make_clip(work, name):
    path = work / f"{name}.yuv"
    if name == "pattern":
        pattern.generate(path, 1920, 1080, 120, raw_yuv=True)
    elif name == "zoom":
        pattern.zoom(path, 1920, 1080, 120)
    else:
        pattern.motion(work / "motion.y4m", 1920, 1080, 120, 8)
        run(["ffmpeg", "-v", "error", "-y", "-i", work / "motion.y4m", "-f", "rawvideo", "-pix_fmt", "yuv420p", path])
        (work / "motion.y4m").unlink()
    return path


def unseen():
    """Clips no parameter was fitted to, and the later part of both captures.

    They were scored now and then during development, so blind() holds the strict test."""
    work = OUT / "tmp-unseen"
    work.mkdir(parents=True, exist_ok=True)
    with futures.ProcessPoolExecutor(3) as pool:
        clips = dict(zip(UNSEEN, pool.map(make_clip, [work] * 3, UNSEEN)))
    for clip in CLIPS:
        clips[f"{clip}_late"] = work / f"{clip}_late.yuv"
        with clip_path(clip, 1080).open("rb") as f, clips[f"{clip}_late"].open("wb") as g:
            f.seek(420 * 1920 * 1080 * 3 // 2)
            for _ in range(120):
                g.write(f.read(1920 * 1080 * 3 // 2))
    digests = {c: sha(p)[:16] for c, p in clips.items()}
    points = curves("u", clips, 120, {"p11": P11, "p10": P10, "svt": None})
    shutil.rmtree(work)
    return {"inputs": digests, "points": points, "bd": compare(points)}


def blind():
    """Two generated clips first encoded after the design was frozen: a fractal zoom and grainy gradients."""
    work = OUT / "tmp-blind"
    work.mkdir(parents=True, exist_ok=True)
    source = {"fractal": "mandelbrot=size=1920x1080:rate=60",
              "grain": "gradients=size=1920x1080:rate=60:nb_colors=4:c0=0x203040:c1=0xd0a060:c2=0x408050:c3=0x802030:"
                       "x0=100:y0=100:x1=1800:y1=900:speed=0.03,format=yuv420p,noise=alls=10:allf=t:all_seed=5"}
    clips = {name: work / f"{name}.yuv" for name in source}
    for name, path in clips.items():
        run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", source[name], "-frames:v", 120,
             "-pix_fmt", "yuv420p", "-f", "rawvideo", path])
    digests = {c: sha(p)[:16] for c, p in clips.items()}
    points = curves("b", clips, 120, {"p11": P11, "p10": P10, "svt": None})
    shutil.rmtree(work)
    return {"inputs": digests, "points": points, "bd": compare(points)}


STAGES = (*base.STAGES, "route", "wide_tx", "inter_tx")


def speed(dev):
    """Interleaved 5-run medians, so that background load hits every build alike."""
    w, h, kbps = (1920, 1080, 8000) if dev == 0 else (1280, 720, 5000)
    builds = {"p11": (P11, {}), "p11_one_in_flight": (P11, {"SOLO_INFLIGHT": 1}), "p11_scalar": (P11, {"SOLO_DP4A": 0})}
    old = {"baseline": True} if base.BASELINE else {}
    builds.update({"p10": (P10, old), "p10_one_in_flight": (P10, {"SOLO_INFLIGHT": 1, **old})})
    out, work = {}, OUT / f"tmp-speed{dev}"
    for clip in CLIPS:
        yuv, runs = clip_path(clip, h), {name: [] for name in builds}
        for _ in range(5):
            for name, (flags, extra) in builds.items():
                fps, rows, _, _ = encode(work, yuv, w, h, 180, dev, kbps, flags, warmup=4, **extra)
                ms = sorted(float(r["ms"]) for r in rows)
                runs[name].append((fps, statistics.median(ms), ms[int(0.99 * len(ms))]))
        for name, (flags, extra) in builds.items():
            fps, p50, p99 = (statistics.median(r[i] for r in runs[name]) for i in range(3))
            row = {"fps": round(fps, 2), "fps_runs": [round(r[0], 1) for r in runs[name]],
                   "p50_ms": round(p50, 3), "p99_ms": round(p99, 3)}
            if name in ("p11", "p10"):
                prof = encode(work, yuv, w, h, 121, dev, kbps, flags, warmup=4, SOLO_PROFILE=2, **extra)[1]
                for kind, pick in (("profile_key_ms", True), ("profile_ms", False)):
                    q = [r for r in prof if (int(r["frame"]) % 120 == 0) == pick]
                    row[kind] = {k: round(statistics.mean(float(r[k]) for r in q), 3) for k in STAGES
                                 if k in q[0] and not (pick and k in STAGES[-3:])}
            out[f"{GPU[dev]}_{h}p_{clip}_{name}"] = row
            print(f"  {GPU[dev]} {h}p {clip} {name:18s}: {row['fps']:6.1f} fps {row['fps_runs']}", flush=True)
    shutil.rmtree(work)
    return out


def pipe():
    """600 frames at 60 Hz. The small GPU runs near its limit, where one run says little, so
    both builds alternate five times there and every late count is kept."""
    out = {}
    cases = [(0, c, P11) for c in CLIPS] + [(1, c, flags) for _ in range(5) for c in CLIPS for flags in (P11, P10)]
    for dev, clip, flags in cases:
        folder = OUT / "tmp-pipe"
        shutil.rmtree(folder, ignore_errors=True)
        h, kbps = (1080, 8000) if dev == 0 else (720, 5000)
        run([sys.executable, ROOT / "tools/pace_solo.py", "--clip", clip, "--height", h, "--device", dev,
             "--frames", 600, "--q", 160, "--zone", 56, "--kbps", kbps, "--flags", flags,
             "--mapped", "--warmup", 8, "--latency-only", "--out", folder], env=clean_env())
        meta = json.loads((folder / "pipe.json").read_text(encoding="utf-8"))
        d, r = meta["delivery"], meta["roundtrip"]
        row = {"late": d["over_one"], "p50_ms": d["p50_ms"], "p99_ms": d["p99_ms"], "max_ms": d["max_ms"],
               "roundtrip_p50_ms": r["p50_ms"], "roundtrip_p99_ms": r["p99_ms"], "roundtrip_max_ms": r["max_ms"]}
        key = f"{GPU[dev]}_{h}p_{clip}_{'p11' if flags == P11 else 'p10'}"
        out.setdefault(key, []).append(row)
        print(f"  pipe {key}: late {row['late']} p50 {row['p50_ms']:.2f} p99 {row['p99_ms']:.2f} max {row['max_ms']:.2f}", flush=True)
        shutil.rmtree(folder)
    return {key: {"frames": 600, "late": [r["late"] for r in rows],
                  **{m: round(statistics.median(r[m] for r in rows), 3) for m in rows[0] if m != "late"}}
            for key, rows in out.items()}


SECTIONS = {"regression": regression, "acceleration": acceleration, "edges": edges, "quality": quality, "quality720": quality720,
            "unseen": unseen, "blind": blind, "speed0": lambda: speed(0), "speed1": lambda: speed(1), "pipe": pipe}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("sections", nargs="*", help=", ".join([*SECTIONS, "merge"]))
    parser.add_argument("--baseline")
    args = parser.parse_args()
    if args.baseline:
        base.BASELINE = pathlib.Path(args.baseline).resolve()
    os.chdir(ROOT)
    OUT.mkdir(parents=True, exist_ok=True)
    for name in args.sections or [*SECTIONS, "merge"]:
        print(f"=== {name} ===", flush=True)
        if name != "merge":
            save(OUT / f"part-{name}.json", SECTIONS[name]())
            continue
        parts = {n: json.loads((OUT / f"part-{n}.json").read_text(encoding="utf-8")) for n in SECTIONS}
        save(OUT / "comparison.json", {
            "flags": P11, "regression": parts["regression"], "acceleration": parts["acceleration"], "edges": parts["edges"],
            "quality": {c: parts["quality"]["points"][c]["p11"] for c in CLIPS},
            "references": {c: {n: parts["quality"]["points"][c][n] for n in ("p10", "svt")} for c in CLIPS},
            "bd": parts["quality"]["bd"], "quality720": parts["quality720"], "unseen": parts["unseen"], "blind": parts["blind"],
            "speed": {**parts["speed0"], **parts["speed1"]}, "pipe": parts["pipe"]})
        for n in SECTIONS:
            (OUT / f"part-{n}.json").unlink()


if __name__ == "__main__":
    main()
