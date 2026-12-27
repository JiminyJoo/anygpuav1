"""Exercise the exact installed Windows binaries. No GUI, network or OBS profiles."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import wave

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build"
CLIP = BUILD / "real/captureB.yuv"
FFDIR = BUILD / "ffmpeg-solo"
FF = FFDIR / "ffmpeg.exe"
PLAYER = BUILD / "av2-player"
DAV = BUILD / "dav2d/tools/dav2d.exe"
AVIDIR = BUILD / "aviutl2-av2"
OBSDIR = BUILD / "obs-solo-av2"
PD = Path(os.environ["ProgramData"])
AVI = PD / "aviutl2/Plugin"
OBS = PD / "obs-studio/plugins/anygpuav2_solo/bin/64bit"
SYSTEM = os.environ["SystemRoot"]
ENV = dict(os.environ, PATH=SYSTEM + r"\System32;" + SYSTEM, SOLO_AUO2_QUIET="1",
           SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
for key in ("SOLO_DIR", "SOLO_AV2_KBPS", "SOLO_AV2_TILES", "SOLO_AV2_FFMPEG", "SOLO_AV2_REQUIRE_GPU", "SOLO_AV2_FORCE_FALLBACK"):
    ENV.pop(key, None)


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def run(*args, env=ENV, timeout=180):
    cmd = [str(arg) for arg in args]
    p = subprocess.run(cmd, cwd=work, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       timeout=timeout, encoding="utf-8", errors="replace")
    check(p.returncode == 0, f"{cmd}: {p.returncode}\n{p.stdout}\n{p.stderr[-3000:]}")
    return p.stdout + p.stderr


def same(file, ref):
    check(file.read_bytes() == ref.read_bytes(), f"mismatch: {file} vs {ref}")


def strict(path):
    md5 = work / "strict.md5"
    if md5.exists():
        md5.unlink()
    run(DAV, "--strict", 1, "-i", path, "-o", md5)
    return md5.read_text().strip()


def decode(path, ref, frames, audio=False):
    info = json.loads(run(PLAYER / "ffprobe.exe", "-v", "error", "-count_frames", "-show_streams",
                          "-of", "json", path))["streams"]
    video = next(s for s in info if s["codec_type"] == "video")
    check(video["codec_name"] == "av2" and int(video["nb_read_frames"]) == frames and
          (video["width"], video["height"]) == (1920, 1080), (path, video))
    if audio:
        a = next(s for s in info if s["codec_type"] == "audio")
        check(a["codec_name"] == "aac" and a["sample_rate"] == "48000" and
              a["channels"] == 2 and int(a["nb_read_frames"]) >= frames * 0.7, a)
        check(int(video["extradata_size"]) == 25, video)
        payload = path.read_bytes()
        if path.suffix == ".mp4":
            check(b"av2C" in payload and b"pixi" in payload and b"colr" in payload and b"av02" in payload[:64] and video["codec_tag_string"] == "av02", path)
        else:
            check(b"V_AV2" in payload, path)
    md5 = run(FF, "-v", "error", "-xerror", "-c:v", "libdav2d", "-i", path, "-map", "0:v:0",
              "-fps_mode", "passthrough", "-f", "md5", "-").strip()
    for ext in (["obu", "ivf"] if audio else [path.suffix[1:]]):
        elementary = path
        if audio:
            elementary = work / ("extract." + ext)
            run(PLAYER / "ffmpeg.exe", "-v", "error", "-y", "-i", path, "-map", "0:v:0",
                "-c:v", "copy", elementary)
        if ext == "ivf":
            data = elementary.read_bytes()
            check(data[:4] == b"DKIF" and data[8:12] == b"AV02", path)
            packets = bytearray()
            pos = 32
            while pos < len(data):
                n = struct.unpack_from("<I", data, pos)[0]
                packets += data[pos+12:pos+12+n]
                pos += n + 12
            check(pos == len(data) and packets == ref.read_bytes(), f"IVF packet mismatch: {path}")
        else:
            same(elementary, ref)
        check(md5 == "MD5=" + strict(elementary), f"strict decoder mismatch: {path} {ext}")
    if path.name.startswith("ff."):
        # Compare decoded planes including every frame. Require actual Vulkan
        # work on each adapter, then exercise replay on a non-key picture.
        def pixels(device, force=None):
            options = dict(ENV, SOLO_AV2_GPU=str(device),
                           SOLO_AV2_DEC_CACHE=str(work / f"gpu{device}.cache"))
            if force is None:
                options["SOLO_AV2_REQUIRE_GPU"] = "1"
            else:
                options.pop("SOLO_AV2_REQUIRE_GPU", None)
                options["SOLO_AV2_FORCE_FALLBACK"] = str(force)
            yuv = work / "vulkan.yuv"
            log = run(FF, "-v", "warning", "-y", "-xerror", "-c:v", "anygpu_solo_av2_dec", "-i", path,
                      "-map", "0:v:0", "-fps_mode", "passthrough", "-c:v", "rawvideo", "-f", "rawvideo", yuv, env=options)
            check(("falling back to libdav2d" in log) == (force is not None), log)
            return digest(yuv)

        def digest(p):
            x = hashlib.sha256()
            with p.open("rb") as stream:
                for chunk in iter(lambda: stream.read(1 << 20), b""):
                    x.update(chunk)
            return x.hexdigest()

        raw = work / "strict.yuv"
        if not raw.exists():
            run(DAV, "--strict", 1, "-i", ref, "-o", raw)
        expected = digest(raw)
        for device in range(2):
            check(pixels(device) == expected, f"Vulkan GPU {device} differs: {path}")
        if path.suffix == ".mp4":
            check(pixels(0, 17) == expected, "mid-GOP replay mismatch")
        print(f"PASS {path.name} Vulkan GPU 0,1 SHA256={expected}", flush=True)
    print(f"PASS {path.name} {frames} frames {md5}", flush=True)


def play(path, audio):
    args = ["-hide_banner", "-loglevel", "verbose", "-autoexit", "-t", "1"]
    for directory in (FFDIR, PLAYER):
        log = run(directory / "ffplay.exe", *args, "-vcodec", "libdav2d", path, timeout=20)
        check("Initialized software renderer" in log and "Video: av2 (libdav2d)" in log
              and "ffplay_buffer" in log and ("A-V:" if audio else "M-V:") in log and
              re.search(r"\b0\.9\d (?:A|M)-V:", log), log[-1500:])
        if audio:
            # ffplay explicitly disables video with -nodisp. Test this separately.
            log = run(directory / "ffplay.exe", *args, "-nodisp", path, timeout=20)
            check("Audio: aac" in log and "M-A:" in log, log[-1000:])
    if path.name.startswith("ff."):
        gpu_env = dict(ENV, SOLO_AV2_REQUIRE_GPU="1", SOLO_AV2_GPU="0",
                       SOLO_AV2_DEC_CACHE=str(work / "gpu0.cache"))
        log = run(PLAYER / "ffplay.exe", *args, "-vcodec", "anygpu_solo_av2_dec", path, env=gpu_env, timeout=45)
        check("ffplay_buffer" in log and ("A-V:" if audio else "M-V:") in log
              and "AV2 GPU rejected" not in log, log[-1500:])
        print(f"PASS ffplay Vulkan SDL2 dummy {path.name}", flush=True)
    print(f"PASS ffplay x2 SDL2 dummy {path.name} audio={audio}", flush=True)


def verify(args):
    for name in ("ffmpeg.exe", "ffprobe.exe", "ffplay.exe", "SDL2.dll", "libwinpthread-1.dll",
                 "libgcc_s_seh-1.dll", "libstdc++-6.dll", "av2_tables.bin", "solo_av2.spv", "solo_av2_dec.spv"):
        same(PLAYER / name, FFDIR / name)
    for directory in (AVI, OBS):
        for name in ("av2_tables.bin", "solo_av2.spv"):
            same(directory / name, BUILD / name)
    same(AVI / "anygpuav2_solo.auo2", AVIDIR / "anygpuav2_solo.auo2")
    same(OBS / "anygpuav2_solo.dll", OBSDIR / "anygpuav2_solo.dll")
    same(AVI / "anygpuav2_ffmpeg/ffmpeg.exe", FF)
    ref = work / "cli.obu"
    run(BUILD / "solo_av2.exe", CLIP, ref, 1920, 1080, 180, "--kbps", 8000)
    print("CLI SHA256", hashlib.sha256(ref.read_bytes()).hexdigest(), flush=True)
    for mode in ("i420", "nv12"):
        file = work / (mode + ".obu")
        run(BUILD / "test_solo_av2_core.exe", CLIP, file, 1920, 1080, 180, mode)
        same(file, ref)
        print("PASS core", mode, flush=True)
    mock = work / "mock.obu"
    run(OBSDIR / "test_obs_solo_av2.exe", CLIP, mock, 1920, 1080, 180)
    same(mock, ref)
    real = work / "libobs.obu"
    log = run(OBSDIR / "test_libobs_av2.exe", (OBS / "anygpuav2_solo.dll").as_posix(),
              CLIP, real, env=dict(ENV, PATH=str(args.obs_bin) + ";" + ENV["PATH"]))
    same(real, ref)
    print("PASS OBS mock + installed", next(line for line in log.splitlines() if line.startswith("libobs ")), flush=True)
    sound = work / "tone.wav"
    with wave.open(str(sound), "wb") as f:
        f.setparams((2, 2, 48000, 0, "NONE", ""))
        f.writeframes(b"".join(struct.pack("<h", round(2000 * math.sin(i * math.pi / 60))) * 2
                               for i in range(48000 * 3)))
    source = ["-v", "error", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", "1920x1080",
              "-framerate", 60, "-t", 3, "-i", CLIP]
    for ext in ("obu", "ivf", "mkv", "mp4"):
        audio = ext in ("mkv", "mp4")
        media = work / ("ff." + ext)
        run(FF, *source, *(["-i", sound, "-c:a", "aac", "-b:a", "192k"] if audio else []),
            "-c:v", "anygpu_solo_av2", "-b:v", "8M", media)
        decode(media, ref, 180, audio)
        play(media, audio)
    gpu = work / "radeon.ivf"
    fast = work / "fast.obu"
    run(BUILD / "solo_av2.exe", CLIP, fast, 1920, 1080, 16, "--kbps", 8000, "--tools", 197, "--gpu", 1)
    run(PLAYER / "ffmpeg.exe", *source, "-frames:v", 16, "-c:v", "anygpu_solo_av2",
        "-gpu", 1, "-preset", "fast", "-b:v", "8M", gpu)
    decode(gpu, fast, 16)
    avi_ref = work / "avi-ref.obu"
    run(BUILD / "solo_av2.exe", CLIP, avi_ref, 1920, 1080, 90, "--kbps", 8000)
    for ext in ("obu", "ivf", "mkv", "mp4"):
        media = work / ("avi." + ext)
        run(AVIDIR / "test_auo2_host.exe", AVI / "anygpuav2_solo.auo2", CLIP, media, 1920, 1080, 90)
        decode(media, avi_ref, 90, ext in ("mkv", "mp4"))
    for dep in ("FFmpeg", "dav2d", "obs-studio", "svt-av2", "svt", "ironav2"):
        check(not run("git", "-C", ROOT / "deps" / dep, "status", "--porcelain", env=os.environ).strip(), dep)
    print("PASS AV2 and clean dependencies", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--obs-bin", type=Path, default=Path(r"C:\Program Files (x86)\obs-studio\bin\64bit"))
    parser.add_argument("--skip-av1", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="av2-verify-", dir=BUILD) as tmp:
        work = Path(tmp)
        verify(args)
    if not args.skip_av1:
        subprocess.run([sys.executable, ROOT / "tools/verify_integrations.py"], cwd=ROOT, check=True)
