#!/usr/bin/env python3
"""AV2-4 measurements. Reuse the AV2-3 proof and metric implementations without overwriting its results."""
import argparse
import json
import os
from pathlib import Path
import re
import statistics
import tempfile

import solo_av2_verify as v

OUT = v.ROOT / "results/solo-av2-phase4"
BASE = v.ROOT / "results/solo-av2-phase3/comparison.json"


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def quality():
    old = {2: read(v.PHASE2), 3: read(BASE)}
    results = {}
    with tempfile.TemporaryDirectory(dir=OUT) as tmp:
        work = Path(tmp)
        for group in ("quality", "generated", "blind"):
            clips = {}
            frames = old[3][group]["frames"]
            for c in old[3][group]["points"]:
                if group == "quality":
                    path = v.ROOT / f"build/real/{c}.yuv"
                elif group == "generated":
                    path = v.make_clip(work, c)
                    v.expect(v.sha(path)[:16] == read(v.PHASE11)["unseen"]["inputs"][c], c)
                else:
                    path = work / f"{c}.yuv"
                    v.run(["ffmpeg", "-v", "error", "-filter_threads", 1, "-f", "lavfi", "-i",
                           old[3][group]["sources"][c], "-frames:v", frames, "-threads", 1, "-f", "rawvideo", path])
                    v.expect(v.sha(path) == old[3][group]["inputs"][c], c)
                clips[c] = path
            points = v.curves("av24", clips, frames, "kbps", v.RATES)
            refs = {}
            for c in clips:
                refs[c] = {}
                for phase, data in old.items():
                    name = f"av2_phase{phase}"
                    curve = data[group]["points"][c]
                    refs[c][name] = curve[name] if group == "blind" else curve
            results[group] = dict(frames=frames, points=points, bd=v.compare(points, refs),
                                  inputs={c: v.sha(path) for c, path in clips.items()})
    return results


def holdout(phase2, phase3):
    """Additional clips first measured after freezing the AV2-4 settings."""
    sources = {
        "fractal2": "mandelbrot=size=1920x1080:rate=60:start_x=-0.745:start_y=0.113:end_pts=180,format=yuv420p",
        "grain2": "testsrc2=size=1920x1080:rate=60,hue=h=45,noise=alls=16:allf=t+u:all_seed=412809,format=yuv420p",
    }
    with tempfile.TemporaryDirectory(dir=OUT) as tmp:
        clips = {}
        for name, source in sources.items():
            clips[name] = Path(tmp) / f"{name}.yuv"
            v.run(["ffmpeg", "-v", "error", "-filter_threads", 1, "-f", "lavfi", "-i", source,
                   "-frames:v", 120, "-threads", 1, "-f", "rawvideo", clips[name]])
        current = v.ENCODER
        curves = {}
        try:
            for label, binary in (("av2_phase2", phase2), ("av2_phase3", phase3), ("av2_phase4", current)):
                v.ENCODER = binary
                curves[label] = v.curves(label, clips, 120, "kbps", v.RATES)
        finally:
            v.ENCODER = current
        points = curves.pop("av2_phase4")
        refs = {c: {label: rows[c] for label, rows in curves.items()} for c in clips}
        return dict(frames=120, sources=sources, inputs={c: v.sha(path) for c, path in clips.items()},
                    points=points, references=refs, bd=v.compare(points, refs))


def timeline(stream):
    """Check the queued decoder and CPU replay at and around a closed key."""
    ff = v.ROOT / f"build/av2-player/ffmpeg{v.EXE}"
    rows = {}
    with tempfile.TemporaryDirectory(dir=OUT) as tmp:
        for mode in ("cpu", "gpu", 1, 119, 120, 121, 599):
            env = {k: val for k, val in os.environ.items() if not k.startswith("SOLO_")}
            env["SOLO_AV2_DEC_CACHE"] = str(Path(tmp) / "timeline.cache")
            if isinstance(mode, int):
                env["SOLO_AV2_FORCE_FALLBACK"] = str(mode)
            elif mode == "gpu":
                env["SOLO_AV2_REQUIRE_GPU"] = "1"
            codec = "libdav2d" if mode == "cpu" else "anygpu_solo_av2_dec"
            run = v.run([ff, "-hide_banner", "-debug_ts", "-nostats", "-threads", 4,
                         "-vcodec", codec, "-i", stream, "-fps_mode", "passthrough",
                         "-c:v", "rawvideo", "-f", "md5", "-"], env=env)
            stamps = re.findall(r"decoder -> pts:(\S+).*? duration:(\S+).*? keyframe:(\d+) .*?time_base:(\S+)", run.stderr)
            v.expect(len(stamps) == 600 and ("falling back to libdav2d" in run.stderr) == isinstance(mode, int),
                     f"600 frames, expected decoder path {mode}")
            if mode == "cpu":
                reference = stamps, run.stdout
            v.expect((stamps, run.stdout) == reference and run.stdout.startswith("MD5="),
                     f"PTS, duration, key flags, time base and decoded MD5 match {mode}")
            rows[str(mode)] = run.stdout.strip()
    return dict(input_sha256=v.sha(stream), frames=len(stamps), outputs=rows,
                keys=[i for i, stamp in enumerate(stamps) if stamp[2] == "1"])


def speed():
    results = {}
    with tempfile.TemporaryDirectory(dir=OUT) as tmp:
        work = Path(tmp)
        for gpu, h, rate, tools, frames, repeats in [(0, 1080, 8000, 191, 180, 3), (1, 720, 5000, 197, 121, 5)]:
            w = h * 16 // 9
            obu = work / "s.obu"
            opts = ["--kbps", rate, "--tools", tools, "--cache", work / f"{gpu}.cache"]
            if gpu == 0:
                opts.extend(["--tiles", "16x8"])
            for clip in v.CLIPS:
                yuv = v.hd_clip(work, clip, h)
                runs = []
                for _ in range(repeats):
                    r = v.encode(yuv, obu, w, h, frames, gpu, *opts)
                    runs.append(float(re.search(r"([\d.]+) fps", r.stderr)[1]))
                row = dict(fps_runs=runs, fps=statistics.median(runs), decoded=v.score(obu, yuv, work, frames, w, h),
                           frames=frames, kbps=rate, tools=tools, tile_request="auto" if gpu else "16x8")
                for field, count in (("stages_ms", frames), ("key_stages_ms", 1)):
                    r = v.encode(yuv, obu, w, h, count, gpu, *opts, "--profile")
                    row[field] = {k: float(ms) for k, ms in re.findall(r"^  (\w+) +([\d.]+) ms$", r.stderr, re.M)}
                    if count == frames:
                        v.expect(v.sha(obu) == row["decoded"]["obu"], "profile matches pipelined encoder")
                if gpu == 0 and clip == "captureB":
                    # The AV2-3 per-stage table used automatic tiles even though
                    # the throughput table used a 16x8 request.
                    r = v.encode(yuv, obu, w, h, frames, gpu, "--kbps", rate, "--tools", tools,
                                 "--cache", work / "auto.cache", "--profile")
                    row["auto_stages_ms"] = {
                        k: float(ms) for k, ms in re.findall(r"^  (\w+) +([\d.]+) ms$", r.stderr, re.M)}
                    quality_file = OUT / "part-quality.json"
                    if quality_file.exists():
                        v.expect(v.sha(obu) == read(quality_file)["quality"]["points"][clip][str(rate)]["obu"],
                                 "automatic tile profile matches the quality curve")
                key = f"{v.GPU[gpu]}_{h}p_{clip}"
                print(key, runs, flush=True)
                results[key] = row
    return results


def paired(phase3):
    """Interleave old and new encoders to separate code changes from host load."""
    old, new = read(BASE), read(OUT / "part-speed.json")
    current = v.ENCODER
    results = {}
    with tempfile.TemporaryDirectory(dir=OUT) as tmp:
        work = Path(tmp)
        try:
            for gpu, h, rate, tools, frames in [(0, 1080, 8000, 191, 180), (1, 720, 5000, 197, 121)]:
                for clip in v.CLIPS:
                    src, dst = v.hd_clip(work, clip, h), work / "paired.obu"
                    key = f"{v.GPU[gpu]}_{h}p_{clip}"
                    ref = (old["speed"][key + "_two_in_flight"]["decoded"] if gpu else
                           old["rtx_1080p_16x8"]["191_" + clip])
                    rows = {"av2_phase3": dict(fps=[], obu=ref["obu"]),
                            "av2_phase4": dict(fps=[], obu=new[key]["decoded"]["obu"])}
                    for trial in range(6):
                        for j in (trial % 2, 1 - trial % 2):
                            v.ENCODER = (phase3, current)[j]
                            row = rows[f"av2_phase{j + 3}"]
                            opts = ["--kbps", rate, "--tools", tools, "--cache", work / f"{gpu}_{j}.cache"]
                            if gpu == 0:
                                opts.extend(["--tiles", "16x8"])
                            if trial == 0:
                                opts.append("--profile")
                            r = v.encode(src, dst, h * 16 // 9, h, frames, gpu, *opts)
                            if v.sha(dst) != row["obu"]:
                                raise RuntimeError(f"unexpected paired output for {key}, AV2-{j + 3}")
                            if trial:
                                row["fps"].append(float(re.search(r"([\d.]+) fps", r.stderr)[1]))
                            else:
                                row["profile_ms"] = {k: float(ms) for k, ms in re.findall(
                                    r"^  (\w+) +([\d.]+) ms$", r.stderr, re.M)}
                    for row in rows.values():
                        row["median"] = statistics.median(row["fps"])
                    results[key] = rows
                    print(key, [r["median"] for r in rows.values()], flush=True)
        finally:
            v.ENCODER = current
    return results


def deadline():
    return v.pipe(True, configurations=[(0, 1080, 8000, 60, 191, "16x8", 100),
                                        (1, 720, 5000, 60, 197, "16x8", 100),
                                        (1, 720, 5000, 60, 197, "16x8", 50),
                                        (1, 720, 5000, 30, 197, "16x8", 50)])


SECTIONS = {"standalone": v.standalone, "edges": v.edges, "tools": v.tools,
            "quality": quality, "speed": speed, "pipe": deadline}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sections", nargs="*", help=", ".join([*SECTIONS, "paired", "holdout", "timeline", "merge"]))
    parser.add_argument("--stream", type=Path, help="600-frame playback OBU for timeline checks")
    parser.add_argument("--phase2", type=Path, help="AV2-2 encoder executable for holdout")
    parser.add_argument("--phase3", type=Path, help="AV2-3 encoder executable for paired or holdout")
    args = parser.parse_args()
    os.chdir(v.ROOT)
    v.OUT = OUT
    OUT.mkdir(parents=True, exist_ok=True)
    for name in args.sections or [*SECTIONS, "merge"]:
        if name == "merge":
            data = {k: read(OUT / f"part-{k}.json") for k in SECTIONS}
            data.update(data.pop("quality"))
            data["encoder"] = "Solo GPU AV2 Phase AV2-4"
            data["quality_tools"] = 191
            data["playback"] = {k: read(OUT / f"{k}.json") for k in ("gpu", "cpu4") if (OUT / f"{k}.json").exists()}
            for optional in ("holdout", "timeline", "paired"):
                path = OUT / f"part-{optional}.json"
                if path.exists():
                    data[optional] = read(path)
            data["mean_bd_percent"] = {
                ref: {metric: statistics.mean(row[metric]["percent"]
                                              for group in ("quality", "generated", "blind")
                                              for row in data[group]["bd"][ref].values())
                      for metric in v.METRICS}
                for ref in data["quality"]["bd"]
            }
            v.save(OUT / "comparison.json", data)
        elif name == "paired":
            if not args.phase3:
                parser.error("paired requires --phase3")
            v.save(OUT / "part-paired.json", paired(args.phase3))
        elif name == "timeline":
            if not args.stream:
                parser.error("timeline requires --stream")
            v.save(OUT / "part-timeline.json", timeline(args.stream))
        elif name == "holdout":
            if not args.phase2 or not args.phase3:
                parser.error("holdout requires --phase2 and --phase3")
            v.save(OUT / "part-holdout.json", holdout(args.phase2, args.phase3))
        else:
            v.save(OUT / f"part-{name}.json", SECTIONS[name]())


if __name__ == "__main__":
    main()
