#!/usr/bin/env python3
"""Local acceptance for #1, #2 and #5. Take /tmp/jgv-gpu.lock once around this script.
No Python packages required. Requires FFmpeg, exiftool, the local release binaries and models.
For AppKit state acceptance build the debug products, run --build-native outside
the GPU lock, then run --native under the same lock as the CLI tests.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import signal
import statistics
import struct
import subprocess
import sys
import tempfile
import time
import uuid
import zlib

ROOT = Path(__file__).resolve().parents[1]
NATIVE = ROOT / ".build/photo-native/PhotoWindowTests"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def png(path, width, height, color, alpha=False):
    def chunk(name, body):
        return (struct.pack(">I", len(body)) + name + body +
                struct.pack(">I", zlib.crc32(name + body)))
    header = struct.pack(">IIBBBBB", width, height, 8, 6 if alpha else 2, 0, 0, 0)
    rows = b"".join(b"\0" + b"".join(bytes(color(x, y)) for x in range(width)) for y in range(height))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) +
                     chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def p3_tiff(path, orientation):
    # Deliberately use odd dimensions and low-bit steps that cannot survive an
    # eight-bit round trip. The same upright pattern is stored in two rotations.
    width, height = 257, 193
    profile = Path("/System/Library/ColorSync/Profiles/Display P3.icc").read_bytes()

    def pixel(x, y):
        u, v = (height - 1 - y, x) if orientation == 6 else (y, width - 1 - x)
        if u < 130 and 64 <= v < 140:
            index = u // 8 + 17 * ((v - 64) // 8)
            return struct.pack("<HHH", 35551 + index, 2352 + 2 * index, 4210 + index * 3)
        return struct.pack("<HHH", 1011 + u * 260, 2093 + v * 183, 56881 - u * 175)

    data = b"".join(pixel(x, y) for y in range(height) for x in range(width))
    offset = 8 + 2 + 12 * 12 + 4
    tags = [(256, 4, 1, width), (257, 4, 1, height), (258, 3, 3, offset), (259, 3, 1, 1),
            (262, 3, 1, 2), (273, 4, 1, offset + 6), (274, 3, 1, orientation), (277, 3, 1, 3),
            (278, 4, 1, height), (279, 4, 1, len(data)), (284, 3, 1, 1),
            (34675, 7, len(profile), offset + 6 + len(data))]
    path.write_bytes(struct.pack("<2sHIH", b"II", 42, 8, len(tags)) +
                     b"".join(struct.pack("<HHII", *tag) for tag in tags) +
                     struct.pack("<IHHH", 0, 16, 16, 16) + data + profile)


def rgb(x, y):
    return (x % 245 + 5, (y * 2) % 239 + 10, 35 + (x // 16 + y // 12) % 2 * 145)


class Workflow:
    def __init__(self, args, work):
        self.work = work
        self.cli, self.tests = args.cli.resolve(), args.selftest.resolve()
        self.baseline = args.baseline.resolve() if args.baseline else None
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("JGV_")}
        self.env.update(HOME=str(work), TMPDIR=str(work), CFFIXED_USER_HOME=str(work),
                        JGV_RESOURCES_DIR=str(ROOT / "vendor"), JGV_ISOLATED_TOOL_DISCOVERY="1",
                        JGV_UI_SMOKE_TEST_ROOT=str(work), JGV_PRESETS_FILE=str(work / "presets.json"))
        self.count = 0
        self.image = work / "原图 01.png"
        self.rotated = work / "P3-6.tiff"

    def run(self, *command, timeout=100, failure=None, cancel=None):
        self.count += 1
        log = self.work / f"task-{self.count}.log"
        with log.open("wb") as stream:
            process = subprocess.Popen(list(map(str, command)), env=self.env, cwd=ROOT,
                                       stdin=subprocess.DEVNULL, stdout=stream, stderr=subprocess.STDOUT,
                                       start_new_session=True)
            try:
                if cancel:
                    deadline = time.monotonic() + 30
                    while not list(cancel.glob(".jgv-image-*/source-*")):
                        require(time.monotonic() < deadline and process.poll() is None, "未进入照片工作目录")
                        time.sleep(0.002)
                    start = time.monotonic()
                    process.send_signal(signal.SIGINT)
                code = process.wait(timeout=timeout)
            except BaseException:
                if process.poll() is None:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait(timeout=8)
                raise
        text = log.read_text(errors="replace")
        if cancel:
            require(code == 130 and "取消" in text, f"取消状态异常 {code} {text[-900:]}")
            print(f"取消退出 130，信号至清理完成 {time.monotonic()-start:.3f} 秒")
        elif failure:
            require(code > 0 and failure in text, f"错误诊断应包含 {failure}，实际 {code} {text[-900:]}")
        else:
            require(code == 0, f"{command[:4]} 退出 {code}\n{text[-1600:]}")
        return text

    def setup(self):
        for tool in [self.cli, self.tests, "ffmpeg", "exiftool"]:
            require(shutil.which(str(tool)), f"找不到 {tool}")
        check = self.run(self.cli, "check")
        core = next((line for line in check.splitlines() if line.startswith("Core ML 超分")), "")
        require("缺少" not in core and "coreml" in core.lower(), check)
        for model in ["span-photo-x2", "realesrgan-x4plus", "realesrnet-x4plus"]:
            require((ROOT / f"vendor/models/coreml/{model}.mlmodelc").is_dir(), f"缺少真实模型 {model}")
        print(core)
        png(self.image, 323, 193, rgb)
        for orientation in [6, 8]:
            path = self.work / f"P3-{orientation}.tiff"
            p3_tiff(path, orientation)
            self.run("exiftool", "-q", "-overwrite_original", "-Make=JGV", "-Model=Photo Camera", "-ISO=800",
                     "-GPSLatitude=31.5", "-GPSLatitudeRef=N", "-GPSLongitude=120.25", "-GPSLongitudeRef=E", path)

    def tags(self, path):
        return json.loads(self.run("exiftool", "-j", "-n", "-ImageWidth", "-ImageHeight", "-BitsPerSample",
                                   "-Orientation", "-ProfileDescription", "-ISO", "-Make", "-Model", "-GPSLatitude",
                                   "-GPSLongitude", path))[0]

    def pixels(self, path, fmt="rgb24"):
        raw = self.work / "inspect.raw"
        self.run("ffmpeg", "-nostdin", "-v", "error", "-y", "-i", path,
                 "-frames:v", 1, "-pix_fmt", fmt, "-f", "rawvideo", raw)
        return raw.read_bytes()

    def job(self, name, *flags, source=None, batch=None):
        folder = self.work / name
        command = ["batch-image", *batch, "--"] if batch else ["image", source or self.image]
        log = self.run(self.cli, *command, "--model", "photo-fast", "--output", folder, *flags)
        if "--ai-strength" in flags and flags[flags.index("--ai-strength") + 1] == "0":
            require("Core ML · 推理" not in log, "原图插值误用网络")
        else:
            require("Core ML · 推理" in log, f"未命中真实 Core ML 推理 {log[-600:]}")
        outputs = [Path(line.split("：", 1)[1]) for line in log.splitlines() if line.startswith("输出：")]
        require(len(outputs) == (len(batch) if batch else 1) and all(p.is_file() for p in outputs), log[-1200:])
        require(not list(folder.glob(".jgv-*")), f"{name} 遗留工作目录")
        return outputs if batch else outputs[0]

    def levels(self):
        w, h = 192, 128
        source = self.work / "网格噪声.png"
        randomizer = random.Random(92)

        def grid(x, y):
            n = randomizer.randint(-7, 7)
            value = (60 if x < w // 2 else 176) + ((x // 8 + y // 8) % 2) * 14 + n
            return (value, value + 5, value + 11)
        png(source, w, h, grid)

        def metrics(path):
            values = self.pixels(path)
            require(len(values) == w*h*12, "网格输出尺寸有误")
            def at(x, y):
                return values[3*(y*w*2 + x)]
            noise, seams, contrast = [], [], []
            for y in range(4, 2*h-4):
                if not 4 <= y % 16 <= 11:
                    continue
                for x in range(16, 2*w-16, 16):
                    patch = [at(x+i, y) for i in range(4, 12)]
                    noise.append(statistics.pstdev(patch))
                    jump = abs(at(x-1, y) - at(x, y))
                    if x == w:
                        contrast.append(abs(at(x-6, y) - at(x+6, y)))
                    else:
                        seams.append(jump)
            return tuple(round(statistics.mean(samples), 4) for samples in (noise, seams, contrast))

        for strength in ["0", "1"]:
            data = [metrics(self.job(f"清理-{strength}-{level}", "--ai-strength", strength, "--pre-denoise", level,
                                     source=source)) for level in ["off", "light", "standard"]]
            print(f"AI {strength} 降噪 关闭/轻度/标准（平区标准差、块缝跳变、强边反差） {data}")
            require(data[0][0] > data[1][0] > data[2][0] and data[2][0] < data[0][0] * .8, "平区降噪未生效")
            require(data[0][1] > data[1][1] > data[2][1] and data[2][1] < data[0][1] * .8, "去块未生效")
            require(data[2][2] >= data[0][2] * .94, "强边缘对比退化")
        sharp = [metrics(self.job("锐化-" + level, "--sharpen", level, "--ai-strength", "0", source=source))[1]
                 for level in ["off", "light", "standard"]]
        require(sharp[0] < sharp[1] < sharp[2], f"锐化未提升微对比 {sharp}")
        print("三级锐化块缝局部对比", sharp)
        compressed = self.work / "强压缩.jpg"
        # Use a native still JPEG. ImageIO can return a non-complete status
        # for the FFmpeg MJPEG packet even when vImage has decoded its pixels.
        self.run("/usr/bin/sips", "-s", "format", "jpeg", "-s", "formatOptions", "18", source, "--out", compressed)
        trial = [metrics(self.job("实压缩-" + level, "--pre-denoise", level, source=compressed))
                 for level in ["off", "standard"]]
        print("强压缩 JPEG 真实模型清理前后", trial)
        require(trial[1][1] < trial[0][1] * .8 and trial[1][2] > trial[0][2] * .94,
                "真实 JPEG 的块缝未改善或强边缘损失")

    def crop(self):
        for a, b in [(16, 9), (3, 2), (4, 3), (1, 1), (9, 16), (2, 3), (3, 4)]:
            n = min(323 // a, 193 // b)
            width, height = a*n, b*n
            path = self.job(f"边缘-{a}x{b}", "--crop", f"{a}:{b}", "--crop-focus", "1,1", "--ai-strength", "0",
                            "--name-template", "{name}-{width}x{height}")
            require(path.name == f"原图 01-{2*width}x{2*height}-crop{a}x{b}-p1.0_1.0.png", path)
            pixels = self.pixels(path)
            require(len(pixels) == width*height*12, path)
            sample = pixels[(6*2*width+6)*3: (6*2*width+6)*3+3]
            require(max(abs(sample[c]-rgb(323-width+3, 193-height+3)[c]) for c in (0, 1)) <= 2,
                    f"右下焦点原点错误 {path.name} {list(sample)}")
        free = self.job("自由", "--crop", "free", "--crop-size", "0.5,0.4", "--width", "324")
        require("-cropfree0.5x0.4-center" in free.name and len(self.pixels(free)) == 324*154*3, "自由裁切或指定像素不符")
        print("323×193 右下焦点全部 7 种有向比例实测，自由居中后宽 324 高 154")

    def consistency(self):
        other = self.work / "第二张.png"
        shutil.copyfile(self.image, other)
        args = ["--pre-denoise", "light", "--crop", "3:2", "--crop-focus", "1,0", "--grain", "68",
                "--sharpen", "standard", "--ai-strength", "0.61"]
        single = self.job("单张", *args, "--grain-seed", "123")
        group = self.job("批量", *args, "--grain-seed", "123", batch=[self.image, other])
        pixels = self.pixels(single)
        require(all(self.pixels(path) == pixels for path in group), "真实模型单张与批量未逐像素一致")
        changed = self.pixels(self.job("换种子", *args, "--grain-seed", "124"))
        distinct = sum(a != b for a, b in zip(changed, pixels))
        require(len(pixels) == len(changed) and distinct > len(pixels)//3, "颗粒种子未改变输出")
        print(f"真实单批三份一致，RGB SHA256 {hashlib.sha256(pixels).hexdigest()}，换种子改变 {distinct} 通道")
        def grain_only(percent):
            return self.pixels(self.job(f"弱颗粒-{percent}", "--ai-strength", "0", "--grain", percent,
                                        "--crop", "1:1"))
        zero, low, full = (grain_only(percent) for percent in ["0", "1", "100"])
        weak = [abs(a-b) for a, b in zip(zero, low)]
        strong = [abs(a-b) for a, b in zip(zero, full)]
        require(0 < sum(weak) < sum(strong) and max(weak) == 1, "8 位微颗粒低档被舍为零或强度失真")
        print(f"8 位 1% 颗粒改变 {sum(weak)} 个通道，每个通道最多 1 级")
        alpha = self.work / "透明.png"
        png(alpha, 193, 129, lambda x, y: (*rgb(x, y), 0 if x < 35 else (103 if x < 112 else 255)), True)
        base = self.job("透明对照", "--ai-strength", "0", "--crop", "1:1", "--crop-focus", "0,0", source=alpha)
        treated = self.job("透明调整", "--grain", "100", "--sharpen", "standard", "--pre-denoise", "standard",
                           "--crop", "1:1", "--crop-focus", "0,0", "--format", "jpeg", source=alpha)
        rgba = self.pixels(treated, "rgba")
        require(treated.suffix == ".png" and rgba[3::4] == self.pixels(base, "rgba")[3::4] and
                {0, 103, 255} <= set(rgba[3::4]), "透明或半透明像素未保留")
        print("透明、半透明和不透明像素的 Alpha 全部一致，JPEG 透明回退 PNG")

    def fidelity(self):
        crop = ["--crop", "1:1", "--crop-focus", "0,1"]
        args = ["--format", "tiff", *crop]
        base = self.job("P3 插值", *args, "--ai-strength", "0", source=self.rotated)
        reference = self.pixels(base, "rgb48le")
        require(len(reference) == 386*386*6, "P3 原图裁切尺寸不符")
        source_tags = self.tags(self.rotated)
        require(source_tags["GPSLatitude"] == 31.5 and source_tags["Orientation"] == 6, source_tags)
        for orientation in [6, 8]:
            source = self.work / f"P3-{orientation}.tiff"
            data = dict(imageOutputFormat="tiff", model="photo-fast", scale=2, imageAIStrength=.68,
                        photoAdjustments=dict(preDenoise="standard", grainPercent=45, grainSeed=77, sharpen="standard",
                                              crop=dict(ratio="1:1", position="focus", x=0, y=1, width=.8, height=.8)),
                        imageProtectionSelections=[dict(
                            input=source.as_uri(), sourceSHA256=hashlib.sha256(source.read_bytes()).hexdigest(),
                            rectangles=[dict(id=str(uuid.uuid4()), x=.125, y=.125, width=.5, height=.375),
                                        dict(id=str(uuid.uuid4()), x=0, y=0, width=.2, height=.1)])])
            recipe = self.work / "recipe.json"
            recipe.write_text(json.dumps(data))
            output = self.work / f"保护-{orientation}"
            report = self.run(self.tests, "--process-fidelity-fixture", source, recipe, output)
            require("手动保护区 1" in report and "Core ML · 推理" in report, report)
            path = next(output.glob("*.tif*"))
            values = self.pixels(path, "rgb48le")
            tags = self.tags(path)
            require((tags["ImageWidth"], tags["ImageHeight"]) == (386, 386) and
                    "P3" in tags["ProfileDescription"] and "16" in str(tags["BitsPerSample"]) and
                    tags.get("Orientation", 1) == 1 and tags["ISO"] == 800 and tags["Make"] == "JGV" and
                    "GPSLatitude" not in tags and "GPSLongitude" not in tags, tags)
            # y = 64..128.5 and x = 24.125..120.625 on the upright source.
            # Test every covered output pixel, not just the centre of the box.
            for y in range(129):
                start = (y*386 + 48)*6
                end = (y*386 + 242)*6
                require(values[start:end] == reference[start:end], f"EXIF {orientation} 裁切交集第 {y} 行保护失败")
            require(values[386*145*6:] != reference[386*145*6:], "框外被整图替换")
            samples = set()
            for v in range(68, 126, 8):
                for u in range(28, 119, 8):
                    offset = (2*(v-64)*386 + u*2)*6
                    pixel = struct.unpack_from("<HHH", values, offset)
                    index = u//8 + 17*((v-64)//8)
                    expected = (35551 + index, 2352 + 2*index, 4210 + 3*index)
                    require(pixel == expected, f"EXIF {orientation} 低位丢失 {u,v} {pixel} {expected}")
                    samples.add(pixel)
            print(f"EXIF {orientation} 旋转保留 193×193，P3 TIFF {len(samples)} 组低位精确，"
                  f"保护交集 {129*194} 像素一致，ISO 与设备保留，GPS 移除")
            data["imageProtectionSelections"][0]["sourceSHA256"] = "0"*64
            recipe.write_text(json.dumps(data))
            stale = self.work / f"过期-{orientation}"
            self.run(self.tests, "--process-fidelity-fixture", source, recipe, stale, failure="源图片已改变")
            require(not list(stale.glob("*")), "过期选区生成了文件")
        common = [*args, "--pre-denoise", "standard", "--grain", "50", "--grain-seed", "33",
                  "--sharpen", "light", "--ai-strength", "0.43"]
        single = self.job("P3 单图", *common, source=self.rotated)
        batch = self.job("P3 批量", *common, batch=[self.rotated, self.work / "P3-8.tiff"])
        sample = self.pixels(single, "rgb48le")
        for path in batch:
            result = self.pixels(path, "rgb48le")
            differences = sum(a != b for a, b in zip(result, sample))
            require(result == sample, f"{path.name} 与 EXIF 6 单张 16 位结果相差 {differences} 字节")
        require(any(value[0] % 257 for value in struct.iter_unpack("<H", sample)), "16 位 TIFF 仅有 8 位填充")
        print("真实 P3 融合单批一致，RGB48 SHA256", hashlib.sha256(sample).hexdigest())

    def previews(self):
        parent = self.work / "局部比较"
        flags = ["--crop", "1:1", "--crop-focus", "1,0", "--ai-strength", "0",
                 "--pre-denoise", "standard", "--grain", "47", "--grain-seed", "935", "--sharpen", "light"]
        log = self.run(self.cli, "compare", self.image, *flags, "--output", parent)
        require("左上 130,0 · 193×193" in log, log)
        primary = next(parent.glob("jgv-preview-*/preview-source.png"))
        local = self.pixels(primary)
        require(len(local) == 193*193*3 and tuple(local[:3]) == rgb(130, 0), "局部原图没有对齐右上焦点")
        full = self.pixels(self.job("局部对照", "--scale", "4", *flags))
        for side in ("left", "right"):
            result = next((primary.parent / side).glob("*.png"))
            require(self.pixels(result) == full, f"{side} 预览调整与同区域成品不符")
        require(not list(parent.rglob("source-*")), "局部预览遗留完整原件副本")
        files = [p for p in parent.rglob("*") if p.is_file()]
        require(len(files) == 3 and not any(p.read_bytes() == self.image.read_bytes() for p in files),
                f"局部比较仅应留下原始局部与两个成品 {files}")
        normal = self.work / "照片调整预览"
        self.run(self.cli, "compare", self.image, "--grain", "52", "--pre-denoise", "light",
                 "--ai-strength", "0.52", "--output", normal, timeout=140)
        left = self.pixels(next(normal.glob("jgv-preview-*/left/*.png")))
        right = self.pixels(next(normal.glob("jgv-preview-*/right/*.png")))
        require(len(left) == len(right) > 0 and left != right, "局部比较未应用两侧真实模型")
        print("照片调整双模型预览有效，右上焦点零强度两侧与成品逐像素一致")

    def defaults(self):
        self.env["JGV_PHOTO_PROFILE"] = "1"
        for fmt in ["png", "jpeg", "avif"]:
            a = self.job(f"默认-{fmt}", "--format", fmt)
            log = (self.work / f"task-{self.count}.log").read_text(errors="replace")
            require("Core ML · 推理" in log and "准备照片" not in log, log[-1600:])
            if fmt in ("jpeg", "png"):
                require("JGV_PROFILE beforeValidation" in log, "默认直写快路未命中")
            b = self.job(f"关闭-{fmt}", "--format", fmt, "--pre-denoise", "off", "--sharpen", "off", "--grain", "0",
                         "--crop", "off", "--grain-seed", "333")
            require(self.pixels(a) == self.pixels(b) and a.name == b.name, f"{fmt} 全关与默认不符")
            if self.baseline:
                previous = self.work / f"旧版-{fmt}"
                self.run(self.baseline, "image", self.image, "--model", "photo-fast", "--format", fmt,
                         "--output", previous)
                require(self.pixels(a) == self.pixels(previous / a.name), f"{fmt} 默认输出与旧版像素不一致")
            require(len(self.pixels(a)) == 646*386*3, f"{fmt} 默认尺寸不符")
            print(f"默认和显式关闭 {fmt} 名称与像素一致，646×386，{a.stat().st_size} 字节")
        self.env.pop("JGV_PHOTO_PROFILE")
        mixed = self.work / "混合批量"
        bad = self.work / "损坏.png"
        bad.write_bytes(b"not a PNG")
        message = self.run(self.cli, "batch-image", bad, self.image, "--", "--crop", "1:1", "--model", "photo-fast",
                           "--grain", "30", "--output", mixed, failure="失败")
        require("成功 1，失败 1" in message and len(list(mixed.glob("*.png"))) == 1, message)

    def invalid_and_cancel(self):
        out = self.work / "拒绝"
        cases = [
            (["--grain", "-1"], "--grain"), (["--grain", "101"], "--grain"), (["--grain", "1.2"], "--grain"),
            (["--grain-seed", "4294967296"], "--grain-seed"), (["--grain", "1", "--grain", "2"], "重复"),
            (["--pre-denoise", "strong"], "--pre-denoise"), (["--sharpen", "no"], "--sharpen"),
            (["--crop", "4:0"], "--crop"), (["--crop", "1:1", "--crop-focus", "nan,1"], "--crop-focus"),
            (["--crop-focus", "0,0"], "--crop-focus"), (["--crop", "free", "--crop-size", "0,1"], "--crop-size"),
            (["--crop", "free", "--crop-focus", "1,1.2"], "--crop-focus"), (["--crop-size", "0.5,1"], "--crop-size"),
            (["--crop", "16:9", "--fit-display", "4k"], "适配显示器"),
            (["--engine", "generative", "--grain", "30"], "生成式"),
        ]
        for flags, expected in cases:
            self.run(self.cli, "image", self.image, *flags, "--output", out, failure=expected)
        self.run(self.cli, "compare", self.image, "--grain", "200", "--output", out, failure="--grain")
        self.run(self.cli, "video-upscale", self.image, "--crop", "1:1", "--output", out, failure="静态图片")
        require(not list(out.glob("*")), "非法配方留下文件")
        print(f"异常参数 {len(cases)+2} 例均被拒绝")
        animation = self.work / "动图.gif"
        self.run("ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc=size=64x48:rate=4:duration=1",
                 animation)
        self.run(self.cli, "image", animation, "--grain", "26", "--output", out, failure="动图不支持照片调整")
        require(not list(out.glob("*")), "动图错误套用了静态照片调整")
        large = self.work / "cancel.png"
        self.run("ffmpeg", "-nostdin", "-v", "error", "-i", self.image, "-vf", "scale=3000:2100", "-frames:v", 1, large)
        dest = self.work / "取消"
        self.run(self.cli, "image", large, "--model", "photo-fast", "--pre-denoise", "standard", "--crop", "3:2",
                 "--sharpen", "standard", "--grain", "75", "--output", dest, cancel=dest, timeout=15)
        require(not list(dest.glob("*")), "取消后残留成品或暂存文件")

    def build_native(self):
        debug = ROOT / ".build/debug"
        matches = list((ROOT / ".build/out/Intermediates.noindex").glob(
            "*/Debug/JiGuangVisionMac-p.build/Objects-normal/*/JiGuangVisionMac.swiftmodule"))
        require(len(matches) == 1 and (debug / "JiGuangVisionCore.o").is_file(), "请先执行严格 Debug 构建")
        objects = matches[0].parent
        binary = self.work / "PhotoWindowTests"
        self.run("xcrun", "swiftc", "-j", "2", "-parse-as-library", "-module-name", "PhotoWindowHarness",
                 "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
                 "-I", debug, "-I", objects, "-Xfrontend", "-entry-point-function-name", "-Xfrontend", "PhotoMain",
                 "-Xlinker", "-e", "-Xlinker", "_PhotoMain", ROOT / "scripts/photo-window-test.swift",
                 debug / "JiGuangVisionCore.o", *sorted(objects.glob("*.o")), "-o", binary, timeout=110)
        NATIVE.parent.mkdir(exist_ok=True)
        os.replace(binary, NATIVE)
        print("已链接 Debug 原生状态验收程序")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, default=ROOT / ".build/release/jgv-cli")
    parser.add_argument("--selftest", type=Path, default=ROOT / ".build/release/jgv-selftest")
    parser.add_argument("--baseline", type=Path, help="额外逐像素比对旧版 Core ML 的 PNG、JPEG、AVIF 默认结果")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--native", action="store_true")
    group.add_argument("--build-native", action="store_true")
    group.add_argument("--only-defaults", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="photo-tests-", dir=ROOT / ".build") as temporary:
        suite = Workflow(args, Path(temporary).resolve())
        if args.build_native:
            suite.build_native()
            return
        suite.setup()
        if args.native:
            require(NATIVE.is_file(), "请先运行 --build-native")
            print(suite.run(NATIVE, suite.image, suite.rotated, timeout=160))
            return
        if args.only_defaults:
            suite.defaults()
            print("默认配置对照通过" if not suite.baseline else f"旧版本像素对照通过 {suite.baseline}")
            return
        failures = []
        for test in [suite.defaults, suite.levels, suite.crop, suite.consistency,
                     suite.fidelity, suite.previews, suite.invalid_and_cancel]:
            try:
                test()
            except (RuntimeError, OSError, subprocess.TimeoutExpired, StopIteration, KeyError) as error:
                failures.append(f"{test.__name__}: {error!s}")
                print(failures[-1], file=sys.stderr)
            sys.stdout.flush()
        require(not failures, "\n".join(failures))
        print(f"照片工作流通过，共 {suite.count} 次本机子进程调用")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
        print(f"照片验收失败 {error}", file=sys.stderr)
        sys.exit(1)
