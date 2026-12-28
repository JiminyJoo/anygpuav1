"""Phase 12 conformance, legacy binary parity and native-format quality/speed."""
from pathlib import Path
import argparse
import concurrent.futures
import json
import os
import re
import statistics
import subprocess as sp
import tempfile

import numpy as np
import pattern
from solo_common import sha, solo_exe

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "results/solo-phase12"
FLAGS = [423, 35094439, 303529895, 840400807, 1914142631, 4061626279, 8356593575]
FORMATS = [(420, 8), (420, 10), (422, 8), (422, 10), (444, 8), (444, 10)]
SIZES = [(192,104), (320,180), (1280,720), (1920,1080), (1920,1088)]
DECODERS = ("libdav1d", "libaom-av1")


def run(args, **kwargs):
    p = sp.run(list(map(str, args)), capture_output=True, encoding="utf-8", errors="replace", **kwargs)
    if p.returncode or re.search(r"Validation (Error|Warning)|VUID-|SYNC-HAZARD", p.stdout + p.stderr):
        raise RuntimeError(f"{args} ({p.returncode})\n{p.stdout[-1500:]}\n{p.stderr[-1200:]}")
    return p


def write(name, obj):
    path = OUT / (name + ".json")
    temp = path.with_suffix(f".{os.getpid()}.tmp")
    temp.write_text(json.dumps(obj, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    temp.replace(path)


def fmt(c, d):
    return f"yuv{c}p" + ("10le" if d == 10 else "")


def source(path, c, d, w, h, frames, clip=None):
    if clip == "pattern":
        raw = path.with_suffix(".raw")
        pattern.generate(raw, w, h, frames, depth=10, raw_yuv=True)
        # pattern.generate scales the 8-bit texture by four. Overlay a true
        # 10-bit ramp to exercise the two low bits on smooth backgrounds.
        samples = np.memmap(raw,dtype="<u2",mode="r+",shape=(frames,h*3//2,w))
        samples[:, :h//4, :] = np.linspace(64,940,w).round().astype("<u2")
        samples.flush()
        del samples
        args = ["-f", "rawvideo", "-pix_fmt", "yuv420p10le", "-s", f"{w}x{h}", "-i", raw]
    elif clip:
        args = ["-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", "1920x1080",
                "-i", ROOT / f"build/real/{clip}.yuv", "-vf", f"scale={w}:{h}:flags=bicubic"]
    else:
        args = ["-f", "lavfi", "-i", f"testsrc2=size={w}x{h}:rate=60"]
    run(["ffmpeg", "-v", "error", "-y", *args, "-frames:v", frames, "-pix_fmt", fmt(c,d),
         "-f", "rawvideo", path])
    if clip == "pattern":
        raw.unlink()


def batch(work, jobs, c, d, flags=FLAGS[-1], exe=None, validate=False, warmup=0):
    env = {k:v for k,v in os.environ.items() if not k.startswith("SOLO_")}
    env.update(SOLO_FLAGS=str(flags), SOLO_CHROMA=str(c), SOLO_BIT_DEPTH=str(d), SOLO_WARMUP=str(warmup))
    if validate:
        env.update(VK_LOADER_DEBUG="layer", VK_INSTANCE_LAYERS="VK_LAYER_KHRONOS_validation",
                   VK_LAYER_ENABLES="VK_VALIDATION_FEATURE_ENABLE_SYNCHRONIZATION_VALIDATION_EXT")
    manifest = work / "jobs.txt"
    manifest.write_text("".join(" ".join(str(x) for x in row)+"\n" for row in jobs))
    if exe is None:
        exe = solo_exe().resolve()
        env["SOLO_DIR"] = str(ROOT)
    p = run([exe, "--batch", manifest], env=env, cwd=work)
    if validate and not re.search(r"(?:Loading layer library|Library:).*VkLayer_khronos_validation", p.stderr, re.I):
        raise RuntimeError("validation layer did not load")
    speeds = list(map(float, re.findall(r" fps=([\d.]+)", p.stderr)))
    if len(speeds) != len(jobs):
        raise RuntimeError(p.stderr)
    return speeds


def decoded_hashes(ivf, recon):
    row = dict(ivf=sha(ivf), recon=sha(recon))
    for dec in DECODERS:
        digest = run(["ffmpeg", "-v", "error", "-xerror", "-c:v", dec, "-i", ivf,
                      "-fps_mode", "passthrough", "-f", "hash", "-hash", "sha256", "-"]).stdout
        row[dec] = digest.strip().split("=")[1].lower()
    if any(row[dec] != row["recon"] for dec in DECODERS):
        raise RuntimeError(f"decoder mismatch for {ivf.name}: {row}")
    return row


def extra_checks(c, d, gpu):
    # Moving, independently sampled planes, including the two low bits.
    # A converted 8-bit testsrc2 alone would not exercise this pattern.
    with tempfile.TemporaryDirectory(dir=ROOT/"build") as tmp:
        work = Path(tmp)
        with (work/"native.yuv").open("wb") as file:
            for frame in range(20):
                for plane in range(3):
                    y, x = np.indices((104 if not plane or c != 420 else 52,
                                       192 if not plane or c == 444 else 96))
                    samples = (x * (11 + plane) + y * (7 + plane) + 5 * frame + (x ^ y)) % (1 << d)
                    samples.astype("<u2" if d == 10 else "u1").tofile(file)
        jobs = [["native.yuv","native.ivf",192,104,20,gpu,100,"native",64,1,16,56,0]]
        if gpu == 0:
            source(work/"src.yuv",c,d,1920,1080,40,"captureA")
            jobs.append(["src.yuv","out.ivf",1920,1080,40,0,160,"out",64,1,32,56,8000])
        batch(work,jobs,c,d,validate=True)
        for src,file,w,h,n,_,q,key,*_ in jobs:
            row = decoded_hashes(work/file,work/(key+".blocks"))
            row.update(frames=n, width=w, height=h, qindex=q, input_sha=sha(work/src))
            tag = f"native-{gpu}" if key == "native" else "captureA"
            write(f"{tag}-{c}-{d}",row)
            print(tag,fmt(c,d),"PASS",flush=True)


def check_format(c, d, gpu, n):
    out = {}
    with tempfile.TemporaryDirectory(dir=ROOT/"build") as tmp:
        work = Path(tmp)
        jobs = []
        for w,h in SIZES:
            src = f"{w}x{h}.yuv"
            source(work/src,c,d,w,h,n)
            for rate in [0,8000]:
                key = f"{w}x{h}-{rate}"
                jobs.append([src, key+".ivf", w,h,n,gpu, 210 if not rate else 160, key,64,1,120,48,rate])
        batch(work,jobs,c,d,validate=True)
        for src, file,w,h,_,_,q,key,*_ in jobs:
            ivf = work/file
            stream = json.loads(run(["ffprobe","-v","error","-show_streams","-of","json",ivf]).stdout)["streams"][0]
            if (stream["width"],stream["height"],stream["pix_fmt"]) != (w,h,fmt(c,d)):
                raise ValueError(stream)
            recon = work/(key+".blocks")
            if recon.stat().st_size != (work/src).stat().st_size:
                raise ValueError("reconstruction size")
            row = decoded_hashes(ivf,recon)
            row.update(frames=n,qindex=q,profile=stream["profile"])
            out[key] = row
            print(gpu,fmt(c,d),key,all(row[dec]==row["recon"] for dec in DECODERS),flush=True)
            write(f"conformance-{gpu}-{c}-{d}",out)
    return out


def legacy(gpu, baseline, n):
    out = {}
    with tempfile.TemporaryDirectory(dir=ROOT/"build") as tmp:
        work = Path(tmp)
        w,h = (1920,1080) if gpu==0 else (1280,720)
        source(work/"in.yuv",420,8,w,h,n,"captureB")
        for flags in FLAGS:
            jobs = [["in.yuv",f"{i}.ivf",w,h,n,gpu,160,i,64,0,120,48,0] for i in range(5)]
            row = {}
            for label,exe in [("before",baseline),("after",None)]:
                runs = batch(work,jobs,420,8,flags,exe,warmup=4)
                hashes = {sha(work/f"{i}.ivf") for i in range(5)}
                if len(hashes)!=1:
                    raise ValueError("unstable output")
                row[label]=dict(sha=hashes.pop(),fps=runs,median=statistics.median(runs))
            row["match"]=row["before"]["sha"]==row["after"]["sha"]
            out[str(flags)]=row
            print(gpu,flags,row["match"],flush=True)
            write(f"legacy-{gpu}",out)


def metrics(work,ivf,raw,c,d,w,h,n,*,expand=False):
    # Avoid implicitly changing color matrices when increasing bit depth.
    # The 8-bit comparison uses exactly four times the decoded code values.
    decoded = work/"decoded.yuv"
    if expand:
        run(["ffmpeg","-v","error","-xerror","-y","-c:v","libdav1d","-i",ivf,
             "-fps_mode","passthrough","-f","rawvideo",decoded])
        with decoded.open("rb") as src, (work/"expanded.yuv").open("wb") as dst:
            for _ in range(n):
                samples = np.fromfile(src,"u1",w*h*3//2)
                if samples.size != w*h*3//2:
                    raise ValueError("short decoded frame")
                (samples.astype("<u2") * 4).tofile(dst)
        decoded.unlink()
    raw_args = ["-f","rawvideo","-pix_fmt",fmt(c,d),"-s",f"{w}x{h}","-framerate","60","-i"]
    first = [*raw_args,work/"expanded.yuv"] if expand else ["-c:v","libdav1d","-i",ivf]
    # Raw YUV has no tags. Otherwise FFmpeg can silently route the reference
    # through RGB to match the BT.709 tag on the decoded AV1 stream.
    tag = "setparams=range=limited:colorspace=bt709:color_primaries=bt709:color_trc=bt709"
    filt = (f"[0:v]{tag},setpts=PTS-STARTPTS[d];[1:v]{tag},setpts=PTS-STARTPTS[r];"
            "[d][r]libvmaf=shortest=1:model=version=vmaf_v0.6.1:feature=name=psnr|name=float_ssim:"
            "log_fmt=json:log_path=metrics.json:n_threads=8")
    run(["ffmpeg","-v","error","-xerror",*first,*raw_args,raw,
         "-lavfi",filt,"-frames:v",n,"-f","null","-"],cwd=work)
    if expand:
        (work/"expanded.yuv").unlink()
    data = json.loads((work/"metrics.json").read_text())
    if len(data["frames"])!=n:
        raise ValueError("metric count")
    return {k:data["pooled_metrics"][k]["mean"] for k in ("vmaf","psnr_y","psnr_cb","psnr_cr","float_ssim")}


def bench(gpu,c,d,n):
    w,h = (1920,1080) if gpu==0 else (1280,720)
    out = {}
    with tempfile.TemporaryDirectory(dir=ROOT/"build") as tmp:
        work = Path(tmp)
        for clip in ("captureB","captureA","pattern"):
            src = work/"input.yuv"
            source(src,c,d,w,h,n,clip)
            if c == 420 and d == 8:
                # Evaluate both encodes against the same 10-bit reference as well.
                source(work/"common.yuv",c,10,w,h,n,clip)
            rates = [4000,6000,8000,12000] if c==420 and gpu==0 else [8000 if gpu==0 else 5000]
            jobs = [[src.name,f"{rate}.ivf",w,h,n,gpu,160,rate,64,0,120,56,rate]
                    for rate in rates for _ in range(5)]
            speeds = batch(work,jobs,c,d,warmup=4)
            for i,rate in enumerate(rates):
                ivf = work/f"{rate}.ivf"
                runs = speeds[i*5:i*5+5]
                row = dict(width=w,height=h,frames=n,fps=runs,median=statistics.median(runs),
                           kbps=(ivf.stat().st_size-32-12*n)*0.48/n,ivf=sha(ivf))
                row.update(metrics(work,ivf,src,c,d,w,h,n))
                if c == 420 and d == 8:
                    row["common10"] = metrics(work,ivf,work/"common.yuv",c,10,w,h,n,expand=True)
                out[f"{clip}-{rate}"]=row
                print(gpu,fmt(c,d),clip,rate,row["median"],row["vmaf"],flush=True)
                write(f"bench-{gpu}-{c}-{d}",out)


def preset_smoke():
    out = {}
    for flags,c,d in [(303529895,420,10),(35094439,422,10),(491431,444,8),
                      (840400807,444,10),(1914142631,422,8),(4061626279,444,10)]:
        with tempfile.TemporaryDirectory(dir=ROOT/"build") as tmp:
            work = Path(tmp)
            source(work/"input.yuv",c,d,192,104,6)
            batch(work,[["input.yuv","test.ivf",192,104,6,0,160,"test",64,1,120,48,0]],c,d,flags,validate=True)
            row = decoded_hashes(work/"test.ivf",work/"test.blocks")
            row["format"] = fmt(c,d)
            out[str(flags)] = row
            print(flags,c,d,"PASS",flush=True)
    write("preset-smoke",out)


def gradient(n):
    """Analyze the ramp alone on a common 10-bit code-value scale."""
    w,h = 1920,1080
    ramp = np.rint(np.linspace(64,940,w)).astype(np.int32)
    rates = (4000,6000,8000,12000)
    out = {}
    with tempfile.TemporaryDirectory(dir=ROOT/"build") as tmp:
        work = Path(tmp)
        for d in (8,10):
            source(work/"in.yuv",420,d,w,h,n,"pattern")
            jobs = [["in.yuv",f"{rate}.ivf",w,h,n,0,160,rate,64,0,120,56,rate] for rate in rates]
            batch(work,jobs,420,d,warmup=4)
            for rate in rates:
                ivf = work/f"{rate}.ivf"
                raw = work/"ramp.raw"
                run(["ffmpeg","-v","error","-xerror","-y","-c:v","libdav1d","-i",ivf,
                     "-vf",f"crop={w}:256:0:0,extractplanes=y","-fps_mode","passthrough","-f","rawvideo",raw])
                pixels = np.memmap(raw,dtype="u1" if d==8 else "<u2",mode="r",shape=(n,256,w))
                mse = []
                levels = []
                for frame in range(n):
                    y = pixels[frame].astype(np.int32) * (4 if d == 8 else 1)
                    mse.append(np.mean((y-ramp)**2))
                    levels.append(len(np.unique(y[128])))
                del pixels
                row = dict(frames=n,ivf=sha(ivf),rmse=float(np.sqrt(np.mean(mse))),
                           mean_distinct_values=float(np.mean(levels)))
                out[f"{d}-{rate}"] = row
                print("ramp",d,rate,row,flush=True)
    write("gradient",out)


def check_complete(data):
    for d in (8,10):
        for rate in (4000,6000,8000,12000):
            ramp = data["gradient"][f"{d}-{rate}"]
            bench_row = data[f"bench-0-420-{d}"][f"pattern-{rate}"]
            if ramp["ivf"] != bench_row["ivf"]:
                raise ValueError(f"gradient and benchmark differ: {d} {rate}")
    for gpu in range(2):
        if set(data[f"legacy-{gpu}"]) != set(map(str, FLAGS)):
            raise ValueError(f"incomplete legacy results for GPU {gpu}")
        for c, d in FORMATS:
            rates = [4000,6000,8000,12000] if c==420 and gpu==0 else [8000 if gpu==0 else 5000]
            expected = {f"{clip}-{rate}" for clip in ("captureA","captureB","pattern") for rate in rates}
            bench_rows = data[f"bench-{gpu}-{c}-{d}"]
            if set(bench_rows) != expected or any(len(r["fps"]) != 5 for r in bench_rows.values()):
                raise ValueError(f"incomplete benchmark: {gpu} {c} {d}")
            if (c,d) == (420,8):
                continue
            rows = data[f"conformance-{gpu}-{c}-{d}"]
            expected = {f"{w}x{h}-{rate}" for w,h in SIZES for rate in (0,8000)}
            if set(rows) != expected or not all(row["cross_gpu"] for row in rows.values()):
                raise ValueError(f"incomplete or inconsistent conformance: {gpu} {c} {d}")
            if data[f"native-0-{c}-{d}"]["ivf"] != data[f"native-1-{c}-{d}"]["ivf"]:
                raise ValueError(f"native GPU mismatch: {c} {d}")
            if not data[f"captureA-{c}-{d}"]["recon"]:
                raise ValueError("missing captureA hash")


def merge(complete=False):
    data = {p.stem:json.loads(p.read_text()) for p in sorted(OUT.glob("*.json")) if p.stem!="comparison"}
    for c,d in FORMATS[1:]:
        a,b=[data.get(f"conformance-{g}-{c}-{d}",{}) for g in range(2)]
        for key in a.keys() & b.keys():
            for row in [a[key],b[key]]:
                row["cross_gpu"]=a[key]["ivf"]==b[key]["ivf"]
    for name, rows in data.items():
        if name.startswith("conformance-"):
            for case, row in rows.items():
                if not row.get("cross_gpu", True) or any(row[dec]!=row["recon"] for dec in DECODERS):
                    raise RuntimeError(f"pixel or GPU mismatch: {name} {case}")
        elif name.startswith(("native-", "captureA-")) and any(rows[d]!=rows["recon"] for d in DECODERS):
            raise RuntimeError(f"extra decoder mismatch: {name}")
        elif name.startswith("legacy-") and any(not r["match"] for r in rows.values()):
            raise RuntimeError(f"legacy mismatch: {name}")
    if complete:
        check_complete(data)
    write("comparison",data)


if __name__=="__main__":
    os.chdir(ROOT)
    OUT.mkdir(exist_ok=True,parents=True)
    p=argparse.ArgumentParser()
    p.add_argument("section",choices=["conformance","extra","bench","gradient","presets","legacy","merge"])
    p.add_argument("--frames",type=int)
    p.add_argument("--gpu",type=int,choices=[0,1])
    p.add_argument("--format",choices=[fmt(*f) for f in FORMATS])
    p.add_argument("--baseline",type=Path)
    args=p.parse_args()
    if args.frames is not None and args.frames < 1:
        p.error("--frames must be positive")
    def verify(gpu):
        for c,d in FORMATS[1:]:
            if args.format in (None,fmt(c,d)):
                if args.section == "extra":
                    extra_checks(c,d,gpu)
                else:
                    check_format(c,d,gpu,args.frames or 8)
    devices=[0,1] if args.gpu is None else [args.gpu]
    if args.section in ("conformance","extra"):
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            list(pool.map(verify,devices))
    elif args.section=="legacy":
        if not args.baseline:
            p.error("--baseline must point to the original executable")
        for gpu in devices:
            legacy(gpu,args.baseline.resolve(),args.frames or 180)
    elif args.section=="presets":
        preset_smoke()
    elif args.section=="gradient":
        gradient(args.frames or 180)
    elif args.section=="bench":
        for gpu in devices:
            for c,d in FORMATS:
                if args.format in (None,fmt(c,d)):
                    bench(gpu,c,d,args.frames or 180)
    merge(complete=args.section=="merge")
