#!/usr/bin/env python3
"""Real, isolated Core ML image encoding checks. Run from the project root.

  /usr/bin/lockf -k /tmp/jgv-gpu.lock python3 scripts/image-quality-options-test.py </dev/null
  python3 scripts/image-quality-options-test.py --build-gui
  /usr/bin/lockf -k /tmp/jgv-gpu.lock python3 scripts/image-quality-options-test.py --gui </dev/null

Build the optional GUI driver separately, outside the GPU lock. --baseline accepts
a previous jgv-cli. Python needs Pillow and NumPy. The independent readers are
Pillow, sips, FFmpeg, djxl and ExifTool. No downloads or model generation.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
from uuid import uuid4
import zlib

try:
    import numpy as np
    from PIL import Image
except ImportError:
    alternate = Path("/opt/anaconda3/bin/python3")
    if alternate.exists() and not alternate.samefile(sys.executable):
        os.execv(alternate, [str(alternate), *sys.argv])
    raise SystemExit("图片专项需要已安装 NumPy 和 Pillow 的 Python 3")

PROJECT = Path(__file__).resolve().parents[1]
SCRIPTS = PROJECT / "scripts"
VENDOR = PROJECT / "vendor"
P3 = Path("/System/Library/ColorSync/Profiles/Display P3.icc")
W, H = 224, 160
SUFFIX = {"jpeg": "jpg", "jpegxl": "jxl", "tiff": "tif"}
MODEL = ["--model", "photo-fast"]


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(command, root, env, *, failure=None, timeout=60):
    """Bound execution, including descendants. Never leave an undrained pipe."""
    with (root / "child.log").open("w+b") as log:
        proc = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                cwd=PROJECT, env=env, start_new_session=True)
        try:
            code = proc.wait(timeout=timeout)
        except BaseException:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.wait()
            raise
        log.seek(0)
        text = log.read().decode(errors="replace")
    ok = code == 0 if failure is None else code > 0 and failure in text
    require(ok, f"{command} 退出码 {code}，期望 {failure or '成功'}\n{text[-2500:]}")
    return text


def texture():
    """Fine natural-scale noise, smooth ramps and high-contrast oblique lines."""
    y, x = np.mgrid[:H, :W]
    noise = np.random.default_rng(1903).normal(0, 20, (H, W))
    detail = 30 * np.sin(0.17 * x + 0.23 * y) + noise
    pattern = np.dstack((35 + 0.78 * x, 45 + y, 157 - 0.18 * x + 14 * np.cos(y / 5)))
    pixels = np.clip(pattern + detail[..., None], 0, 255).astype("uint8")
    pixels[10:34, 8:48] = [235, 45, 15]
    return pixels


def make_inputs(root, env):
    rgb = texture()
    picture = root / "纹理 100%.png"
    Image.fromarray(rgb).save(picture)
    alpha = np.tile(np.linspace(32, 255, W).astype("uint8"), (H, 1))
    alpha[:, W // 2:] = 255
    clear = root / "渐变 alpha.png"
    Image.fromarray(np.dstack((rgb, alpha))).save(clear)
    opaque = root / "带定位的不透明 P3.png"
    Image.fromarray(rgb).save(opaque, icc_profile=P3.read_bytes())
    # Construct true 16-bit RGBA channels, including non-repeating low bytes.
    # Pillow's normal RGB save path would truncate this fixture to eight bits.
    deep = root / "广色域.png"
    array = np.dstack((rgb, alpha)).astype("uint16") * 255
    array += np.random.default_rng(4).integers(0, 480, size=array.shape, dtype="uint16")

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    rows = b"".join(b"\0" + row.tobytes() for row in array.astype(">u2"))
    deep.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 16, 6, 0, 0, 0))
                     + chunk(b"iCCP", b"Display P3\0\0" + zlib.compress(P3.read_bytes()))
                     + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
    run(["exiftool", "-q", "-overwrite_original", "-n", "-Make=TestCamera", "-Model=Format-Q",
         "-DateTimeOriginal=2025:03:10 12:34:56", "-XMP-xmp:Rating=4", "-XMP-dc:Subject=needle",
         "-GPSLatitude=30.5", "-GPSLatitudeRef=N", "-GPSLongitude=120.5", "-GPSLongitudeRef=E",
         "-XMP-photoshop:City=PrivateTown", "-Orientation=6", deep, opaque], root, env)
    return picture, clear, deep, opaque


def signature(path, fmt):
    data = path.read_bytes()
    signatures = {"png": data.startswith(b"\x89PNG\r\n\x1a\n"), "jpeg": data.startswith(b"\xff\xd8") and data.endswith(b"\xff\xd9"),
                  "tiff": data[:4] in (b"II*\0", b"MM\0*"), "webp": data[:4] == b"RIFF" and data[8:12] == b"WEBP"
                  and int.from_bytes(data[4:8], "little") + 8 == len(data),
                  "jpegxl": data.startswith((b"\xff\x0a", b"\0\0\0\x0cJXL \r\n\x87\n")),
                  "heic": data[4:8] == b"ftyp" and b"heic" in data[8:52],
                  "avif": data[4:8] == b"ftyp" and b"avif" in data[8:52]}
    require(path.suffix == "." + SUFFIX.get(fmt, fmt) and signatures[fmt], f"{fmt} 后缀或真实签名错误 {path} {data[:48]!r}")


class Suite:
    def __init__(self, args, root, env):
        self.args, self.root, self.env, self.count = args, root, env, 0
        tools = run([args.cli, "check"], root, env)
        require("Core ML 超分:" in tools and "coreml" in tools and "未启用" not in tools, tools)
        require((VENDOR / "models/coreml/span-photo-x2.mlmodelc").is_dir(), "缺少 SPAN Core ML 模型")
        print(next(line for line in tools.splitlines() if "Core ML 超分" in line), flush=True)
        self.pic, self.alpha, self.deep, self.opaque = make_inputs(root, env)

    def job(self, fmt, *flags, sources=None, cli=None, failure=None, expect=None, require_ai=True):
        self.count += 1
        dest = self.root / f"out-{self.count}"
        dest.mkdir()
        sources = sources or [self.pic]
        batch = len(sources) > 1
        command = [cli or self.args.cli, "batch-image" if batch else "image", *sources]
        log = run([*command, *(["--"] if batch else []), *MODEL, "--output", dest, *flags,
                   *(["--format", fmt] if fmt else [])], self.root, self.env, failure=failure)
        files = sorted(dest.iterdir())
        if failure:
            require(not files, f"无效选项仍留下成品或暂存目录 {files}")
            return
        require(len(files) == len(sources) and all(path.is_file() for path in files), f"成品数量错误或暂存残留 {files}")
        if require_ai:
            require("Core ML" in log and "质量闸门" in log, f"没有走 Core ML 和质量闸门\n{log[-1400:]}")
        if batch:
            require("批量" in log and "失败 0" in log, log[-1000:])
        for path in files:
            expected = expect or fmt or "png"
            if isinstance(expected, dict):
                expected = next(kind for name, kind in expected.items() if path.name.startswith(name))
            signature(path, expected)
        if not batch:
            return files[0], log
        return files, log

    def pixels(self, path, size=(W * 2, H * 2)):
        decoded = self.root / "independent.png"
        decoded.unlink(missing_ok=True)
        if path.suffix == ".jxl":
            run(["djxl", "--quiet", path, decoded], self.root, self.env)
            path = decoded
        if path.suffix in (".heic", ".avif"):
            run(["sips", "-s", "format", "png", path, "--out", decoded], self.root, self.env)
            path = decoded
        with Image.open(path) as image:
            image.load()
            require(image.size == size, f"{path.name} 尺寸 {image.size}，期望 {size}")
            return np.asarray(image.convert("RGBA")).astype("int32")

    def tags(self, file):
        result = run(["exiftool", "-n", "-json", "-G1", "-a", file], self.root, self.env)
        return json.loads(result)[0]

    def verify_tags(self, file, *, keep=False, strip=False):
        tags = self.tags(file)
        values = {k.split(":")[-1]: v for k, v in tags.items()}
        require(values.get("Orientation", 1) == 1 and "P3" in str(values.get("ProfileDescription")), f"{file}: 方向或 P3 配置错误\n{tags}")
        require(values.get("ExifImageWidth", values["ImageWidth"]) == values["ImageWidth"], f"{file}: EXIF 宽度过期")
        if strip:
            require(not {"Model", "DateTimeOriginal", "Rating", "Subject", "Make"}.intersection(values), f"未去除拍摄信息 {tags}")
        else:
            require(values.get("Model") == "Format-Q" and values.get("Rating") == 4
                    and "needle" in str(values.get("Subject")) and values.get("DateTimeOriginal") == "2025:03:10 12:34:56",
                    f"{file}: 未保留 EXIF/XMP {tags}")
        located = [(k, v) for k, v in tags.items() if ("GPS" in k and "VersionID" not in k) or "PrivateTown" in str(v)]
        require((keep and values.get("GPSLatitude") == 30.5 and "PrivateTown" in str(located))
                or (not keep and not located), f"{file}: 位置字段异常 {located}")

    def quality(self):
        png, _ = self.job(None)
        reference = self.pixels(png)
        for fmt in ["jpeg", "webp", "heic", "avif", "jpegxl"]:
            results, errors = [], []
            for q in [60, 83, 100]:
                path, log = self.job(fmt, "--quality", str(q))
                if fmt in ("jpeg", "heic"):
                    require("JGV_PROFILE auditParallel" in log and "JGV_PROFILE beforeValidation" in log, f"{fmt} 未走直写")
                results.append(path.stat().st_size)
                rgba = self.pixels(path)
                errors.append(float(np.mean((rgba[:, :, :3] - reference[:, :, :3]) ** 2)))
                if fmt == "webp":
                    require(b"VP8 " in path.read_bytes(), f"WebP {q} 应为有损码流")
            print(f"{fmt} 60/83/100 字节 {results} RGB 均方误差 {np.round(errors, 3)}", flush=True)
            require(results[0] < results[1] < results[2] and errors[0] > errors[1] > errors[2] > 0,
                    f"{fmt} 质量参数未实际生效")
            if fmt in ("webp", "jpegxl"):
                lossless, _ = self.job(fmt, "--quality", "lossless")
                require(np.array_equal(reference, self.pixels(lossless)), f"{fmt} 无损 RGB 与原生 PNG 不一致")
                if fmt == "webp":
                    require(b"VP8L" in lossless.read_bytes(), "WebP 缺少 VP8L 无损码流")
                print(f"{fmt} 无损逐像素一致 {lossless.stat().st_size} 字节", flush=True)

    def defaults(self):
        for fmt in ("jpeg", "heic", "avif", "jpegxl", "webp"):
            original, _ = self.job(fmt)
            high, _ = self.job(fmt, "--quality", "high")
            ninety, _ = self.job(fmt, "--quality", "90")
            reference = self.pixels(original)
            require(np.array_equal(reference, self.pixels(high)) and np.array_equal(reference, self.pixels(ninety)),
                    f"{fmt} 默认不等于 high 或 90")
            if self.args.baseline and fmt != "webp":
                previous, _ = self.job(fmt, cli=self.args.baseline)
                require(np.array_equal(reference, self.pixels(previous)), f"{fmt} 与上一版默认像素不符")
        for fmt in ("jpeg", "jpegxl"):
            for level, q in (("standard", "80"), ("maximum", "97")):
                preset, _ = self.job(fmt, "--quality", level)
                numeric, _ = self.job(fmt, "--quality", q)
                require(np.array_equal(self.pixels(preset), self.pixels(numeric)), f"{fmt} {level} 映射错误")
        print("默认高画质与三档映射一致" + ("，已对比旧版" if self.args.baseline else ""), flush=True)

    def paths(self):
        for flags, size in [((), (448, 320)), (("--long-edge", "336"), (336, 240)),
                            (("--ai-strength", "0.5"), (448, 320)), (("--protect-text",), (448, 320))]:
            png, _ = self.job("png", *flags, sources=[self.alpha])
            reference = self.pixels(png, size)
            require(reference[..., 3].min() < 64 and reference[..., 3].max() == 255, "透明夹具错误")
            fmt = "jpegxl" if "--ai-strength" in flags else "webp"
            encoded, _ = self.job(fmt, "--quality", "lossless", *flags, sources=[self.alpha])
            actual = self.pixels(encoded, size)
            require(np.array_equal(actual, reference), f"{fmt} {flags} RGBA 无损错误，最大偏差 {np.max(abs(actual - reference))}")
            fallback, log = self.job("jpeg", "--quality", "73", *flags, sources=[self.alpha], expect="png")
            require("改存 PNG" in log and np.array_equal(self.pixels(fallback, size), reference), f"{flags} JPEG 透明回退错误")
        sources = [self.pic, self.alpha]
        batch, log = self.job("webp", "--quality", "lossless", sources=sources)
        require("结构质量闸门" in log, "未覆盖合并批量闸门")
        for path in batch:
            source = next(f for f in sources if path.name.startswith(f.stem))
            png, _ = self.job("png", sources=[source])
            require(np.array_equal(self.pixels(path), self.pixels(png)), f"{path} 批量无损错误")
        mixed, _ = self.job("jpeg", "--quality", "62", sources=sources, expect={self.pic.stem: "jpeg", self.alpha.stem: "png"})
        for path in mixed:
            source = next(f for f in sources if path.name.startswith(f.stem))
            single, _ = self.job("jpeg", "--quality", "62", sources=[source], expect="jpeg" if source == self.pic else "png")
            require(np.array_equal(self.pixels(path), self.pixels(single)), f"{path} 批量质量或透明回退不一致")
        for fmt in ("jpeg", "heic", "avif", "webp", "jpegxl"):
            small, _ = self.job(fmt, "--long-edge", "336", "--quality", "60")
            large, _ = self.job(fmt, "--long-edge", "336", "--quality", "100")
            require(small.stat().st_size < large.stat().st_size
                    and not np.array_equal(self.pixels(small, (336, 240)), self.pixels(large, (336, 240))),
                    f"重采样 {fmt} 质量不生效")
        print("原生直写、批量、保护文字、半强度、长边重采样和透明回退通过", flush=True)

    def tiff(self):
        original = self.tags(self.deep)
        require(original.get("PNG:BitDepth") == 16 and original.get("IFD0:Orientation") == 6, f"16 位夹具无效 {original}")
        ref = None
        for mode, tag in [(None, 5), ("lzw", 5), ("zip", 8), ("none", 1)]:
            extra = ["--tiff-compression", mode] if mode else []
            path, _ = self.job("tiff", *extra, "--long-edge", "336", sources=[self.deep])
            self.verify_tags(path)
            with Image.open(path) as tiff:
                require(tiff.size == (240, 336) and tiff.tag_v2[259] == tag and tuple(tiff.tag_v2[258]) == (16,) * 4,
                        f"TIFF {mode} 位深、压缩码或尺寸不符 {tiff.tag_v2}")
            raw = self.root / "rgba64le.raw"
            run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", path, "-pix_fmt", "rgba64le", "-f", "rawvideo", raw],
                self.root, self.env)
            pixels = np.fromfile(raw, dtype="<u2").reshape(336, 240, 4)
            opaque = pixels[-80:, :, :3]
            fraction = np.mean(opaque % 257 != 0)
            require(fraction > 0.3 and pixels[:40, :, 3].mean() < 18000 and pixels[-40:, :, 3].mean() > 64000,
                    f"{mode} 低位无效、方向或 alpha 错误 {fraction}")
            require(ref is None or np.array_equal(pixels, ref), f"{mode} 非无损压缩")
            ref = pixels
            print(f"TIFF {mode or '默认'} {path.stat().st_size} 字节 tag={tag} RGBA16 低位有效比例={fraction:.2%}", flush=True)
        batch, _ = self.job("tiff", "--tiff-compression", "zip", sources=[self.pic, self.deep])
        for path in batch:
            with Image.open(path) as tiff:
                require(tiff.tag_v2[259] == 8 and set(tiff.tag_v2[258]) == {16}, f"批量 TIFF 无效 {path}")

    def metadata(self):
        for fmt in ("webp", "tiff", "jpeg", "heic", "avif"):
            for flags, keep, strip in [((), False, False), (("--keep-location",), True, False),
                                       (("--strip-metadata",), False, True)]:
                extra = {"webp": ("--quality", "lossless"), "tiff": ("--tiff-compression", "zip")}
                source = self.deep if fmt in extra else self.opaque
                path, _ = self.job(fmt, *flags, *extra.get(fmt, ("--quality", "100")), sources=[source])
                self.verify_tags(path, keep=keep, strip=strip)
                pixels = self.pixels(path, (H * 2, W * 2)) if fmt != "tiff" else None
                if fmt == "webp":
                    require(pixels[:60, :, 3].mean() < 80 and pixels[-60:, :, 3].mean() > 245, "WebP 方向或透明度错误")
        for flags, strip in [((), False), (("--strip-metadata",), True)]:
            fallback, _ = self.job("jpeg", "--quality", "100", *flags, sources=[self.deep], expect="png")
            self.verify_tags(fallback, strip=strip)
        jxl, log = self.job("jpegxl", "--quality", "lossless", sources=[self.opaque])
        require("JPEG XL 格式暂不写入拍摄信息" in log
                and all(value not in str(self.tags(jxl)) for value in ("TestCamera", "PrivateTown", "GPSLatitude")),
                "JPEG XL 拍摄信息限制提示或位置剔除错误")
        print("P3、方向归一、EXIF/XMP、GPS 默认过滤、显式保留与全部剔除通过", flush=True)

    def animated(self):
        source = self.root / "animation.webp"
        frames = [Image.fromarray(np.roll(texture(), x, axis=1)) for x in (0, 9, 25)]
        frames[0].save(source, save_all=True, append_images=frames[1:], lossless=True, loop=2, duration=[90, 120, 60])
        default, _ = self.job(None, sources=[source], expect="webp")
        still, log = self.job("webp", "--quality", "lossless", sources=[source])
        maximum, _ = self.job(None, "--quality", "maximum", sources=[source], expect="webp")
        require("仅影响静态图片" in log and default.read_bytes() == still.read_bytes(),
                "静态无损开关不应改变动图原有档位")
        require(b"VP8 " in default.read_bytes() and b"VP8L" in maximum.read_bytes(), "动图高质量和最高档编码方式回归")
        for path in (default, still, maximum):
            with Image.open(path) as image:
                require(image.size == (W * 2, H * 2) and image.info["loop"] == 2 and image.n_frames == 3,
                        "WebP 动图画布、帧数或循环次数不符")
                for n, delay in enumerate([90, 120, 60]):
                    image.seek(n)
                    image.load()
                    require(image.info["duration"] == delay, "WebP 动图延时改变")
        print("静态无损模式不影响 WebP 动图，动图原有最高档仍无损", flush=True)

    def invalid(self):
        for value in ["59", "101", "90.5", "70%", "+80", "max", "nine", ""]:
            self.job("jpeg", "--quality", value, failure="60–100")
        for fmt in ["png", "tiff"]:
            self.job(fmt, "--quality", "90", failure="数值质量")
        for fmt in ["jpeg", "heic", "avif", "tiff", "png"]:
            self.job(fmt, "--quality", "lossless", failure="无损")
        self.job("jpeg", "--tiff-compression", "lzw", failure="--format tiff")
        self.job("webp", "--long-edge", "16384", failure="16383")
        self.job("tiff", "--tiff-compression", "bad", failure="zip")
        self.job("webp", "--quality", "61", "--quality", "lossless", failure="只能指定一次")
        self.job("tiff", "--tiff-compression", "none", "--tiff-compression", "zip", failure="只能指定一次")
        self.job(None, "--quality", failure="缺少值")
        self.job(None, "--tiff-compression", failure="缺少值")
        run([self.args.cli, "video-upscale", self.pic, "--quality", "80"], self.root, self.env, failure="仅支持图片任务")
        print("CLI 非法参数、互斥、边界和空值拒绝通过", flush=True)

    def cancel(self):
        # Observe the actual libwebp child. Do not replace it with a delayed
        # stub or depend on when CLI stdout happens to be flushed.
        picture = self.root / "cancel.png"
        Image.fromarray(np.tile(texture(), (5, 5, 1))).save(picture)
        destination = self.root / "cancel"
        destination.mkdir()
        log_path = self.root / "cancel.log"
        child = None
        with log_path.open("wb") as log, (self.root / "processes").open("w+b") as pids:
            process = subprocess.Popen([self.args.cli, "image", picture, *MODEL, "--output", destination,
                                        "--format", "webp", "--quality", "lossless", "--ai-strength", "0"],
                                       cwd=PROJECT, env=self.env, start_new_session=True,
                                       stdin=subprocess.DEVNULL, stdout=log, stderr=log)
            try:
                deadline = time.monotonic() + 30
                while process.poll() is None and time.monotonic() < deadline:
                    pids.seek(0)
                    pids.truncate()
                    status = subprocess.run(["pgrep", "-P", str(process.pid), "-f", "libwebp"], stdin=subprocess.DEVNULL,
                                            stdout=pids, stderr=log, timeout=2)
                    if status.returncode == 0:
                        pids.seek(0)
                        child = int(pids.readline())
                        process.send_signal(signal.SIGINT)
                        break
                    time.sleep(0.03)
                code = process.wait(timeout=8)
            finally:
                if process.poll() is None:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()
        message = log_path.read_text(errors="replace")
        require(child and code == 130 and "已取消" in message and not list(destination.iterdir()), message[-1200:])
        try:
            os.kill(child, 0)
        except ProcessLookupError:
            print("已取消正在编码的 libwebp，无子进程和暂存残留", flush=True)
        else:
            raise RuntimeError(f"取消后 FFmpeg 仍存在 {child}")

    def gui(self):
        executable = self.args.cli.parent / "image-quality-gui-test"
        require(executable.is_file(), "请先在 GPU 锁外运行 --build-gui")
        env = dict(self.env, JGV_UI_SMOKE_TEST_ROOT=str(self.root))
        print(run([executable, f"--jgv-ui-smoke-token={uuid4()}", self.pic], self.root, env, timeout=150), flush=True)
        jpg = next((self.root / "gui-jpeg").glob("*.jpg"))
        webp = next((self.root / "gui-webp").glob("*.webp"))
        tif = next((self.root / "gui-tiff").glob("*.tif"))
        reference, _ = self.job("jpeg", "--quality", "74")
        require(np.array_equal(self.pixels(reference), self.pixels(jpg)), "界面质量与 CLI 不一致")
        png, _ = self.job("png")
        require(np.array_equal(self.pixels(png), self.pixels(webp)), "界面 WebP 无损不一致")
        with Image.open(tif) as image:
            require(image.tag_v2[259] == 8 and set(image.tag_v2[258]) == {16}, "界面 TIFF 未采用 ZIP 或位深不正确")
        locked = self.root / "gui-locked" / "导出-336x240.tif"
        signature(locked, "tiff")
        with Image.open(locked) as image:
            require(image.size == (336, 240) and image.tag_v2[259] == 8 and set(image.tag_v2[258]) == {16},
                    "锁定的 TIFF 预设与实际成品不一致")


def build_gui(binary, root):
    """Link the real inspector and AppModel against the specified SwiftPM build."""
    mac = PROJECT / "Sources/JiGuangVisionMac"
    startup = mac / "JiGuangVisionMacApp.swift"
    original = startup.read_text()
    require(original.count("\n@main\n") == 1, "无法定位应用入口")
    entry = root / startup.name
    entry.write_text(original.replace("\n@main\n", "\n"))
    sources = [p for p in sorted(mac.glob("*.swift")) if p != startup]
    package = PROJECT.name.replace("-", "_")
    manifest = PROJECT / ".build/manifest.pif"
    if manifest.exists():
        for item in json.loads(manifest.read_text()):
            for configuration in item["contents"].get("buildConfigurations", []):
                package = configuration.get("buildSettings", {}).get("SWIFT_PACKAGE_NAME", package)
    modules, objects = binary, [binary / "JiGuangVisionCore.o"]
    if not objects[0].exists():
        modules, objects = binary / "Modules", sorted((binary / "JiGuangVisionCore.build").glob("*.swift.o"))
    require(objects and (modules / "JiGuangVisionCore.swiftmodule").exists(), "请先构建对应版本")
    run(["xcrun", "swiftc", "-j", "2", "-target", f"{platform.machine()}-apple-macosx13.0",
         "-swift-version", "6", "-strict-concurrency=complete", "-warn-concurrency", "-warnings-as-errors",
         "-parse-as-library", "-package-name", package, "-I", modules, *objects, *sources, entry,
         SCRIPTS / "image-quality-gui-test.swift", "-o", binary / "image-quality-gui-test"],
        root, os.environ, timeout=300)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, default=PROJECT / ".build/release/jgv-cli")
    parser.add_argument("--baseline", type=Path)
    choices = ("invalid", "quality", "paths", "tiff", "metadata", "defaults", "animated", "cancel")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--only", nargs="+", choices=choices)
    mode.add_argument("--build-gui", action="store_true")
    mode.add_argument("--gui", action="store_true")
    args = parser.parse_args()
    args.cli = args.cli.resolve(strict=True)
    if args.baseline:
        args.baseline = args.baseline.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="jgv-image-quality-") as directory:
        root = Path(directory).resolve()
        if args.build_gui:
            build_gui(args.cli.parent, root)
            return
        for tool in ["ffmpeg", "ffprobe", "exiftool", "djxl", "sips"]:
            require(shutil.which(tool), f"缺少 {tool}")
        (root / "tmp").mkdir()
        env = dict(PATH=os.environ["PATH"], HOME=str(root), CFFIXED_USER_HOME=str(root),
                   TMPDIR=str(root / "tmp") + "/", CFPREFERENCES_AVOID_DAEMON="1", JGV_DISABLE_UPDATES="1",
                   JGV_ISOLATED_TOOL_DISCOVERY="1", JGV_RESOURCES_DIR=str(VENDOR), JGV_PHOTO_PROFILE="1",
                   JGV_PRESETS_FILE=str(root / "presets.json"))
        suite = Suite(args, root, env)
        failures = []
        for name in (["gui"] if args.gui else args.only or choices):
            start = time.monotonic()
            try:
                getattr(suite, name)()
                print(f"通过 {name} {time.monotonic() - start:.2f}s", flush=True)
            except Exception as error:
                print(f"失败 {name} {error}", file=sys.stderr, flush=True)
                failures.append(name)
        require(not failures, f"未通过 {failures}")
        print(f"全部通过，共执行 {suite.count} 个图片任务")


if __name__ == "__main__":
    main()
