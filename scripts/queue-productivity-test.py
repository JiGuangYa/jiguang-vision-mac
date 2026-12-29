#!/usr/bin/env python3
"""Run under /usr/bin/lockf -k /tmp/jgv-gpu.lock, with stdin from /dev/null.

Link the production GUI sources to the selected SwiftPM Core build. A temporary
copy of the app entry point injects isolated dialog responses and starts the
test after the production window, delegate, and SwiftUI menus are connected.
No accessibility permissions, user defaults or external UI automation needed.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import signal
import subprocess
import sys
import tempfile
import uuid
from urllib.parse import unquote, urlparse

ROOT = Path(__file__).resolve().parents[1]


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def run(args, root, env, name, timeout=60, expected=0):
    log = root / (name + ".log")
    with log.open("wb") as output:
        process = subprocess.Popen(args, cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
                                   stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            code = process.wait(timeout=timeout)
        except BaseException:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
            raise
    text = log.read_text(errors="replace")
    require(code == expected, f"{name} 退出码 {code}，预期 {expected}\n{text[-7000:]}")
    return text


def build_harness(build, root):
    source = ROOT / "Sources/JiGuangVisionMac"
    main = source / "JiGuangVisionMacApp.swift"
    code = main.read_text()
    hooks = {
        "@StateObject private var model = AppModel()":
            "@StateObject private var model = AppModel(dialogs: QueueFixtureDialogs.shared)",
        "appDelegate.connect(to: model, updateController: updateController)":
            "appDelegate.connect(to: model, updateController: updateController)\n"
            "                    QueueFixture.start(model)",
    }
    for old, new in hooks.items():
        require(code.count(old) == 1, f"无法唯一定位验收入口 {old}")
        code = code.replace(old, new)
    entry = root / main.name
    entry.write_text(code)
    sources = sorted(path for path in source.glob("*.swift") if path != main)
    bundle = root / "QueueProductivity.app/Contents"
    binary = bundle / "MacOS/QueueProductivity"
    binary.parent.mkdir(parents=True)
    (bundle / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "local.jgv.queuecheck." + str(uuid.uuid4()),
        "CFBundleName": "队列验收", "CFBundlePackageType": "APPL",
        "NSPrincipalClass": "NSApplication", "CFBundleExecutable": binary.name,
        "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
    }))
    # Swift Build and older SwiftPM have different layouts.
    core = build / "JiGuangVisionCore.o"
    if core.is_file():
        include, objects = build, [core]
    else:
        include = build / "Modules"
        objects = sorted((build / "JiGuangVisionCore.build").glob("*.swift.o"))
    require(objects and (include / "JiGuangVisionCore.swiftmodule").exists(), f"缺少构建的核心模块 {build}")
    package = re.sub(r"[^a-z0-9_]", "_", ROOT.name.lower())
    command = ["xcrun", "swiftc", "-parse-as-library", "-j", "2", "-whole-module-optimization",
               "-target", f"{platform.machine()}-apple-macosx13.0",
               "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
               "-package-name", package, "-module-name", "QueueProductivity", "-I", include,
               *sources, entry, Path(__file__).with_suffix(".swift"), *objects, "-o", binary]
    run(command, root, os.environ.copy(), "compile", 240)
    return binary


def exercise(build, root):
    env = os.environ.copy()
    for key in list(env):
        if key.startswith("JGV_"):
            del env[key]
    env.update(JGV_RESOURCES_DIR=str(ROOT / "vendor"), JGV_UI_SMOKE_TEST_ROOT=str(root),
               JGV_CUSTOM_MODELS_DIR=str(root / "models"), JGV_ISOLATED_TOOL_DISCOVERY="1",
               JGV_DISABLE_UPDATES="1", JGV_PRESETS_FILE=str(root / "cli-presets.json"),
               HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root))
    cli = build / "jgv-cli"
    info = run([cli, "check"], root, env, "discovery")
    print(info.strip(), flush=True)
    require("Core ML 超分: /" in info and (ROOT / "vendor/models/coreml/span-photo-x2.mlmodelc").is_dir(),
            "未发现本树的 Core ML 模型")
    launch = run([build / "JiGuangVisionMac", "--jgv-release-launch-probe"], root, env, "launch")
    require("JGV_RELEASE_LAUNCH_PROBE_OK" in launch, "主程序启动探针失败")
    binary = build_harness(build, root)
    mixed = root / "mixed"
    ignored = mixed / "JiGuang Vision Output"
    ignored.mkdir(parents=True)
    ffmpeg = next(line.split(": ", 1)[1] for line in info.splitlines() if line.startswith("FFmpeg: "))
    ffprobe = next(line.split(": ", 1)[1] for line in info.splitlines() if line.startswith("FFprobe: "))
    def generate(target, source, *options):
        run([ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-f", "lavfi",
             "-i", source, *options, target], root, env, "fixture-" + target.stem)
    for index, name in enumerate(("a", "b", "c", "d", "e")):
        generate(mixed / (name + ".png"), f"testsrc2=size=128x96:rate=1,hue=h={index*16}",
                 "-frames:v", "1", "-pix_fmt", "rgb24")
    generate(mixed / "video.mp4", "testsrc2=size=96x64:rate=12:duration=1",
             "-c:v", "libx264", "-pix_fmt", "yuv420p")
    (ignored / "loop.png").write_bytes((mixed / "a.png").read_bytes())
    (ignored / "loop.mp4").write_bytes((mixed / "video.mp4").read_bytes())
    for name in ("broken", "reset"):
        (root / (name + ".png")).write_bytes(b"intentionally corrupt PNG")
    # Terminate the first process at the exact durable commit. The normal
    # history writer and queue cleanup never run in that process.
    crash = root / "crash"
    crash.mkdir()
    crash_env = dict(env, JGV_UI_SMOKE_TEST_ROOT=str(crash), JGV_QUEUE_CASE="crash",
                     HOME=str(crash), CFFIXED_USER_HOME=str(crash), TMPDIR=str(crash))
    run([binary], crash, crash_env, "crash", 120, expected=83)
    support = crash / "Library/Application Support/JiGuang Vision Mac"
    journal = support / "recovery/pending-session.json.journal"
    require(journal.is_file() and not (support / "history.json").exists(), "未在历史写入前退出")
    commits = [item for item in map(json.loads, journal.read_text().splitlines()) if item["kind"] == "completed"]
    require(len(commits) == 1 and commits[0]["history"]["options"]["scale"] == 3, "崩溃点没有保留实际配方")
    result = run([binary], crash, dict(crash_env, JGV_QUEUE_CASE="resume"), "resume", 120)
    require("QUEUE_RECOVERY_OK" in result and not journal.exists(), "重启没有接管未完成记录")
    print(result.strip(), flush=True)
    recovered = json.loads((support / "history.json").read_bytes())
    require(len(recovered) == 3 and recovered[-1]["id"] == commits[0]["history"]["id"]
            and len(list((crash / "out").glob("*.jpg"))) == 2
            and len(list((crash / "out").glob("*.png"))) == 1, "重启后历史和成品重复或缺失")
    require([entry["inputSize"] for entry in recovered] == [{"width": 128, "height": 96}] * 3,
            "重启恢复的输入尺寸错误")
    extra = root / "extra"
    extra.mkdir()
    for index in range(3):
        (extra / f"part{index}.mp4").write_bytes((mixed / "video.mp4").read_bytes())
    result = run([binary], root, env, "gui", 300)
    print(result.strip(), flush=True)
    require("QUEUE_PRODUCTIVITY_OK" in result, "原生验收未完成")
    history = root / "Library/Application Support/JiGuang Vision Mac/history.json"
    records = json.loads(history.read_bytes())
    require(len(records) == 15 and history.stat().st_mode & 0o777 == 0o600, "历史数量或权限错误")
    def thumbnail(path, name, crop=False):
        raw = root / f"{name}.rgb"
        filters = ("crop=96:96:16:0," if crop else "") + "scale=16:12:flags=area,format=rgb24"
        run([ffmpeg, "-nostdin", "-loglevel", "error", "-i", path, "-vf", filters,
             "-frames:v", "1", "-f", "rawvideo", raw], root, env, name)
        pixels = raw.read_bytes()
        require(len(pixels) == 16 * 12 * 3, f"缩略图尺寸不正确 {name}")
        return pixels

    originals = {crop: {name: thumbnail(mixed / f"{name}.png", f"ref-{crop}-{name}", crop)
                        for name in "abcde"} for crop in [True, False]}
    paths = set()
    for index, entry in enumerate(records + recovered):
        path = Path(unquote(urlparse(entry["output"]).path))
        require(path.is_relative_to(root) and path.is_file() and path not in paths, f"成品缺失或重复 {path}")
        paths.add(path)
        size = run([ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
                    "-of", "csv=p=0:s=x", path], root, env, f"size-{index}").strip()
        dims = entry["outputSize"]
        require(size == f"{dims['width']}x{dims['height']}" and entry["elapsedSeconds"] > 0,
                f"真实成品尺寸或耗时与历史不符 {path.name}")
        if entry["mode"] != "imageUpscale":
            rate = run([ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries",
                        "stream=avg_frame_rate", "-of", "csv=p=0", path], root, env, f"rate-{index}").strip()
            expected = "24/1" if entry["mode"] in ("videoInterpolate", "videoEnhance") else "12/1"
            require(rate == expected, f"混合视频模式实际帧率 {rate}，预期 {expected}")
            print(f"模式 {entry['mode']} {rate} fps")
        else:
            # Compare the five deliberately different hues. A swapped source
            # with the correct filename, dimensions and recipe must still fail.
            source = Path(unquote(urlparse(entry["input"]).path)).stem
            square = entry["options"]["imageOutputSizing"]["kind"] == "display"
            actual = thumbnail(path, f"output-{index}")
            distances = {name: sum(abs(a - b) for a, b in zip(actual, reference))
                         for name, reference in originals[square].items()}
            expected = "c" if source == "broken" else source
            require(all(distances[expected] < value for name, value in distances.items() if name != expected),
                    f"图像内容与源素材不符 {path.name}，距离 {distances}")
        print(f"实测 {path.name} {size} {entry['elapsedSeconds']:.3f}s")
    cli_output = root / "cli-output"
    run([cli, "image", mixed / "a.png", "--preset", root / "portable.jgvpreset",
         "--output", cli_output], root, env, "cli-preset", 90)
    exported = list(cli_output.glob("*.jpg"))
    require(len(exported) == 1, "命令行未使用指定预设输出 JPEG")
    size = run([ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
                "-of", "csv=p=0:s=x", exported[0]], root, env, "size-cli").strip()
    require(size == "384x288", f"命令行预设尺寸错误 {size}")
    print("通过 CLI 复用 .jgvpreset，384x288 JPEG")
    require(not list(root.rglob(".jgv-*")), "验收留下了未清理的暂存文件")
    print(f"队列生产力端到端验收通过，共核实 {len(paths)} 个成品")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin-dir", type=Path, default=ROOT / ".build/release",
                        help="包含 jgv-cli、JiGuangVisionMac 及对应 Core 模块的 SwiftPM 构建目录")
    build = parser.parse_args().bin_dir.resolve()
    require((build / "jgv-cli").is_file() and (build / "JiGuangVisionMac").is_file(), f"缺少二进制文件 {build}")
    with tempfile.TemporaryDirectory(prefix="queue-productivity-", dir=ROOT / ".build") as work:
        exercise(build, Path(work).resolve())


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.TimeoutExpired, StopIteration) as error:
        print("验收失败", error, file=sys.stderr)
        sys.exit(1)
