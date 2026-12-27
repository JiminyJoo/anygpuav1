"""Measure Windows process CPU (including child threads) and wall time on a real SDL display."""
import argparse
import ctypes
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

def measure(args):
    start = time.perf_counter()
    with tempfile.TemporaryFile() as log, subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=log) as p:
        def seconds():
            v = [ctypes.c_ulonglong() for _ in range(4)]
            if not ctypes.windll.kernel32.GetProcessTimes(ctypes.c_void_p(int(p._handle)), *map(ctypes.byref, v)):
                raise ctypes.WinError()
            return (v[2].value + v[3].value) / 1e7
        prev = start
        last = 0
        samples = []
        while p.poll() is None:
            try:
                p.wait(timeout=.25)
            except subprocess.TimeoutExpired:
                pass
            now, cpu = time.perf_counter(), seconds()
            if now - prev > .20:
                samples.append(100 * (cpu - last) / ((now - prev) * os.cpu_count()))
            prev, last = now, cpu
        elapsed = time.perf_counter() - start
        log.seek(0)
        msg = log.read().decode(errors="replace")
        if p.returncode:
            raise RuntimeError(msg[-2000:])
        return dict(seconds=elapsed, cpu_seconds=seconds(), cpu_pct=100*seconds()/elapsed/os.cpu_count(),
                    peak_250ms_pct=max(samples, default=None),
                    samples_250ms_pct=[round(x, 3) for x in samples], log=msg[-700:])

if __name__ == "__main__":
    a = argparse.ArgumentParser(description=__doc__)
    a.add_argument("directory", type=Path)
    a.add_argument("input", type=Path)
    a.add_argument("frames", type=int)
    a.add_argument("--threads", default="0")
    a.add_argument("--codec", default="libdav2d")
    a.add_argument("--skip-play", action="store_true")
    opt = a.parse_args()
    if opt.codec == "anygpu_solo_av2_dec":
        os.environ["SOLO_AV2_REQUIRE_GPU"] = "1"
    common = ["-hide_banner", "-nostats", "-threads", opt.threads, "-vcodec", opt.codec, "-i", str(opt.input)]
    dec = measure([str(opt.directory / "ffmpeg.exe"), *common, "-an", "-c:v", "rawvideo", "-f", "null", "-"])
    if "frame=" not in dec["log"] or int(dec["log"].rsplit("frame=", 1)[1].split()[0]) != opt.frames:
        raise RuntimeError("unexpected decoded frame count")
    dec["fps"] = opt.frames / dec["seconds"]
    result = dict(decode=dec, threads=opt.threads, codec=opt.codec, logical_cpus=os.cpu_count())
    if not opt.skip_play:
        result["play"] = measure([str(opt.directory / "ffplay.exe"), "-autoexit", *common])
    bench = Path("build/test_solo_av2_dec.exe")
    if opt.codec == "anygpu_solo_av2_dec" and opt.input.suffix == ".obu" and bench.exists():
        for mode in ("download", "discard"):
            result[mode] = measure([str(bench), str(opt.input), os.environ.get("SOLO_AV2_GPU", "0"), "--" + mode])
    print(json.dumps(result, indent=2))
