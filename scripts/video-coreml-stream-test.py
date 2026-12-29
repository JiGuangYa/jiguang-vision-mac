#!/usr/bin/env python3
"""Real Core ML video acceptance. Run under lockf -k /tmp/jgv-gpu.lock.
Use --baseline PATH for an older Core ML CLI. By default use the same build
with only the streaming route disabled, so models and encoders stay identical.
"""
import argparse
import ctypes
from fractions import Fraction
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import time

PROJECT = Path(__file__).resolve().parents[1]
MIB = 1024 ** 2
PROCS = ctypes.CDLL("/usr/lib/libproc.dylib")
SYSTEM = ("--interpolation-engine", "system", "--fps-factor", "2")
HQ = ("--codec", "prores422hq")
ANIME = ("--model", "realesr-animevideov3")


def need(ok, message):
    if not ok:
        raise RuntimeError(message)


def capture(*command, timeout=90, environment=None):
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        result = subprocess.run(list(map(str, command)), cwd=root, env=environment or env, stdin=subprocess.DEVNULL,
                                stdout=out, stderr=err, timeout=timeout)
        err.seek(0)
        need(result.returncode == 0, f"{command[0]} 失败\n{err.read().decode(errors='replace')[-700:]}")
        out.seek(0)
        return out.read().decode(errors="replace")


def ff(*args):
    return capture(ffmpeg, "-hide_banner", "-nostdin", "-v", "error", "-y", *args)


def probe(path):
    streams = json.loads(capture(ffprobe, "-v", "error", "-show_streams", "-of", "json", path))["streams"]
    video = next(s for s in streams if s["codec_type"] == "video")
    frames = json.loads(capture(ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries",
                                "frame=best_effort_timestamp_time", "-of", "json", path))["frames"]
    times = [float(f["best_effort_timestamp_time"]) for f in frames]
    sound = None
    if any(s["codec_type"] == "audio" for s in streams):
        sound = ff("-i", path, "-map", "0:a", "-f", "hash", "-hash", "sha256", "-")
        need("SHA256=" in sound, "没有取得音频校验值")
    return video, times, sound


def inspect(path, size, count, fps, audio=True):
    video, times, sound = probe(path)
    actual = (video["width"], video["height"])
    need(actual == size, f"{path.name} 尺寸 {actual}，预期 {size}")
    need(len(times) == count, f"{path.name} 解码帧数 {len(times)}，预期 {count}")
    drift = max(abs(t - times[0] - i / fps) for i, t in enumerate(times))
    need(drift <= 0.0011, f"{path.name} 时序偏差 {drift:.6f} 秒")
    need((sound is not None) == audio, f"{path.name} 音轨数量不对")
    tags = [video.get(k) for k in ("color_space", "color_primaries", "color_transfer", "color_range")]
    if tags[-1] is None and video["codec_name"] == "prores":
        tags[-1] = "tv"  # ProRes 422 has implicit limited range.
    need(tags == ["bt709"] * 3 + ["tv"], f"{path.name} SDR 颜色标记不对 {tags}")
    return video.get("sample_aspect_ratio", "1:1"), times, sound


def compare(name, old, new, *expected, least=43):
    shape, a, old_audio = inspect(old, *expected)
    new_shape, b, new_audio = inspect(new, *expected)
    need(shape == new_shape and old_audio == new_audio, f"{name} 像素宽高比或音频与旧路径不同")
    delta = max(abs(x - y) for x, y in zip(a, b))
    need(delta <= 0.0011, f"{name} 时间线偏差 {delta:.6f} 秒")
    stats = root / "psnr.txt"
    ff("-threads:v", "2", "-i", old, "-threads:v", "2", "-i", new, "-filter_complex",
       "[0:v]settb=1/24,setpts=N[a];[1:v]settb=1/24,setpts=N[b];[a][b]psnr=stats_file=psnr.txt",
       "-f", "null", "-")
    rows = stats.read_text().splitlines()
    need(len(rows) == len(a), f"{name} 有画面未参加比对")
    minima = [min(float(row.split("psnr_" + k + ":")[1].split()[0]) for row in rows) for k in ("avg", "y", "u", "v")]
    print(f"{name} {len(rows)} 帧 {expected[0]}，时差 {delta * 1000:.3f} ms，最低 PSNR 总/Y/U/V "
          + "/".join(f"{v:.2f}" for v in minima), flush=True)
    need(minima[0] >= least and min(minima) >= least - 5, f"{name} 画面差异过大，要求 {least} dB")


def clip(name, size="192x108", rate="24", frames=12, video=(), filters=()):
    path = root / name
    ff("-f", "lavfi", "-i", f"testsrc2=size={size}:rate={rate}",
       "-f", "lavfi", "-i", f"sine=frequency=523:sample_rate=48000:duration={frames / float(Fraction(rate)):.9f}",
       "-frames:v", frames, "-shortest", *filters,
       *(video or ("-c:v", "libx264", "-crf", "12", "-pix_fmt", "yuv420p",
                   "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709")),
       "-c:a", "aac", path)
    return path


def usage(pid):
    # Darwin rusage_info_v4 (sys/resource.h): UUID, then uint64_t fields.
    info = (ctypes.c_uint64 * 37)()
    if PROCS.proc_pid_rusage(pid, 4, ctypes.byref(info)) != 0:
        return 0, 0, 0
    # Keep the process start time with the PID so a long test can never
    # mistake a reused number for a child it should reap on timeout.
    return info[8], max(info[9], info[30]), info[10]


def children(pid):
    found = (ctypes.c_int * 32)()
    PROCS.proc_listchildpids(pid, found, ctypes.sizeof(found))
    return {p for p in found if p > 0}


def temporary_size(out):
    size = 0
    pictures = False
    inodes = set()  # Legacy interpolation can hard-link its anchor PNGs.
    for directory in out.glob(".jgv-video-*"):
        for current, _, files in os.walk(directory):
            for file in files:
                try:
                    item = (Path(current) / file).stat()
                except FileNotFoundError:
                    pass
                else:
                    identity = item.st_dev, item.st_ino
                    if identity not in inodes:
                        size += item.st_blocks * 512
                        inodes.add(identity)
                pictures |= file.lower().endswith((".png", ".jpg", ".raw", ".yuv", ".rgba", ".tiff"))
    return size, pictures


def inject(name, action):
    """Intercept only the named pipe end. All other calls use real FFmpeg."""
    resources = root / f"{name}-resources"
    tools = resources / "tools"
    tools.mkdir(parents=True)
    (resources / "models").symlink_to(args.resources / "models")
    script = tools / "ffmpeg"
    script.write_text("""#!/bin/sh
case " $* " in
    *"freezedetect@"*) if [ "$ACTION" = audit ]; then echo "$*" >> "$FLAG"; fi;;
    *" -hwaccel videotoolbox "*) if [ "$ACTION" = hardware ]; then echo $$ >> "$FLAG"; echo "injected hardware decoder failure" >&2; exit 72; fi;;
esac
case " $* " in
    *" -i pipe:0 "*) role=encoder;;
    *" -f rawvideo pipe:1 "*) role=decoder;;
    *) role=other;;
esac
case "$ACTION:$role" in
    dead:encoder) echo $$ >> "$FLAG"; echo "encoder failure 4771" >&2; exit 71;;
    empty:decoder) echo $$ >> "$FLAG"; exit 0;;
    short:decoder) echo $$ >> "$FLAG"; printf 'partial frame'; exit 0;;
    eof:decoder) echo $$ >> "$FLAG"; exec 1>&-; exec /bin/sleep 180;;
    stalled:encoder|paused:decoder) echo $$ >> "$FLAG"; trap '' TERM; exec /bin/sleep 180;;
    tree:encoder)
        trap 'exit 0' TERM
        (trap '' TERM; exec /bin/sleep 180) <&0 &
        echo $! >> "$FLAG"; wait; exit 0;;
    orphan:decoder)
        (trap '' TERM; exec /bin/sleep 180) &
        echo $! >> "$FLAG"; /bin/sleep 0.1; echo "decoder failure 4772" >&2; exit 72;;
    closed:encoder) echo $$ >> "$FLAG"; exec 0<&-; exec /bin/sleep 180;;
    closed:decoder)
        "$REAL_FFMPEG" -nostdin -v error -i "$SOURCE" -frames:v 1 -pix_fmt rgba -f rawvideo pipe:1 || exit 73
        exec /bin/sleep 180;;
    drain:encoder) cat >/dev/null; echo $$ >> "$FLAG"; trap '' TERM; exec /bin/sleep 180;;
esac
exec "$REAL_FFMPEG" "$@"
""")
    script.chmod(0o700)
    return resources


def run(name, source, options=(), *, combo=False, legacy=False, out=None, action=None,
        cancel=None, resume=False, refuse=None, fallback=None, timeout=240, probe_tools=None):
    out = out or root / (name + "-out")
    out.mkdir(exist_ok=True)
    settings = env.copy()
    if legacy and not args.baseline:
        settings["JGV_DISABLE_COREML_VIDEO_STREAM"] = "1"
    marker = root / (name + ".pids")
    if action and action != "probe":
        settings.update(JGV_RESOURCES_DIR=str(inject(name, action)), ACTION=action, REAL_FFMPEG=ffmpeg,
                        FLAG=str(marker), SOURCE=str(source))
    if probe_tools:
        settings.update(JGV_RESOURCES_DIR=str(probe_tools), REAL_FFPROBE=ffprobe, PROBE_FLAG=str(marker),
                        INTERRUPT_PROBE="1" if action == "probe" else "0")
    command = [args.baseline if legacy and args.baseline else args.cli, "enhance" if combo else "video-upscale", source,
               "--output", out, "--model", "photo-fast", "--scale", "2", "--codec", "hevc", *options]
    if resume:
        command.append("--resume")
    began = time.monotonic()
    peak = rss = footprint = family_rss = 0
    saw_pictures = False
    sent = None
    ready_since = None
    known = {}
    # A cancellation diagnostic on stderr can land in the middle of a
    # buffered UTF-8 progress character on stdout. Decode each stream alone.
    with (root / (name + ".log")).open("w+", encoding="utf-8") as log, \
            (root / (name + ".err")).open("w+", encoding="utf-8") as errors:
        p = subprocess.Popen(command, cwd=root, env=settings, stdin=subprocess.DEVNULL, stdout=log,
                             stderr=errors, start_new_session=True)
        try:
            while p.poll() is None:
                now = time.monotonic()
                need(now - began < timeout and (sent is None or now - sent < 4), f"{name} 超时")
                size, pictures = temporary_size(out)
                saw_pictures |= pictures
                peak = max(peak, size)
                current, physical, _ = usage(p.pid)
                active = {child: usage(child) for child in children(p.pid)}
                known.update({child: data[2] for child, data in active.items() if data[2]})
                if action and marker.exists():
                    for pid in map(int, marker.read_text().splitlines()):
                        started = usage(pid)[2]
                        if started:
                            known.setdefault(pid, started)
                rss = max(rss, current)
                footprint = max(footprint, physical)
                family_rss = max(family_rss, current + sum(data[0] for data in active.values()))
                if cancel and sent is None:
                    if action == "probe":
                        ready = marker.exists()
                    elif legacy:
                        ready = pictures
                    elif resume:
                        ready = any(out.glob(".jgv-video-*/segments/segment_00000.*")) and any(
                            out.glob(".jgv-video-*/segments/.segment_00001-*"))
                    else:
                        ready = marker.exists() if action else any(out.glob(".jgv-video-*/segments/.segment_00000-*"))
                    if ready:
                        ready_since = ready_since or now
                    # Give the live decoder enough time to fill the pipe of
                    # a stalled encoder. Continue measuring while blocked.
                    if ready_since and now - ready_since >= (1 if action else 0.10):
                        p.send_signal(cancel)
                        sent = time.monotonic()
                time.sleep(0.012)
            ended = time.monotonic()
            log.seek(0)
            errors.seek(0)
            text = log.read() + "\n" + errors.read()
            alive = {pid for pid, start in known.items() if usage(pid)[2] == start}
            if marker.exists():
                alive.update(pid for pid in map(int, marker.read_text().splitlines()) if usage(pid)[2])
            need(not alive, f"{name} 命令返回后仍有子进程 {alive}")
        finally:
            if p.poll() is None:
                p.kill()
                p.wait(timeout=5)
            for pid, start in known.items():
                if usage(pid)[2] == start:
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
    if action:
        need(marker.exists(), f"{name} 未触发预定的管道故障\n{text[-500:]}")
    if cancel or refuse:
        need(p.returncode > 0 and not any(f for f in out.iterdir() if not f.name.startswith(".")),
             f"{name} 失败或取消后产生了成品，退出码 {p.returncode}\n{text[-500:]}")
        if cancel:
            need(sent is not None and "取消" in text, f"{name} 未真正进入取消路径")
            need(known and saw_pictures == legacy, f"{name} 没有观测到子进程或中间图片路径不符合预期")
            if legacy:
                need("接着上次的进度" not in text and not any(out.iterdir()),
                     f"{name} 图片路径误用了流式分段或保留了无用的空检查点")
            if action:
                need(rss < 1024 * MIB, f"{name} 阻塞期间积压了画面")
            latency = ended - sent
            print(f"{name} 取消到退出 {latency:.3f}s，已核对 {len(known)} 个子进程", flush=True)
            need(latency <= 1, f"{name} 取消超过 1 秒")
        else:
            need(refuse in text, f"{name} 缺少错误原因 {refuse}\n{text[-500:]}")
        if not resume:
            need(not list(out.iterdir()), f"{name} 留有临时文件")
        return
    files = list(out.iterdir())
    need(p.returncode == 0 and len(files) == 1 and files[0].suffix in (".mp4", ".mov", ".mkv"),
         f"{name} 退出码 {p.returncode}，输出 {files}\n{text[-700:]}")
    need("校验输出" in text and "Core ML · 推理" in text, f"{name} 缺少质量校验或 Core ML 耗时")
    if legacy or fallback:
        need(saw_pictures and "Core ML 直连" not in text, f"{name} 未实际经过 PNG 路径")
        if fallback:
            need(fallback in text, f"{name} 没有明确回退原因")
    else:
        need(not saw_pictures and "Core ML 直连" in text, f"{name} 未使用内存帧或仍在读写图片")
        progress = [int(value) for value in re.findall(r"(?m)^\[(\d+)%\].*AI 超分.*(?:已处理|已生成)", text)]
        need(progress and progress == sorted(progress), f"{name} 缺少逐帧进度或出现倒退")
    need(rss > 0 and footprint > 0, "无法确认进程内存用量")
    return files[0], text, (ended - began, peak / MIB, rss / MIB, footprint / MIB, family_rss / MIB)


def pair(name, source, options, expected, *, combo=False, least=43):
    old, _, _ = run(name + "-old", source, options, legacy=True, combo=combo)
    new, log, _ = run(name, source, options, combo=combo)
    compare(name, old, new, *expected, least=least)
    return log


def quality():
    plain = clip("plain.mp4", frames=24)
    pair("倍率与范围", plain, (*HQ, "--scale", "3", "--start", "0.25", "--end", "0.75",
                             "--denoise", "light", "--deband", "--deblock"), ((576, 324), 12, 24))
    ntsc = clip("ntsc.mp4", frames=12, rate="24000/1001", filters=("-vf", "setsar=4/3"))
    turned = root / "turned.mp4"
    ff("-display_rotation", "90", "-i", ntsc, "-c", "copy", turned)
    pair("旋转与像素比例", turned, (*HQ, *ANIME, "--scale", "3"), ((324, 576), 12, 24000 / 1001))
    odd = clip("odd.mp4", frames=6, filters=("-vf", "format=yuv444p,crop=191:107:0:0,setsar=4/3"),
               video=("-c:v", "libx264", "-crf", "8", "-pix_fmt", "yuv444p"))
    rotated = root / "odd-turned.mp4"
    ff("-display_rotation", "270", "-i", odd, "-c", "copy", rotated)
    pair("奇数竖屏与非原生倍率", rotated, (*HQ, "--scale", "3"), ((320, 572), 6, 24))
    exact_sar = clip("sar.mp4", frames=6, filters=("-vf", "setsar=1001/1000:max=65535"))
    sar_output, _, _ = run("扩展像素比例", exact_sar, HQ)
    need(probe(exact_sar)[0].get("sample_aspect_ratio") == "1001:1000"
         and inspect(sar_output, (384, 216), 6, 24)[0] == "1001:1000", "编码时丢失了精确像素比例")
    vfr = root / "vfr.mp4"
    ff("-i", plain, "-vf", "select='not(eq(mod(n,7),3))'", "-fps_mode", "vfr",
       "-c:v", "libx264", "-crf", "8", "-c:a", "copy", vfr)
    need(len(probe(vfr)[1]) == 21, "变帧率样本不正确")
    pair("变帧率重建", vfr, HQ, ((384, 216), 24, 24))
    alpha = clip("alpha.mov", frames=6, filters=("-vf", "format=rgba,colorchannelmixer=aa=0.35,format=argb"),
                 video=("-c:v", "qtrle"))
    pair("直通透明通道", alpha, (*HQ, "--tta"), ((384, 216), 6, 24))
    full = clip("full.mp4", frames=6, video=("-c:v", "libx264", "-crf", "8", "-pix_fmt", "yuvj420p",
                                           "-color_range", "pc", "-colorspace", "bt709"))
    pair("全范围", full, (*HQ, "--container", "mkv"), ((384, 216), 6, 24))
    hdr = clip("hlg.mkv", frames=8, video=("-c:v", "ffv1", "-pix_fmt", "yuv420p10le", "-colorspace", "bt2020nc",
                                          "-color_primaries", "bt2020", "-color_trc", "arib-std-b67"))
    pair("HLG 转 SDR", hdr, HQ, ((384, 216), 8, 24))
    run("HDR 拒绝", hdr, ("--hdr", "keep"), refuse="保留 HDR")
    if system:
        pair("变帧率范围与系统补帧", vfr, (*HQ, *SYSTEM, "--start", "0.25", "--end", "0.75"),
             ((384, 216), 24, 48), combo=True)
        sparse = clip("sparse.mp4", rate="4", frames=4)
        pair("低帧率多批系统补帧", sparse, (*HQ, "--interpolation-engine", "system", "--target-fps", "60"),
             ((384, 216), 60, 60), combo=True)
        pair("系统目标帧率", ntsc, (*HQ, "--interpolation-engine", "system", "--target-fps", "60"),
             ((384, 216), 30, 60000 / 1001), combo=True)
        pair("系统慢动作与缩放", plain, (*HQ, "--scale", "3", "--interpolation-engine", "system", "--slow-motion", "2"),
             ((576, 324), 48, 24, False), combo=True, least=38)
        cut = root / "cut.mp4"
        ff("-f", "lavfi", "-i", "testsrc2=s=192x108:r=24:d=0.5", "-vf",
           "drawbox=w=iw:h=ih:color=white:t=fill:enable='gte(n,6)'", "-c:v", "libx264", cut)
        log = pair("系统切镜", cut, (*SYSTEM, *HQ), ((384, 216), 24, 48, False), combo=True)
        need("切镜保护" in log, "系统补帧未识别硬切")
        run("去重回退", plain, (*SYSTEM, "--dedupe"), combo=True, fallback="动画去重复帧")
        run("透明回退", alpha, SYSTEM, combo=True, fallback="透明视频")


def faults():
    source = clip("failures.mp4", size="640x360", frames=36)
    run("空解码", source, action="empty", refuse="没有从视频中提取到")
    run("截断解码", source, action="short", refuse="不完整")
    run("解码关闭输出后挂起", source, action="eof", refuse="解码器未退出", timeout=15)
    run("编码失败", source, action="dead", refuse="4771")
    run("编码阻塞", source, action="stalled", cancel=signal.SIGINT)
    run("解码阻塞", source, action="paused", cancel=signal.SIGTERM)
    run("编码父进程先退出", source, action="tree", cancel=signal.SIGINT)
    run("解码孙进程持管", source, action="orphan", refuse="4772", timeout=12)
    run("编码断管且解码阻塞", source, action="closed", refuse="编码器提前结束", timeout=12)
    run("编码收尾取消", source, action="drain", cancel=signal.SIGTERM, timeout=30)
    if system:
        run("系统补帧取消", source, SYSTEM, combo=True, action="stalled", cancel=signal.SIGTERM)
    hd = clip("hardware.mp4", size="1920x1080", frames=4)
    video, log, _ = run("硬解回退", hd, action="hardware")
    need(log.count("改用软件解码重试") == 1, f"未按段回退到软解\n{log[-500:]}")
    inspect(video, (3840, 2160), 4, 24)
    print("解码和编码失败、取消、硬解回退通过", flush=True)


def resume_job(name, source, options, combo, reference, expected, seam):
    out = root / (name + "-out")
    # Keep the tool path, mtime and digest identical across all attempts.
    resources = root / (name + "-resume-resources")
    (resources / "tools").mkdir(parents=True)
    (resources / "models").symlink_to(args.resources / "models")
    wrapper = resources / "tools/ffprobe"
    wrapper.write_text("""#!/bin/sh
case "$*" in
    *"/segments/segment_00000."*)
        if [ "$INTERRUPT_PROBE" = 1 ]; then echo $$ >> "$PROBE_FLAG"; exec /bin/sleep 180; fi;;
esac
exec "$REAL_FFPROBE" "$@"
""")
    wrapper.chmod(0o700)
    run(name + "-interrupt", source, options, combo=combo, out=out, resume=True,
        cancel=signal.SIGINT, probe_tools=resources)
    work = list(out.glob(".jgv-video-*"))
    need(len(work) == 1, f"{name} 缺少工作目录")
    checkpoint = work[0] / "video-segment-checkpoint.json"
    saved = checkpoint.read_bytes()
    records = json.loads(saved)["records"]
    need(json.loads(saved)["signature"].get("coreMLStreamVersion") == 1, f"{name} 签名未记录直连模式")
    need(len(records) == 1 and records[0]["sourceFrameCount"] == seam, f"{name} 分段边界不对")
    need(not records[0].get("contextRelativePath") and not any(work[0].rglob("*.png"))
         and not any(work[0].rglob("*.tmp.*")), f"{name} 留下待处理画面或未完成分段")
    if combo and not args.baseline:
        switched = root / "switch-out"
        copied = switched / work[0].name
        shutil.copytree(work[0], copied)
        # This is an independent, owned job. A copy with the old inode would
        # be ignored before the test reaches the route-signature comparison.
        marker = copied / "video-work-owner"
        identity = json.loads(marker.read_bytes())
        identity["inode"] = copied.stat().st_ino
        marker.write_text(json.dumps(identity))
        run("切换到分段图片", source, options, legacy=True, combo=True, out=switched,
            resume=True, cancel=signal.SIGINT, probe_tools=resources)
    segment = work[0] / records[0]["relativePath"]
    identity = segment.stat()
    stale = segment.with_name(f".segment_00001-8FE1D39A-E0F7-45DD-8DC6-A4C4338EDEAB.tmp{segment.suffix}")
    stale.write_bytes(b"interrupted encode")
    run(name + "-probe", source, options, combo=combo, out=out, resume=True,
        cancel=signal.SIGTERM, probe_tools=resources, action="probe", timeout=30)
    need(not stale.exists() and checkpoint.read_bytes() == saved and segment.stat().st_ino == identity.st_ino and
         segment.stat().st_size == identity.st_size, f"{name} 取消分段复核后丢失了已完成的进度")
    retried, log, _ = run(name, source, options, combo=combo, out=out, resume=True, probe_tools=resources)
    need("接着上次的进度" in log and "已完成 1/2 段" in log and log.count("Core ML 直连") == 1,
         f"{name} 未跳过已完成分段")
    compare(name, reference, retried, *expected, least=38)


def benchmark():
    frames = 24
    source = clip("1080p.mp4", size="1920x1080", frames=frames,
                  filters=("-vf", "noise=alls=3:allf=t+u:all_seed=42"))
    for combo in [False, True] if system else [False]:
        name = "1080p-超分加系统补帧" if combo else "1080p-超分"
        options = ("--chunk-gb", "1", *(SYSTEM if combo else ()))
        factor = 2 if combo else 1
        expected = ((3840, 2160), frames * factor, 24 * factor)
        def measure(legacy):
            label = name + ("-PNG" if legacy else "-直连")
            video, _, data = run(label, source, options, combo=combo, legacy=legacy)
            seconds, disk, rss, physical, total = data
            print(f"{label} {seconds:.3f}s，{frames/seconds:.3f} 源帧/s，临时盘 {disk:.2f} MiB，"
                  f"CLI RSS {rss:.1f} MiB，footprint {physical:.1f} MiB，含子进程 RSS {total:.1f} MiB", flush=True)
            if not legacy:
                need(max(rss, physical) < 2048 and total < 4096, f"{name} 的 4K 输出内存超出水位")
            return video, seconds, disk
        # Alternate which pipeline runs first to reduce warm-cache bias.
        if combo:
            new, now, disk = measure(False)
            old, then, previous = measure(True)
        else:
            old, then, previous = measure(True)
            new, now, disk = measure(False)
        need(previous > 0 and disk > 0, f"{name} 未采集到临时盘占用")
        print(f"{name} 吞吐提高 {(then/now - 1):.1%}，用时减少 {1 - now/then:.1%}，"
              f"临时盘节省 {1 - disk/previous:.1%}", flush=True)
        compare(name, old, new, *expected, least=36)
        need(disk <= previous * 0.5, f"{name} 临时盘降幅未达 50%")
        need(now < then, f"{name} 直连未加速")
        if combo:
            resume_job("系统补帧续做", source, options, True, new, expected, 17)


def memory():
    frames = 15
    source = clip("4k.mp4", size="3840x2160", frames=frames)
    options = ("--chunk-gb", "1")
    expected = ((7680, 4320), frames, 24)
    new, _, (_, disk, rss, physical, family) = run("4K", source, options)
    inspect(new, *expected)
    print(f"4K→8K {frames} 帧，临时盘 {disk:.2f} MiB，CLI RSS {rss:.1f} MiB，"
          f"footprint {physical:.1f} MiB，含子进程 RSS {family:.1f} MiB", flush=True)
    need(max(rss, physical) < 2048 and family < 4096, "4K 直连内存超出水位")
    resume_job("单超分续做", source, options, False, new, expected, 11)
    if system:
        # 4x at 4K spans multiple VT batches for each pair of source frames.
        hd = clip("four.mp4", size="1920x1080", frames=5)
        four, _, (_, _, rss, physical, total) = run("4K 补帧分批", hd,
            ("--interpolation-engine", "system", "--fps-factor", "4"), combo=True)
        inspect(four, (3840, 2160), 20, 96)
        print(f"4K 输出 4× 补帧，CLI RSS {rss:.1f} MiB，footprint {physical:.1f} MiB，含子进程 RSS {total:.1f} MiB", flush=True)
        need(max(rss, physical) < 2048 and total < 4096, "4K 输出 4× 补帧内存超出水位")
    long = clip("windows.mp4", size="3840x2160", rate="2", frames=28)
    marker = root / "audit.txt"
    settings = dict(env, JGV_RESOURCES_DIR=str(inject("windows", "audit")), REAL_FFMPEG=ffmpeg,
                    ACTION="audit", FLAG=str(marker))
    audit = capture(args.cli, "audit-video", long, long, "--scale", "1", "--expected-fps", "2",
                    "--expected-frames", "28", environment=settings)
    need("视频审计通过" in audit, f"4K 验收失败 {audit}")
    calls = marker.read_text().splitlines()
    need(len(calls) == 5 and all(c.count(" -i ") == 1 and "-threads:v 2" in c for c in calls)
         and "signalstats" in calls[0], "4K 验收没有逐一解码全部五个窗口或缺少亮度样本")
    print("4K 长视频逐窗审计通过，保留 5/5 窗口和首窗亮度检查", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, default=PROJECT / ".build/release/jgv-cli")
    parser.add_argument("--resources", type=Path, default=PROJECT / "vendor")
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--only", choices=("quality", "faults", "benchmark", "memory"))
    args = parser.parse_args()
    args.cli = args.cli.resolve()
    args.resources = args.resources.resolve()
    if args.baseline:
        args.baseline = args.baseline.resolve()
    ffmpeg, ffprobe = (shutil.which(name) for name in ("ffmpeg", "ffprobe"))
    need(ffmpeg and ffprobe and args.cli.is_file(), "缺少 FFmpeg、FFprobe 或本工作树的 Release CLI")
    with tempfile.TemporaryDirectory(prefix="jgv-coreml-video-") as tmp:
        root = Path(tmp)
        env = dict(os.environ, JGV_ISOLATED_TOOL_DISCOVERY="1", JGV_RESOURCES_DIR=str(args.resources),
                   JGV_CUSTOM_MODELS_DIR=str(root / "custom"), JGV_PRESETS_FILE=str(root / "presets.json"))
        for key in ("JGV_DISABLE_COREML_VIDEO_STREAM", "JGV_DISABLE_COREML_UPSCALE", "JGV_GENERATIVE_MODELS_DIR"):
            env.pop(key, None)
        status = capture(args.cli, "check")
        need("Core ML 超分: /" in status, "没有发现 Core ML 超分模型")
        system = "系统补帧引擎: 可用" in status
        print("系统补帧可用" if system else "本机不支持系统补帧，跳过系统补帧组合", flush=True)
        for test in (quality, faults, benchmark, memory):
            if not args.only or args.only == test.__name__:
                test()
        print("Core ML 视频直连测试通过")
