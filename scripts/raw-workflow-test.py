#!/usr/bin/env python3
"""Run under the external GPU lock. Uses the local SwiftPM build, no photos or downloads."""

import argparse
import hashlib
import io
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

try:
    import numpy as np
    from PIL import Image, ImageCms
except ImportError:
    fallback = Path("/opt/anaconda3/bin/python3")
    if fallback.is_file() and not fallback.samefile(sys.executable):
        os.execv(fallback, [str(fallback), *sys.argv])
    raise SystemExit("需要已安装 NumPy 与 Pillow 的 Python 3")

PROJECT = Path(__file__).resolve().parents[1]


def require(test, message):
    if not test:
        raise RuntimeError(message)


class Workflow:
    def __init__(self, root, cli):
        self.root = root
        self.cli = cli
        self.counter = 0
        home = root / "home"
        home.mkdir()
        (home / "tmp").mkdir()
        self.env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home / "tmp"),
                        JGV_ISOLATED_TOOL_DISCOVERY="1", JGV_RESOURCES_DIR=str(PROJECT / "vendor"), JGV_PHOTO_PROFILE="1",
                        JGV_UI_SMOKE_TEST_ROOT=str(home), JGV_PRESETS_FILE=str(home / "presets.json"), JGV_DISABLE_UPDATES="1")
        for variable in ("JGV_GENERATIVE_MODELS_DIR", "JGV_DISABLE_COREML_UPSCALE"):
            self.env.pop(variable, None)

    def run(self, *command, code=0, timeout=90, observe=None):
        self.counter += 1
        log = self.root / f"{self.counter}.log"
        with log.open("wb") as output:
            process = subprocess.Popen(command, cwd=PROJECT, env=self.env, stdin=subprocess.DEVNULL,
                                       stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
            end = time.monotonic() + timeout
            try:
                if observe:
                    observe(process, end)
                result = process.wait(timeout=max(0, end - time.monotonic()))
            finally:
                if process.poll() is None:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait(timeout=10)
        text = log.read_text(errors="replace")
        require(result == code, f"{command[:3]} 退出 {result}，预期 {code}\n{text[-3000:]}")
        return text

    def fixtures(self, build_native=None):
        # Only compile the small fixture generator / workspace driver here.
        # Production algorithms come from the existing SwiftPM product.
        build = self.cli.parent
        modules, objects = build, [build / "JiGuangVisionCore.o"]
        if not objects[0].exists():
            modules = build / "Modules"
            objects = sorted((build / "JiGuangVisionCore.build").glob("*.swift.o"))
        require(objects and (modules / "JiGuangVisionCore.swiftmodule").exists(), "请先严格构建完整的 SwiftPM 产品")
        package = PROJECT.name.replace("-", "_")
        pif = next((p for p in (build.parent / "manifest.pif", PROJECT / ".build/manifest.pif") if p.exists()), None)
        if pif:
            for item in json.loads(pif.read_text()):
                for config in item["contents"].get("buildConfigurations", []):
                    package = config.get("buildSettings", {}).get("SWIFT_PACKAGE_NAME", package)
        compiler = ["xcrun", "swiftc", "-j", "2", "-target", f"{platform.machine()}-apple-macosx13.0",
                    "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors", "-warn-concurrency",
                    "-parse-as-library", "-package-name", package, "-I", modules, *objects]
        if build_native:
            # This optional, much larger build runs separately, outside the GPU lock.
            mac = PROJECT / "Sources/JiGuangVisionMac"
            app = mac / "JiGuangVisionMacApp.swift"
            source = app.read_text()
            require(source.count("\n@main\n") == 1, "无法识别应用入口")
            entry = self.root / app.name
            entry.write_text(source.replace("\n@main\n", "\n"))
            self.run(*compiler, *(p for p in sorted(mac.glob("*.swift")) if p != app), entry,
                     "scripts/raw-workspace-tests.swift", "-o", build_native, timeout=300)
            return
        driver = self.root / "driver"
        self.run(*compiler, "Sources/jgv-selftest/CameraRAWFixture.swift",
                 "Sources/JiGuangVisionMac/WorkspaceMetadata.swift", "Sources/JiGuangVisionMac/GUISmokeSession.swift",
                 "Sources/JiGuangVisionMac/WorkspaceMediaLoader.swift", "Sources/JiGuangVisionMac/FinderServices.swift",
                 "scripts/raw-workflow-tests.swift", "-o", driver)
        status = self.run(self.cli, "check")
        require("Core ML 超分: " in status and "models/coreml" in status, status)
        print(status.strip())
        empty = self.root / "missing-generative-models"
        for model in ("VOSRSD2Encoder", "VOSRDINOv2BLayer8", "VOSRDiT05BOneStep", "VOSRLightDecoderExport"):
            (empty / f"{model}.mlmodelc").mkdir(parents=True)
        self.env["JGV_GENERATIVE_MODELS_DIR"] = str(empty)
        try:
            print(self.run(driver, self.root, timeout=150).strip())
        finally:
            self.env.pop("JGV_GENERATIVE_MODELS_DIR")

    def metadata(self, path):
        return json.loads(self.run("exiftool", "-j", "-n", path))[0]

    def deep(self, path, region=None):
        # FFmpeg reads the actual channel samples, independently of ImageIO.
        stream = json.loads(self.run("ffprobe", "-v", "error", "-show_streams", "-of", "json", path))["streams"][0]
        require(stream["pix_fmt"] in {"rgb48be", "rgb48le", "rgba64be", "rgba64le"}, f"{path} 位深错误 {stream['pix_fmt']}")
        data = self.root / "pixels.rgb"
        self.run("ffmpeg", "-nostdin", "-v", "error", "-y", "-i", path, "-frames:v", "1",
                 "-f", "rawvideo", "-pix_fmt", "rgb48le", data)
        pixels = np.fromfile(data, dtype="<u2").reshape((stream["height"], stream["width"], 3))
        # A protected TIFF at 100% AI strength has true source precision
        # inside the protection box and an 8-bit model result outside it.
        samples = pixels if region is None else pixels[region]
        distinct = np.unique(samples[:, :, 1]).size
        require(distinct > 512 and (samples % 257 != 0).mean() > 0.8, f"{path} 疑似 8 位扩展，绿色仅 {distinct} 级")
        print(f"{path.name} {stream['pix_fmt']} {'保护区' if region else ''}绿色 {distinct} 级")
        return pixels

    def capture(self, path, size, *, gps=False, stripped=False, wide=True):
        info = self.metadata(path)
        require((info["ImageWidth"], info["ImageHeight"]) == size and info.get("Orientation", 1) == 1,
                f"{path} 尺寸或方向错误")
        require(("P3" in profile(path)) == wide, f"{path} 色域错误 {profile(path)}")
        if gps:
            require(abs(info["GPSLatitude"] - 31.2) < 0.0001 and abs(info["GPSLongitude"] - 121.4) < 0.0001,
                    f"{path} 没有保留指定位置")
        else:
            require(not any("gps" in key.lower() for key in info), f"{path} 仍含 GPS")
        if stripped:
            require(not {"Make", "Model", "LensModel", "ExposureTime", "ISO"}.intersection(info), f"{path} 未移除拍摄信息")
        else:
            require((info.get("Make"), info.get("Model"), info.get("LensModel"), info.get("ISO")) ==
                    ("JGV", "Test Camera", "JGV Prime 35mm", 400) and
                    abs(info.get("ExposureTime", 0) - 0.008) < 1e-6 and info.get("FNumber") == 2.8,
                    f"{path} 拍摄信息丢失 {info}")
        require("DNGVersion" not in info and "CFAPattern" not in info, f"{path} 残留传感器存储标记")

    def image(self, name, source, *args, observe=None):
        folder = self.root / name
        log = self.run("/usr/bin/time", "-l", self.cli, "image", source, "--output", folder, *args,
                       observe=observe, timeout=150)
        peak = next(line.split()[0] for line in log.splitlines() if "maximum resident set size" in line)
        print(f"{name} 最大常驻内存 {peak} 字节")
        files = list(folder.glob("*"))
        require(len(files) == 1 and files[0].is_file() and "相机 RAW 显影" in log, f"{name} 未进入 RAW 路径\n{log}")
        return files[0], log

    def observe_input(self, process, end):
        while process.poll() is None and time.monotonic() < end:
            for path in (self.root / "default").glob(".jgv-image-*/oriented-input.png"):
                try:
                    data = path.read_bytes()
                except FileNotFoundError:
                    continue
                if data.endswith(b"IEND\xaeB\x60\x82"):
                    (self.root / "model-input.png").write_bytes(data)
                    return
            time.sleep(0.005)
        raise RuntimeError("默认 Core ML 路径未观察到完整工作图")

    def cancel(self, batch=False, writing=False):
        folder = self.root / ("interrupted-write" if writing else "interrupted-batch" if batch else "interrupted")
        source = self.root / ("camera24.DNG" if writing else "cancel.DNG")
        command = ("image", source)
        if batch:
            second = self.root / "cancel-two.dng"
            shutil.copyfile(source, second)
            command = ("batch-image", source, second, "--", "--model", "photo-fast", "--ai-strength", "0.5")

        def interrupt(process, end):
            log = self.root / f"{self.counter}.log"
            while process.poll() is None and time.monotonic() < end:
                if writing:
                    try:
                        ready = any(p.stat().st_size > 256 * 1024 for p in folder.glob(".jgv-image-*/.jgv-raw-*.png"))
                    except FileNotFoundError:
                        ready = False
                elif batch:
                    ready = b"JGV_PROFILE cameraRGB16ToFloat16 " in log.read_bytes()
                else:
                    ready = any(folder.glob(".jgv-image-*"))
                if ready:
                    if not batch and not writing:
                        time.sleep(0.035)
                    self.interrupted = time.monotonic()
                    process.send_signal(signal.SIGINT)
                    return
                time.sleep(0.003)
            raise RuntimeError("取消前未进入 RAW 处理")
        log = self.run(self.cli, *command, "--output", folder, code=130,
                       observe=interrupt, timeout=30)
        require("已取消" in log and not list(folder.iterdir()), "取消后留有成品或临时文件\n" + log)
        elapsed = time.monotonic() - self.interrupted
        phase = "24 MP 工作图写入" if writing else "批量推理" if batch else "单张显影"
        print(f"{phase} SIGINT 退出 130，响应 {elapsed * 1000:.0f} ms")
        require(elapsed <= 1, "取消响应超过 1 秒")

    def mixed_batch(self, source, reference):
        # Mix a camera file with a normal JPEG whose name resembles a staging
        # file. The latter must be byte-identical after grouping and standalone.
        plain = self.root / "oriented-input.jpg"
        with Image.open(self.root / "normalized.png") as picture:
            picture.convert("RGB").save(plain, quality=94)
        recipe = ("--model", "photo-fast", "--format", "tiff")
        alone = self.root / "ordinary"
        log = self.run(self.cli, "image", plain, "--output", alone, *recipe)
        require("cameraRGB16ToFloat16" not in log, log)
        output = self.root / "mixed"
        log = self.run(self.cli, "batch-image", source, plain, "--", "--output", output, *recipe)
        require(log.count("JGV_PROFILE cameraRGB16ToFloat16 ") == 1 and "AI 批量图片超分" in log, log)
        ordinary, = alone.glob("*.tif")
        grouped, = output.glob("oriented-input*.tif")
        raw, = output.glob("vertical*.tif")
        with Image.open(ordinary) as first, Image.open(grouped) as second:
            require(np.array_equal(np.asarray(first), np.asarray(second)), "混合批量改变了普通 JPG 的处理结果")
        self.capture(raw, (512, 768))
        check_pixels(raw, reference)
        print("混合批量中只有 RAW 进入高位深张量，普通 JPEG 单张与合批像素一致")

    def location(self, source):
        # Generate a second DNG in the private fixture directory, so location
        # exists independently in the GPS IFD, XMP and IPTC. Never edit input.
        tagged = self.root / "locations.DNG"
        self.run("exiftool", "-n", "-o", tagged, "-XMP-exif:GPSLatitude=31.2", "-XMP-exif:GPSLongitude=121.4",
                 "-XMP-photoshop:City=JGVTestTown", "-IPTC:City=JGVTestTown", "-XMP-iptcCore:Location=JGVTestTown", source)
        before = tagged.stat().st_mtime_ns, hashlib.sha256(tagged.read_bytes()).digest()
        fields = json.loads(self.run("exiftool", "-n", "-a", "-G1", "-j", tagged))[0]
        require(all(key in fields for key in ("GPS:GPSLatitude", "XMP-exif:GPSLatitude", "IPTC:City",
                                               "XMP-photoshop:City", "XMP-iptcCore:Location")), "未写入独立定位字段")
        result, _ = self.image("privacy", tagged, "--model", "photo-fast", "--format", "jpeg")
        self.capture(result, (512, 768))
        fields = self.run("exiftool", "-n", "-a", "-G1", "-j", result)
        require("GPS" not in fields and "JGVTestTown" not in fields and b"JGVTestTown" not in result.read_bytes(),
                "位置从第二份 XMP 或 IPTC 泄露")
        require(before == (tagged.stat().st_mtime_ns, hashlib.sha256(tagged.read_bytes()).digest()), "相机元数据被改写")
        print("GPS IFD、XMP 和 IPTC 的独立位置字段均已移除")

    def burst(self):
        output = self.root / "burst"
        files = [self.root / name for name in ("cancel.DNG", "cancel-two.dng", "cancel-three.DNG")]
        shutil.copyfile(files[0], files[2])
        log = self.run("/usr/bin/time", "-l", self.cli, "batch-image", *files, "--", "--model", "photo-fast",
                       "--format", "jpeg", "--output", output, timeout=180)
        rss = int(next(line.split()[0] for line in log.splitlines() if "maximum resident set size" in line))
        peak = int(next(line.split()[0] for line in log.splitlines() if "peak memory footprint" in line))
        after = [int(line.split()[4]) for line in log.splitlines() if line.startswith("JGV_PROFILE total ")]
        print(f"连续三张 6 MP RAW，RSS {rss}，物理峰值 {peak}，逐项结束 {after}")
        require(0 < rss <= 1200 * 2**20 and 0 < peak <= 1200 * 2**20 and len(after) == 3 and
                after[-1] - after[0] < 96 * 2**20, "连续 RAW 处理峰值或末项增长过大")
        require(log.count("JGV_PROFILE cameraRGB16ToFloat16 ") == 3 and len(list(output.glob("*.jpg"))) == 3, log)
        for path in output.glob("*.jpg"):
            self.capture(path, (4096, 6144))

    def verify(self, native=None):
        root = self.root
        source = root / "inputs/vertical.dNg"
        bad = root / "invalid"
        bad.mkdir()
        data = source.read_bytes()
        (bad / "truncated.DNG").write_bytes(data[:-500])
        for name, changed in damaged_negatives(data):
            (bad / name).write_bytes(changed)
        Image.new("RGB", (400, 272), "green").save(bad / "false.dng", "TIFF")
        Image.new("RGB", (400, 272), "blue").save(bad / "false.NEF", "JPEG")
        for ext in ("CR3", "ARW", "rAf", "orf", "RW2"):
            (bad / f"damaged.{ext}").write_bytes(data[:8])
        before = snapshot(root)
        if native:
            print(self.run(native.resolve(), root, timeout=180).strip())
            self.capture(next((root / "workspace-results").glob("*.png")), (512, 768))
            self.capture(next((root / "workspace-results").glob("*.jpg")), (1152, 768), wide=False)
        raw = self.metadata(source)
        require(raw["FileType"] == "DNG" and raw["Orientation"] == 6 and raw.get("LensModel") == "JGV Prime 35mm"
                and abs(raw["GPSLatitude"] - 31.2) < 0.0001, "源 DNG 信息错误")
        target = sensor_reference(data)
        probe = self.run(self.cli, "probe", source)
        require(all(field in probe for field in ("256x384", "方向 6", "JGV Test Camera", "JGV Prime 35mm", "0.008", "400"))
                and "31.2" not in probe and "121.4" not in probe, probe)
        print(probe.strip())
        normalized = self.deep(root / "normalized.png")
        require(np.array_equal(self.deep(root / "workspace.png"), normalized),
                "分带写入未逐位保持 ImageIO 独立写出的显影画布")
        require(np.array_equal(self.deep(root / "bands.png"), self.deep(root / "reference.png")),
                "跨分带或末尾不足整带处有像素差异")
        print("分带工作图与 ImageIO 独立编码的 1024×640 RGB16 画布全通道相同")
        tensor = np.fromfile(root / "input.f16", dtype="<f2").reshape(3, 384, 256).transpose(1, 2, 0)
        expected = (normalized.astype(np.float64) / 65535).astype(np.float16)
        rounded = (np.rint(normalized.astype(np.float64) / 257) / 255).astype(np.float16)
        changed = np.count_nonzero(tensor != rounded)
        require(np.array_equal(expected, tensor) and changed > tensor.size * 0.8 and
                np.unique(tensor[:, :, 1]).size > 512, "模型张量未直接保留工作图的低位，或通道/行序不符")
        print(f"Float16 张量 {tensor.size} 个通道样本逐位一致，绿色 {np.unique(tensor[:, :, 1]).size} 级，"
              f"{changed} 个样本区别于 UInt8 路径")
        generated = root / "generative-input.png"
        self.capture(generated, (256, 384), stripped=True)
        require(np.array_equal(self.deep(generated), normalized), "生成式输入与原图显影不一致")
        other = self.deep(root / "level.png")
        require(normalized.shape == (384, 256, 3) and np.mean(np.abs(normalized.astype(float) - np.rot90(other, -1))) < 40,
                "DNG 方向有误或重复转正")
        for number, expected in [(2, np.fliplr(other)), (3, np.rot90(other, 2)), (4, np.flipud(other)),
                                 (5, other.transpose(1, 0, 2)), (7, np.rot90(other.transpose(1, 0, 2), 2)),
                                 (8, np.rot90(other))]:
            oriented = self.deep(root / f"direction-{number}.png")
            require(oriented.shape == expected.shape and np.mean(np.abs(oriented.astype(float) - expected)) < 40,
                    f"DNG 方向 {number} 翻转或旋转错误")
        print("八种 EXIF 方向与独立旋转、镜像对照均吻合")
        for name in ("row", "workspace", "review", "fidelity", "normalized"):
            check_pixels(root / f"{name}.png", target)
        default, log = self.image("default", source, observe=self.observe_input)
        require("Core ML · realesrgan-x4plus" in log and "质量闸门" in log, log)
        require(log.count("JGV_PROFILE cameraRGB16ToFloat16 ") == 1, "默认模型未走高位深张量路径\n" + log)
        work = root / "model-input.png"
        staged = self.deep(work)
        self.capture(work, (256, 384), stripped=True)
        require(np.mean(np.abs(staged.astype(float) - normalized)) < 40, "生产 Core ML 工作图像素不一致")
        self.capture(default, (512, 768))
        check_pixels(default, target)
        print(self.run(self.cli, "audit-image", source, default, "--scale", "2").strip())

        fast = ("--model", "photo-fast")
        jpg, log = self.image("fast", source, *fast, "--format", "jpeg", "--keep-location")
        require("Core ML · span-photo-x2" in log and jpg.suffix == ".jpg", log)
        require(log.count("JGV_PROFILE cameraRGB16ToFloat16 ") == 1, "照片直写未走高位深张量路径\n" + log)
        self.capture(jpg, (512, 768), gps=True)
        self.location(source)
        square, log = self.image("square", source, *fast, "--fit-display", "512x512", "--display-fit", "fill", "--tta")
        require(log.count("JGV_PROFILE cameraRGB16ToFloat16 ") == 1, "裁切后没有把 RAW 低位传入模型\n" + log)
        self.capture(square, (512, 512))
        check_pixels(square, target[32:160, :])
        compatible, _ = self.image("compatible", source, "--preset", root / "camera.jgvpreset", "--strip-metadata")
        self.capture(compatible, (512, 768), wide=False, stripped=True)
        check_pixels(compatible, target)
        for value in ("0", "0.5"):
            tiff, log = self.image("deep-" + value, source, *fast, "--format", "tiff", "--ai-strength", value)
            self.capture(tiff, (512, 768))
            pixels = self.deep(tiff)
            check_pixels(tiff, target)
            require(("Core ML · span-photo-x2" in log) == (value != "0"), log)
            if value == "0":
                protected, = (root / "protected").glob("*.tif")
                self.capture(protected, (512, 768))
                box = np.s_[96:288, 128:384]
                control = np.s_[480:672, 128:384]
                mixed = self.deep(protected, box)
                delta = np.abs(mixed.astype(np.int32) - pixels)
                inside, outside = delta[box], delta[control]
                require(inside.max() == 0 and outside.mean() > 100, "相机原件的手动保护框、方向或位深不一致")
                require((mixed[control] % 257 == 0).all(), "对照区域不是原生 AI 推理结果")
                print(f"保护区最大通道误差 {inside.max()}，镜像对照区域平均差 {outside.mean():.1f}")

        folder = root / "inputs/output"
        folder.mkdir()
        (folder / "skip.DNG").write_bytes(b"not an image")
        log = self.run(self.cli, "batch-image", root / "inputs", bad / "truncated.DNG", "--",
                       *fast, "--ai-strength", "0.5", "--output", folder, code=2)
        require("尝试 3，成功 2，失败 1" in log and "Core ML · span-photo-x2" in log and
                "AI 批量图片超分" in log and "无法解码相机 RAW" in log, log)
        require(log.count("JGV_PROFILE cameraRGB16ToFloat16 ") == 2, "批量工作图未按项进入高位深张量\n" + log)
        outputs = sorted(folder.rglob("*.png"))
        require(len(outputs) == 2, log)
        for path in outputs:
            portrait = "vertical" in path.name
            self.capture(path, (512, 768) if portrait else (768, 512))
            check_pixels(path, target if portrait else np.rot90(target))
        print("递归目录批量 2 成功 1 失败，已排除输出子树")
        shutil.rmtree(folder)
        self.mixed_batch(source, target)
        compare = root / "compare"
        log = self.run(self.cli, "compare", source, "--output", compare, timeout=180)
        crops = list(compare.rglob("preview-source.png"))
        require(len(crops) == 1 and len(list(compare.rglob("*.png"))) == 3 and "局部对比已完成" in log, log)
        require(log.count("JGV_PROFILE cameraRGB16ToFloat16 ") == 2, "原图局部对比未让两侧直接读取高位深裁片\n" + log)
        crop = self.deep(crops[0])
        require(crop.shape == (320, 320, 3) and crop[:, :, 1].std() > 600, "局部对比误用嵌图")
        for broken in sorted(bad.iterdir()):
            output = root / "rejected"
            info = self.run(self.cli, "probe", broken, code=1)
            require("无法解码相机 RAW" in info and "16 位 TIFF" in info, info)
            log = self.run(self.cli, "image", broken, "--output", output, code=1)
            require("无法解码相机 RAW" in log and "16 位 TIFF" in log and not list(output.glob("*")), log)
        print(f"遇到 {len(list(bad.iterdir()))} 个损坏、截断或伪装文件均拒绝")
        self.cancel()
        self.cancel(writing=True)
        self.cancel(batch=True)
        large, log = self.image("large", root / "cancel.DNG", *fast, "--format", "jpeg")
        require("Core ML · span-photo-x2" in log, log)
        self.capture(large, (4096, 6144))
        self.burst()
        full, log = self.image("camera24", root / "camera24.DNG", *fast, "--format", "jpeg")
        self.capture(full, (8064, 12096))
        require("JGV_PROFILE cameraRGB16ToFloat16 " in log and "质量闸门" in log, log)
        peak = int(next(line.split()[0] for line in log.splitlines() if "peak memory footprint" in line))
        print(f"24 MP RAW → 8064×12096，物理峰值 {peak}")
        require(0 < peak <= 2048 * 2**20, "24 MP RAW 占用超限")
        require(snapshot(root) == before and not list(root.rglob(".jgv-*")), "写入了原件、旁车或遗留临时文件")


def profile(path):
    with Image.open(path) as image:
        data = image.info.get("icc_profile")
    return ImageCms.getProfileName(ImageCms.ImageCmsProfile(io.BytesIO(data))).strip() if data else ""


def snapshot(root):
    files = [*(root / "inputs").rglob("*"), *(root / "invalid").iterdir(), root / "cancel.DNG",
             root / "camera24.DNG", root / "bands.dng"]
    return {p: (p.stat().st_mtime_ns, hashlib.sha256(p.read_bytes()).hexdigest()) for p in files if p.is_file()}


def damaged_negatives(data):
    def slot(offset, tag):
        count, = struct.unpack_from("<H", data, offset)
        return next(index + 8 for index in range(offset + 2, offset + 2 + 12 * count, 12)
                    if struct.unpack_from("<H", data, index)[0] == tag)
    sensor, = struct.unpack_from("<I", data, slot(8, 330))
    jpeg, = struct.unpack_from("<I", data, slot(8, 273))
    for name, offset, value in (
            ("invalid-camera", slot(8, 50708) - 8, 50705), ("no-matrix", slot(8, 50721) - 8, 50718),
            ("short-strip", slot(sensor, 279), 8), ("points-to-jpeg", slot(sensor, 273), jpeg),
            ("false-compression", slot(sensor, 259), 7), ("invalid-cfa", slot(sensor, 33422), 0),
            ("oversized-array", slot(sensor, 273) - 4, 0xffffffff), ("bad-offset", slot(8, 330), 0xffffffff),
            ("invalid-orientation", slot(8, 274), 13), ("newer-decoder-required", slot(8, 50707), 2)):
        copy = bytearray(data)
        struct.pack_into("<H" if name in {"invalid-camera", "no-matrix"} else "<I", copy, offset, value)
        yield name + ".DNG", copy
    yield "renamed.CR3", data


def sensor_reference(data):
    # Parse the IFD offsets directly. Compare the outputs with sensor levels,
    # independent of Core Image, and check the real decoy JPEG separately.
    def fields(offset):
        count, = struct.unpack_from("<H", data, offset)
        entries = [struct.unpack_from("<HHII", data, offset + 2 + n * 12) for n in range(count)]
        return {tag: value for tag, _, _, value in entries}
    main = fields(8)
    raw = fields(main[330])
    preview = Image.open(io.BytesIO(data[main[273]:main[273] + main[279]]))
    require(preview.size == (96, 64) and np.array(preview)[:, :, 1].max() < 5, "嵌图非独立洋红 JPEG")
    require(raw[262] == 32803 and raw[258] == 16 and raw[277] == 1 and raw[33422] == 0x02010100,
            "主图不是 16 位单平面 RGGB 传感器")
    cfa = np.frombuffer(data, dtype="<u2", count=raw[279] // 2, offset=raw[273]).reshape(raw[257], raw[256])
    require(cfa.shape == (272, 400) and raw[50717] == 16383, "CFA 存储尺寸错误")
    green = (cfa[8:-8:2, 9:-8:2] + cfa[9:-8:2, 8:-8:2]) / 2
    return np.rot90(np.sqrt(green), -1)


def check_pixels(path, target):
    with Image.open(path) as image:
        green = np.array(image.convert("RGB").resize((target.shape[1], target.shape[0])))[:, :, 1]
    score = np.corrcoef(target.ravel(), green.ravel())[0, 1]
    require(score > 0.97 and green.std() > 15, f"{path} 传感器相关性不符 {score:.5f}")
    print(f"{path.name} 传感器相关性 {score:.5f}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("cli", nargs="?", type=Path, default=PROJECT / ".build/release/jgv-cli")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--build-native", type=Path, help="只编译原生 AppModel 驱动到指定路径，须在 GPU 锁外运行")
    mode.add_argument("--native", type=Path, help="加测已编译的原生 AppModel 驱动")
    args = parser.parse_args()
    cli = args.cli.resolve()
    require(cli.is_file(), f"未找到 {cli}")
    for tool in ("xcrun", "ffprobe", "ffmpeg", "exiftool"):
        require(shutil.which(tool), f"需要本机 {tool}")
    with tempfile.TemporaryDirectory(prefix="raw-workflow-", dir=PROJECT / ".build") as name:
        workflow = Workflow(Path(name), cli)
        workflow.fixtures(args.build_native)
        if args.build_native:
            return
        workflow.verify(args.native)
        print("相机 RAW 全流程通过")


if __name__ == "__main__":
    main()
