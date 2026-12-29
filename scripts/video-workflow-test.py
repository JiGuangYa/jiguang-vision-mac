#!/usr/bin/env python3
"""Real CLI, Core ML, native window and relaunch tests. Acquire the GPU lock externally.

    /usr/bin/lockf -k /tmp/jgv-gpu.lock python3 scripts/video-workflow-test.py </dev/null

Use the local Release products by default or pass a SwiftPM build directory.
No accessibility authorization, application install or network access is required.
"""
import argparse
import array
import fcntl
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import signal
import subprocess
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]


def need(value, reason):
    if not value:
        raise RuntimeError(reason)


def finish(process, log, expected, timeout):
    try:
        status = process.wait(timeout=timeout)
    except BaseException:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait()
        raise
    text = log.read_text(errors="replace")
    need(status == expected if expected is not None else status > 0,
         f"{log.stem} 退出码 {status}，预期 {expected}\n{text[-5000:]}")
    return text


def launch(args, log, env):
    with log.open("wb") as output:
        return subprocess.Popen(args, cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
                                stdout=output, stderr=subprocess.STDOUT, start_new_session=True)


def run(args, home, env, name, expected=0, timeout=120):
    log = home / (name + ".log")
    return finish(launch(args, log, env), log, expected, timeout)


def build_driver(build, root):
    # Compile the real app with an isolated dialog presenter and one onAppear
    # hook in a disposable copy of the entry point. No shipping test hooks.
    source = ROOT / "Sources/JiGuangVisionMac"
    main = source / "JiGuangVisionMacApp.swift"
    code = main.read_text()
    for old, replacement in [
        ("@StateObject private var model = AppModel()",
         "@StateObject private var model = AppModel(dialogs: VideoWorkflowDialogs())"),
        ("appDelegate.connect(to: model, updateController: updateController)",
         "appDelegate.connect(to: model, updateController: updateController)\n                    VideoWorkflow.start(model)"),
    ]:
        need(code.count(old) == 1, f"应用入口已改变，找不到 {old}")
        code = code.replace(old, replacement)
    entry = root / main.name
    entry.write_text(code)
    bundle = root / "VideoWorkflow.app/Contents"
    binary = bundle / "MacOS/VideoWorkflow"
    binary.parent.mkdir(parents=True)
    (bundle / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "local.jgv.video." + str(uuid.uuid4()),
        "CFBundleName": "视频流程验收", "CFBundlePackageType": "APPL", "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0", "CFBundleExecutable": binary.name, "NSPrincipalClass": "NSApplication",
    }))
    core = build / "JiGuangVisionCore.o"
    if core.is_file():
        include, objects = build, [core]
    else:
        include = build / "Modules"
        objects = sorted((build / "JiGuangVisionCore.build").glob("*.swift.o"))
    need(objects and (include / "JiGuangVisionCore.swiftmodule").exists(), f"请先严格构建 {build}")
    package = re.sub(r"[^a-z0-9_]", "_", ROOT.name.lower())
    sources = sorted(path for path in source.glob("*.swift") if path != main)
    run(["xcrun", "swiftc", "-j", "2", "-parse-as-library", "-whole-module-optimization",
         "-target", f"{platform.machine()}-apple-macosx13.0", "-swift-version", "6",
         "-warnings-as-errors", "-strict-concurrency=complete", "-warn-concurrency",
         "-package-name", package, "-module-name", "VideoWorkflow", "-I", include,
         *sources, entry, Path(__file__).with_suffix(".swift"), *objects, "-o", binary],
        root, os.environ.copy(), "compile", timeout=240)
    return binary


def exercise(build, root):
    cli = build / "jgv-cli"
    env = {key: value for key, value in os.environ.items() if not key.startswith("JGV_")}
    env.update(JGV_RESOURCES_DIR=str(ROOT / "vendor"), JGV_ISOLATED_TOOL_DISCOVERY="1", JGV_DISABLE_UPDATES="1",
               JGV_PRESETS_FILE=str(root / "presets.json"), CFFIXED_USER_HOME=str(root), HOME=str(root),
               TMPDIR=str(root) + "/", CFPREFERENCES_AVOID_DAEMON="1")
    info = run([cli, "check"], root, env, "discovery")
    need("Core ML 超分: /" in info and (ROOT / "vendor/models/coreml/realesr-animevideov3-x2.mlmodelc").is_dir(),
         f"本树没有发现 Core ML 模型\n{info}")
    ffmpeg, ffprobe = [next(line.split(": ", 1)[1] for line in info.splitlines() if line.startswith(key + ": "))
                       for key in ("FFmpeg", "FFprobe")]
    print(f"已发现本树 Core ML 模型与 {ffmpeg}、{ffprobe}", flush=True)
    driver = build_driver(build, root)

    def ff(name, *args):
        run([ffmpeg, "-v", "error", "-nostdin", "-y", *args], root, env, name, timeout=40)

    def probe(video, *args):
        return json.loads(run([ffprobe, "-v", "error", "-of", "json", *args, video], root, env, "probe", timeout=30))

    def source(path, frames, subtitles=False):
        # Eleven high-contrast bars encode the frame number. Moving texture
        # below the bars exercises actual AI inference and frame conversion.
        bars = ("color=black:size=176x96:rate=24,format=gray,geq=lum="
                "'if(lt(Y,64),if(mod(floor(N/pow(2,floor(X/16))),2),235,16),128+85*sin((X+N*2)/9))'")
        extra = []
        if subtitles:
            captions = root / "captions.srt"
            captions.write_text("1\n00:00:00,500 --> 00:00:01,500\n左边界\n\n"
                                "2\n00:00:04,500 --> 00:00:06,500\n右边界\n")
            extra = ["-i", captions, "-map", "0", "-map", "1", "-map", "2", "-c:s", "mov_text"]
        ff("make-" + path.stem, "-f", "lavfi", "-i", bars, "-f", "lavfi", "-i",
           "aevalsrc='0.45*sin(2*PI*(300+30*t)*t)':sample_rate=48000", *extra,
           "-t", str(frames / 24), "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "12", "-g", "24",
           "-threads", "2", "-c:a", "aac", path)

    def numbers(video, expected, factor=1):
        raw = root / "pictures.gray"
        ff("pictures", "-i", video, "-map", "0:V:0", "-vf", "crop=iw:ih/2:0:0,scale=11:1:flags=area,format=gray",
           "-fps_mode", "passthrough", "-f", "rawvideo", raw)
        data = raw.read_bytes()
        values = [sum(1 << bit for bit, pixel in enumerate(data[i:i + 11]) if pixel > 125)
                  for i in range(0, len(data), 11)]
        need(values[::factor] == list(expected) and len(values) == len(expected) * factor,
             f"{video.name} 帧序列错误 {values[:4]}…{values[-4:]}，共 {len(values)} 帧")
        pts = sorted(float(p["pts_time"]) for p in probe(video, "-select_streams", "V:0", "-show_packets")["packets"])
        need(len(pts) == len(values) and max(abs(t - pts[0] - i / (24 * factor)) for i, t in enumerate(pts)) < 0.0011,
             "视频时间戳错误")
        print(f"{video.name} 逐帧核对 {values[0]}…{values[-1]} 共 {len(values)} 帧", flush=True)

    def sound(video):
        raw = root / "audio.s16le"
        ff("audio", "-i", video, "-map", "0:a:0", "-ac", "1", "-ar", "8000", "-f", "s16le", raw)
        return array.array("h", raw.read_bytes())

    def compare_audio(original, video, start, duration=2):
        samples = sound(video)
        need(abs(len(samples) / 8000 - duration) < 0.055, "音轨长度异常")
        drifts = []
        for offset in (1600, round(duration * 4000), round(duration * 8000) - 3200):
            snippet = samples[offset:offset + 1024]
            place = round(start * 8000) + offset
            def error(lag):
                return sum(abs(x - y) for x, y in zip(snippet, original[place + lag:place + lag + len(snippet)]))
            drifts.append(min(range(-480, 481, 2), key=error))
        need(max(map(abs, drifts)) <= 160, f"{video.name} 音画漂移 {drifts}")
        print(f"解码音频 {len(samples)} 个采样，首中尾偏移为 {[d / 8 for d in drifts]} 毫秒", flush=True)

    sample = root / "sample.mp4"
    source(sample, 288, subtitles=True)
    source(root / "short.mp4", 36)
    source(root / "long.mp4", 720)
    args = ["--scale", "2", "--model", "realesr-animevideov3", "--codec", "h264"]

    def command(folder, *options, video=sample):
        return [cli, "video-upscale", video, *args, "--output", root / folder, *options]

    dual = ["--range", "1-3", "--range", "00:04-00:06"]
    text = run(command("dual", *dual, "--resume"), root, env, "dual")
    need("Core ML" in text and "区间 1/2" in text and "区间 2/2" in text, "没有走默认 Core ML 或缺少区间进度")
    outputs = [Path(line[3:]) for line in text.splitlines() if line.startswith("输出：")]
    need(len(outputs) == 2 and set(outputs) == set((root / "dual").iterdir()), "独立成品数不正确或遗留缓存")
    original = sound(sample)
    for i, (start, bounds) in enumerate([(1, (0, 0.5)), (4, (0.5, 2))]):
        output = outputs[i]
        need(f"区间0{i + 1}-00-0{start}至00-0{start + 2}" in output.name, f"区间命名错误 {output}")
        numbers(output, range(start * 24, (start + 2) * 24))
        compare_audio(original, output, start)
        packets = probe(output, "-select_streams", "s:0", "-show_packets")["packets"]
        cues = [(float(p["pts_time"]), float(p["pts_time"]) + float(p["duration_time"])) for p in packets if int(p["size"]) > 2]
        need(len(cues) == 1 and all(abs(a - b) < 0.05 for a, b in zip(cues[0], bounds)), f"字幕切分错误 {cues}")
        print(f"字幕实际区间 {cues}", flush=True)
    run(command("legacy", "--start", "1", "--end", "3"), root, env, "legacy")
    old = root / "legacy/sample-AI-2x.mp4"
    numbers(old, range(24, 72))
    need(sound(old) == sound(outputs[0]), "单段和多段的音轨不同")
    precise = run(command("precise", "--range", "0-1.0004", "--range", "1.0004-2.0004"),
                  root, env, "precise")
    a, b = [Path(line[3:]) for line in precise.splitlines() if line.startswith("输出：")]
    need("至00-01.0004" in a.name and "00-01.0004至00-02.0004" in b.name, "文件名丢失精确标记")
    numbers(a, range(25))
    numbers(b, range(25, 49))
    compare_audio(original, a, 0, 25 / 24)
    compare_audio(original, b, 25 / 24, 1)
    for index, options in enumerate([
        ["--range", "1-2", "--start", "1"], ["--range", "1-2", "--range", "1.5-4"],
        ["--range", "4-5", "--range", "1-2"], ["--range", "2-2"], ["--range", "NaN-2"],
        ["--range", "1-2", "--range", "14-15"], ["--range", "1-2", "--range", "3.001-3.002"],
        ["--range", "1-2"] * 33,
    ]):
        error = run(command("invalid", *options), root, env, f"invalid-{index}", expected=None)
        need(("区间" in error or "范围" in error or "--range" in error) and not list((root / "invalid").glob("*")),
             f"错误区间未被提前拒绝 {error[-500:]}")
    print("通过旧单区间和 8 组异常预检", flush=True)

    restart = command("restart", "--range", "0-1", "--range", "1-6", "--resume")
    log = root / "interrupt.log"
    proc = launch(restart, log, env)
    deadline = time.monotonic() + 90
    def recorded():
        for receipt in (root / "restart").glob(".jgv-video-*/video-range-publications.json"):
            try:
                items = json.loads(receipt.read_text())
            except FileNotFoundError:
                continue
            if items and items[0].get("confirmed"):
                return receipt
        return None
    while recorded() is None and proc.poll() is None and time.monotonic() < deadline:
        time.sleep(0.01)
    if proc.poll() is None:
        proc.send_signal(signal.SIGINT)
    finish(proc, log, None, 30)
    first, = (root / "restart").glob("*.mp4")
    identity = first.stat()
    receipt = recorded()
    need(receipt is not None, "已发布的区间缺少完成确认")
    with (receipt.parent / ".video-segment.lock").open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        busy = run(restart, root, env, "busy", expected=None)
        need("正在使用" in busy and first.stat().st_ino == identity.st_ino, "并发任务抢占区间记录或重复处理")
    moved = root / "moved-first.mp4"
    first.rename(moved)
    try:
        missing = run(restart, root, env, "missing", expected=None)
        need("移动或替换" in missing and not list((root / "restart").glob("*.mp4")), "已确认的成品被移动后重复发布")
    finally:
        moved.rename(first)
    report = run(restart, root, env, "resume")
    need("已发布，跳过" in report and len(list((root / "restart").iterdir())) == 2 and
         first.stat().st_ino == identity.st_ino and first.stat().st_mtime_ns == identity.st_mtime_ns, "重启重复发布首区间")
    print("CLI 中断后拒绝占用锁和成品被移走的续做，恢复原文件后 inode 和修改时间不变", flush=True)

    def gui(home, scenario, status=0):
        home = root / home
        home.mkdir(exist_ok=True)
        environment = dict(env, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home) + "/",
                           JGV_UI_SMOKE_TEST_ROOT=str(home), JGV_VIDEO_CASE=scenario,
                           JGV_CUSTOM_MODELS_DIR=str(home / "models"))
        report = run([driver, "--jgv-ui-smoke-token=" + str(uuid.uuid4())], home, environment,
                     scenario, status, timeout=240)
        if status == 0:
            need("VIDEO_WORKFLOW_OK" in report, report[-2000:])
        print("\n".join(line for line in report.splitlines() if line.startswith("实测")), flush=True)

    def trials():
        gui("samples", "samples")
        for length, start in ((3, 2), (5, 7), (10, 1)):
            numbers(root / f"samples/out/sample-AI-2x-试做{length}秒.mp4", range(start * 24, (start + length) * 24))
        numbers(root / "samples/out/short-AI-2x-试做10秒.mp4", range(36))
        numbers(root / "samples/out/short-AI-2x-试做3秒.mkv", range(36))

    def markers():
        gui("markers", "markers")
        files = sorted((root / "markers/out").iterdir())
        need(len(files) == 3, "运行中编辑队列未生成三个独立成品或遗留缓存")
        for path, frames in zip(files, [range(24, 72), range(96, 144), range(36)]):
            numbers(path, frames)

    def resume():
        gui("accept", "cancel")
        one, = (root / "accept/out").glob("*.mp4")
        stamp = one.stat()
        gui("accept", "resume")
        need(one.stat().st_ino == stamp.st_ino and one.stat().st_mtime_ns == stamp.st_mtime_ns, "GUI 首区间被重复写入")
        first, second = sorted((root / "accept/out").glob("*.mp4"))
        numbers(first, range(24))
        numbers(second, range(24, 720))

    def cleanup():
        gui("clean", "quit")
        gui("clean", "cleanup")

    def mux():
        gui("crash", "crash", 83)
        gui("crash", "mux")
        numbers(next((root / "crash/out").glob("*.mp4")), range(720))

    def direct():
        gui("direct", "stopDirect", 86)
        gui("direct", "resumeDirect")
        numbers(next((root / "direct/out").glob("*.mp4")), range(720), factor=2)

    def boundary():
        gui("boundary", "renamed", 84)
        renamed, = (root / "boundary/out").glob("*.mp4")
        stamp = renamed.stat()
        gui("boundary", "observe", 85)
        gui("boundary", "retry")
        need(renamed.stat().st_ino == stamp.st_ino and renamed.stat().st_mtime_ns == stamp.st_mtime_ns,
             "改名与日志之间退出后首个成品发生变化")
        for name in ("single", "whole", "last"):
            gui(name, name + "Renamed", 84)
            products = sorted((root / name / "out").glob("*.mp4"))
            stamps = [(p.stat().st_ino, p.stat().st_mtime_ns) for p in products]
            moved = sample.with_suffix(".moved")
            sample.rename(moved)
            try:
                gui(name, name + "Result")
            finally:
                moved.rename(sample)
            need(stamps == [(p.stat().st_ino, p.stat().st_mtime_ns) for p in products], "恢复时重复提交已完成的输出")
            numbers(products[0], range(288) if name == "whole" else range(24, 72))
            if name == "last":
                numbers(products[1], range(96, 144))

    def journal():
        gui("disk", "journal")
        gui("disk", "retry")

    def failure():
        gui("media", "failure")
        gui("media", "retry")

    errors = []
    for scenario in (markers, trials, resume, cleanup, mux, direct, boundary, journal, failure):
        try:
            scenario()
        except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
            print(f"{scenario.__name__} 失败，{error}", flush=True)
            errors.append(scenario.__name__)
    need(not errors, "、".join(errors))
    print("视频工作流实测通过", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("build", type=Path, nargs="?", default=ROOT / ".build/release")
    args = parser.parse_args()
    try:
        with tempfile.TemporaryDirectory(prefix="video-workflow-", dir=ROOT / ".build") as temp:
            exercise(args.build.resolve(), Path(temp).resolve())
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        raise SystemExit(f"视频工作流实测失败，{error}")
