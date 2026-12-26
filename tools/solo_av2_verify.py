#!/usr/bin/env python3
"""Solo GPU AV2 verification: conformance on both GPUs, quality against AV1 Phase 11, speed and latency.

  python tools/solo_av2_verify.py                    every section, then comparison.json
  python tools/solo_av2_verify.py edges tools        only those sections
  python tools/solo_av2_verify.py merge              combine finished sections

Needs build/solo_av2, build/dav2d/tools/dav2d and FFmpeg with libvmaf. Timing sections (speed0,
speed1, pipe) need an otherwise idle machine; the rest may run side by side.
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
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import pattern
from solo_common import save, sha
from solo_phase9 import bd_rate

EXE = ".exe" if os.name == "nt" else ""
ENCODER = ROOT / f"build/solo_av2{EXE}"
DECODER = ROOT / f"build/dav2d/tools/dav2d{EXE}"
OUT = ROOT / "results/solo-av2-phase1"
PHASE11 = ROOT / "results/solo-phase11/comparison.json"
GPU = {0: "rtx", 1: "radeon"}
CLIPS = ("captureB", "captureA")
RATES = (4000, 6000, 8000, 12000)
QUANTIZERS = (110, 126, 142, 158)
METRICS = ("vmaf", "psnr_y", "ssim")
# Whole and partial superblocks in both directions, odd cell counts and portrait.
GEOMETRIES = ((64, 64), (16, 16), (66, 50), (192, 104), (200, 136), (320, 180), (426, 240), (640, 360),
              (854, 480), (1080, 1920), (1280, 720), (1366, 768), (1920, 1080), (1920, 1088))
SEQUENCE_HEADER, TEMPORAL_DELIMITER, CLOSED_LOOP_KEY, TILE_GROUP = 1, 2, 4, 7


def expect(ok, text):
    print(("  ok    " if ok else "  FAIL  ") + text, flush=True)
    if not ok:
        raise SystemExit(1)


def run(cmd, **kw):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, errors="replace", **kw)
    if r.returncode:
        raise RuntimeError(f"failed ({r.returncode}): {cmd}\n{r.stdout[-1500:]}\n{r.stderr[-1500:]}")
    return r


def encode(yuv, obu, w, h, frames, gpu, *extra):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SOLO_")}
    return run([ENCODER, yuv, obu, w, h, frames, "--gpu", gpu, *extra], env=env)


def leb128(data, at):
    value = shift = 0
    while True:
        byte = data[at]
        at += 1
        value |= (byte & 127) << shift
        if byte < 128:
            return value, at
        shift += 7


def units(data):
    """Splits a Section 5 stream into [(type, bytes)] and checks that the sizes add up."""
    at, out = 0, []
    while at < len(data):
        size, at = leb128(data, at)
        if not size or at + size > len(data):
            raise ValueError("bad OBU size")
        out.append((data[at] >> 2 & 31, size))
        at += size
    return out


def structure(path, frames):
    """Every temporal unit: delimiter, sequence header in front of key frames, one frame."""
    kinds, keys = [k for k, _ in units(path.read_bytes())], 0
    at = 0
    for _ in range(frames):
        key = kinds[at + 1] == SEQUENCE_HEADER
        want = [TEMPORAL_DELIMITER, SEQUENCE_HEADER, CLOSED_LOOP_KEY] if key else [TEMPORAL_DELIMITER, TILE_GROUP]
        if kinds[at:at + len(want)] != want:
            raise ValueError(f"unexpected OBU order at {at}: {kinds[at:at + 4]}")
        at += len(want)
        keys += key
    if at != len(kinds):
        raise ValueError("trailing OBUs")
    return keys


def decode(obu, yuv):
    """Strict reference decode. Anything on stderr besides the progress line counts as an error."""
    r = run([DECODER, "--strict", 1, "--quiet", "-i", obu, "-o", yuv])
    if r.stderr.strip():
        raise RuntimeError(f"dav2d: {r.stderr[-800:]}")


def proof(work, yuv, w, h, frames, gpu, *extra, validate=True):
    """Encodes with the validation layer; GPU reconstruction = strict decode. Returns (stream hash, keys)."""
    work.mkdir(parents=True, exist_ok=True)
    obu, recon, dec = work / "s.obu", work / "recon.yuv", work / "dec.yuv"
    r = encode(yuv, obu, w, h, frames, gpu, "--recon", recon, "--quiet", *(["--validate"] if validate else []), *extra)
    if r.stderr.strip():
        raise RuntimeError(r.stderr[-800:])
    keys = structure(obu, frames)
    decode(obu, dec)
    if recon.stat().st_size != w * h * 3 // 2 * frames or sha(recon) != sha(dec):
        raise RuntimeError(f"{w}x{h} gpu {gpu} {extra}: reconstruction differs from dav2d")
    out = sha(obu), keys, sha(dec), obu.stat().st_size
    shutil.rmtree(work)
    return out


def scaled_clip(path, w, h, parts):
    """Frames of the captures scaled to w x h, joined: a scene cut between the parts."""
    with path.open("wb") as f:
        for clip, start, count in parts:
            r = subprocess.run(["ffmpeg", "-v", "error", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", "1920x1080",
                                "-framerate", "60", "-ss", f"{start / 60:.6f}", "-i", str(ROOT / f"build/real/{clip}.yuv"),
                                "-frames:v", str(count), "-vf", f"scale={w}:{h}:flags=area", "-f", "rawvideo",
                                "-pix_fmt", "yuv420p", "-"], capture_output=True, check=True)
            f.write(r.stdout)


def matrix(label, cases):
    """cases: {name: (yuv, w, h, frames, extra)}. Both GPUs, validated, bit exact and identical."""
    def job(case):
        name, dev = case
        yuv, w, h, frames, extra = cases[name]
        return proof(OUT / f"tmp-{label}-{name}-{dev}", yuv, w, h, frames, dev, *extra)
    with futures.ThreadPoolExecutor(4) as pool:
        rows = dict(zip([(n, d) for n in cases for d in GPU], pool.map(job, [(n, d) for n in cases for d in GPU])))
    out = {}
    for name, (_, w, h, frames, extra) in cases.items():
        (a, keys, pixels, size), b = rows[name, 0], rows[name, 1]
        expect(a == b[0], f"{label} {name}: {w}x{h} {' '.join(map(str, extra))} RTX = Radeon, recon = dav2d, {keys} key, {a[:12]}")
        out[name] = {"size": [w, h], "frames": frames, "options": " ".join(map(str, extra)), "bytes": size, "key_frames": keys,
                     "obu_sha256": a, "yuv_sha256": pixels, "gpus": list(GPU.values()), "validation_messages": 0}
    return out


def edges():
    """Geometries x fixed quantizer and target rate. Frame 11 of 18 is a scene cut."""
    work = OUT / "tmp-edges-input"
    work.mkdir(parents=True, exist_ok=True)
    cases = {}
    for k, (w, h) in enumerate(GEOMETRIES):
        yuv = work / f"{w}x{h}.yuv"
        scaled_clip(yuv, w, h, (("captureB", 60 + k, 11), ("captureA", 200 + k, 7)))
        cases[f"{w}x{h}-q"] = (yuv, w, h, 18, ("--q", 60 + k * 12))
        cases[f"{w}x{h}-kbps"] = (yuv, w, h, 18, ("--kbps", max(60, w * h * 60 * 8 // 125000), "--gop", 9 + k % 3 * 6))
    out = matrix("edges", cases)
    shutil.rmtree(work)
    expect(any(v["key_frames"] == 2 and "--q" in v["options"] for v in out.values()), "a scene cut became a key frame")
    return out


def tools():
    """Quantizer range, in-loop filters, GOP lengths, tile grids and a long GOP."""
    work = OUT / "tmp-tools-input"
    work.mkdir(parents=True, exist_ok=True)
    small, wide = work / "small.yuv", work / "wide.yuv"
    scaled_clip(small, 320, 180, (("captureA", 100, 8), ("captureB", 300, 4)))
    scaled_clip(wide, 1280, 720, (("captureA", 400, 6),))
    cases = {f"q{q}": (small, 320, 180, 12, ("--q", q)) for q in (1, 8, 25, 49, 90, 91, 140, 141, 190, 191, 230, 255)}
    cases.update({f"filters{t}": (small, 320, 180, 12, ("--q", 170, "--tools", t)) for t in range(8)})
    cases.update({f"gop{g}": (small, 320, 180, 12, ("--kbps", 700, "--gop", g)) for g in (1, 2, 5)})
    long = work / "long.yuv"
    scaled_clip(long, 192, 104, (("captureB", 0, 300), ("captureA", 0, 300)))
    cases["long"] = (long, 192, 104, 600, ("--kbps", 300, "--gop", 1000))   # order hints wrap after 256
    cases.update({f"tiles{t}": (wide, 1280, 720, 6, ("--q", 120, "--tiles", t)) for t in ("1x1", "2x2", "8x1", "1x8", "4x4", "8x8")})
    out = matrix("tools", cases)
    shutil.rmtree(work)
    return out


def score(obu, yuv, work, frames, w=1920, h=1080):
    """Metrics of the dav2d output, not of the encoder's own reconstruction."""
    dec = work / "dec.yuv"
    decode(obu, dec)
    raw = ["-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", f"{w}x{h}", "-framerate", "60", "-i"]
    log = "vmaf.json"
    run(["ffmpeg", "-v", "error", *raw, dec.resolve(), *raw, yuv.resolve(), "-lavfi",
         "[0:v][1:v]libvmaf=shortest=1:model=version=vmaf_v0.6.1:feature=name=psnr|name=float_ssim:"
         f"log_fmt=json:log_path={log}:n_threads=8", "-frames:v", frames, "-f", "null", "-"], cwd=work)
    v = json.loads((work / log).read_text(encoding="utf-8"))
    if len(v["frames"]) != frames:
        raise RuntimeError("VMAF frame count")
    pooled = v["pooled_metrics"]
    row = {"mbps": round(obu.stat().st_size * 480 / frames / 1e6, 6), "obu": sha(obu)}
    for name, key in (("vmaf", "vmaf"), ("psnr_y", "psnr_y"), ("ssim", "float_ssim"), ("psnr_cb", "psnr_cb"), ("psnr_cr", "psnr_cr")):
        row[name] = round(pooled[key]["mean"], 6)
    return row


def curves(label, clips, frames, mode, points):
    def job(case):
        clip, value = case
        work = OUT / f"tmp-{label}-{clip}-{value}"
        work.mkdir(parents=True, exist_ok=True)
        encode(clips[clip], work / "s.obu", 1920, 1080, frames, 0, f"--{mode}", value, "--quiet")
        row = score(work / "s.obu", clips[clip], work, frames)
        shutil.rmtree(work)
        print(f"  {clip:9s} {mode} {value:5d}: {row['mbps']:7.3f} Mbps VMAF={row['vmaf']:7.3f} Y={row['psnr_y']:6.3f} "
              f"SSIM={row['ssim']:.6f}", flush=True)
        return row
    cases = [(c, v) for c in clips for v in points]
    with futures.ThreadPoolExecutor(4) as pool:
        rows = dict(zip(cases, pool.map(job, cases)))
    return {c: {str(v): rows[c, v] for v in points} for c in clips}


def compare(points, references):
    """BD-rate of the AV2 curves against {clip: {encoder: {rate: row}}}; negative means fewer bits."""
    out = {}
    for clip, rows in points.items():
        for name, ref in references[clip].items():
            bd = {m: bd_rate([(v["mbps"], v[m]) for v in ref.values()], [(v["mbps"], v[m]) for v in rows.values()]) for m in METRICS}
            out.setdefault(f"vs_{name}", {})[clip] = bd
            print(f"  BD-rate {clip} vs {name}: " + " / ".join(
                f"{m} n/a" if v["percent"] is None else f"{m} {v['percent']:+.2f}%" for m, v in bd.items()), flush=True)
    return out


def quality():
    """The published Phase 11 clips, frames, rates and metrics."""
    clips = {c: ROOT / f"build/real/{c}.yuv" for c in CLIPS}
    old = json.loads(PHASE11.read_text(encoding="utf-8"))
    refs = {c: {"av1_phase11": old["quality"][c], "svt_av1_p11": old["references"][c]["svt"]} for c in CLIPS}
    points = curves("quality", clips, 180, "kbps", RATES)
    return {"frames": 180, "points": points, "bd": compare(points, refs), "fixed_q": curves("fixed", clips, 180, "q", QUANTIZERS)}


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


def generated():
    """Synthetic clips of pattern.py: exact translation with overlays, noise, a scene cut and a rotating zoom."""
    work = OUT / "tmp-generated-input"
    work.mkdir(parents=True, exist_ok=True)
    names = ("pattern", "motion", "zoom")
    with futures.ProcessPoolExecutor(3) as pool:
        clips = dict(zip(names, pool.map(make_clip, [work] * 3, names)))
    old = json.loads(PHASE11.read_text(encoding="utf-8"))["unseen"]
    for c, path in clips.items():
        expect(sha(path)[:16] == old["inputs"][c], f"{c} is the clip Phase 11 was scored on")
    points = curves("generated", clips, 120, "kbps", RATES)
    out = {"frames": 120, "points": points, "bd": compare(points, {c: {"av1_phase11": old["points"][c]["p11"]} for c in names})}
    shutil.rmtree(work)
    return out


def hd_clip(work, clip, h):
    if h == 1080:
        return ROOT / f"build/real/{clip}.yuv"
    path = work / f"{clip}{h}.yuv"
    if not path.exists():
        work.mkdir(parents=True, exist_ok=True)
        run(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", "1920x1080", "-framerate", "60",
             "-i", ROOT / f"build/real/{clip}.yuv", "-frames:v", 600, "-vf", f"scale={h * 16 // 9}:{h}:flags=lanczos",
             "-f", "rawvideo", "-pix_fmt", "yuv420p", path])
    return path


def speed(dev):
    """Five-run medians, two frames in flight and one."""
    out, work = {}, OUT / f"tmp-speed{dev}"
    work.mkdir(parents=True, exist_ok=True)
    sizes = ((1080, 8000, 180),) if dev == 0 else ((720, 5000, 121), (1080, 8000, 61))
    for h, kbps, frames in sizes:
        for clip in CLIPS:
            yuv, w = hd_clip(work, clip, h), h * 16 // 9
            for mode, extra in (("two_in_flight", ()), ("low_latency", ("--low-latency",))):
                runs = []
                for _ in range(5):
                    r = encode(yuv, work / "s.obu", w, h, frames, dev, "--kbps", kbps, *extra)
                    runs.append([float(x) for x in re.search(r"([\d.]+) fps.*p50 ([\d.]+) p99 ([\d.]+)", r.stderr).groups()])
                fps, p50, p99 = (statistics.median(x[i] for x in runs) for i in range(3))
                row = {"fps": fps, "fps_runs": [x[0] for x in runs], "p50_ms": p50, "p99_ms": p99, "frames": frames, "kbps": kbps}
                if mode == "two_in_flight":
                    r = encode(yuv, work / "s.obu", w, h, frames, dev, "--kbps", kbps, "--profile")
                    row["stages_ms"] = {k: float(v) for k, v in re.findall(r"^  (\w+) +([\d.]+) ms$", r.stderr, re.M)}
                    # Key frames alone, since one of them hides among 120 frames.
                    r = encode(yuv, work / "s.obu", w, h, 1, dev, "--kbps", kbps, "--profile")
                    row["key_stages_ms"] = {k: float(v) for k, v in re.findall(r"^  (\w+) +([\d.]+) ms$", r.stderr, re.M)}
                out[f"{GPU[dev]}_{h}p_{clip}_{mode}"] = row
                print(f"  {GPU[dev]} {h}p {clip} {mode}: {fps:.1f} fps {row['fps_runs']} p50 {p50} p99 {p99} ms", flush=True)
    shutil.rmtree(work)
    return out


def read_unit(stream):
    """One temporal unit from a pipe: it ends with its single frame OBU."""
    total = 0
    while True:
        head = b""
        while not head or head[-1] >= 128:
            head += stream.read(1)
        size, _ = leb128(head, 0)
        body = stream.read(size)
        total += len(head) + size
        if body[0] >> 2 & 31 in (CLOSED_LOOP_KEY, TILE_GROUP):
            return total


def pipe():
    """Raw frames sent at a fixed rate through OS pipes; latency from the scheduled send to the complete unit.

    The small GPU cannot keep 60 Hz at 720p, where the queue grows without bound, so it also runs at 30 Hz."""
    out, work = {}, OUT / "tmp-pipe"
    for dev, h, kbps, hz in ((0, 1080, 8000, 60), (1, 720, 5000, 60), (1, 720, 5000, 30)):
        frames = 600 if hz == 60 else 360
        for clip in CLIPS:
            yuv, w = hd_clip(work, clip, h), h * 16 // 9
            size, times = w * h * 3 // 2, []
            with yuv.open("rb") as f:
                pictures = memoryview(f.read(size * 120))
            proc = subprocess.Popen([str(ENCODER), "-", "-", str(w), str(h), str(frames), "--gpu", str(dev), "--kbps", str(kbps), "--fps", str(hz),
                                     "--low-latency", "--quiet"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=1 << 20)

            def receive():
                for _ in range(frames):
                    read_unit(proc.stdout)
                    times.append(time.perf_counter())
            reader = threading.Thread(target=receive)
            reader.start()
            sent = []
            # The first frame waits for the device and the pipelines.
            proc.stdin.write(pictures[:size])
            proc.stdin.flush()
            while not times:
                time.sleep(0.005)
            start = time.perf_counter() + 0.1
            for i in range(1, frames):
                due = start + (i - 1) / hz
                while (rest := due - time.perf_counter()) > 0:
                    time.sleep(rest if rest > 0.002 else 0)
                sent.append(due)
                k = i % 120
                proc.stdin.write(pictures[k * size:(k + 1) * size])
                proc.stdin.flush()
            reader.join()
            proc.stdin.close()
            expect(proc.wait() == 0, f"pipe {GPU[dev]} {clip} finished")
            ms = sorted(1000 * (b - a) for a, b in zip(sent, times[1:]))
            row = {"frames": len(ms), "late": sum(m > 1000 / hz for m in ms), "p50_ms": round(ms[len(ms) // 2], 3),
                   "p99_ms": round(ms[int(len(ms) * 0.99)], 3), "max_ms": round(ms[-1], 3)}
            out[f"{GPU[dev]}_{h}p{hz}_{clip}"] = row
            print(f"  pipe {GPU[dev]} {h}p {hz} Hz {clip}: {row}", flush=True)
    shutil.rmtree(work, ignore_errors=True)
    return out


def standalone():
    """The committed snapshots alone rebuild the same shader and tables, in a tree without deps/."""
    tree = OUT / "tmp-clone"
    shutil.rmtree(tree, ignore_errors=True)
    for folder, names in (("src", "solo_av2*"), ("tools", "solo_av2*")):
        (tree / folder).mkdir(parents=True)
        for f in (ROOT / folder).glob(names):
            shutil.copy2(f, tree / folder / f.name)
    text = run([sys.executable, tree / "tools/solo_av2_tables.py"]).stdout
    expect("from snapshots" in text and "spirv-val passed" in text, "rebuilt from snapshots, spirv-val passed")
    out = {}
    for name in ("solo_av2.spv", "av2_tables.bin"):
        a, b = sha(ROOT / "build" / name), sha(tree / "build" / name)
        expect(a == b, f"{name} is identical {a[:16]}")
        out[name] = a
    shutil.rmtree(tree)
    return out


SECTIONS = {"standalone": standalone, "edges": edges, "tools": tools, "quality": quality, "generated": generated,
            "speed0": lambda: speed(0), "speed1": lambda: speed(1), "pipe": pipe}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("sections", nargs="*", help=", ".join([*SECTIONS, "merge"]))
    args = parser.parse_args()
    os.chdir(ROOT)
    OUT.mkdir(parents=True, exist_ok=True)
    for name in args.sections or [*SECTIONS, "merge"]:
        print(f"=== {name} ===", flush=True)
        if name != "merge":
            save(OUT / f"part-{name}.json", SECTIONS[name]())
            continue
        parts = {n: json.loads((OUT / f"part-{n}.json").read_text(encoding="utf-8")) for n in SECTIONS}
        old = json.loads(PHASE11.read_text(encoding="utf-8"))
        speeds = {**parts.pop("speed0"), **parts.pop("speed1")}
        save(OUT / "comparison.json", {
            "encoder": "Solo GPU AV2 Phase AV2-1", **parts, "speed": speeds,
            "av1_phase11": {"flags": old["flags"], "quality": old["quality"], "speed": {
                k: {m: v[m] for m in ("fps", "p50_ms", "p99_ms")} for k, v in old["speed"].items() if k.endswith("_p11")},
                "pipe": {k: v for k, v in old["pipe"].items() if k.endswith("_p11")}}})
        for n in SECTIONS:
            (OUT / f"part-{n}.json").unlink()


if __name__ == "__main__":
    main()
