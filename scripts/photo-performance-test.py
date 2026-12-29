#!/usr/bin/env python3
"""Run under the shared GPU lock. Sample content and local paths stay private."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import statistics
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
MIB = 1024 * 1024


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def check(root, cli, sample, rounds):
    env = dict(os.environ, JGV_RESOURCES_DIR=str(ROOT / "vendor"),
               JGV_UI_SMOKE_TEST_ROOT=str(root), JGV_ISOLATED_TOOL_DISCOVERY="1",
               JGV_PRESETS_FILE=str(root / "presets.json"), JGV_PHOTO_PROFILE="1", TMPDIR=str(root))
    env.pop("JGV_DISABLE_COREML_UPSCALE", None)
    out = root / "out"
    out.mkdir()
    memory_failures = []
    cold = {}
    warm = {}

    def run(args, expected=0, timeout=180, cancel=None):
        with (root / "stdout").open("w+") as stdout, (root / "stderr").open("w+") as stderr:
            started = time.monotonic()
            with subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr,
                                  start_new_session=True, cwd=ROOT, env=env) as task:
                try:
                    if cancel:
                        while f"JGV_PROFILE {cancel} " not in (root / "stderr").read_text(errors="replace"):
                            require(task.poll() is None and time.monotonic() - started < 40,
                                    "等待 Core ML 计算超时")
                            time.sleep(0.02)
                        cancelled_at = time.monotonic()
                        task.send_signal(signal.SIGINT)
                    code = task.wait(timeout=timeout)
                    if cancel:
                        delay = time.monotonic() - cancelled_at
                        require(delay <= 1, f"{cancel} 取消超过一秒")
                        print(f"{cancel} 取消耗时 {delay:.3f} 秒", flush=True)
                finally:
                    if task.poll() is None:
                        os.killpg(task.pid, signal.SIGKILL)
                        task.wait()
            stdout.seek(0)
            stderr.seek(0)
            text = stderr.read()
            if code != expected:
                detail = [line for line in text.splitlines() if line.startswith(("错误", "JGV_PROFILE"))]
                diagnostic = " / ".join(detail[-5:]).replace(str(root), "~").replace(str(sample), "样片")
                raise RuntimeError(f"预期退出码 {expected}，收到 {code}（{Path(args[0]).name}） {diagnostic}")
            return stdout.read(), text

    def profile(name, args, images, budget):
        stdout, stderr = run(["/usr/bin/time", "-l", cli] + args, timeout=360)
        require(stdout.count("质量闸门 结构") == images and "span-photo-x2" in stdout, "未通过全部图片的质量闸门")
        records = {}
        for stage, seconds, rss, footprint in re.findall(r"JGV_PROFILE (\w+) ([\de+.-]+) (\d+) (\d+)", stderr):
            records.setdefault(stage, []).append((round(1000 * float(seconds), 2), int(rss), int(footprint)))
        stages = ("decode", "load", "prediction", "stitch", "encode", "audit", "validate")
        for stage in stages + ("auditParallel", "total"):
            require(len(records.get(stage, [])) == images, f"缺少阶段数据 {stage}")
        for i in range(images):
            require(all(records[s][i][0] >= 0 for s in stages)
                    and 0 <= records["auditParallel"][i][0] <= records["encode"][i][0]
                    and records["audit"][i][0] + records["auditParallel"][i][0] > 0,
                    "审计实际耗时或阶段交集无效")
        require(len(records.get("verifiedRGB", [])) == (images if name.endswith("png") else 0),
                "默认大图 PNG 未逐行恢复并核对全部原生 RGB")
        require("png" not in records, "发生多余 PNG 中转")
        hits = [item == "Hit" for item in re.findall(r"JGV_PROFILE cache(Hit|Miss) ", stderr)]
        require(len(hits) == images and not hits[0], "新进程首次推理未记录实际模型加载")
        peak = int(re.search(r"(\d+)\s+peak memory footprint", stderr)[1])
        rss = int(re.search(r"(\d+)\s+maximum resident set size", stderr)[1])
        wall = round(float(re.search(r"([\d.]+)\s+real\s", stderr)[1]) * 1000)
        times = {k: [v[0] for v in records[k]] for k in stages + ("total",)}
        times["other"] = [round(times["total"][i] - sum(times[k][i] for k in stages), 2)
                          for i in range(images)]
        outside = round(wall - sum(times["total"]), 2)
        # /usr/bin/time prints whole centiseconds. Stage records round to 0.01 ms.
        require(min(times["other"]) >= -0.04 and outside >= -10,
                "阶段或同目录逐张计时出现重叠")
        require(abs(sum(sum(times[k]) for k in stages + ("other",)) + outside - wall) < 0.1,
                "阶段、其他和进程启动退出未能还原墙钟")
        if name.startswith("burst-"):
            warm[name[6:]] = [ms for ms, hit in zip(times["total"], hits) if hit]
        elif name != "61MP":
            cold.setdefault(name, []).append(wall)
        if not (0 < peak <= budget * MIB and 0 < rss <= budget * MIB):
            memory_failures.append(f"{name} 峰值超出 {budget} MiB，RSS {rss}，物理占用 {peak}")
        after = [round(sample[2] / MIB, 2) for sample in records["total"]]
        require(all(value > 0 for value in after), "未取得物理内存数据")
        if images > 1 and max(after[1:]) - after[0] >= 180:
            memory_failures.append("连续处理后仍持有前一张大图")
        physical = {k: [round(v[2] / MIB, 1) for v in values] for k, values in records.items()}
        print(json.dumps(dict(name=name, wall_ms=wall, peak_bytes=peak, rss_bytes=rss, end_MiB=after,
                              footprint_MiB=physical, process_overhead_ms=outside, model_cache_hits=hits,
                              audit_overlapped_ms=[v[0] for v in records["auditParallel"]], ms=times)), flush=True)
        files = list(out.iterdir())
        require(len(files) == images and all(path.is_file() for path in files), "文件数量异常或暂存目录残留")
        return files

    status, _ = run([cli, "check"])
    require("Core ML 超分:" in status and "未启用或缺少模型" not in status, "未发现 Core ML 模型")
    require((ROOT / "vendor/models/coreml/span-photo-x2.mlmodelc").is_dir(), "缺少 2× 模型")
    dims, _ = run(["/usr/bin/sips", "-g", "pixelWidth", "-g", "pixelHeight", sample])
    require("pixelWidth: 6048" in dims and "pixelHeight: 4032" in dims, "需要 6048×4032 的相机样片")
    original = sample.stat()
    digest = hashlib.sha256(sample.read_bytes()).digest()
    flags = ["--scale", "2", "--model", "photo-fast", "--output", out, "--format"]
    formats = [("png", ".png", 1100), ("jpeg", ".jpg", 1100), ("heic", ".heic", 1550)]
    for index in range(rounds):
        start = index % len(formats)
        for fmt, ext, budget in formats[start:] + formats[:start]:
            recipe = ["--preset", "照片 2× 极速", "--output", out] if fmt == "png" and index == 0 else flags + [fmt]
            output, = profile(fmt, ["image", sample] + recipe, 1, budget)
            require(output.suffix == ext, "实际编码与请求不一致")
            audit, _ = run([cli, "audit-image", sample, output, "--scale", "2"])
            require("12096x8064" in audit and "图片质量审计通过" in audit, "最终文件解码或结构异常")
            if index == 0:
                with output.open("r+b") as target:
                    target.truncate(output.stat().st_size - 1)
                _, problems = run([cli, "audit-image", sample, output, "--scale", "2"], expected=1)
                require("错误" in problems, "截断检测未报告错误")
            output.unlink()

    # Exercise the same real pixels with one model cache and ordered commits.
    copies = []
    for index in range(3):
        copy = root / f"burst-{index}.jpg"
        copy.symlink_to(sample)
        copies.append(copy)
    for fmt, count, budget in [("jpeg", 3, 1200), ("heic", 3, 1550), ("png", 3, 1100)]:
        for path in profile("burst-" + fmt, ["batch-image", *copies[:count], "--"] + flags + [fmt],
                            count, budget):
            path.unlink()
    # Derive the larger input only in the temporary tree. No changes to EXIF or
    # pixel dimensions of the original fixture are made in place.
    # Use a native ImageIO JPEG. Some FFmpeg MJPEG builds produce a file
    # ImageIO flags as incomplete despite returning a successful pixel draw.
    source = root / "camera-copy.jpg"
    shutil.copyfile(sample, source)
    large = root / "large.jpg"
    run(["/usr/bin/sips", "--resampleHeightWidth", "6384", "9568",
         "--setProperty", "formatOptions", "95", source, "--out", large])
    dims, _ = run(["/usr/bin/sips", "-g", "pixelWidth", "-g", "pixelHeight", large])
    require("pixelWidth: 9568" in dims and "pixelHeight: 6384" in dims, "未能创建 61 MP 压力样片")
    output, = profile("61MP", ["image", large] + flags + ["jpeg"], 1, 2300)
    audit, _ = run([cli, "audit-image", large, output, "--scale", "2"])
    require("19136x12768" in audit, "大图被降采样")
    output.unlink()

    # The TIFF writer uses a 16-bit context snapshot. Inspect the stored
    # component depth with a decoder independent of the encoding framework.
    small = root / "small.jpg"
    run(["/usr/bin/sips", "--resampleHeightWidth", "256", "384", source, "--out", small])
    _, diagnostic = run([cli, "image", small] + flags + ["tiff"])
    result, = out.iterdir()
    require(result.suffix == ".tif" and "JGV_PROFILE png " in diagnostic,
            "TIFF 不应进入 8 位直写分支")
    probe, _ = run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                    "stream=width,height,pix_fmt", "-of", "json", result])
    stream, = json.loads(probe)["streams"]
    require((stream["width"], stream["height"]) == (768, 512)
            and stream["pix_fmt"] in {"rgb48be", "rgb48le", "rgba64le", "rgba64be"},
            "TIFF 文件不是预期的 16 位 RGB 输出")
    print("TIFF 768×512", stream["pix_fmt"], flush=True)
    result.unlink()

    for stage in ("load", "encode"):
        _, stderr = run([cli, "image", sample] + flags + ["png"], expected=130, cancel=stage, timeout=8)
        require("已取消" in stderr and not list(out.iterdir()), "取消后发布了结果或留下暂存目录")
    # A correctly sized, decodable pure black frame must still fail the gate.
    blank = root / "blank.png"
    run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "color=black:s=12096x8064",
         "-frames:v", "1", "-update", "1", blank])
    _, stderr = run([cli, "audit-image", sample, blank, "--scale", "2"], expected=1)
    require("纯色或空白" in stderr, "空白输出未被拦截")
    require((original.st_size, original.st_mtime_ns) == (sample.stat().st_size, sample.stat().st_mtime_ns)
            and digest == hashlib.sha256(sample.read_bytes()).digest(),
            "原始样片发生变化")
    for fmt, _, _ in formats:
        print(json.dumps(dict(format=fmt, cold_wall_ms=cold[fmt], median_cold_ms=statistics.median(cold[fmt]),
                              warm_item_ms=warm[fmt],
                              median_warm_ms=statistics.median(warm[fmt]) if warm[fmt] else None)))
    require(not memory_failures, "，".join(memory_failures))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", type=Path, required=True)
    parser.add_argument("--cli", type=Path, default=ROOT / ".build/release/jgv-cli")
    parser.add_argument("--rounds", type=int, choices=range(1, 11), default=3)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir=ROOT / ".build", prefix="photo-perf-") as directory:
        check(Path(directory), args.cli.resolve(strict=True), args.input.absolute(), args.rounds)
    print("照片性能、内存、质量与取消检查通过")


if __name__ == "__main__":
    main()
