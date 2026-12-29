#!/usr/bin/env python3
"""Non-AX AppModel integration test. Run under the external GPU lock."""

import json
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
from uuid import uuid4

SCRIPTS = Path(__file__).resolve().parent
PROJECT = SCRIPTS.parent
MAC = PROJECT / "Sources/JiGuangVisionMac"
BIN = Path(sys.argv[1]).resolve() if len(sys.argv) == 2 else PROJECT / ".build/release"


def build_driver(root):
    # Compile the actual workspace, replacing only the @main annotation in a
    # disposable copy. No test flags, entry points or model overrides ship.
    startup = MAC / "JiGuangVisionMacApp.swift"
    source = startup.read_text()
    if source.count("\n@main\n") != 1:
        raise RuntimeError("无法识别应用入口")
    entry = root / startup.name
    entry.write_text(source.replace("\n@main\n", "\n"))
    sources = [path for path in sorted(MAC.glob("*.swift")) if path != startup]
    package = PROJECT.name.replace("-", "_")
    pif = BIN.parent / "manifest.pif"
    if not pif.exists():
        pif = PROJECT / ".build/manifest.pif"
    if pif.exists():
        for item in json.loads(pif.read_text()):
            for configuration in item["contents"].get("buildConfigurations", []):
                package = configuration.get("buildSettings", {}).get("SWIFT_PACKAGE_NAME", package)
    if (BIN / "JiGuangVisionCore.o").exists():
        modules, objects = BIN, [BIN / "JiGuangVisionCore.o"]
    else:
        modules, objects = BIN / "Modules", sorted((BIN / "JiGuangVisionCore.build").glob("*.swift.o"))
    if not objects or not (modules / "JiGuangVisionCore.swiftmodule").exists():
        raise RuntimeError("请先严格构建 Release 或指定 SwiftPM 的构建输出目录")
    subprocess.run([
        "xcrun", "swiftc", "-j", "2", "-target", f"{platform.machine()}-apple-macosx13.0",
        "-swift-version", "6", "-strict-concurrency=complete",
        "-warn-concurrency", "-warnings-as-errors", "-parse-as-library", "-package-name", package,
        "-I", modules, *objects, *sources, entry, SCRIPTS / "gui-workflow-tests.swift", "-o", root / "driver",
    ], check=True, timeout=240, stdin=subprocess.DEVNULL)


def run(root):
    ffmpeg = shutil.which("ffmpeg")
    ffprobe = shutil.which("ffprobe")
    if not ffmpeg or not ffprobe:
        raise RuntimeError("需要本地 ffmpeg 和 ffprobe")
    build_driver(root)
    resources = root / "resources"
    tools = resources / "tools"
    models = resources / "models"
    tools.mkdir(parents=True)
    (models / "realesrgan").mkdir(parents=True)
    vendor = PROJECT / "vendor"
    shutil.copy2(vendor / "tools/realesrgan-ncnn-vulkan", tools / "realesrgan-ncnn-vulkan.real")
    for suffix in ("param", "bin"):
        shutil.copy2(vendor / f"models/realesrgan/realesrgan-x4plus.{suffix}", models / "realesrgan")
    for name in ("realesrgan-x4plus", "span-photo-x2"):
        directory = f"coreml/{name}.mlmodelc"
        shutil.copytree(vendor / "models" / directory, models / directory)
    shutil.copy2(ffprobe, tools / "ffprobe.real")
    shutil.copy2(ffmpeg, tools / "ffmpeg")
    shutil.copy2(SCRIPTS / "fixtures/ffprobe-ui-smoke-wrapper.sh", tools / "ffprobe")
    shutil.copy2(SCRIPTS / "fixtures/realesrgan-ui-smoke-wrapper.sh", tools / "realesrgan-ncnn-vulkan")
    (root / "tmp").mkdir()
    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(root), "CFFIXED_USER_HOME": str(root),
        "TMPDIR": str(root / "tmp") + "/", "CFPREFERENCES_AVOID_DAEMON": "1",
        "JGV_DISABLE_UPDATES": "1", "JGV_UI_SMOKE_TEST_ROOT": str(root),
        "JGV_UI_SMOKE_PROBE_LOG": str(root / "probe-calls"), "JGV_RESOURCES_DIR": str(resources),
        "JGV_UI_SMOKE_SLOW_READY": str(root / "slow.ready"), "JGV_UI_SMOKE_SLOW_RELEASE": str(root / "slow.release"),
        "JGV_UI_SMOKE_NCNN_LOG": str(root / "ncnn-calls"),
    }
    for path, size, count in [
        ("camera.png", "6048x4032", 1), ("cancel-fast/fast.png", "24x20", 1),
        ("cache-probe.mp4", "160x90", 10), ("replacement.mp4", "160x90", 20),
    ]:
        (root / path).parent.mkdir(exist_ok=True)
        subprocess.run([
            ffmpeg, "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", f"testsrc2=size={size}:rate=10",
            "-frames:v", str(count), "-threads", "2", root / path,
        ], check=True, env=env, timeout=30, stdin=subprocess.DEVNULL)
    (root / "cancel-slow").mkdir()
    shutil.copy2(root / "cancel-fast/fast.png", root / "cancel-slow/slow.png")
    failures = []
    for mode, disable in [("Core ML", "0"), ("ncnn", "1")]:
        env["JGV_DISABLE_COREML_UPSCALE"] = disable
        log = root / (disable + ".log")
        try:
            with log.open("w") as output:
                subprocess.run([root / "driver", f"--jgv-ui-smoke-token={uuid4()}"], check=True, env=env, cwd=root, timeout=200,
                               stdin=subprocess.DEVNULL, stdout=output, stderr=output)
        except subprocess.SubprocessError as error:
            failures.append(f"{mode}: {error}")
        finally:
            print(log.read_text(errors="replace")[-2000:], end="")
    if failures:
        raise RuntimeError("\n".join(failures))


if __name__ == "__main__":
    if len(sys.argv) > 2:
        sys.exit("用法：gui-workflow-test.py [SwiftPM 构建目录]")
    with tempfile.TemporaryDirectory(prefix="jgv-gui-workflow-") as directory:
        try:
            run(Path(directory).resolve())
        except (subprocess.SubprocessError, OSError, RuntimeError) as error:
            sys.exit(f"工作台验收失败：{error}")
