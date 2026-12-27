#!/usr/bin/env python3
"""Idempotently patch an external FFmpeg source tree to add Solo AV1 and optional AV2 support.
Never run this against deps/FFmpeg; pass a separate working copy (e.g. build/ffmpeg-solo-src).
"""
import pathlib
import shutil
import sys
import subprocess


def main() -> int:
    av2 = "--av2" in sys.argv
    if av2:
        sys.argv.remove("--av2")
    if len(sys.argv) != 2:
        print("usage: apply_ffmpeg_patch.py <ffmpeg-source-dir> [--av2]", file=sys.stderr)
        return 2
    src_dir = pathlib.Path(sys.argv[1]).resolve()
    repo_root = pathlib.Path(__file__).resolve().parents[2]
    deps_ff = (repo_root / "deps" / "FFmpeg").resolve()
    if deps_ff.parent in src_dir.parents or src_dir == deps_ff.parent:
        print("ERROR: refusing to modify deps/FFmpeg in place; use a working copy!", file=sys.stderr)
        return 1

    enc_src = repo_root / "integrations" / "ffmpeg" / "anygpu_solo_enc.c"
    shutil.copy2(enc_src, src_dir / "libavcodec" / "anygpu_solo_enc.c")

    # 1. Register in libavcodec/allcodecs.c
    allcodecs = src_dir / "libavcodec" / "allcodecs.c"
    text = allcodecs.read_text(encoding="utf-8")
    decl = "extern const FFCodec ff_anygpu_solo_av1_encoder;\n"
    if decl not in text:
        anchor = "extern const FFCodec ff_apng_encoder;\n"
        if anchor not in text:
            raise RuntimeError("anchor not found in libavcodec/allcodecs.c")
        text = text.replace(anchor, decl + anchor, 1)
        with open(allcodecs, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)

    # 2. Add object rule to libavcodec/Makefile
    makefile = src_dir / "libavcodec" / "Makefile"
    mtext = makefile.read_text(encoding="utf-8")
    rule = "OBJS-$(CONFIG_ANYGPU_SOLO_AV1_ENCODER) += anygpu_solo_enc.o\n"
    if rule not in mtext:
        manchor = "OBJS-$(CONFIG_APNG_ENCODER)"
        idx = mtext.find(manchor)
        if idx < 0:
            raise RuntimeError("anchor not found in libavcodec/Makefile")
        mtext = mtext[:idx] + rule + mtext[idx:]
        with open(makefile, "w", encoding="utf-8", newline="\n") as f:
            f.write(mtext)

    if av2:
        here = pathlib.Path(__file__).resolve().parent
        patch = str(here / "av2.patch")
        if subprocess.run(["git", "apply", "--reverse", "--check", patch], cwd=src_dir,
                          stderr=subprocess.DEVNULL).returncode:
            subprocess.run(["git", "apply", patch], cwd=src_dir, check=True)
        # Append outside the original patch hunks to support existing AV2 checkouts.
        for path, line in ((allcodecs, "extern const FFCodec ff_anygpu_solo_av2_dec_decoder;"),
                           (makefile, "OBJS-$(CONFIG_ANYGPU_SOLO_AV2_DEC_DECODER) += libdav2d.o")):
            source = path.read_text(encoding="utf-8")
            if line not in source:
                anchor = "extern const FFCodec ff_apng_encoder;" if path == allcodecs else "OBJS-$(CONFIG_APNG_ENCODER)"
                pos = source.index("\n", source.index(anchor)) + 1
                with path.open("w", encoding="utf-8", newline="\n") as out:
                    out.write(source[:pos] + line + "\n" + source[pos:])
        for lib, files in {"libavcodec": ["anygpu_solo_av2_enc.c", "libdav2d.c"],
                           "libavformat": ["av2raw.c", "av2config.h"]}.items():
            for name in files:
                shutil.copy2(here / name, src_dir / lib / name)

    print(f"Patched FFmpeg tree at {src_dir}: Solo AV1" + (" + Solo AV2 / dav2d" if av2 else ""))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
