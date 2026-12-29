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
                        JGV_UI_SMOKE_TEST_ROOT=str(home), JGV_PRESETS_FILE=str(home / "presets.json"))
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

    def fixtures(self):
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
        driver = self.root / "driver"
        self.run("xcrun", "swiftc", "-j", "2", "-target", f"{platform.machine()}-apple-macosx13.0",
                 "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors", "-warn-concurrency",
                 "-parse-as-library", "-package-name", package, "-I", modules, *objects, "Sources/jgv-selftest/CameraRAWFixture.swift",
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

    def cancel(self):
        folder = self.root / "interrupted"
        def interrupt(process, end):
            while process.poll() is None and time.monotonic() < end:
                if any(folder.glob(".jgv-image-*")):
                    # The processor has opened the registered work root.
                    time.sleep(0.035)
                    self.interrupted = time.monotonic()
                    process.send_signal(signal.SIGINT)
                    return
                time.sleep(0.003)
            raise RuntimeError("取消前未进入 RAW 处理")
        log = self.run(self.cli, "image", self.root / "cancel.DNG", "--output", folder, code=130,
                       observe=interrupt, timeout=30)
        require("已取消" in log and not list(folder.iterdir()), "取消后留有成品或临时文件\n" + log)
        print(f"SIGINT 退出 130，响应 {(time.monotonic() - self.interrupted) * 1000:.0f} ms")

    def verify(self):
        root = self.root
        source = root / "inputs/vertical.dNg"
        bad = root / "invalid"
        bad.mkdir()
        data = source.read_bytes()
        (bad / "truncated.DNG").write_bytes(data[:-500])
        Image.new("RGB", (400, 272), "green").save(bad / "false.dng", "TIFF")
        Image.new("RGB", (400, 272), "blue").save(bad / "false.NEF", "JPEG")
        for ext in ("CR3", "ARW", "rAf", "orf", "RW2"):
            (bad / f"damaged.{ext}").write_bytes(data[:8])
        before = snapshot(root)
        raw = self.metadata(source)
        require(raw["FileType"] == "DNG" and raw["Orientation"] == 6 and raw.get("LensModel") == "JGV Prime 35mm"
                and abs(raw["GPSLatitude"] - 31.2) < 0.0001, "源 DNG 信息错误")
        target = sensor_reference(data)
        probe = self.run(self.cli, "probe", source)
        require(all(field in probe for field in ("256x384", "方向 6", "JGV Test Camera", "JGV Prime 35mm", "0.008", "400"))
                and "31.2" not in probe and "121.4" not in probe, probe)
        print(probe.strip())
        normalized = self.deep(root / "normalized.png")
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
        compare = root / "compare"
        log = self.run(self.cli, "compare", source, "--output", compare, timeout=180)
        crops = list(compare.rglob("preview-source.png"))
        require(len(crops) == 1 and len(list(compare.rglob("*.png"))) == 3 and "局部对比已完成" in log, log)
        require(log.count("JGV_PROFILE cameraRGB16ToFloat16 ") == 2, "原图局部对比未让两侧直接读取高位深裁片\n" + log)
        crop = self.deep(crops[0])
        require(crop.shape == (320, 320, 3) and crop[:, :, 1].std() > 600, "局部对比误用嵌图")
        for broken in sorted(bad.iterdir()):
            output = root / "rejected"
            log = self.run(self.cli, "image", broken, "--output", output, code=1)
            require("无法解码相机 RAW" in log and "16 位 TIFF" in log and not list(output.glob("*")), log)
        print(f"遇到 {len(list(bad.iterdir()))} 个损坏、截断或伪装文件均拒绝")
        self.cancel()
        large, log = self.image("large", root / "cancel.DNG", *fast, "--format", "jpeg")
        require("Core ML · span-photo-x2" in log, log)
        self.capture(large, (4096, 6144))
        require(snapshot(root) == before and not list(root.rglob(".jgv-*")), "写入了原件、旁车或遗留临时文件")


def profile(path):
    with Image.open(path) as image:
        data = image.info.get("icc_profile")
    return ImageCms.getProfileName(ImageCms.ImageCmsProfile(io.BytesIO(data))).strip() if data else ""


def snapshot(root):
    files = [*(root / "inputs").rglob("*"), *(root / "invalid").iterdir(), root / "cancel.DNG"]
    return {p: (p.stat().st_mtime_ns, hashlib.sha256(p.read_bytes()).hexdigest()) for p in files if p.is_file()}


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
    cli = parser.parse_args().cli.resolve()
    require(cli.is_file(), f"未找到 {cli}")
    for tool in ("xcrun", "ffprobe", "ffmpeg", "exiftool"):
        require(shutil.which(tool), f"需要本机 {tool}")
    with tempfile.TemporaryDirectory(prefix="raw-workflow-", dir=PROJECT / ".build") as name:
        workflow = Workflow(Path(name), cli)
        workflow.fixtures()
        workflow.verify()
        print("相机 RAW 全流程通过")


if __name__ == "__main__":
    main()
