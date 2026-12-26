#!/usr/bin/env python3
"""End-to-end acceptance of animated images, AVIF and JPEG XL.

Builds every input itself, runs the production CLI and decodes the finished
files with Pillow and the raw container fields. Nothing is skipped. Needs
Python with Pillow and NumPy, plus ffmpeg, cjxl and djxl on this Mac.
  animated-image-test.py <jgv-cli> <Resources dir> --baseline <v1.9.0 jgv-cli> [--only a,b] [--keep]
  animated-image-test.py --self-check      checks the checker with ideal outputs
Every job takes /tmp/jgv-gpu.lock itself, so do not hold that lock around this script.
"""
import argparse, os, re, shutil, signal, struct, subprocess, sys, tempfile, time, traceback, zlib
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import numpy as np
from PIL import Image, ImageDraw, PngImagePlugin

parser = argparse.ArgumentParser()
parser.add_argument("cli", nargs="?"); parser.add_argument("resources", nargs="?")
parser.add_argument("--baseline"); parser.add_argument("--only"); parser.add_argument("--keep", action="store_true"); parser.add_argument("--self-check", action="store_true")
args = parser.parse_args()
if not args.self_check and not (args.cli and args.resources and args.baseline): parser.error("需要 jgv-cli、Resources 目录和 --baseline")
ROOT = Path(tempfile.mkdtemp(prefix="jgv-animated-image."))
ENV = dict(os.environ, JGV_ISOLATED_TOOL_DISCOVERY="1", JGV_RESOURCES_DIR=args.resources or "", JGV_PRESETS_FILE=str(ROOT / "presets.json"))
W = H = 64
CASES = {}


class Failure(Exception): pass
def need(condition, message):
    if not condition: raise Failure(str(message))
def case(name):
    def add(function): CASES[name] = function; return function
    return add


# ---- raw container fields -------------------------------------------------
def raw(path):
    """(kind, frame count, delays in ms, raw loop field or None)"""
    d = Path(path).read_bytes()
    if d[:3] == b"GIF":
        p, delays, loop, count = 13, [], None, 0
        if d[10] & 0x80: p += 3 << ((d[10] & 7) + 1)
        def skip(p):
            while d[p]: p += d[p] + 1
            return p + 1
        while d[p] != 0x3B:
            if d[p] == 0x21:
                if d[p + 1] == 0xF9: delays.append(struct.unpack_from("<H", d, p + 4)[0] * 10)
                if d[p + 1] == 0xFF and d[p + 3:p + 14] == b"NETSCAPE2.0": loop = struct.unpack_from("<H", d, p + 16)[0]
                p = skip(p + 2)
            else:
                need(d[p] == 0x2C, "GIF 结构损坏"); count += 1; flags = d[p + 9]; p += 10
                if flags & 0x80: p += 3 << ((flags & 7) + 1)
                p = skip(p + 1)
        return "gif", count, delays, loop
    if d[:8] == b"\x89PNG\r\n\x1a\n":
        p, delays, loop, frames = 8, [], None, 1
        while p < len(d):
            size, kind = struct.unpack_from(">I4s", d, p)
            if kind == b"acTL": frames, loop = struct.unpack_from(">II", d, p + 8)
            if kind == b"fcTL":
                a, b = struct.unpack_from(">HH", d, p + 28); delays.append(round(1000 * a / (b or 100)))
            p += 12 + size
        return ("apng" if delays else "png"), frames, delays, loop
    if d[:4] == b"RIFF" and d[8:12] == b"WEBP":
        p, delays, loop = 12, [], None
        while p + 8 <= len(d):
            kind, size = struct.unpack_from("<4sI", d, p)
            if kind == b"ANIM": loop = struct.unpack_from("<H", d, p + 12)[0]
            if kind == b"ANMF": delays.append(int.from_bytes(d[p + 20:p + 23], "little"))
            p += 8 + size + (size & 1)
        return "webp", max(1, len(delays)), delays, loop
    return "other", 0, [], None


def decode(path):
    with Image.open(path) as image:
        frames = []
        for index in range(getattr(image, "n_frames", 1)):
            image.seek(index); frames.append(np.asarray(image.convert("RGBA")).copy())
    return frames


# ---- fixtures with a known full picture for every frame --------------------
def background():
    y, x = np.mgrid[0:H, 0:W]
    return np.dstack([60 + x // 16 * 32, 80 + y // 16 * 32, np.full((H, W), 140), np.full((H, W), 255)]).astype(np.uint8)
def empty(): return np.zeros((H, W, 4), np.uint8)
def box(i): return 4 + (i * 8) % 40, 8 + (i * 6) % 40, 16
COLORS = [(230, 30, 30, 255), (30, 200, 60, 255), (240, 220, 40, 255), (250, 250, 250, 255)]
def with_box(frame, i, color=None):
    x, y, s = box(i); frame = frame.copy(); frame[y:y + s, x:x + s] = color or COLORS[i % 4]; return frame


def write_gif(path, parts, loop=0):
    """parts: (rgba, (x, y, w, h), delay in 10 ms, disposal). Exact rectangles
    and disposal codes, which Pillow's own writer would optimise away."""
    colors = sorted({tuple(c) for rgba, (x, y, w, h), _, _ in parts for c in rgba[y:y + h, x:x + w].reshape(-1, 4) if c[3]})
    need(len(colors) < 127, "素材颜色过多"); index = {c: i + 1 for i, c in enumerate(colors)}
    table = bytearray(3 * 128)
    for c, i in index.items(): table[3 * i:3 * i + 3] = bytes(c[:3])
    out = bytearray(b"GIF89a" + struct.pack("<HHBBB", W, H, 0xF6, 0, 0) + table)
    if loop is not None: out += b"\x21\xFF\x0BNETSCAPE2.0\x03\x01" + struct.pack("<H", loop) + b"\x00"
    for rgba, (x, y, w, h), delay, disposal in parts:
        out += b"\x21\xF9\x04" + struct.pack("<BHB", disposal << 2 | 1, delay, 0) + b"\x00" + b"\x2C" + struct.pack("<HHHHB", x, y, w, h, 0) + b"\x07"
        codes = []
        for n, c in enumerate(rgba[y:y + h, x:x + w].reshape(-1, 4)):
            if n % 100 == 0: codes.append(128)
            codes.append(index[tuple(c)] if c[3] else 0)
        codes.append(129)
        bits = 0; data = bytearray(); have = 0
        for code in codes:
            bits |= code << have; have += 8
            while have >= 8: data.append(bits & 255); bits >>= 8; have -= 8
        if have: data.append(bits)
        for start in range(0, len(data), 255): part = data[start:start + 255]; out += bytes([len(part)]) + part
        out += b"\x00"
    Path(path).write_bytes(out + b"\x3B")


FULL = (0, 0, W, H)
def mark(frames):
    """Makes every frame different with few colours, so none can be reused."""
    for i, f in enumerate(frames):
        for n, digit in enumerate((i % 8, i // 8 % 8, i // 64 % 8)): f[0:8, 40 + n * 8:48 + n * 8] = (digit * 36, 255 - digit * 36, 128, 255)


def full_gif(path, count=6, delays=None, loop=0):
    frames = [with_box(background(), i) for i in range(count)]
    write_gif(path, [(f, FULL, (delays or [8] * count)[i], 1) for i, f in enumerate(frames)], loop); return frames


def soft(i):
    """Half-transparent disc over nothing, for formats with real alpha."""
    y, x = np.mgrid[0:H, 0:W]; cx, cy, _ = box(i)
    alpha = np.clip(255 - ((x - cx - 8) ** 2 + (y - cy - 8) ** 2) * 0.8, 0, 255)
    return np.dstack([np.full((H, W), 220), np.full((H, W), 90), np.full((H, W), 40), alpha]).astype(np.uint8)


def save_pillow(path, frames, durations, loop, **options):
    images = [Image.fromarray(f, "RGBA") for f in frames]
    images[0].save(path, save_all=True, append_images=images[1:], duration=durations, loop=loop, **options)


# ---- running and comparing -------------------------------------------------
def ideal(source, folder, options):
    """A perfect output, used only to check this script."""
    frames = [np.asarray(Image.fromarray(f).resize((W * 2, H * 2), Image.NEAREST)) for f in decode(source)]
    kind, count, delays, loop = raw(source)
    wanted = options[options.index("--animated-format") + 1] if "--animated-format" in options else kind
    target = folder / f"{Path(source).stem}.{ {'apng': 'png'}.get(wanted, wanted)}"
    images = [Image.fromarray(f) for f in frames]
    extra = {"lossless": True} if wanted == "webp" else {"disposal": 2} if wanted == "gif" else {"disposal": 1}
    if loop is not None: extra["loop"] = loop
    images[0].save(target, save_all=True, append_images=images[1:], duration=delays, **({"format": "PNG"} if wanted == "apng" else {}), **extra)
    return "动图"


def counting(name):
    """Resources whose upscaling engine writes down how many pictures it is given."""
    real = Path(args.resources); fake = ROOT / f"{name}-resources"; (fake / "tools").mkdir(parents=True); record = ROOT / f"{name}-engine.txt"; record.touch()
    for item in list(real.iterdir()) + list((real / "tools").iterdir()):
        if item.name not in ("tools", "realesrgan-ncnn-vulkan"): (fake / item.relative_to(real)).symlink_to(item)
    wrapper = fake / "tools/realesrgan-ncnn-vulkan"
    wrapper.write_text(f"""#!/bin/sh
last=; from=
for a in "$@"; do [ "$last" = "-i" ] && from="$a"; last="$a"; done
if [ -d "$from" ]; then ls "$from" | wc -l; else echo 1; fi >> "{record}"
exec "{real}/tools/realesrgan-ncnn-vulkan" "$@"
""")
    wrapper.chmod(0o755); return fake, lambda: [int(n) for n in record.read_text().split()]


def job(name, *sources, options=(), cli=None, command="image", fails=False, resources=None):
    folder = ROOT / f"{name}-out"; folder.mkdir()
    if args.self_check:
        log = "".join(ideal(s, folder, list(options)) for s in sources); code = 0
    else:
        result = subprocess.run(["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock", "/usr/bin/nice", "-n", "10", "/usr/bin/time", "-l", cli or args.cli, command, *map(str, sources), *(["--"] if command == "batch-image" else []),
                                 "--scale", "2", "--model", "realesr-animevideov3", "--output", str(folder), *options], capture_output=True, text=True, errors="replace", env=dict(ENV, JGV_RESOURCES_DIR=str(resources)) if resources else ENV)
        log, code = result.stdout + result.stderr, result.returncode
    everything = list(folder.rglob("*")); leftovers = [p.name for p in everything if p.name.startswith(".")]
    need(not leftovers, f"留下临时文件 {leftovers}")
    files = sorted(p for p in everything if p.is_file())
    if fails:
        need(code != 0 and not files, f"应失败且没有成品，实际返回 {code}，成品 {files}"); return None, log
    need(code == 0, "处理失败：" + " / ".join([l for l in log.splitlines() if "错误" in l or "失败" in l][-2:] or log.splitlines()[-2:])[-400:])
    need(len(files) == len(sources), f"应有 {len(sources)} 个成品，实际 {[f.name for f in files]}")
    return (files[0] if len(sources) == 1 else files), log


def compare(output, expected, tolerance=10, block=45, binary_alpha=False):
    """Every output frame, reduced to the input size, against the known picture.
    The per-block limit catches trails left by wrong disposal."""
    frames = decode(output); need(len(frames) == len(expected), f"应有 {len(expected)} 帧，实际 {len(frames)}")
    for number, (got, want) in enumerate(zip(frames, expected), 1):
        need(got.shape[:2] == (H * 2, W * 2), f"第 {number} 帧尺寸为 {got.shape[1]}×{got.shape[0]}")
        g, w = got.astype(float), want.astype(float)
        for a in (g, w): a[..., :3] *= a[..., 3:] / 255
        g = g.reshape(H, 2, W, 2, 4).mean((1, 3)); d = np.abs(g - w).mean(2)
        blocks = d.reshape(H // 8, 8, W // 8, 8).mean((1, 3))
        need(d.mean() <= tolerance and blocks.max() <= block, f"第 {number} 帧与来源不符：平均差 {d.mean():.1f}，最差 8×8 区块 {blocks.max():.1f}")
        if binary_alpha: need(set(np.unique(got[..., 3])) <= {0, 255}, "GIF 透明度应只有开关")


def same_timing(source, output, kind=None):
    a, b = raw(source), raw(output)
    need(b[0] == (kind or a[0]), f"格式应为 {kind or a[0]}，实际 {b[0]}")
    need(b[1] == a[1], f"帧数应为 {a[1]}，实际 {b[1]}"); need(b[2] == a[2], f"延迟应为 {a[2]}，实际 {b[2]}")
    if kind in (None, a[0]): need(b[3] == a[3], f"循环字段应为 {a[3]}，实际 {b[3]}")


@case("gif-opaque")
def _():
    s = ROOT / "opaque.gif"; frames = full_gif(s); o, _ = job("gif-opaque", s); same_timing(s, o); compare(o, frames)


@case("gif-partial")
def _():
    """Only the changed rectangle is stored and stays in place."""
    canvas = background(); parts, frames = [(canvas, FULL, 8, 1)], [canvas]
    for i in range(1, 6):
        canvas = with_box(canvas, i); x, y, size = box(i); parts.append((canvas, (x, y, size, size), 8, 1)); frames.append(canvas)
    s = ROOT / "partial.gif"; write_gif(s, parts); o, _ = job("gif-partial", s); same_timing(s, o); compare(o, frames)


@case("gif-background")
def _():
    """Transparent canvas, disposal 2: the last box disappears every time."""
    frames = [with_box(empty(), i) for i in range(6)]
    s = ROOT / "background.gif"; write_gif(s, [(f, (*box(i)[:2], 16, 16), 8, 2) for i, f in enumerate(frames)])
    o, _ = job("gif-background", s); same_timing(s, o); compare(o, frames, binary_alpha=True)


@case("gif-previous")
def _():
    base = background(); frames = [base] + [with_box(base, i) for i in range(1, 6)]
    s = ROOT / "previous.gif"; write_gif(s, [(base, FULL, 8, 1)] + [(f, (*box(i)[:2], 16, 16), 8, 3) for i, f in enumerate(frames) if i])
    o, _ = job("gif-previous", s); same_timing(s, o); compare(o, frames)


@case("gif-delays")
def _():
    """0 and 10 ms are written back unchanged."""
    s = ROOT / "delays.gif"; frames = full_gif(s, 6, [0, 1, 5, 20, 33, 100]); o, _ = job("gif-delays", s); same_timing(s, o); compare(o, frames)


@case("loops")
def _():
    for loop in (None, 1, 3, 65535):
        s = ROOT / f"loop-{loop}.gif"; full_gif(s, 3, loop=loop); o, _ = job(f"loop-gif-{loop}", s); same_timing(s, o)
    for loop in (1, 3, 65535):
        for kind, options in (("png", {}), ("webp", {"lossless": True})):
            s = ROOT / f"loop-{loop}.{kind}"; save_pillow(s, [soft(i) for i in range(3)], 80, loop, **options)
            o, _ = job(f"loop-{kind}-{loop}", s); same_timing(s, o)


@case("apng-alpha")
def _():
    frames = [soft(i) for i in range(6)]
    for extension in ("png", "apng"):
        s = ROOT / f"alpha-{extension}.{extension}"; save_pillow(s, frames, [40, 80, 120, 40, 80, 120], 0, format="PNG", disposal=1, blend=0)
        o, _ = job(f"apng-alpha-{extension}", s); same_timing(s, o); compare(o, frames)


@case("webp-alpha")
def _():
    frames = [soft(i) for i in range(6)]; s = ROOT / "alpha.webp"; save_pillow(s, frames, [40, 80, 120, 40, 80, 120], 0, lossless=True)
    o, _ = job("webp-alpha", s); same_timing(s, o); compare(o, frames)


@case("single-frame")
def _():
    s = ROOT / "single.gif"; frames = full_gif(s, 1, loop=None); o, _ = job("single-frame", s); compare(o, frames)


@case("repeated-frames")
def _():
    """A, B, A, B, …: the engine must see two pictures, not twenty-four."""
    pair = [with_box(background(), i) for i in (0, 3)]; frames = [pair[i % 2] for i in range(24)]
    s = ROOT / "repeated.gif"; write_gif(s, [(f, FULL, 5, 1) for f in frames]); fake, seen = (None, None) if args.self_check else counting("repeated")
    o, log = job("repeated-frames", s, resources=fake); same_timing(s, o); compare(o, frames)
    if args.self_check: return
    need(sum(seen()) == 2, f"引擎应收到 2 张图，实际每次启动收到 {seen()}"); need(re.search(r"24 帧.*2 (张|帧)", log), "日志没有写明“24 帧，实际推理 2 张”")


@case("long")
def _():
    s = ROOT / "long.gif"; frames = full_gif(s, 240, [4] * 240)
    mark(frames)
    write_gif(s, [(f, FULL, 4, 1) for f in frames]); fake, seen = (None, None) if args.self_check else counting("long")
    o, log = job("long", s, resources=fake); same_timing(s, o); compare(o, frames)
    if args.self_check: return
    need(sum(seen()) == 240 and len(seen()) <= 15, f"引擎应在 15 次启动内收到 240 张图，实际启动 {len(seen())} 次、共 {sum(seen())} 张")
    peak = int(re.search(r"(\d+)\s+maximum resident set size", log)[1]) / 1e6; need(peak <= 400, f"内存峰值 {peak:.0f} MB")
    need(re.search(r"\d+ ?/ ?(共 ?)?240 帧", log), "没有“第 x / 共 240 帧”的进度")


@case("convert")
def _():
    g = ROOT / "convert.gif"; frames = full_gif(g)
    for kind in ("apng", "webp"):
        o, _ = job(f"convert-gif-{kind}", g, options=("--animated-format", kind)); same_timing(g, o, kind); compare(o, frames); need(raw(o)[3] == 0, "无限循环丢失")
    a = ROOT / "convert.png"; discs = [soft(i) for i in range(4)]; save_pillow(a, discs, 80, 0)
    o, log = job("convert-apng-gif", a, options=("--animated-format", "gif")); same_timing(a, o, "gif")
    if not args.self_check: need("256" in log and "透明" in log, "转成 GIF 时没有说明 256 色和半透明限制")


@case("still-format-chosen")
def _():
    """JPEG cannot animate: keep the animation and say so."""
    s = ROOT / "tojpeg.gif"; frames = full_gif(s)
    for kind in ("jpeg", "heic", "avif", "jpegxl"):
        o, log = job(f"still-{kind}", s, options=() if args.self_check else ("--format", kind)); same_timing(s, o); compare(o, frames); need("动图" in log, "日志没有说明为何没有用所选格式")


@case("new-stills")
def _():
    if args.self_check: return
    y, x = np.mgrid[0:H, 0:W]; picture = np.dstack([x * 3, y * 3, (x + y) * 2, np.full((H, W), 255)]).astype(np.uint8)
    png = ROOT / "still.png"; Image.fromarray(picture).save(png)
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", png, "-c:v", "libaom-av1", "-crf", "5", "-still-picture", "1", "-pix_fmt", "yuv444p", ROOT / "still.avif"], check=True)
    subprocess.run(["cjxl", "--quiet", "-d", "0", png, ROOT / "still.jxl"], check=True)
    for kind in ("avif", "jxl"): o, _ = job(f"still-in-{kind}", ROOT / f"still.{kind}"); compare(o, [picture])
    clear = ROOT / "clear.png"; Image.fromarray(soft(2)).save(clear); sizes = []
    for quality in ("standard", "high", "maximum"):
        o, _ = job(f"jxl-out-{quality}", clear, options=("--format", "jpegxl", "--quality", quality)); need(o.suffix == ".jxl", o); sizes.append(o.stat().st_size)
        back = ROOT / f"jxl-{quality}.png"; subprocess.run(["djxl", "--quiet", o, back], check=True); compare(back, [soft(2)])
    need(sizes == sorted(sizes) and sizes[0] < sizes[2], f"三档大小应递增：{sizes}")


@case("cancel")
def _():
    if args.self_check: return
    s = ROOT / "cancel.gif"; frames = [with_box(background(), i) for i in range(400)]
    mark(frames)
    write_gif(s, [(f, FULL, 4, 1) for f in frames]); folder = ROOT / "cancel-out"; folder.mkdir()
    process = subprocess.Popen(["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock", args.cli, "image", str(s), "--scale", "2", "--model", "realesr-animevideov3", "--output", str(folder)],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", env=ENV)
    for line in process.stdout:
        if re.search(r"\d+ ?/ ?(共 ?)?400 帧", line): break
    child = subprocess.run(["pgrep", "-P", str(process.pid)], capture_output=True, text=True).stdout.split()
    need(child and process.poll() is None, "没有等到逐帧进度就结束了"); os.kill(int(child[0]), signal.SIGINT)
    process.stdout.read(); need(process.wait(30) != 0, "取消后仍返回成功"); need(not list(folder.iterdir()), f"取消后留下 {[p.name for p in folder.iterdir()]}")


@case("damaged")
def _():
    if args.self_check: return
    s = ROOT / "whole.gif"; full_gif(s, 6); cut = ROOT / "damaged.gif"; cut.write_bytes(s.read_bytes()[:900])
    _, log = job("damaged", cut, fails=True); need("damaged.gif" in log and re.search("损坏|不完整|无法(读取|解码)", log), "错误信息没有写明文件和原因：" + " / ".join(l for l in log.splitlines() if "错误" in l or "失败" in l))


@case("settings")
def _():
    """Unsupported settings are refused or honoured, never silently ignored."""
    if args.self_check: return
    s = ROOT / "settings.gif"; full_gif(s)
    # Empty model folders satisfy the environment check, so the refusal must be about the animation.
    models = ROOT / "vosr"; [(models / f"{n}.mlmodelc").mkdir(parents=True) for n in ("VOSRSD2Encoder", "VOSRDINOv2BLayer8", "VOSRDiT05BOneStep", "VOSRLightDecoderExport")]
    for name, options in (("strength", ("--ai-strength", "0.4")), ("target", ("--long-edge", "100")), ("engine", ("--engine", "generative"))):
        folder = ROOT / f"settings-{name}"; folder.mkdir()
        result = subprocess.run(["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock", args.cli, "image", str(s), *(("--scale", "2", "--model", "realesr-animevideov3") if name == "strength" else ()), "--output", str(folder), *options], capture_output=True, text=True, errors="replace", env=dict(ENV, JGV_GENERATIVE_MODELS_DIR=str(models)))
        files = list(folder.iterdir()); log = result.stdout + result.stderr
        need("未知选项" not in log, f"{name}：脚本用的参数名不存在，请用 ask 告诉我")
        need((result.returncode == 0 and len(files) == 1 and raw(files[0])[1] == 6) or (result.returncode != 0 and not files and "动图" in log), f"{name}：返回 {result.returncode}，{[f.name for f in files]}，{log[-200:]}")


@case("batch")
def _():
    g = ROOT / "batch-a.gif"; full_gif(g); a = ROOT / "batch-b.png"; save_pillow(a, [soft(i) for i in range(4)], 80, 0); p = ROOT / "batch-c.png"; Image.fromarray(background()).save(p)
    if args.self_check: return
    files, _ = job("batch", g, a, p, command="batch-image"); kinds = sorted(raw(f)[:2] for f in files)
    need(kinds == [("apng", 4), ("gif", 6), ("png", 1)], f"批处理成品：{kinds}")


@case("stills-unchanged")
def _():
    """Ordinary pictures give the same pixels as v1.9.0."""
    if args.self_check: return
    base = Image.fromarray(background()); clear = Image.fromarray(soft(1)); files = []
    for name, image, options in (("a.png", base, {}), ("b.jpg", base.convert("RGB"), {"quality": 95}), ("c.webp", base, {"lossless": True}), ("d.png", clear, {}), ("e.webp", clear, {"lossless": True})):
        image.save(ROOT / f"same-{name}", **options); files.append(ROOT / f"same-{name}")
    old, _ = job("same-old", *files, command="batch-image", cli=args.baseline); new, _ = job("same-new", *files, command="batch-image")
    for a, b in zip(old, new): need(a.name == b.name and np.array_equal(decode(a)[0], decode(b)[0]), f"{a.name} 与 v1.9.0 不同")


def detailed(i, alpha=False):
    """Antialiased lines and circles, where AI, bicubic and nearest differ."""
    big = Image.new("RGB", (W * 8, H * 8), (70, 110, 150)); draw = ImageDraw.Draw(big)
    for n in range(7): draw.line([(n * 90 - 60 + i * 24, 0), (n * 60 + i * 40, H * 8)], fill=COLORS[n % 4][:3], width=18)
    draw.ellipse([120 + i * 40, 150, 330 + i * 40, 360], outline=(20, 20, 40), width=22)
    picture = np.dstack([np.asarray(big.resize((W, H), Image.LANCZOS)), np.full((H, W), 255)]).astype(np.uint8)
    if alpha: picture[..., 3] = soft(i)[..., 3]
    return picture


def distance(a, b):
    a, b = a.astype(float), b.astype(float)
    for x in (a, b): x[..., :3] *= x[..., 3:] / 255
    return np.abs(a - b).mean()


def same_as_stills(name, output, frames, options=(), limit=0.5):
    """Frame n must be what v1.9.0 makes of frame n saved as a picture."""
    stills = []
    for i, frame in enumerate(frames): stills.append(ROOT / f"{name}-ref-{i}.png"); Image.fromarray(frame).save(stills[-1])
    reference, _ = job(f"{name}-ref", *stills, options=options, cli=args.baseline, command="batch-image")
    got = decode(output); need(len(got) == len(frames), f"应有 {len(frames)} 帧，实际 {len(got)}")
    for i, (frame, still, result) in enumerate(zip(frames, reference, got), 1):
        want = decode(still)[0]; nearest = np.repeat(np.repeat(frame, 2, 0), 2, 1); d, plain = distance(result, want), distance(nearest, want)
        need(plain > 2 * (limit or 0.5), f"素材分辨不出 AI 与普通放大（{plain:.2f}）")
        need(d <= limit if limit else d < distance(result, nearest), f"{name} 第 {i} 帧不是 AI 放大的结果：与静态图成品差 {d:.2f}，与最近邻放大差 {distance(result, nearest):.2f}")


@case("really-ai")
def _():
    if args.self_check: return
    for name, extension, alpha, extra in (("ai-apng", "png", False, {}), ("ai-apng-alpha", "png", True, {}), ("ai-webp", "webp", True, {"lossless": True})):
        frames = [detailed(i, alpha) for i in range(3)]; s = ROOT / f"{name}.{extension}"; save_pillow(s, frames, 80, 0, **extra, **({"disposal": 1, "blend": 0} if extension == "png" else {}))
        o, _ = job(name, s, options=("--quality", "maximum")); same_timing(s, o); same_as_stills(name, o, frames)
    s = ROOT / "ai-gif.gif"; images = [Image.fromarray(detailed(i)).convert("RGB").quantize(64) for i in range(3)]; images[0].save(s, save_all=True, append_images=images[1:], duration=80, loop=0)
    o, _ = job("ai-gif", s); same_as_stills("ai-gif", o, decode(s), limit=None)


@case("strength")
def _():
    """--ai-strength gives the same pixels as for still pictures."""
    if args.self_check: return
    frames = [detailed(i) for i in range(3)]; s = ROOT / "strength.png"; save_pillow(s, frames, 80, 0, disposal=1, blend=0)
    for value in ("0.4", "0"):
        o, _ = job(f"strength-{value}", s, options=("--ai-strength", value)); stills = []
        for i, f in enumerate(frames): stills.append(ROOT / f"strength-{value}-{i}.png"); Image.fromarray(f).save(stills[-1])
        reference, _ = job(f"strength-ref-{value}", *stills, options=("--ai-strength", value), cli=args.baseline, command="batch-image")
        for i, (a, b) in enumerate(zip(decode(o), reference), 1): need(distance(a, decode(b)[0]) <= 0.5, f"强度 {value} 第 {i} 帧与静态图成品差 {distance(a, decode(b)[0]):.2f}")


@case("no-overwrite")
def _():
    """A second run keeps the first file, like it does for still pictures."""
    if args.self_check: return
    s = ROOT / "twice.gif"; full_gif(s, 3); folder = ROOT / "twice-out"; folder.mkdir(); before = {}
    for _ in range(2):
        before = {f: f.read_bytes() for f in folder.iterdir()}
        subprocess.run(["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock", args.cli, "image", str(s), "--scale", "2", "--model", "realesr-animevideov3", "--output", str(folder)], capture_output=True, env=ENV)
    need(len(list(folder.iterdir())) == 2 and all(f.read_bytes() == data for f, data in before.items()), f"再次处理覆盖了已有成品，现有 {[f.name for f in folder.iterdir()]}")


@case("false-markers")
def _():
    """Marker words inside a comment are not animation fields."""
    if args.self_check: return
    text = PngImagePlugin.PngInfo(); text.add_text("Comment", "acTL fcTL ANIM NETSCAPE2.0"); s = ROOT / "words.png"; Image.fromarray(detailed(1)).save(s, pnginfo=text)
    old, _ = job("words-old", s, cli=args.baseline); new, _ = job("words-new", s); need(raw(new)[0] == "png" and np.array_equal(decode(old)[0], decode(new)[0]), "带文字注释的静态 PNG 与 v1.9.0 不同")
    s = ROOT / "words.gif"; full_gif(s, 3, loop=None); data = s.read_bytes(); at = 13 + 3 * 128; note = b"NETSCAPE2.0\x03\x01\x07\x00"
    s.write_bytes(data[:at] + b"\x21\xFE" + bytes([len(note)]) + note + b"\x00" + data[at:]); o, _ = job("words-gif", s); same_timing(s, o)


@case("partial-others")
def _():
    """APNG and WebP that store only the changed part of each frame."""
    frames = [with_box(background(), i) for i in range(6)]
    for name, extension, options in (("over", "png", {"disposal": 0, "blend": 1}), ("previous", "png", {"disposal": [0, 2, 2, 2, 2, 2], "blend": 1}), ("webp", "webp", {"lossless": True, "minimize_size": True})):
        s = ROOT / f"part-{name}.{extension}"; save_pillow(s, frames, 80, 0, **options); o, _ = job(f"part-{name}", s); same_timing(s, o)
        # Pillow computes the parts for "previous" wrongly, so its file shows something else than intended; FFmpeg agrees with this reading.
        compare(o, decode(s) if name == "previous" else frames)


@case("pixel-art")
def _():
    """Lossy WebP smears small colored pixels; that is no reason to refuse the file."""
    y, x = np.mgrid[0:16, 0:16]; frames = [Image.fromarray(np.dstack([((x + i) % 3 == n) * 255 for n in range(3)]).astype(np.uint8)) for i in range(3)]
    s = ROOT / "pixels.webp"; frames[0].save(s, save_all=True, append_images=frames[1:], duration=80, loop=0, lossless=True)
    o, _ = job("pixel-art", s, options=("--quality", "standard", "--ai-strength", "0")) if not args.self_check else job("pixel-art", s); same_timing(s, o)


@case("default-image")
def _():
    """An APNG may hold a still picture for old viewers that is not a frame."""
    if args.self_check: return
    frames = [detailed(i + 1) for i in range(4)]; s = ROOT / "default.png"; cover = Image.fromarray(detailed(0))
    cover.save(s, save_all=True, append_images=[Image.fromarray(f) for f in frames], duration=80, loop=0, default_image=True, disposal=1, blend=0)
    need(raw(s)[1] == 4, "素材不对"); o, _ = job("default-image", s); same_timing(s, o); same_as_stills("default-image", o, frames)


@case("batch-grouping")
def _():
    """One animation does not cost the still pictures their shared engine start."""
    if args.self_check: return
    g = ROOT / "group.gif"; full_gif(g, 2); stills = []
    for i in range(8): stills.append(ROOT / f"group-{i}.png"); Image.fromarray(detailed(i)).save(stills[-1])
    fake, seen = counting("group"); job("group", *stills[:4], g, *stills[4:], command="batch-image", resources=fake); need(sum(seen()) == 10 and len(seen()) <= 4, f"10 张图最多启动 4 次引擎，实际 {seen()}")


@case("still-messages")
def _():
    """Messages about still pictures do not talk about animations."""
    if args.self_check: return
    s = ROOT / "message.png"; Image.fromarray(background()).save(s)
    for options in (("--scale", "2", "--long-edge", "100"), ("--scale", "2", "--fit-display", "4k"), ("--engine", "generative", "--scale", "2")):
        said = [subprocess.run([cli, "image", str(s), *options, "--output", str(ROOT)], capture_output=True, text=True, errors="replace", env=ENV).stderr for cli in (args.baseline, args.cli)]
        need(said[0] == said[1], f"{options} 的提示从“{said[0].strip()}”变成“{said[1].strip()}”")


chosen = args.only.split(",") if args.only else list(CASES)
def run(name):
    try: CASES[name](); return name, None
    except Failure as error: return name, str(error)
    except Exception: return name, "脚本异常：" + traceback.format_exc()[-600:]
with ThreadPoolExecutor(4) as pool: results = list(pool.map(run, chosen))
for name, error in results: print("失败" if error else "通过", name, "· " + error.replace("\n", " ") if error else "")
failed = sum(1 for _, error in results if error)
print(f"{len(results) - failed}/{len(results)} 通过" + (f"；文件在 {ROOT}" if args.keep else ""))
if not args.keep: shutil.rmtree(ROOT)
sys.exit(1 if failed else 0)
