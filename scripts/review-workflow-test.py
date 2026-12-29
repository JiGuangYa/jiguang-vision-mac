#!/usr/bin/env python3
"""Real local review acceptance. Run under the shared GPU lock, outside any other tests."""
import argparse
import csv
import hashlib
import io
import json
import os
import re
from pathlib import Path
import plistlib
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]


def require(condition, explanation):
    if not condition:
        raise RuntimeError(explanation)


class Workflow:
    def __init__(self, work, args):
        self.work = work
        self.cli = args.cli.resolve()
        self.tests = args.selftest.resolve()
        self.ffmpeg = shutil.which("ffmpeg")
        require(self.cli.is_file() and self.tests.is_file() and self.ffmpeg, "请先构建 CLI、自检工具并安装 FFmpeg")
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("JGV_")}
        self.env.update(HOME=str(work), CFFIXED_USER_HOME=str(work), TMPDIR=str(work),
                        JGV_UI_SMOKE_TEST_ROOT=str(work), JGV_ISOLATED_TOOL_DISCOVERY="1",
                        JGV_REVIEW_FIXTURE=str(work), JGV_RESOURCES_DIR=str(ROOT / "vendor"),
                        JGV_PRESETS_FILE=str(work / "presets.json"))
        self.sequence = 0

    def run(self, *arguments, timeout=75, failure=None, interrupt=None):
        self.sequence += 1
        log = self.work / f"command-{self.sequence}.log"
        with log.open("wb") as output:
            proc = subprocess.Popen([str(arg) for arg in arguments], cwd=ROOT, env=self.env,
                                    stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
                                    start_new_session=True)
            try:
                if interrupt:
                    deadline = time.monotonic() + 20
                    while not list(interrupt.glob("jgv-preview-*")):
                        require(time.monotonic() < deadline and proc.poll() is None, "未能在生成预览期间注入取消")
                        time.sleep(0.005)
                    proc.send_signal(signal.SIGINT)
                code = proc.wait(timeout=timeout)
            except BaseException:
                try:
                    proc.terminate()
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait(timeout=10)
                except ProcessLookupError:
                    pass
                raise
        text = log.read_text(errors="replace")
        if interrupt:
            valid = code == 130 and "取消" in text
        elif failure:
            valid = code > 0 and failure in text
        else:
            valid = code == 0
        require(valid, f"{arguments[:4]} 退出码 {code}，预期 {failure or '成功'}\n{text[-2400:]}")
        return text

    def media(self, *args):
        self.run(self.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", *args)

    def pixels(self, path, filters=None, fmt="rgb24"):
        raw = self.work / "pixels.raw"
        self.media("-i", path, *(["-vf", filters] if filters else []), "-frames:v", "1",
                   "-pix_fmt", fmt, "-f", "rawvideo", raw)
        return raw.read_bytes()

    def verify_tools(self):
        tools = self.run(self.cli, "check")
        for name in ["Core ML 超分", "FFmpeg", "FFprobe"]:
            require(any(line.startswith(name) and "缺少" not in line for line in tools.splitlines()), tools)
        for name in ("span-photo-x2", "realesr-animevideov3-x2"):
            require((ROOT / f"vendor/models/coreml/{name}.mlmodelc").is_dir(), f"缺少真实模型 {name}")

    def fixture(self):
        self.verify_tools()
        self.image = self.work / "source.png"
        self.movie = self.work / "参考片 100%.mp4"
        self.media("-f", "lavfi", "-i", "testsrc2=size=384x192:rate=12:duration=2",
                   "-c:v", "libx264", "-crf", "17", "-pix_fmt", "yuv420p", self.movie)
        self.media("-i", self.movie, "-vf", "scale=128:96", "-frames:v", "1", self.image)

    def compare(self, second, label, *choices):
        dest = self.work / label
        text = self.run(self.cli, "compare", self.movie, "--at", second, "--scale", "2",
                        "--center-x", "0.25", *choices, "--output", dest)
        previews = list(dest.glob("jgv-preview-*"))
        require(len(previews) == 1, "未生成唯一的局部预览目录")
        directory = previews[0]
        source = self.pixels(directory / "preview-source.png")
        n = int(second * 12)
        expected = self.pixels(self.movie, rf"select=eq(n\,{n}),format=rgb24,crop=192:192:0:0")
        require(source == expected and f"第 {n + 1} 帧" in text, f"参考帧 {n} 原始像素与独立解码不符")
        results = []
        for side in ("left", "right"):
            files = list((directory / side).glob("*.png"))
            require(len(files) == 1, f"{side} 结果数量错误")
            image = self.pixels(files[0])
            require(len(image) == 384 * 384 * 3, "真实输出像素尺寸错误")
            results.append(image)
        differences = sum(x != y for x, y in zip(*results))
        require(differences > 0, "两侧真实结果像素相同")
        # An accidental left/right swap, a changed crop or an ignored filter
        # can still produce two different images. Rebuild each side separately.
        for index, side in enumerate(("left", "right")):
            model = choices[choices.index(f"--{side}-model") + 1]
            chain = []
            if f"--{side}-denoise" in choices:
                chain += ["format=yuv420p10le", "hqdn3d=3:2:4:3", "deblock=filter=weak:block=8",
                          "deband=1thr=0.02:2thr=0.02:3thr=0.02:4thr=0.02:range=16"]
            chain += ["setparams=colorspace=smpte170m", rf"select=eq(n\,{n})", "format=rgb24", "crop=192:192:0:0"]
            crop = self.work / f"{label}-{side}.png"
            control = self.work / f"{label}-{side}"
            self.media("-i", self.movie, "-vf", ",".join(chain), "-frames:v", "1", crop)
            self.run(self.cli, "image", crop, "--scale", "2", "--model", model, "--output", control)
            require(results[index] == self.pixels(next(control.glob("*.png"))), f"{label} {side} 与独立清理、裁切及模型输出不符")
        print(f"{label} 第 {n+1} 帧，原始像素 SHA256 {hashlib.sha256(source).hexdigest()[:16]}，两侧相异通道 {differences}")
        return source

    def video(self):
        two_models = ("--left-model", "photo-fast", "--right-model", "realesr-animevideov3")
        t1 = self.compare(0.25, "模型对比", *two_models)
        t2 = self.compare(1.25, "参数对比", "--left-model", "photo-fast", "--right-model", "photo-fast",
                          "--right-denoise", "light", "--right-deblock", "--right-deband")
        require(t1 != t2, "两个时间点错误复用了同一局部")
        bad = [
            (self.movie, ["--at", "-1"], "--at"), (self.movie, ["--at", "nan"], "--at"),
            (self.movie, ["--at", "inf"], "--at"), (self.movie, ["--at", "2"], "参考帧时间"),
            (self.movie, ["--at", "0", "--at", "1"], "重复"), (self.movie, ["--at"], "缺少值"),
            (self.movie, ["--center-y", "2"], "--center-y"), (self.movie, ["--scale", "0"], "--scale"),
            (self.movie, ["--right-model", "missing"], "未知模型"),
            (self.movie, ["--left-denoise", "other"], "--left-denoise"),
            (self.movie, ["--left-model", "photo-fast", "--right-model", "photo-fast"], "不同"),
            (self.image, ["--at", "0"], "图片"), (self.image, ["--strip-metadata"], "不支持"),
        ]
        bad_root = self.work / "invalid"
        for path, flags, diagnostic in bad:
            self.run(self.cli, "compare", path, "--output", bad_root, *flags, failure=diagnostic)
        require(not list(bad_root.glob("*")), "参数错误遗留预览文件")
        cancel_dir = self.work / "cancel"
        self.run(self.cli, "compare", self.movie, "--at", "0.5", "--output", cancel_dir,
                 interrupt=cancel_dir, timeout=12)
        require(not list(cancel_dir.glob("*")), "取消后遗留预览目录")
        print(f"异常参数 {len(bad)} 项及真实 SIGINT 取消通过")

    def video_timeline(self):
        # Do not derive the expected image from the application's CFR grid.
        # There is a source frame at 50 ms which the 10 Hz grid places at 100 ms.
        raw = self.work / "variable.mp4"
        rotated = self.work / "rotated.mp4"
        times = [0, 1, 4, 7, 14, 22, 25, 35, 39]
        select = "+".join(rf"eq(n\,{n})" for n in times)
        self.media("-f", "lavfi", "-i", "testsrc2=size=384x192:rate=20:duration=2", "-vf", "select=" + select,
                   "-fps_mode", "vfr", "-c:v", "libx264", "-bf", "0", "-video_track_timescale", "1000", raw)
        self.media("-display_rotation", "90", "-i", raw, "-c", "copy", "-output_ts_offset", "2.75", rotated)
        info = json.loads(self.run("ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                                   "frame=best_effort_timestamp_time:stream=duration:stream_side_data=rotation",
                                   "-of", "json", rotated))
        stamps = [float(frame["best_effort_timestamp_time"]) for frame in info["frames"]]
        track = info["streams"][0]
        require(stamps == [2.75 + n / 20 for n in times] and any(
                side.get("rotation") == 90 for side in track.get("side_data_list", []))
                and float(track["duration"]) == 2, f"变帧率测试片时间戳或旋转不符 {info}")
        cases = [(rotated, "0.05", 1, 0, 192), (rotated, "0.349999", 2, 0, 192),
                 (rotated, "1.999999", 8, 0, 192), (self.movie, "0.24999999", 2, 192, 0),
                 (self.movie, "0", 0, 192, 0)]
        for index, (movie, instant, frame, x, y) in enumerate(cases):
            dest = self.work / f"timeline-{index}"
            log = self.run(self.cli, "compare", movie, "--at", instant, "--left-model", "photo-fast",
                           "--right-model", "realesr-animevideov3", "--center-x", 1, "--center-y", 1, "--output", dest)
            expected = self.pixels(movie, rf"select=eq(n\,{frame}),format=rgb24,crop=192:192:{x}:{y}")
            actual = self.pixels(next(dest.glob("jgv-preview-*/preview-source.png")))
            require(actual == expected and f"第 {frame+1} 帧" in log and f"（{x}, {y}）" in log,
                    f"{movie.name} {instant} 秒应取源帧 {frame+1}，像素或坐标不符\n{log}")
            print(f"{movie.name} {instant} 秒，第 {frame+1} 帧，局部 {x},{y}，RGB 完全匹配")
        self.run(self.cli, "compare", rotated, "--at", "2", "--output", self.work / "end", failure="参考帧时间")

    def protection(self):
        for radius in ["-1", "65", "1.5"]:
            self.run(self.cli, "image", self.image, "--protection-feather", radius, failure="--protection-feather")
        self.run(self.cli, "video-upscale", self.movie, "--protect-faces", failure="图片任务")
        output = self.work / "vision"
        text = self.run(self.cli, "image", self.image, "--scale", "2", "--model", "photo-fast",
                        "--protect-faces", "--protection-feather", "8", "--output", output)
        require("自动人脸区" in text and len(list(output.glob("*.png"))) == 1, "Vision 人脸保护没有进入正式图片链路")
        print(next(line for line in text.splitlines() if "自动人脸区" in line))
        width, height = 384, 512
        source = self.work / "original.png"
        ai = self.work / "detail.png"
        options = self.work / "options.json"

        def render(radius, depth):
            result = self.work / f"fused-{depth}-{radius}.png"
            options.write_text(json.dumps(dict(imageProtectionSelections=[selection], imageProtectionFeatherRadius=radius,
                                               imageOutputFormat="tiff" if depth == 16 else "png")))
            self.run(self.tests, "--photo-fidelity-fixture", source, ai, result, options)
            if depth == 16:
                require(result.read_bytes()[24] == 16, "16 位保真中间结果被截断")
            return self.pixels(result, fmt="rgb48le" if depth == 16 else "rgb24")

        for depth in (8, 16):
            # Use native samples at each depth. The independent FFmpeg decode
            # must not introduce its own 16-to-8 conversion/dithering.
            for path, rgb in [(source, (46215, 1396, 2017)), (ai, (1337, 300, 52773))]:
                raw = self.work / "linear.raw"
                pixel = struct.pack("<HHH", *rgb) if depth == 16 else bytes(v // 257 for v in rgb)
                raw.write_bytes(pixel * (width * height))
                self.media("-f", "rawvideo", "-pix_fmt", "rgb48le" if depth == 16 else "rgb24",
                           "-s", f"{width}x{height}", "-i", raw, "-frames:v", "1",
                           "-pix_fmt", "rgb48be" if depth == 16 else "rgb24", path)
                require(path.read_bytes()[24] == depth, "测试输入位深不符")
            selection = {"input": source.as_uri(), "sourceSHA256": hashlib.sha256(source.read_bytes()).hexdigest(),
                         "rectangles": [dict(id=str(uuid.uuid4()), x=.25, y=.25, width=.5, height=.5)]}
            hard = render(0, depth)
            feather = render(12, depth)
            fmt = "rgb48le" if depth == 16 else "rgb24"
            base = self.pixels(source, fmt=fmt)
            detail = self.pixels(ai, fmt=fmt)
            def sample(data, x, y):
                return struct.unpack_from("<HHH" if depth == 16 else "BBB", data, (y * width + x) * 3 * depth // 8)
            for y in (128, 255, 256, 383):
                for x in (96, 192, 287):
                    require(sample(hard, x, y) == sample(feather, x, y) == sample(base, x, y),
                            f"{depth} 位保护框内部或分带接缝像素错误，{sample(feather, x, y)} / {sample(base, x, y)}")
            require(sample(hard, 95, 256) == sample(detail, 95, 256) == sample(feather, 83, 256), "保护边缘位置错误")
            values = [sample(feather, x, 256)[0] for x in range(83, 97)]
            require(all(x < y for x, y in zip(values, values[1:])), f"羽化应向框内单调增强 {values}")
            print(f"{depth} 位羽化红通道 {values}")
        shutil.copyfile(ai, source)
        stale = self.work / "stale.png"
        self.run(self.tests, "--photo-fidelity-fixture", source, ai, stale, options, failure="源图片已改变")
        require(not stale.exists(), "原图已改变却套用了旧框")

    @staticmethod
    def tiff(source, width, height, orientation, pixels, profile=b""):
        # A single native RGB48 TIFF strip. Set orientation without relying on a
        # system utility which might silently quantize the source or rotate it.
        offset = 8 + 2 + (12 if profile else 11) * 12 + 4
        tags = [(256, 4, 1, width), (257, 4, 1, height), (258, 3, 3, offset),
                (259, 3, 1, 1), (262, 3, 1, 2), (273, 4, 1, offset + 6), (274, 3, 1, orientation),
                (277, 3, 1, 3), (278, 4, 1, height), (279, 4, 1, len(pixels)), (284, 3, 1, 1)]
        if profile:
            tags.append((34675, 7, len(profile), offset + 6 + len(pixels)))
        source.write_bytes(struct.pack("<2sHIH", b"II", 42, 8, len(tags)) +
                           b"".join(struct.pack("<HHII", *tag) for tag in tags) +
                           struct.pack("<IHHH", 0, 16, 16, 16) + pixels + profile)

    def rotated_protection(self):
        """EXIF 6, non-square, with samples that cannot survive an 8-bit detour."""
        source = self.work / "转向.tiff"
        width, height = 192, 128
        rgb = (46215, 1396, 2017)
        pixels = b"".join(struct.pack("<HHH", *(rgb if x < 80 and y > 64 else
                          (1400 + x * 307, 2800 + y * 450, 57000 - x * 218)))
                          for y in range(height) for x in range(width))
        self.tiff(source, width, height, 6, pixels)
        fixture = self.work / "旋转保护.json"
        selection = dict(input=source.as_uri(), sourceSHA256=hashlib.sha256(source.read_bytes()).hexdigest(),
                         rectangles=[dict(id=str(uuid.uuid4()), x=0, y=0, width=.25, height=.25)])
        fixture.write_text(json.dumps(dict(imageProtectionSelections=[selection], imageProtectionFeatherRadius=4,
                                           imageOutputFormat="tiff", model="photo-fast", scale=2)))
        ai = self.work / "rotated-ai.png"
        self.media("-f", "lavfi", "-i", "color=blue:s=256x384", "-frames:v", 1, ai)
        fused = self.work / "rotated-protected.png"
        self.run(self.tests, "--photo-fidelity-fixture", source, ai, fused, fixture)
        def sample(data, x, y):
            require(len(data) == 256 * 384 * 6, "旋转后宽高或位深不符")
            return struct.unpack_from("<HHH", data, 6 * (y * 256 + x))
        raw = self.pixels(fused, fmt="rgb48le")
        actual = sample(raw, 32, 48)
        require(actual == rgb and sample(raw, 32, 336) != rgb, f"EXIF 方向、16 位框内像素或纵轴有误 {actual} / {rgb}")
        for strength in [1, 0]:
            out = self.work / f"rotated-{strength}"
            recipe = json.loads(fixture.read_text())
            recipe["imageAIStrength"] = strength
            fixture.write_text(json.dumps(recipe))
            self.run(self.tests, "--process-fidelity-fixture", source, fixture, out)
            final = next(out.glob("*.tif*"))
            result = self.pixels(final, fmt="rgb48le")
            protected = sample(result, 32, 48)
            require(protected == rgb, f"旋转 16 位原图经正式链路后丢失精度 {protected} / {rgb}")
            print(f"EXIF 6，AI 强度 {strength}，16 位 TIFF 框内 {protected} 与原始通道完全相等")

    def wide_gamut(self):
        profile = Path("/System/Library/ColorSync/Profiles/Display P3.icc").read_bytes()
        width, height = 192, 128

        def channels(x, y, orientation):
            # Every 8x8 block in the protected region has its own RGB triple.
            # Adjacent steps are much smaller than the 257-unit spacing of RGB8.
            if x < 64 and y < 72:
                step = x // 8 + 8 * (y // 8)
                return (11000 + orientation * 4000 + step, 21318 + 2 * step, 47111 - step * 3)
            return (1200 + x * 480, 2300 + y * 310, 54000 - x * 241)

        for orientation in [6, 8]:
            def stored(x, y):
                u, v = (height - y - 1, x) if orientation == 6 else (y, width - x - 1)
                return struct.pack("<HHH", *channels(u, v, orientation))
            pixels = b"".join(stored(x, y) for y in range(height) for x in range(width))
            self.tiff(self.work / f"p3-{orientation}.tiff", width, height, orientation, pixels, profile)
        print(self.run(self.tests, "--comparison-batch-fixture", self.work, "review-p3", timeout=120).strip())
        for kind, orientation in [("single", 6), ("batch", 6), ("batch", 8)]:
            results = []
            for strength in [0, 1]:
                filename = self.work / f"gradient-{kind}-{strength}" / f"result-p3-{orientation}.tiff"
                data = self.pixels(filename, fmt="rgb48le")
                require(len(data) == 256 * 384 * 6, "广色域成品尺寸错误")
                results.append(data)
                samples = []
                for y in range(4, 72, 8):
                    for x in range(4, 64, 8):
                        actual = struct.unpack_from("<HHH", data, 6 * (2 * y * 256 + 2 * x))
                        expected = channels(x, y, orientation)
                        require(actual == expected, f"{kind} EXIF {orientation} 强度 {strength} 细渐变不符 {x},{y}: {actual}/{expected}")
                        samples.append(actual)
                require(len(set(samples)) == 72, "16 位渐变被量化")
            require(all(results[0][y*1536:y*1536+768] == results[1][y*1536:y*1536+768] for y in range(144)),
                    "保护框内与零强度插值存在像素差异")
            require(results[0][160*1536:] != results[1][160*1536:], "框外未执行 AI")
            print(f"Display P3 {kind} EXIF {orientation}，两档各 72 组低位完全匹配，框内 18432 像素差异 0")

    def review(self):
        text = self.run(self.tests, "--comparison-batch-fixture", self.work, "review-workflow", timeout=120)
        print(text.splitlines()[-1])
        summary = json.loads((self.work / "review.json").read_text())
        rows = summary["rows"]
        records = list(csv.DictReader(io.StringIO((self.work / "review.csv").read_text(), newline="")))
        require(len(records) == len(rows) == 4 and summary["failed"] == 2 and summary["succeeded"] == 2, "清单数量异常")
        require(summary["inputBytes"] == sum(row["inputBytes"] for row in rows)
                == 2 * self.image.stat().st_size + len(b"broken") + len(b"also broken"), "输入字节统计异常")
        require(summary["outputBytes"] == sum(Path(r["output"]).stat().st_size for r in rows if "output" in r), "输出字节统计异常")
        for row, csvrow in zip(rows, records):
            require(csvrow["输入路径"] == row["input"] and csvrow["输出路径"] == row.get("output", "") and
                    csvrow["状态"] == row["status"] and csvrow["失败详情"] == row.get("detail", ""), "CSV/JSON 解析不一致")
        require("\n" in rows[0]["input"] and '"' in rows[0]["input"] and "," in rows[0]["input"], "特殊路径未覆盖")
        cancel = json.loads((self.work / "cancelled.json").read_text())
        require(cancel["outcome"] == "已取消" and [cancel[k] for k in ("succeeded", "failed", "unfinished")] == [1, 1, 1],
                "未完成项混入失败项")
        selected = json.loads((self.work / "selected.json").read_text())
        require(len(selected["rows"]) == 1 and selected["rows"][0]["input"] == rows[1]["input"], "选择重跑范围不正确")
        require(self.pixels(selected["rows"][0]["output"]) != self.pixels(rows[1]["output"]), "更换 AI 强度后像素未变")
        print(f"清单核验通过，输入 {summary['inputBytes']} 字节，输出 {summary['outputBytes']} 字节，耗时 {summary['elapsedSeconds']:.3f} 秒")

    def memory(self):
        print(self.run(self.tests, "--comparison-batch-fixture", self.work, "review-memory", timeout=180).strip())
        require(not list(self.work.rglob(".jgv-*")), "存在未清理的暂存文件")

    def camera(self, path, output_format):
        """Exercise the extended single-photo budget on a local 6048x4032 JPEG."""
        # Resolve data through an independent copy, including for symlinks.
        original = self.work / "camera.jpg"
        shutil.copyfile(path, original)
        out = self.work / "camera-output"
        timing = self.work / "camera-time.txt"
        ffprobe = shutil.which("ffprobe")
        require(ffprobe and (ROOT / "vendor/models/coreml/span-photo-x2.mlmodelc").is_dir(),
                "相机测试需要 FFprobe 和 SPAN 2 倍模型")
        self.verify_tools()
        def probe(file):
            return json.loads(self.run(ffprobe, "-v", "error", "-select_streams", "v:0",
                                       "-show_entries", "stream=width,height,pix_fmt", "-of", "json", file))["streams"][0]
        source = probe(original)
        require([source["width"], source["height"]] == [6048, 4032], "需要 6048×4032 的相机 JPEG")
        log = self.run("/usr/bin/time", "-l", "-o", timing, self.cli, "image", original, "--scale", "2",
                       "--model", "photo-fast", "--ai-strength", "0.75", "--protect-text", "--protect-faces",
                       "--protection-feather", "8", "--format", output_format, "--output", out, timeout=240)
        require("保真融合完成" in log and "自动人脸区" in log and "质量闸门" in log, "相机处理未进入保护与质检")
        outputs = list(out.iterdir())
        require(len(outputs) == 1 and not list(self.work.rglob(".jgv-*")), "相机输出数量或清理状态异常")
        result = probe(outputs[0])
        require(sorted([result["width"], result["height"]]) == [8064, 12096], "未生成 2 倍完整画布")
        if output_format == "tiff":
            require(result["pix_fmt"] in {"rgb48le", "rgb48be", "rgba64le", "rgba64be"}, "成品 TIFF 不是 16 位")
        audit = self.run(self.cli, "audit-image", original, outputs[0], "--scale", "2", "--engine", "faithful", timeout=120)
        require("图片质量审计通过" in audit, "独立质量审计未通过")
        metrics = timing.read_text()
        maximum = int(re.search(r"(\d+)\s+maximum resident set size", metrics)[1])
        footprint = re.search(r"(\d+)\s+peak memory footprint", metrics)
        budget = 32 * 12096 * 8064 + 512 * 1024 * 1024
        print(next(line for line in log.splitlines() if "自动人脸区" in line))
        print(f"相机 {output_format} {result}，输出 {outputs[0].stat().st_size} 字节")
        print(audit.strip())
        print(metrics.splitlines()[0].strip(), f"RSS {maximum}，footprint {footprint[1] if footprint else '未报告'}，预算 {budget}")
        require(0 < maximum <= budget and (not footprint or int(footprint[1]) <= budget), "相机保真融合超过内存预算")

    def native_window(self):
        self.verify_tools()
        # Optional, links the Debug GUI objects built locally by SwiftPM.
        # An alternate entry point hosts the real views without launching the
        # installed application or accessing its settings and recovery data.
        build = ROOT / ".build"
        debug = build / "debug"
        matches = list((build / "out/Intermediates.noindex").glob(
            "*/Debug/JiGuangVisionMac-p.build/Objects-normal/*/JiGuangVisionMac.swiftmodule"))
        require(len(matches) == 1 and (debug / "JiGuangVisionCore.o").is_file(),
                "原生窗口验收需要先在本机执行 swift build -j 2 -c debug（SwiftPM 的 Xcode 构建布局）")
        objects = matches[0].parent
        app = self.work / "ReviewWindowTests"
        self.run("xcrun", "swiftc", "-parse-as-library", "-module-name", "ReviewHarness", "-j", "2",
                 "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
                 "-I", debug, "-I", objects, "-Xfrontend", "-entry-point-function-name", "-Xfrontend", "ReviewMain",
                 "-Xlinker", "-e", "-Xlinker", "_ReviewMain", ROOT / "scripts/review-window-tests.swift",
                 debug / "JiGuangVisionCore.o", *sorted(objects.glob("*.o")), "-o", app, timeout=90)
        # LaunchServices gives the real window keyboard focus, unlike a
        # background command-line process. Give this run its own identity.
        bundle = self.work / "ReviewHarness.app" / "Contents"
        (bundle / "MacOS").mkdir(parents=True)
        shutil.copy2(app, bundle / "MacOS" / app.name)
        (bundle / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": f"local.jgv.review.harness-{uuid.uuid4()}",
            "CFBundleExecutable": app.name, "CFBundleName": "审片验收",
            "CFBundlePackageType": "APPL", "CFBundleVersion": "1", "NSHighResolutionCapable": True,
        }))
        print(self.run(app, "--launch-window", timeout=140).strip())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cli", type=Path, default=ROOT / ".build/release/jgv-cli")
    parser.add_argument("--selftest", type=Path, default=ROOT / ".build/release/jgv-selftest")
    parser.add_argument("--native-window", action="store_true", help="单独运行隔离的 Debug 原生窗口验收")
    parser.add_argument("--camera-photo", type=Path, help="单独实测本地 6048×4032 相机 JPEG，仅在内存预算充足的机器运行")
    parser.add_argument("--camera-format", choices=("jpeg", "tiff"), default="jpeg")
    args = parser.parse_args()
    # Darwin URL.standardizedFileURL can collapse /private/var to /var.
    # Use one unambiguous path for the isolation guard and the queue journal.
    scratch = ROOT / ".build"
    scratch.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="jgv-review-", dir=scratch) as directory:
        suite = Workflow(Path(directory).resolve(), args)
        if args.camera_photo:
            suite.camera(args.camera_photo, args.camera_format)
            return
        if args.native_window:
            suite.native_window()
            return
        suite.fixture()
        failures = []
        for check in [suite.video, suite.video_timeline, suite.protection, suite.rotated_protection,
                      suite.wide_gamut, suite.review, suite.memory]:
            try:
                check()
            except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
                failures.append(str(error))
            sys.stdout.flush()
        require(not failures, "\n".join(failures))
        print(f"审片工作流通过，共 {suite.sequence} 次子进程调用")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
        print(f"审片工作流失败：{error}", file=sys.stderr)
        sys.exit(1)
