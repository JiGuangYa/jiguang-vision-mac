#!/usr/bin/env python3
"""Video geometry acceptance. Run under /usr/bin/lockf -k /tmp/jgv-gpu.lock.
After a strict build, --prepare-gui precompiles the isolated native driver
outside the GPU lock. No third-party Python packages or network are needed.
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
import tempfile
import time
import traceback
import uuid

PROJECT = Path(__file__).resolve().parents[1]
VENDOR = PROJECT / "vendor"
MODEL = "realesr-animevideov3"
AUTO = ("--crop", "auto")
UPSCALE = ("--model", MODEL, "--scale", "2")
COLORS = {"r": (224, 36, 35), "g": (30, 202, 45), "b": (40, 55, 225), "y": (227, 209, 36)}
PLAIN, CW, CCW, HFLIP, VFLIP = "rgby", "bryg", "gyrb", "gryb", "byrg"


def need(condition, why):
    if not condition:
        raise RuntimeError(why)


def stopped(child):
    if child.poll() is None:
        child.terminate()
        try:
            child.wait(8)
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            child.wait(10)


def run(command, *, environment=None, timeout=60, status=0, interrupt=None):
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        child = subprocess.Popen(list(map(str, command)), cwd=PROJECT, env=environment or env, stdin=subprocess.DEVNULL,
                                 stdout=out, stderr=err, start_new_session=True)
        try:
            if interrupt:
                deadline = time.monotonic() + timeout
                while not interrupt.exists() and child.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.05)
                if interrupt.exists():
                    child.send_signal(signal.SIGINT)
                timeout = 15
            code = child.wait(timeout)
        finally:
            stopped(child)
        out.seek(0)
        err.seek(0)
        output, error = out.read().decode(), err.read().decode(errors="replace")
        need(code == status, f"{command[:6]} 退出 {code}，预期 {status}\n{output[-1500:]}\n{error[-1800:]}")
        if interrupt:
            need(interrupt.exists(), "未到达指定中断位置")
        return output


def driver(build, *, prepare=False):
    # Build the shipping GUI with an onAppear driver in a private copy of
    # the entry file. No test callbacks in the production executable.
    source = PROJECT / "Sources/JiGuangVisionMac"
    entry = source / "JiGuangVisionMacApp.swift"
    helper = Path(__file__).with_suffix(".swift")
    core = build / "JiGuangVisionCore.o"
    include, objects = (build, [core]) if core.exists() else (
        build / "Modules", sorted((build / "JiGuangVisionCore.build").glob("*.swift.o")))
    need(objects and (include / "JiGuangVisionCore.swiftmodule").exists(), f"请先严格构建 {build}")
    sources = sorted(p for p in source.glob("*.swift") if p != entry)
    cache = PROJECT / ".build" / ("geometry-ui-" + build.name)
    binary = Path("Geometry.app/Contents/MacOS/Geometry")
    latest = max(p.stat().st_mtime_ns for p in [entry, helper, *sources, *objects])
    if not prepare and (cache / binary).exists() and (cache / binary).stat().st_mtime_ns >= latest:
        return cache / binary
    work = cache if prepare else root / "native"
    executable = work / binary
    executable.parent.mkdir(parents=True, exist_ok=True)
    (executable.parent.parent / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "local.jgv.geometry." + str(uuid.uuid4()), "NSPrincipalClass": "NSApplication",
        "CFBundleName": "视频画面几何验收", "CFBundlePackageType": "APPL", "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0", "CFBundleExecutable": executable.name}))
    code = entry.read_text()
    for before, after in [
        ("@StateObject private var model = AppModel()", "@StateObject private var model = AppModel(dialogs: GeometryDialogs())"),
        ("appDelegate.connect(to: model, updateController: updateController)",
         "appDelegate.connect(to: model, updateController: updateController)\n                    GeometryAcceptance.start(model)"),
    ]:
        need(code.count(before) == 1, "原生应用入口已改变")
        code = code.replace(before, after)
    copy = work / entry.name
    copy.write_text(code)
    package = re.sub(r"[^a-z0-9_]", "_", PROJECT.name.lower())
    run(["xcrun", "swiftc", "-j", "2", "-parse-as-library", "-whole-module-optimization",
         "-target", f"{platform.machine()}-apple-macosx13.0", "-swift-version", "6", "-warnings-as-errors",
         "-strict-concurrency=complete", "-warn-concurrency", "-package-name", package, "-module-name", "Geometry",
         "-I", include, *sources, copy, helper, *objects, "-o", executable], environment=os.environ.copy(), timeout=360)
    copy.unlink()
    return executable


def ff(*args):
    return run([ffmpeg, "-v", "error", "-hide_banner", "-nostdin", "-y", *args])


def streams(path):
    return json.loads(run([ffprobe, "-v", "error", "-show_streams", "-of", "json", path]))["streams"]


def write_source(path, count=48, rate=4, *, width=128, height=80, border=(16, 12), sound=False,
                 sar="1/1", hdr=False, dark=(), subtitle=(), odd=False):
    # Four colored corners plus a pulsing central square. The latter identifies
    # the exposed frame across range boundaries and native VFR compare.
    w = width + 2 * border[0] + int(odd)
    h = height + 2 * border[1] + int(odd)
    raw = root / "source.rgb"
    rows = []
    black = bytes(3 * w)
    for y in range(h):
        if not border[1] <= y < border[1] + height:
            rows.append(black)
        else:
            colors = PLAIN[:2] if y < h // 2 else PLAIN[2:]
            row = bytes(border[0] * 3) + b"".join(bytes(COLORS[k]) * (width // 2) for k in colors)
            rows.append(row.ljust(len(black), b"\0"))
    with raw.open("wb") as media:
        for n in range(count):
            if n in dark:
                media.write(black * h)
                continue
            picture = bytearray(b"".join(rows))
            for y in range(h // 2 - 8, h // 2 + 8):
                pos = (y * w + w // 2 - 8) * 3
                picture[pos:pos + 48] = bytes([223 if n % 2 else 48]) * 48
            if n in subtitle:
                for y in range(h - 8, h - 3):
                    pos = (y * w + 48) * 3
                    picture[pos:pos + 144] = bytes([245]) * 144
            media.write(picture)
    extra = []
    if sound:
        srt = root / "captions.srt"
        srt.write_text("1\n00:00:00,200 --> 00:00:01,750\n字幕甲\n\n2\n00:00:02,000 --> 00:00:10,900\n字幕乙\n")
        extra = ["-f", "lavfi", "-i", "sine=frequency=450:sample_rate=48000", "-i", srt,
                 "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:a", "aac", "-c:s", "mov_text"]
    codec = ["-c:v", "libx264", "-crf", "9", "-g", str(rate), "-pix_fmt", "yuv444p" if odd else "yuv420p",
             "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709"]
    if hdr:
        codec = ["-c:v", "libx265", "-tag:v", "hvc1", "-crf", "4", "-pix_fmt", "yuv420p10le",
                 "-colorspace", "bt2020nc", "-color_primaries", "bt2020", "-color_trc", "arib-std-b67",
                 "-x265-params", "pools=1:log-level=none:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc:range=limited"]
    ff("-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{w}x{h}", "-framerate", rate, "-i", raw, *extra,
       "-vf", f"setsar={sar},scale=out_color_matrix={'bt2020' if hdr else 'bt709'}:out_range=tv",
       "-t", count / rate, *codec, "-threads:v", "2", path)
    raw.unlink()
    return path


def cli(*args, **kwargs):
    status = kwargs.get("status", 0)
    raw = run([binary, *args, "--json"], **kwargs)
    events = list(map(json.loads, raw.splitlines()))
    need(events and events[-1]["event"] == "summary" and events[-1]["exitCode"] == status, raw[-1000:])
    need([e["sequence"] for e in events] == list(range(1, len(events) + 1)), "NDJSON 序号不连续")
    if status:
        need(any(e["event"] in ("error", "cancelled") for e in events), raw[-500:])
    return events


def results(events):
    return [e for e in events if e["event"] == "result" and e.get("status") == "succeeded"]


def process(name, source, *args, command="video-upscale", environment=None, times=1, out=None):
    folder = out or root / name
    recipe = UPSCALE if command != "interpolate" else ()
    events = cli(command, source, *recipe, "--output", folder, *args, environment=environment, timeout=240)
    paths = [Path(e["output"]) for e in results(events)]
    need(len(paths) == times and all(p.is_file() for p in paths), f"{name} 成品数量不符 {paths}")
    text = "\n".join(e.get("stage", "") + " " + e.get("detail", "") for e in events)
    print(f"已处理 {name} · {next((line for line in text.splitlines() if '裁去' in line), '默认画面')}", flush=True)
    return (paths[0] if times == 1 else paths), text


def pixels(path, size, count, corners, *, fps=None, sar=None, audio=False, hdr=False, first=None,
           cells=1, dark=(), inset=0.06):
    meta = streams(path)
    stream = next(s for s in meta if s["codec_type"] == "video")
    w, h = size
    need((stream["width"], stream["height"]) == size, f"{path.name} 尺寸错 {stream['width']}×{stream['height']} 应为 {size}")
    need(not any(s.get("rotation") or "displaymatrix" in s for s in stream.get("side_data_list", [])), "遗留旋转标记")
    if sar:
        need(stream.get("sample_aspect_ratio", "1:1") == sar, f"{path.name} 像素比例错误 {stream.get('sample_aspect_ratio')}")
    if fps:
        tags = tuple(stream.get(k) for k in ("color_primaries", "color_transfer", "color_space"))
        need(tags == (("bt2020", "arib-std-b67", "bt2020nc") if hdr else ("bt709",) * 3), f"色彩信息错误 {tags}")
        need(stream.get("color_range") == "tv", f"{path.name} 视频范围标记丢失")
        if hdr:
            need("10" in stream["pix_fmt"], "没有保留 10 位")
        if audio:
            tracks = {s["codec_type"] for s in meta}
            need({"audio", "subtitle"} <= tracks, f"{path.name} 字幕或音轨缺失 {tracks}")
        frames = json.loads(run([ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries",
                                 "frame=best_effort_timestamp_time", "-of", "json", path]))["frames"]
        times = [float(f["best_effort_timestamp_time"]) for f in frames]
        need(len(times) == count and all(abs(t - times[0] - i / fps) <= 0.0011 for i, t in enumerate(times)),
             f"{path.name} 时间轴有误，帧数 {len(times)}/{count}")
    raw = root / "pixels.rgb"
    ff("-noautorotate", "-i", path, "-map", "0:v:0",
       "-pix_fmt", "rgb24", "-fps_mode", "passthrough", "-f", "rawvideo", raw)
    need(raw.stat().st_size == count * w * h * 3, f"{path.name} 帧字节布局有误")
    with raw.open("rb") as data:
        for frame in range(count):
            image = data.read(w * h * 3)

            def sample(x, y):
                pos = (y * w + x) * 3
                return tuple(image[pos:pos + 3])

            for cell in range(cells):
                for j, color in enumerate(corners):
                    x = int((cell + (1 - inset if j % 2 else inset)) * w / cells)
                    y = int((1 - inset if j >= 2 else inset) * h)
                    pixel = sample(x, y)
                    if frame in dark:
                        need(max(pixel) < 32, "原始暗场改变")
                        continue
                    distance = sum((v - target) ** 2 for v, target in zip(pixel, COLORS[color]))
                    need(distance < 105 ** 2, f"{path.name} 帧 {frame} 单元 {cell} 角 {j} 应为 {color}，实测 {pixel}")
                if first is not None and frame not in dark:
                    center = sample(int((cell + 0.5) * w / cells), h // 2)
                    need((sum(center) > 3 * 128) == bool((first + frame) % 2),
                         f"{path.name} 第 {frame} 帧单元 {cell} 选帧错误，中心 {center}，期望源帧 {first + frame}")
    raw.unlink()


def instrument():
    resources = root / "wrapped"
    tools = resources / "tools"
    tools.mkdir(parents=True)
    (resources / "models").symlink_to(VENDOR / "models")
    for name in ("realesrgan-ncnn-vulkan", "rife-ncnn-vulkan"):
        (tools / name).symlink_to(VENDOR / "tools" / name)
    wrapper = tools / "ffmpeg"
    wrapper.write_text("""#!/bin/sh
echo "$*" >> "$TRACE"
case "$INJECT:$*" in
  hardware:*"-hwaccel videotoolbox"*) echo "测试硬解失败" >&2; exit 72;;
  wait:*"-ss "*"rawvideo pipe:1"*) touch "$MARKER"; exec /bin/sleep 180;;
  detect:*"cropdetect="*) touch "$MARKER"; exec /bin/sleep 180;;
  fallback:*"cropdetect="*) exit 71;;
esac
exec "$REAL" "$@"
""")
    wrapper.chmod(0o755)
    return dict(env, JGV_RESOURCES_DIR=str(resources), REAL=ffmpeg, TRACE=str(root / "trace"), MARKER=str(root / "marker"))


def validation(source):
    for flags in [
        ("--crop", "-2:1:0:0"), ("--crop", "20:2:84:4"), ("--crop", "0:0:0:159"),
        ("--crop", "0:1:2"), ("--crop", "nan:0:0:2"), ("--crop-aspect", "Infinity:1"),
        ("--crop-aspect", "1:0"), ("--crop-aspect", "32768:1"), ("--rotate", "45"),
        ("--crop", "auto", "--crop-aspect", "1:1"), ("--rotate", "auto", "--flip-horizontal"),
        ("--flip-horizontal", "--flip-horizontal"),
    ]:
        cli("video-upscale", source, *UPSCALE, "--output", root / "invalid", *flags, status=1)
    cli("compare", source, "--crop", "1:2:3:4", "--crop-aspect", "5:4", status=1)
    cli("image", source, "--flip-vertical", status=1)
    need(not list((root / "invalid").glob("*")), "错误任务残留")
    print("无效参数、互斥选项及 NDJSON 错误终态通过", flush=True)


def geometry(plain, movie, turned, wrapper):
    auto, log = process("自动黑边", movie, *AUTO, "--name-template", "{name}-{width}x{height}", environment=wrapper)
    trace = (root / "trace").read_text()
    need("Core ML 直连" in log and "256x160" in auto.name and trace.count("cropdetect=") == 7,
         f"默认直连、命名或采样次数异常 {auto.name}")
    need(any("crop=128:80:16:12" in s and "rawvideo pipe:1" in s for s in trace.splitlines()), "推理前未裁切")
    pixels(auto, (256, 160), 48, PLAIN, fps=4, audio=True, first=0)
    cli("audit-video", movie, auto, "--expected-fps", "4", "--scale", "2", *AUTO)
    cli("audit-video", movie, auto, "--expected-fps", "4", "--scale", "2", status=1)
    sound = lambda path: ff("-i", path, "-map", "0:a:0", "-f", "hash", "-hash", "sha256", "-")
    need(sound(movie) == sound(auto) and "字幕乙" in ff("-i", auto, "-map", "0:s", "-f", "srt", "-"),
         "声音或字幕内容不符")
    ranges, _ = process("相邻区间", turned, *AUTO, "--range", "0.25-2", "--range", "2-3.25", "--resume", times=2)
    for path, first, count in zip(ranges, (1, 8), (7, 5)):
        pixels(path, (160, 256), count, CCW, fps=4, audio=True, first=first)
    default, _ = process("无几何选项", turned, "--end", "2")
    pixels(default, (208, 320), 8, CCW, fps=4, audio=True, first=0, inset=0.18)
    manual, _ = process("手动方向", turned, "--rotate", "0", "--flip-horizontal", "--crop", "12:16:12:16", "--end", "2")
    pixels(manual, (256, 160), 8, HFLIP, fps=4, audio=True, first=0)
    mirrored = root / "mirror.mp4"
    ff("-display_rotation", "90", "-display_hflip", "-i", plain, "-c", "copy", mirrored)
    auto_mirrored, _ = process("来源镜像", mirrored, "--crop", "0:0:0:0")
    upright = root / "upright.png"
    ff("-i", mirrored, "-frames:v", "1", "-update", "1", upright)
    # Follow FFmpeg's own display-matrix interpretation independently.
    pixels(upright, (80, 128), 1, "ygbr")
    pixels(auto_mirrored, (160, 256), 8, "ygbr", fps=4, first=0)
    sar = write_source(root / "sar.mp4", 8, border=(0, 0), sar="4/3")
    cropped, _ = process("非方形像素", sar, "--rotate", "90", "--crop-aspect", "3:4")
    pixels(cropped, (160, 160), 8, CW, fps=4, sar="3:4", first=0)
    cli("audit-video", sar, cropped, "--rotate", "90", "--crop-aspect", "3:4", "--scale", "2", "--expected-fps", "4")
    odd = write_source(root / "odd.mov", 8, odd=True)
    odd_out, _ = process("奇数像素", odd, "--crop", "13:16:12:17", "--rotate", "180")
    pixels(odd_out, (256, 160), 8, "ybgr", fps=4, first=0)
    mixed = write_source(root / "mixed.mp4", 28, dark=(2, 26), subtitle=(10,))
    clean, _ = process("暗场与字幕干扰", mixed, *AUTO)
    pixels(clean, (256, 160), 28, PLAIN, fps=4, first=0, dark=(2, 26))
    full, log = process("检测不可用", movie, *AUTO, "--end", "1", environment=dict(wrapper, INJECT="fallback"))
    need("未检测到稳定黑边" in log, log[-500:])
    pixels(full, (320, 208), 4, PLAIN, fps=4, first=0, inset=0.18)
    stopped_dir = root / "stopped"
    cli("video-upscale", movie, *UPSCALE, *AUTO, "--output", stopped_dir, status=130,
        environment=dict(wrapper, INJECT="detect"), interrupt=root / "marker")
    need(not list(stopped_dir.glob("*")), "探测取消后遗留工作目录")
    (root / "marker").unlink()


def comparison(movie):
    # Select a VFR exposure and crop after rotating. The centre luminance
    # checks original exposure selection as well as square RGB byte layout.
    vfr = root / "vfr.mp4"
    ff("-i", movie, "-vf", "select='not(eq(mod(n,4),1))'", "-fps_mode", "vfr", "-an", "-sn",
       "-c:v", "libx264", "-crf", "9", "-pix_fmt", "yuv420p", vfr)
    for t, first in (("0.49", 0), ("0.75", 3)):
        answer = cli("compare", vfr, "--at", t, "--rotate", "90", "--flip-horizontal", *AUTO,
                     "--output", root / "compare", "--left-model", MODEL, "--right-model", MODEL,
                     "--right-denoise", "light")
        data = results(answer)[0]["data"]
        need("80×80" in data["crop"], f"局部区域未使用实际尺寸 {data}")
        for key, factor in (("original", 1), ("left", 2), ("right", 2)):
            pixels(Path(data[key]), (80 * factor, 80 * factor), 1, "rbgy", first=first)
    print("VFR 原始曝光、旋转翻转后 compare 局部和双侧字节布局通过", flush=True)


def routes(plain, movie, wrapper):
    disk, _ = process("原图片管道", movie, *AUTO, "--rotate", "90", "--end", "2",
                      environment=dict(env, JGV_DISABLE_COREML_VIDEO_STREAM="1"))
    pixels(disk, (160, 256), 8, CW, fps=4, audio=True, first=0)
    ncnn, log = process("ncnn", movie, "--flip-vertical", "--crop", "12:16:12:16", "--end", "1",
                        environment=dict(env, JGV_DISABLE_COREML_UPSCALE="1"))
    need("Core ML 直连" not in log and "外部超分" in log, "没有选择 ncnn")
    pixels(ncnn, (256, 160), 4, VFLIP, fps=4, first=0)
    for engine in ("system", "rife"):
        out, log = process(engine, movie, "--rotate", "90", *AUTO, "--end", "2",
                           "--interpolation-engine", engine, "--fps-factor", "2", command="enhance")
        need(("Core ML 直连" in log) == (engine == "system"), "补帧路径选择错误")
        pixels(out, (160, 256), 16, CW, fps=8)
    hdr = write_source(root / "hlg.mp4", 8, rate=8, hdr=True)
    source_tags = streams(hdr)[0]
    need(source_tags.get("color_transfer") == "arib-std-b67" and source_tags.get("pix_fmt") == "yuv420p10le",
         f"HLG 源样本标记错误 {source_tags}")
    out, _ = process("系统直连保留 HDR", hdr, "--crop", "12:16:12:16", "--flip-vertical",
                     "--interpolation-engine", "system", "--fps-factor", "2", "--codec", "hevc10",
                     "--hdr", "keep", command="interpolate")
    pixels(out, (128, 80), 16, VFLIP, fps=16, hdr=True)
    hd = root / "hd.mp4"
    ff("-i", plain, "-vf", "pad=1920:1080:896:500:black", "-c:v", "libx264", "-pix_fmt", "yuv420p", hd)
    trace = root / "trace"
    trace.write_text("")
    out, _ = process("硬解失败回退", hd, "--crop", "500:896:500:896", "--flip-horizontal",
                     environment=dict(wrapper, INJECT="hardware"))
    attempts = [s for s in trace.read_text().splitlines() if "rawvideo pipe:1" in s]
    need(len(attempts) == 2 and "-hwaccel" in attempts[0] and "-hwaccel" not in attempts[1]
         and all("hflip,crop=128:80:896:500" in s for s in attempts), f"硬解回退未复用几何 {attempts}")
    pixels(out, (256, 160), 8, HFLIP, fps=4, first=0)


def resume(wrapper):
    path = write_source(root / "long.mp4", 612, 24, width=64, height=64, border=(8, 8))
    folder = root / "resume"
    marker = root / "marker"
    flags = (*AUTO, "--rotate", "90", "--resume", "--codec", "h264")
    cli("video-upscale", path, *UPSCALE, *flags, "--output", folder, status=130, timeout=210,
        environment=dict(wrapper, INJECT="wait"), interrupt=marker)
    saved = list(folder.glob(".jgv-video-*/segments/segment_00000.mp4"))
    need(len(saved) == 1, "中断后缺少已提交首段")
    pixels(saved[0], (128, 128), 600, CW, fps=24, first=0)
    # A standalone CLI run removes incompatible work for this source.
    # Stop again at the same point and inspect the replacement itself.
    marker.unlink()
    trace = root / "trace"
    trace.write_text("")
    changed = (*flags, "--flip-horizontal")
    events = cli("video-upscale", path, *UPSCALE, *changed, "--output", folder, status=130, timeout=210,
                 environment=dict(wrapper, INJECT="wait"), interrupt=marker)
    replacement = list(folder.glob(".jgv-video-*/segments/segment_00000.mp4"))
    need(len(replacement) == 1 and not saved[0].exists() and trace.read_text().count("rawvideo pipe:1") == 2
         and not any(e.get("stage") == "接着上次的进度" for e in events), "改变翻转后沿用了旧几何缓存")
    pixels(replacement[0], (128, 128), 600, "rbgy", fps=24, first=0)
    trace.write_text("")
    finished, log = process("重启复用首段", path, *changed, environment=wrapper, out=folder)
    need("接着上次的进度" in log and trace.read_text().count("rawvideo pipe:1") == 1,
         "重启时没有只解码第二段")
    pixels(finished, (128, 128), 612, "rbgy", fps=24, first=0)
    need(not list(folder.glob(".jgv-video-*")), "续做后仍有分段目录")
    print("第 600 帧后取消，拒绝同尺寸翻转缓存，重启只重算后 12 帧", flush=True)


def gui(executable):
    home = root / "gui"
    home.mkdir()
    environment = dict(env, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home) + "/",
                       JGV_UI_SMOKE_TEST_ROOT=str(home), JGV_CUSTOM_MODELS_DIR=str(home / "models"))
    log = run([executable, "--jgv-ui-smoke-token=" + str(uuid.uuid4())], environment=environment, timeout=260)
    need("GEOMETRY_GUI_OK" in log, log[-1200:])
    print("\n".join(line for line in log.splitlines() if line.startswith("实测")), flush=True)
    pixels(home / "thumbnail.png", (80, 128), 1, CCW, first=6)
    for seconds in (3, 5, 10):
        w, h, colors = (256, 160, HFLIP) if seconds == 5 else (160, 256, CCW)
        files = list((home / "out").glob(f"*-试做{seconds}秒.mp4"))
        need(len(files) == 1, f"{seconds} 秒成品缺失")
        pixels(files[0], (w, h), seconds * 4, colors, fps=4, first=4)
        pixels(home / f"proxy-{seconds}.mp4", (w // 2, h // 2), seconds * 4, colors, first=4)
        for n in range(4):
            pixels(home / f"player-{seconds}-{n}.png", (2 * w, h), 1, colors, first=4 + n, cells=2)
    need(not list(home.glob("jgv-sample-*")) and not list(home.glob("jgv-geometry-*")), "试做或缩略图未清理")


def main():
    global root, binary, env, ffmpeg, ffprobe
    parser = argparse.ArgumentParser()
    parser.add_argument("--build", type=Path, default=PROJECT / ".build/release")
    parser.add_argument("--only", choices=("validation", "geometry", "comparison", "routes", "resume", "gui"))
    parser.add_argument("--prepare-gui", action="store_true", help="只编译临时原生驱动，不运行媒体或图形处理")
    options = parser.parse_args()
    build = options.build.absolute()
    binary = build / "jgv-cli"
    if options.prepare_gui:
        print(driver(build, prepare=True))
        return
    with tempfile.TemporaryDirectory(prefix="geometry-", dir=PROJECT / ".build") as temp:
        root = Path(temp)
        env = {k: v for k, v in os.environ.items() if not k.startswith("JGV_")}
        env.update(JGV_RESOURCES_DIR=str(VENDOR), JGV_ISOLATED_TOOL_DISCOVERY="1", JGV_DISABLE_UPDATES="1",
                   HOME=temp, CFFIXED_USER_HOME=temp, TMPDIR=temp + "/", CFPREFERENCES_AVOID_DAEMON="1",
                   JGV_PRESETS_FILE=str(root / "presets.json"), JGV_CUSTOM_MODELS_DIR=str(root / "custom"))
        info = run([binary, "check"])
        need("Core ML 超分: /" in info and (VENDOR / f"models/coreml/{MODEL}-x2.mlmodelc").is_dir(), info)
        ffmpeg, ffprobe = (next(l.split(": ", 1)[1] for l in info.splitlines() if l.startswith(name + ": "))
                           for name in ("FFmpeg", "FFprobe"))
        print(info.splitlines()[2], flush=True)
        plain = write_source(root / "plain.mp4", 8, border=(0, 0))
        movie = write_source(root / "movie.mp4", sound=True)
        turned = root / "turned.mp4"
        ff("-display_rotation", "90", "-i", movie, "-map", "0", "-c", "copy", turned)
        need({"audio", "subtitle", "video"} <= {s["codec_type"] for s in streams(turned)}, "旋转源未带字幕或音轨")
        wrapper = instrument()
        failures = []
        for test, args in [(validation, [movie]), (geometry, [plain, movie, turned, wrapper]), (comparison, [movie]),
                           (routes, [plain, movie, wrapper]), (resume, [wrapper]), (gui, [])]:
            if options.only and options.only != test.__name__:
                continue
            start = time.monotonic()
            if test is gui:
                args = [driver(build)]
            try:
                test(*args)
                print(f"通过 {test.__name__} · {time.monotonic() - start:.2f} 秒", flush=True)
            except Exception:
                traceback.print_exc()
                failures.append(test.__name__)
            finally:
                (root / "marker").unlink(missing_ok=True)
        need(not failures, f"验收未通过 {failures}")
        need(not list(root.rglob(".jgv-video-*")), "发现视频临时目录残留")
        print("视频画面几何验收通过", flush=True)


if __name__ == "__main__":
    main()
