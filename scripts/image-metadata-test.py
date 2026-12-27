#!/usr/bin/env python3
"""End-to-end acceptance of shooting information, wide gamut and 16-bit TIFF.

Files are judged by independent readers: exiftool for the information, Pillow
and FFmpeg for the pixels. Needs exiftool, ffmpeg, Pillow and NumPy. Every job
takes /tmp/jgv-gpu.lock itself.
  image-metadata-test.py <release jgv-cli> <Resources dir> [--baseline <v1.10.0 jgv-cli>] [--only a,b] [--keep]
"""
import argparse, io, json, os, shutil, subprocess, sys, tempfile, traceback
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import numpy as np
from PIL import Image, ImageCms

parser = argparse.ArgumentParser(); parser.add_argument("cli"); parser.add_argument("resources"); parser.add_argument("--baseline"); parser.add_argument("--only"); parser.add_argument("--keep", action="store_true"); args = parser.parse_args()
args.baseline = args.baseline or args.resources + "/jgv-cli"
ROOT = Path(tempfile.mkdtemp(prefix="jgv-image-metadata.")); FFMPEG = "/opt/homebrew/bin/ffmpeg"; EXIFTOOL = "/opt/homebrew/bin/exiftool"; PROFILES = Path("/System/Library/ColorSync/Profiles")
ENV = dict(os.environ, JGV_ISOLATED_TOOL_DISCOVERY="1", JGV_RESOURCES_DIR=args.resources, JGV_PRESETS_FILE=str(ROOT / "presets.json"))
CASES = {}; FORMATS = ("png", "jpeg", "heic", "avif", "tiff"); FAST = ("--model", "realesr-animevideov3")
class Failure(Exception): pass
def need(condition, message):
    if not condition: raise Failure(str(message))
def case(name):
    def add(function): CASES[name] = function; return function
    return add


def scene(w=240, h=160, space="RGB"):
    """Large flat patches in full colors, so that values survive scaling; plus a texture that shows where up is."""
    a = np.zeros((h, w, 3), np.uint8); colors = [(250, 20, 20), (20, 250, 20), (20, 20, 250), (240, 240, 30), (128, 128, 128), (200, 90, 40)]
    for i, c in enumerate(colors): a[(i // 3) * h // 2:(i // 3 + 1) * h // 2, (i % 3) * w // 3:(i % 3 + 1) * w // 3] = c
    a[4:12, 4:60] = 255; return Image.fromarray(a).convert(space)


def tags(path, *extra):
    out = subprocess.run([EXIFTOOL, "-json", "-G1", "-n", "-a", *extra, str(path)], capture_output=True, text=True); need(out.returncode == 0, f"exiftool：{out.stderr}"); return json.loads(out.stdout)[0]
def value(found, name):
    hits = [v for k, v in found.items() if k.split(":")[-1] == name]; return hits[0] if hits else None


WRITTEN = {"DateTimeOriginal": "2024:05:01 10:11:12", "OffsetTimeOriginal": "+08:00", "SubSecTimeOriginal": "37", "LensModel": "Test Lens 35mm F1.4", "FocalLength": 35, "FNumber": 1.4, "ExposureTime": 0.004, "ISO": 400, "Make": "ACME", "Model": "Camera X", "Artist": "Somebody", "Copyright": "(c) Somebody", "ImageDescription": "A field"}
PLACES = ["-GPSLatitude=30.5", "-GPSLatitudeRef=N", "-GPSLongitude=120.25", "-GPSLongitudeRef=E", "-XMP-exif:GPSLatitude=30.5", "-XMP-exif:GPSLongitude=120.25", "-IPTC:City=Hangzhou", "-IPTC:Country-PrimaryLocationName=China", "-XMP-photoshop:City=Hangzhou", "-XMP-photoshop:Country=China", "-XMP-iptcCore:Location=Lake", "-XMP-iptcExt:LocationShownCity=Hangzhou", "-XMP-iptcExt:LocationCreatedCity=Hangzhou", "-IPTC:Sub-location=Lake", "-IPTC:ContentLocationName=Lake", "-GPSAreaInformation=Lake", "-GPSDateStamp=2024:05:01"]
def photograph(name, icc="Display P3.icc", rotate=None, thumbnail=False, places=True, image=None, **save):
    path = ROOT / name; (image or scene()).save(path, icc_profile=(PROFILES / icc).read_bytes() if icc else None, **({"quality": 98, "subsampling": 0} if path.suffix == ".jpg" else {}), **save)
    if thumbnail: scene(60, 40).save(ROOT / f"{name}-thumb.jpg")
    result = subprocess.run([EXIFTOOL, "-q", "-overwrite_original", "-n", *[f"-{k}={v}" for k, v in WRITTEN.items()], "-XMP-xmp:Rating=4", "-XMP-dc:Subject=lake", "-XMP-dc:Title=Morning", "-IPTC:Keywords=water", "-Software=Editor 9", *(PLACES if places else []),
        *([f"-Orientation={rotate}"] if rotate else []), *([f"-ThumbnailImage<={ROOT / (name + '-thumb.jpg')}"] if thumbnail else []), str(path)], capture_output=True, text=True); need(result.returncode == 0, "素材生成失败：" + result.stderr); return path


def job(name, *sources, options=(), command="image", cli=None, model=FAST, scale=("--scale", "2"), fails=False):
    folder = ROOT / f"{name}-out"; folder.mkdir()
    result = subprocess.run(["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock", "/usr/bin/nice", "-n", "10", cli or args.cli, command, *map(str, sources), *(["--"] if command == "batch-image" else []), *scale, *model, "--output", str(folder), *options], capture_output=True, text=True, errors="replace", env=ENV); log = result.stdout + result.stderr
    need((result.returncode != 0) == fails, ("应当拒绝" if fails else "处理失败：") + " / ".join(log.strip().splitlines()[-2:])[-400:]); files = sorted(f for f in folder.iterdir() if not f.name.startswith("."))
    return (files[0] if len(files) == 1 else files), log


def values(path):
    """The stored numbers without any color conversion, as 8 bit."""
    p = Path(path)
    if p.suffix in (".heic", ".avif"): png = p.with_name(p.name + ".raw.png"); need(subprocess.run(["sips", "-s", "format", "png", str(p), "--out", str(png)], capture_output=True).returncode == 0, "sips 无法读取成品"); data = np.asarray(Image.open(png).convert("RGB")).astype(int); png.unlink(); return data
    if p.suffix in (".tif", ".tiff") and Image.open(p).mode != "RGB": return sixteen(p)[..., :3] // 257
    return np.asarray(Image.open(p).convert("RGB")).astype(int)
def sixteen(path):
    info = json.loads(subprocess.run([FFMPEG.replace("ffmpeg", "ffprobe"), "-v", "error", "-of", "json", "-show_streams", str(path)], capture_output=True, text=True).stdout)["streams"][0]; need("16" in info["pix_fmt"] or "48" in info["pix_fmt"] or "64" in info["pix_fmt"], f"TIFF 不是 16 位：{info['pix_fmt']}"); alpha = "a" in info["pix_fmt"]
    raw = subprocess.run([FFMPEG, "-v", "error", "-i", str(path), "-f", "rawvideo", "-pix_fmt", "rgba64le" if alpha else "rgb48le", "-"], capture_output=True).stdout; return np.frombuffer(raw, "<u2").reshape(info["height"], info["width"], 4 if alpha else 3).astype(int)
def profile(path):
    with Image.open(path) as i: data = i.info.get("icc_profile")
    return ImageCms.getProfileDescription(ImageCms.ImageCmsProfile(io.BytesIO(data))).strip() if data else None
def icc(path): found = tags(path, "-ICC_Profile:all"); return next((v for k, v in found.items() if k.endswith("ProfileDescription")), None)
def patches(a): h, w = a.shape[:2]; return np.array([np.median(a[int(h * y) - 4:int(h * y) + 4, int(w * x) - 4:int(w * x) + 4].reshape(-1, 3), axis=0) for y in (0.27, 0.75) for x in (1 / 6, 0.5, 5 / 6)])
def kept_values(source, output, limit=8):
    if Path(output).suffix == ".tif": sixteen(output)  # a finished TIFF has 16 bits, a source may have 8
    a, b = patches(values(source)), patches(values(output)); need(np.abs(a - b).max() <= limit, f"色块数值改变：原图 {a.tolist()} 成品 {b.tolist()}")
def informed(o, place=False, title=""):
    f = tags(o)
    for k, v in WRITTEN.items():
        got = value(f, k); need(got is not None and (abs(float(got) - v) < 1e-3 if isinstance(v, (int, float)) else str(got) == v), f"{title}{k} 应为 {v}，实际 {got}")
    need(value(f, "Rating") == 4 and "lake" in str(value(f, "Subject")) and "Morning" in str(value(f, "Title")), f"{title}XMP 的评级、关键词或标题丢失"); need("water" in str(value(f, "Keywords")) or "water" in str(value(f, "Subject")), f"{title}IPTC 关键词丢失")
    need(value(f, "Orientation") in (None, 1), f"{title}方向应为 1，实际 {value(f, 'Orientation')}"); located = {k: v for k, v in f.items() if any(w in k for w in ("GPSL", "City", "Country", ":Location", "GPSPosition"))}
    leaked = {k: v for k, v in f.items() if "Hangzhou" in str(v) or "Lake" in str(v) or ":GPS" in k and "VersionID" not in k}; need(place or not leaked, f"{title}位置没有去掉：{leaked}"); need(not place or "Hangzhou" in str(f), f"{title}城市应保留")
    if place: need(abs(float(value(f, "GPSLatitude")) - 30.5) < 1e-3 and abs(float(value(f, "GPSLongitude")) - 120.25) < 1e-3, f"{title}位置应保留：{located}")
    else: need(not located, f"{title}位置没有去掉：{located}")
    with_size = {k: v for k, v in f.items() if k.endswith(("ExifImageWidth", "PixelXDimension"))}; need(all(v == value(f, "ImageWidth") for v in with_size.values()), f"{title}记录的宽度 {with_size} 与图片不符")


@case("information")
def _():
    s = photograph("shot.jpg", thumbnail=True)
    for f in FORMATS:
        o, log = job(f"info-{f}", s, options=("--format", f)); informed(o, title=f + "："); need(not value(tags(o), "ThumbnailImage"), f"{f}：带着旧缩略图"); need("位置" in log, f"{f}：没有说明位置未写入"); need(value(tags(o), "Software") == "Editor 9", f"{f}：Software 应保留原值")
        o, _ = job(f"place-{f}", s, options=("--format", f, "--keep-location")); informed(o, place=True, title=f + " 带位置：")
        o, _ = job(f"strip-{f}", s, options=("--format", f, "--strip-metadata")); found = tags(o); need(not any(value(found, k) for k in WRITTEN) and not value(found, "Rating") and not value(found, "GPSLatitude"), f"{f}：--strip-metadata 后仍有信息")


@case("every-path")
def _():
    """Whatever the way to the finished picture, the information, the space and the numbers arrive."""
    s = photograph("path.jpg"); ways = {"scale3": dict(scale=("--scale", "3"), model=("--model", "realesrgan-x4plus-anime")), "strength": dict(options=("--ai-strength", "0.4")), "strength0": dict(options=("--ai-strength", "0")), "text": dict(options=("--protect-text",)), "long-edge": dict(scale=("--long-edge", "700")), "down": dict(scale=("--long-edge", "200")), "display-fill": dict(scale=("--fit-display", "600x600", "--display-fit", "fill")), "display-fit": dict(scale=("--fit-display", "600x600", "--display-fit", "fit")), "fast": dict(model=("--model", "photo-fast"))}
    for f in ("png", "tiff"):
        for name, way in ways.items():
            o, _ = job(f"path-{name}-{f}", s, **{**way, "options": (*way.get("options", ()), "--format", f)}); informed(o, title=f"{name}-{f}："); need("P3" in str(icc(o)), f"{name}-{f}：色彩配置是 {icc(o)}")
            if name != "display-fill": kept_values(s, o, 12)


@case("batch")
def _():
    """Pictures of different spaces share one run, and each keeps its own."""
    made = {n: photograph(f"batch-{n}.jpg", icc=i, image=scene()) for n, i in (("p3", "Display P3.icc"), ("adobe", "AdobeRGB1998.icc"), ("srgb", "sRGB Profile.icc"), ("none", None))}; files, _ = job("batch", *made.values(), command="batch-image", options=("--format", "png")); need(len(files) == 4, files)
    for n, s in made.items():
        o = next(f for f in files if f.name.startswith(f"batch-{n}")); informed(o, title=n + "："); wanted = {"p3": "P3", "adobe": "Adobe RGB"}.get(n); kept_values(s, o)
        need(wanted in str(profile(o)) if wanted else "P3" not in str(profile(o)) and "Adobe" not in str(profile(o)), f"{n}：色彩配置是 {profile(o)}")


@case("wide-gamut")
def _():
    for name, file, wanted in (("p3", "Display P3.icc", "P3"), ("adobe", "AdobeRGB1998.icc", "Adobe RGB"), ("romm", "ROMM RGB.icc", "ROMM")):
        for extension in ("jpg", "png", "tif"):
            s = photograph(f"wide-{name}.{extension}", icc=file)
            for f in FORMATS: o, _ = job(f"wide-{name}-{extension}-{f}", s, options=("--format", f)); need(wanted in str(icc(o)), f"{name}→{f}：色彩配置是 {icc(o)}"); kept_values(s, o, 8)
    s = ROOT / "wide-p3.jpg"; new, _ = job("wide-srgb", s, options=("--color-space", "srgb")); old, _ = job("wide-old", s, cli=args.baseline); need(np.array_equal(values(new), values(old)) and "P3" not in str(profile(new)), "--color-space srgb 应与 v1.10.0 的画面一致")


@case("deep-wide")
def _():
    """A 16-bit P3 source, and an HDR one that has to become an ordinary picture."""
    a = np.repeat(np.repeat(np.linspace(0, 65535, 240).astype(np.uint16)[None, :, None], 160, 0), 3, 2); raw = ROOT / "deep.raw"; raw.write_bytes(a.astype("<u2").tobytes()); s = ROOT / "deep.png"
    subprocess.run([FFMPEG, "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb48le", "-s", "240x160", "-i", str(raw), str(s)], check=True); need(subprocess.run(["sips", "-m", str(PROFILES / "Display P3.icc"), str(s), "--out", str(s)], capture_output=True).returncode == 0, "素材生成失败")
    o, _ = job("deep", s, options=("--format", "tiff")); need("P3" in str(icc(o)), f"色彩配置是 {icc(o)}"); v = sixteen(o)[160, ::2, 1] / 257; need(np.abs(v - np.linspace(0, 255, 240)).max() < 8 and np.all(np.diff(v[8:-8]) > -2), "渐变的数值不对")
    s = ROOT / "hdr.heic"; made = subprocess.run([FFMPEG, "-v", "error", "-y", "-f", "lavfi", "-i", "color=0xB0B0B0:s=256x160,format=yuv420p10le", "-frames:v", "1", "-c:v", "libx265", "-x265-params", "colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:log-level=0", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", str(s.with_suffix(".avif"))], capture_output=True, text=True)
    if made.returncode: made = subprocess.run([FFMPEG, "-v", "error", "-y", "-f", "lavfi", "-i", "color=0xB0B0B0:s=256x160,format=yuv420p10le", "-frames:v", "1", "-c:v", "libaom-av1", "-still-picture", "1", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", str(s.with_suffix(".avif"))], capture_output=True, text=True)
    need(made.returncode == 0, "素材生成失败：" + made.stderr[-200:]); o, _ = job("hdr", s.with_suffix(".avif")); need("PQ" not in str(profile(o)) and "2084" not in str(profile(o)), f"成品仍标为 HDR：{profile(o)}")


@case("rotated")
def _():
    for rotate in (3, 6, 8):
        s = photograph(f"turned-{rotate}.jpg", rotate=rotate)
        for f in ("png", "heic", "tiff"):
            o, _ = job(f"turned-{rotate}-{f}", s, options=("--format", f)); informed(o, title=f"方向 {rotate} {f}："); t = tags(o); need((value(t, "ImageWidth"), value(t, "ImageHeight")) == ((480, 320) if rotate == 3 else (320, 480)), "尺寸不对")
            upright = np.rot90(values(s), {3: 2, 6: 3, 8: 1}[rotate]); a = values(o); h, w = upright.shape[:2]; points = [(int(h * y), int(w * x)) for y in (0.2, 0.8) for x in (0.2, 0.8)]; need(all(np.abs(upright[y, x] - a[y * 2, x * 2]).max() <= 12 for y, x in points), f"方向 {rotate} {f}：画面方向不对")


@case("every-orientation")
def _():
    """All eight orientations, with nothing but the orientation in the file, alone and in a batch, and as HEIC."""
    turn = {1: lambda a: a, 2: lambda a: a[:, ::-1], 3: lambda a: a[::-1, ::-1], 4: lambda a: a[::-1], 5: lambda a: a.transpose(1, 0, 2), 6: lambda a: np.rot90(a, 3), 7: lambda a: a[::-1, ::-1].transpose(1, 0, 2), 8: lambda a: np.rot90(a, 1)}; made = {}
    for n in turn:
        exif = Image.Exif(); exif[274] = n
        for extension in ("jpg", "png"): s = ROOT / f"turn{n}.{extension}"; scene().save(s, exif=exif, **({"quality": 98, "subsampling": 0} if extension == "jpg" else {})); made[s.stem + extension] = (s, n)
    heic = ROOT / "turn6h.heic"; need(subprocess.run(["sips", "-s", "format", "heic", "-s", "formatOptions", "100", str(ROOT / "turn6.jpg"), "--out", str(heic)], capture_output=True).returncode == 0, "素材生成失败"); need(value(tags(heic), "Orientation") == 6 or value(tags(heic), "ImageWidth") == 160, "HEIC 素材没有方向")
    def check(o, n, what):
        a, b = turn[n](values(made["turn1png"][0])), values(o); h, w = a.shape[:2]; need(b.shape[:2] == (h * 2, w * 2), f"{what}：尺寸 {b.shape}"); points = [(int(h * y), int(w * x)) for y in (0.25, 0.8) for x in (0.2, 0.8)]; need(all(np.abs(a[y, x] - b[y * 2, x * 2]).max() <= 14 for y, x in points), f"{what}：画面方向不对"); need(value(tags(o), "Orientation") in (None, 1), f"{what}：成品仍带方向标记")
    for key, (s, n) in made.items(): check(job(f"turn-{key}", s)[0], n, key)
    check(job("turn-heic", heic)[0], 6, "heic"); check(job("turn-strength", ROOT / "turn6.jpg", options=("--ai-strength", "0.5"))[0], 6, "融合")
    files, _ = job("turn-batch", *[made[f"turn{n}jpg"][0] for n in turn], command="batch-image"); need(len(files) == 8, files)
    for n in turn: check(next(f for f in files if f.name.startswith(f"turn{n}")), n, f"批量 {n}")


@case("unchanged")
def _():
    """Without information and in ordinary spaces the pixels are those of v1.10.0."""
    plain = ROOT / "plain.png"; scene().save(plain); gray = ROOT / "gray.jpg"; scene(space="L").save(gray, quality=95); cmyk = ROOT / "cmyk.jpg"; scene(space="CMYK").save(cmyk, quality=95, icc_profile=(PROFILES / "Generic CMYK Profile.icc").read_bytes()); tagged = ROOT / "tagged.jpg"; scene().save(tagged, quality=95, icc_profile=(PROFILES / "sRGB Profile.icc").read_bytes()); palette = ROOT / "palette.png"; scene().quantize(16).save(palette); clear = ROOT / "clear.png"; c = scene().convert("RGBA"); c.putalpha(Image.linear_gradient("L").resize(c.size)); c.save(clear)
    for s in (plain, gray, cmyk, tagged, palette, clear):
        for f, extra in (("png", ()), ("png", ("--ai-strength", "0.5")), ("heic", ()), ("jpeg", ())):
            name = f"same-{s.stem}-{f}{len(extra)}"; new, _ = job(name, s, options=("--format", f, *extra)); old, _ = job(name + "-old", s, options=("--format", f, *extra), cli=args.baseline); need(np.array_equal(values(new), values(old)), f"{s.name} → {f} {extra} 的画面与 v1.10.0 不同")
            if s in (plain, clear) and f == "png": need(new.read_bytes() == old.read_bytes(), f"{s.name} 没有任何信息，成品应与 v1.10.0 逐字节相同")


@case("unchanged-scale")
def _():
    """A model whose own scale differs from the wanted one, and a wanted size: still the pixels of v1.10.0, alone and in a batch."""
    made = []
    for n in range(3): made.append(ROOT / f"scale{n}.png"); scene(240 + 24 * n).save(made[-1])
    for name, way in (("x2", dict(model=("--model", "realesrgan-x4plus-anime"))), ("edge", dict(scale=("--long-edge", "700"))), ("batch", dict(model=("--model", "realesrgan-x4plus-anime"), command="batch-image"))):
        sources = made if name == "batch" else made[:1]; new, _ = job(f"scale-{name}", *sources, **way); old, _ = job(f"scale-{name}-old", *sources, cli=args.baseline, **way)
        for a, b in zip(*(x if isinstance(x, list) else [x] for x in (new, old))): need(np.array_equal(values(a), values(b)), f"{name}：{a.name} 的画面与 v1.10.0 不同")


@case("tiff")
def _():
    s = photograph("deep-tiff.jpg", image=Image.fromarray(np.clip(np.add.outer(np.linspace(30, 90, 160), np.linspace(0, 130, 240))[..., None] * [1, 0.8, 0.6] + np.random.default_rng(1).normal(0, 2, (160, 240, 3)), 0, 255).astype(np.uint8)))
    for name, way in (("resized", dict(model=("--model", "realesrgan-x4plus-anime"))), ("strength", dict(options=("--ai-strength", "0.5"))), ("long-edge", dict(scale=("--long-edge", "700")))):
        o, _ = job(f"tiff-{name}", s, **{**way, "options": (*way.get("options", ()), "--format", "tiff")}); need(o.suffix == ".tif", o.name); a = sixteen(o); between = np.mean(a % 257 != 0); need(between > 0.3, f"{name}：只有 {between:.0%} 的数值是 8 位表示不了的，缩放或融合仍按 8 位计算")
        t = tags(o); need(value(t, "Compression") == 5, f"{name}：应为 LZW，实际 {value(t, 'Compression')}"); png, _ = job(f"tiff-{name}-png", s, **{**way, "options": (*way.get("options", ()), "--format", "png")}); need(np.abs(np.round(a[..., :3] / 257) - values(png)).max() <= 2, f"{name}：TIFF 与 PNG 的画面不同")
    c = scene().convert("RGBA"); c.putalpha(Image.linear_gradient("L").resize(c.size)); clear = ROOT / "clear-tiff.png"; c.save(clear); o, _ = job("tiff-clear", clear, options=("--format", "tiff")); a = sixteen(o); need(a.shape[2] == 4 and a[..., 3].min() < 2000 and a[..., 3].max() > 63000, "TIFF 的透明度丢失"); need(Image.open(o).size == (480, 320), "Pillow 读不出 TIFF")


@case("jpeg-xl")
def _():
    s = photograph("jxl.jpg"); o, log = job("jxl", s, options=("--format", "jpegxl")); need(subprocess.run([FFMPEG, "-v", "error", "-i", str(o), "-f", "null", "-"], capture_output=True, text=True).stderr == "", "JPEG XL 无法完整解码"); found = tags(o)
    if value(found, "DateTimeOriginal"): informed(o, title="JPEG XL：")
    else: need("JPEG XL" in log and "拍摄信息" in log and log.index("拍摄信息") < log.index("100%"), "JPEG XL 没有写入拍摄信息，也没有事先说明")


chosen = args.only.split(",") if args.only else list(CASES)
def run(name):
    try: CASES[name](); return name, None
    except Failure as error: return name, str(error)
    except Exception: return name, "脚本异常：" + traceback.format_exc()[-600:]
with ThreadPoolExecutor(4) as pool: results = list(pool.map(run, chosen))
for name, error in results: print("失败" if error else "通过", name, "· " + error.replace("\n", " ") if error else "")
failed = sum(1 for _, error in results if error); print(f"{len(results) - failed}/{len(results)} 通过" + (f"；文件在 {ROOT}" if args.keep else ""))
if not args.keep: shutil.rmtree(ROOT)
sys.exit(1 if failed else 0)
