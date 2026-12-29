#!/usr/bin/env python3
"""Run once under /usr/bin/lockf -k /tmp/jgv-gpu.lock with stdin from /dev/null."""
import argparse
import ctypes
from fractions import Fraction
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
NCNN, RIFE = "realesrgan-ncnn-vulkan", "rife-ncnn-vulkan"
PHOTO = {"model": "photo-fast"}
HIGH, UTILITY = 0x19, 0x11  # Darwin QoS and Swift TaskPriority raw values


def need(condition, message):
    if not condition:
        raise RuntimeError(message)


def stop_tree(pid):
    # Process and the two pipe ends can own separate process groups.
    lib = ctypes.CDLL("/usr/lib/libproc.dylib")
    children = (ctypes.c_int * 64)()
    lib.proc_listchildpids(pid, children, ctypes.sizeof(children))
    for child in children:
        if child > 0:
            stop_tree(child)
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def run(args, env, timeout=90):
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        process = subprocess.Popen(args, cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
                                   stdout=out, stderr=err, start_new_session=True)
        try:
            code = process.wait(timeout)
        except BaseException:
            if process.poll() is None:
                stop_tree(process.pid)
                process.wait()
            raise
        out.seek(0)
        err.seek(0)
        text = out.read().decode(errors="replace") + err.read().decode(errors="replace")
        need(code == 0, f"{args[0]} 退出码 {code}\n{text[-2500:]}")
        return text


def values(args, name):
    return [args[i + 1] for i, item in enumerate(args) if item == name]


def check_commands(rows, saving, jobs):
    for row in rows:
        tool, args = row["tool"], row["args"]
        try:
            os.kill(row["pid"], 0)
        except ProcessLookupError:
            pass
        else:
            raise RuntimeError(f"{tool} 进程未退出")
        if tool in (NCNN, RIFE):
            expected = "1:1:1" if saving else jobs
            need(values(args, "-j") == [expected], f"{tool} 并行参数异常 {args}，应为 {expected}")
        if tool == "ffprobe":
            need(values(args, "-threads") == (["1"] if saving else []), "探测线程参数错误")
        if tool != "ffmpeg" or "-i" not in args:
            continue
        for flag in ("-filter_threads", "-filter_complex_threads"):
            need(values(args, flag) == (["1"] if saving else []), f"滤镜线程不符 {args}")
        # A -threads argument after the last input cannot limit any decoder.
        files = [i for i, arg in enumerate(args) if arg == "-i"] + [len(args) - 1]
        start = 0
        for index in files:
            section = args[start:index]
            need(values(section, "-threads") == (["1"] if saving else []), f"编解码线程不符 {args}")
            need(not saving or "-threads:v" not in section, f"重复线程参数 {args}")
            start = index + 2
        if "libx265" in args:
            need(values(args, "-x265-params") == (["pools=1:frame-threads=1"] if saving else []),
                 "软件回退未限制 x265 独立线程池")


def audit_windows(rows, saving):
    windows = [row for row in rows if "mappings" in row]
    intervals, starts = [], []
    for row in windows:
        args = row["args"]
        times = list(map(float, values(args, "-ss")))
        durations = list(map(float, values(args, "-t")))
        need(row["code"] == 0 and len(times) == len(values(args, "-i")) and durations == [3] * len(times),
             f"质检时间窗口参数或退出码错误 {row}")
        for index in range(len(times)):
            need(any(f"Stream #{index}:" in line and line.startswith("Stream #") for line in row["mappings"]),
                 f"质检窗口没有实际映射输入 {row}")
        starts += times
        intervals.extend([(row["start"], len(times)), (row["end"], -len(times))])
    peak = active = 0
    for _, delta in sorted(intervals):
        active += delta
        peak = max(peak, active)
    need(starts == [0, 3.25, 6.5, 9.75, 13] and peak == (1 if saving else 5),
         f"16 秒素材质检窗口不符 {starts}，峰值 {peak}")
    print(f"  质检 {starts} 秒，各 3 秒，实际映射并成功执行 {len(starts)} 个窗口，同时打开峰值 {peak}")


def depth(events, begin, end, expected, cap):
    peak = active = count = 0
    for event in events:
        if event["stage"] == begin:
            count += 1
            active += 1
            peak = max(peak, active)
        if event["stage"] == end:
            active -= 1
        need(0 <= active <= cap, f"{begin}/{end} 在途数 {active} 超出范围 0…{cap}")
    need(active == 0 and count == expected, f"{begin}/{end} 未收齐 {expected} 帧，实际 {count}，剩余 {active}")
    return peak


def scheduling(events, saving):
    priority = UTILITY if saving else HIGH
    need(events[0]["stage"] == "caller" and events[0]["priority"] == HIGH, f"对照入口优先级不一致 {events[:3]}")
    for event in events[1:]:
        stage = event["stage"]
        if stage in ("held", "cancelled"):
            continue
        need(event["saving"] == saving, f"跨任务策略丢失 {event}")
        if stage in ("read", "write"):
            need(event["qos"] == priority, f"管道线程 QoS 错误 {event}")
        elif stage == "detached" and not saving:
            # Existing standard-mode image audits explicitly request utility.
            need(event["priority"] in (UTILITY, HIGH), f"独立任务优先级错误 {event}")
        else:
            need(event.get("priority") == priority, f"任务优先级错误 {event}")
        if stage == "launch":
            need((event["units"] == UTILITY) == saving, f"子进程 QoS 与策略不符 {event}")
        if stage == "completed" and saving:
            need(event["qos"] == UTILITY, f"完成线程 QoS 错误 {event}")


def suite(root, build):
    env = dict(os.environ, HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root),
               JGV_UI_SMOKE_TEST_ROOT=str(root), JGV_ISOLATED_TOOL_DISCOVERY="1",
               JGV_PRESETS_FILE=str(root / "presets.json"), JGV_RESOURCES_DIR=str(ROOT / "vendor"))
    for key in ("JGV_DISABLE_COREML_UPSCALE", "JGV_DISABLE_COREML_VIDEO_STREAM", "JGV_ENERGY_FALLBACK"):
        env.pop(key, None)
    status = dict(line.split(": ", 1) for line in run([build / "jgv-cli", "check"], env).splitlines() if ": " in line)
    models = ROOT / "vendor/models/coreml"
    need(status["Core ML 超分"] == str(models) and (models / "span-photo-x2.mlmodelc").is_dir(), "未发现本树 2× 模型")
    ffmpeg, probe = status["FFmpeg"], status["FFprobe"]
    tools = {"ffmpeg": ffmpeg, "ffprobe": probe, NCNN: status["Real-ESRGAN"], RIFE: status["RIFE"]}
    cpus = int(run(["/usr/sbin/sysctl", "-n", "hw.activecpu"], env))
    memory = int(run(["/usr/sbin/sysctl", "-n", "hw.memsize"], env))
    standard_jobs = "1:2:2" if cpus < 8 or memory <= 8 << 30 else ("4:2:4" if cpus >= 10 else "2:2:4")
    print(f"已发现 {len(list(models.glob('*.mlmodelc')))} 个 Core ML 模型，系统补帧{status['系统补帧引擎']}", flush=True)
    wrapper = (ROOT / "scripts/fixtures/energy-process.py").read_text()
    (root / "tools").mkdir()
    for name, program in tools.items():
        need(os.access(program, os.X_OK), f"缺少 {name}")
        script = root / "tools" / name
        script.write_text(f"#!{sys.executable}\n" + wrapper)
        script.chmod(0o700)

    def generate(file, source, *flags):
        run([ffmpeg, "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=" + source, *flags, root / file], env)

    generate("photo.png", "s=1280x864", "-frames:v", "1", "-pix_fmt", "rgb24", "-update", "1")
    generate("small.png", "s=160x96", "-frames:v", "1", "-pix_fmt", "rgb24", "-update", "1")
    generate("motion.png", "s=160x96:r=8:d=0.5", "-pix_fmt", "rgb24", "-f", "apng", "-plays", "0")
    # The hardware decode path requires a 1920-pixel edge. Its 2x output
    # also exercises the decoder limit in the existing 4K audit branch.
    for name, size, rate, duration in [("short", "160x96", 8, 1), ("long", "160x96", 2, 16),
                                       ("hardware", "1920x96", 8, 0.5)]:
        generate(name + ".mp4", f"s={size}:r={rate}:d={duration}", "-c:v", "libx264", "-pix_fmt", "yuv420p",
                 "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709")

    def inspect(path, expected):
        raw = run([probe, "-v", "error", "-select_streams", "v:0", "-count_frames", "-show_entries",
                   "stream=width,height,nb_read_frames,avg_frame_rate", "-of", "json", path], env)
        stream, = json.loads(raw)["streams"]
        actual = (stream["width"], stream["height"], int(stream["nb_read_frames"]))
        need(actual == expected[:3], f"完整解码所得尺寸或帧数错误 {actual}，预期 {expected}")
        if len(expected) > 3:
            need(Fraction(stream["avg_frame_rate"]) == expected[3], f"帧率错误 {stream}")

    def job(name, saving, source, mode, options, action=None):
        base = root / name / ("utility" if saving else "standard")
        out = base / "out"
        out.mkdir(parents=True, exist_ok=True)
        return dict(inputs=[(root / source).as_uri()], mode=mode, saving=saving, action=action,
                    options=dict(options, outputDirectory=out.as_uri() + "/")), base

    def execute(jobs, *, external=False, fallback=False):
        trace = root / "trace"
        trace.mkdir(exist_ok=True)
        for path in trace.glob("*.json"):
            path.unlink()
        config = root / "jobs.json"
        config.write_text(json.dumps([spec for spec, _ in jobs]))
        settings = dict(env, JGV_RESOURCES_DIR=str(root), JGV_ENERGY_TRACE=str(trace), JGV_ENERGY_BINARIES=json.dumps(tools),
                        JGV_PHOTO_PROFILE="1")
        if external:
            settings["JGV_DISABLE_COREML_UPSCALE"] = "1"
        if fallback:
            settings["JGV_ENERGY_FALLBACK"] = "1"
        log = run([build / "jgv-selftest", "--energy-policy-fixture", config], settings, timeout=150)
        rows = sorted((json.loads(file.read_text()) for file in trace.glob("*.json")), key=lambda r: r["start"])
        if len(jobs) == 1:
            check_commands(rows, jobs[0][0]["saving"], standard_jobs)
            events = json.loads((jobs[0][1] / "events.json").read_text())
            need(sum(e["stage"] == "launch" for e in events) == len(rows), "实际进程与队列启动记录不匹配")
        return rows, log

    def report(item, expected):
        spec, base = item
        events = json.loads((base / "events.json").read_text())
        scheduling(events, spec["saving"])
        paths = list((base / "out").iterdir())
        if expected:
            need(len(paths) == 1 and paths[0].is_file() and not paths[0].name.startswith("."),
                 f"成品或临时清理异常 {paths}")
            inspect(paths[0], expected)
            need(sum(e["stage"] == "completed" for e in events) == 1, "未实际完成一次发布")
        elif spec["action"] == "checkpoint":
            need(len(paths) == 1 and paths[0].name.startswith(".jgv-video-") and
                 len(list(paths[0].glob("segments/segment_*.mp4"))) == 2 and
                 not list(paths[0].rglob("*.tmp.*")), "中断后只应保留完成的两段")
        else:
            need(not paths, f"取消后残留 {paths}")
        need(not list(base.glob("pending.json*journal")) and not (base / "pending.json").exists(), "队列暂存未回收")
        return events

    def units(events, stage):
        return [e["units"] for e in events if e["stage"] == stage]

    def peak(events, stage):
        found = units(events, stage)
        need(found, f"生产路径未观察到 {stage}")
        return max(found)

    half = max(1, cpus // 2)
    for saving in (False, True):
        label = "低打扰" if saving else "普通"
        print(f"{label}，从 userInitiated 进入队列，要求所有引擎任务优先级 {UTILITY if saving else HIGH}", flush=True)
        photo = job("photo", saving, "photo.png", "imageUpscale", PHOTO)
        _, log = execute([photo])
        events = report(photo, (2560, 1728, 1))
        stages = {s: float(t) for s, t in re.findall(r"JGV_PROFILE (\w+) ([\de+.-]+)", log)}
        need("verifiedRGB" in stages and "png" not in stages and len(units(events, "audit")) == 1 and
             stages["encode"] > 0 and stages["audit"] + stages["auditParallel"] > 0 and
             (stages["auditParallel"] == 0 if saving else stages["auditParallel"] > 0), "照片快路质检与编码计时异常")
        batches = units(events, "prediction")
        bands = [peak(events, stage) for stage in ("compress", "verify")]
        need(batches == ([1] * 6 if saving else [4, 2]) and
             bands == ([1, 1] if saving else [min(6, half), min(4, half)]), f"照片批量或分带错误 {batches} {bands}")
        print(f"  照片 2560×1728，预测 {batches}，PNG 压缩/验证 {bands}，质检重叠 {stages['auditParallel'] * 1000:.3f} ms")

        still = job("blend", saving, "small.png", "imageUpscale", dict(PHOTO, imageAIStrength=0.7))
        execute([still])
        events = report(still, (320, 192, 1))
        workers = peak(events, "blend")
        need(workers == (1 if saving else min(192, cpus)) and units(events, "detached"), "独立图像任务未限制融合")

        animation = job("animated", saving, "motion.png", "imageUpscale", PHOTO)
        rows, _ = execute([animation])
        events = report(animation, (320, 192, 4))
        audits = units(events, "auditWave")
        need(sum(audits) == 4 and max(audits) == (1 if saving else min(4, half)), f"动图质检波次错误 {audits}")
        need(any(row["tool"] == "ffmpeg" and "apng" in row["args"] for row in rows), "未真实编码 APNG")
        print(f"  融合 {workers} 路，APNG 4 帧，逐文件质检 {audits}", flush=True)

        # Cancel after the second durable segment and restart in a new process.
        for action in ("checkpoint", "resume"):
            segment = job("direct", saving, "long.mp4", "videoUpscale", PHOTO, action)
            rows, _ = execute([segment])
            events = report(segment, (320, 192, 32, 2) if action == "resume" else None)
            active = depth(events, "read", "write", 16, 1 if saving else 2)
            need(len(units(events, "prediction")) == 16 and len(units(events, "asyncWrite")) == (0 if saving else 16),
                 "直连未使用预期的 Core ML 读写路径")
            need(any("pipe:0" in row["args"] for row in rows) and any("pipe:1" == row["args"][-1] for row in rows),
                 "直连没有启动独立读写进程")
            if action == "checkpoint":
                need(units(events, "checkpoint") and units(events, "cancelled"), "缺少真实取消回收")
            else:
                probes = units(events, "probeWave")
                need(probes == ([1, 1] if saving else [2]), f"续做预检并行度错误 {probes}")
                checked = sorted(Path(row["args"][-1]).name for row in rows if row["tool"] == "ffprobe"
                                 and "-show_streams" in row["args"] and Path(row["args"][-1]).name.startswith("segment_"))
                need(checked == ["segment_00000.mp4", "segment_00001.mp4"], f"未实际复检保存的两段 {checked}")
                audit_windows(rows, saving)
                print(f"  直连 32 帧，续做预检 {probes}，续跑在途峰值 {active}，异步写 {len(units(events, 'asyncWrite'))}")

        if status["系统补帧引擎"] == "可用":
            system = job("system", saving, "short.mp4", "videoEnhance",
                         dict(PHOTO, interpolationSettings={"engine": "system"}, interpolationFactor=4))
            execute([system])
            events = report(system, (320, 192, 32, 32))
            anchors = depth(events, "read", "retireAnchor", 8, 2 if saving else 3)
            batch = peak(events, "convert")
            need(len(units(events, "write")) == 32 and batch == (1 if saving else 3) and
                 bool(units(events, "asyncWrite")) != saving, "VT 转换或写出未收紧")
            print(f"  Core ML + 系统 4× 补帧，8 → 32 帧，参考帧峰值 {anchors}，单次实际转换 {batch} 帧")

        for external in (False, True):
            pair = job("ncnn" if external else "rife", saving, "short.mp4", "videoEnhance",
                       {"model": "realesr-animevideov3", "interpolationSettings": {"engine": "rife"}})
            rows, _ = execute([pair], external=external)
            events = report(pair, (320, 192, 16, 16))
            engines = {r["tool"]: values(r["args"], "-j")[0] for r in rows if r["tool"] in (RIFE, NCNN)}
            need(set(engines) == ({NCNN, RIFE} if external else {RIFE}), f"外部引擎调用异常 {engines}")
            waves = units(events, "sceneWave")
            need(sum(waves) == 8 and max(waves) == (1 if saving else min(4, half)), f"切镜并发不符 {waves}")
            if not external:
                active = depth(events, "decode", "encode", 8, 1 if saving else 3)
                need(len(units(events, "prediction")) == 8 and len(units(events, "detached")) >= 16,
                     "图片分段未走 Core ML 独立读写任务")
            print(f"  8 → 16 帧，切镜 {waves}，引擎 {engines}，Core ML 读写峰值 {active if not external else '不适用'}", flush=True)

        for action in ("pause", "cancel"):
            source = "hardware.mp4" if action == "pause" else "short.mp4"
            short = job(action, saving, source, "videoUpscale", dict(PHOTO, videoCodec="hevc"), action)
            rows, _ = execute([short], fallback=action == "pause")
            events = report(short, (3840, 192, 4, 8) if action == "pause" else None)
            need(units(events, "held") and not units(events, "advanced") and not units(events, "lostPause"),
                 "管线在暂停期间推进")
            if action == "pause":
                need(units(events, "fallback") and any("libx265" in r["args"] and "pipe:0" in r["args"] for r in rows)
                     and any(r.get("rejected") and "-hwaccel" in r["args"] for r in rows), "未实际回退到软件编解码")
            else:
                times = {e["stage"]: e["time"] for e in events}
                latency = times["cancelled"] - times["held"]
                need(0 <= latency <= 1, f"暂停后取消超时 {latency}")
                print(f"  硬件失败后软件重试、暂停恢复通过，暂停后取消 {latency * 1000:.1f} ms，成品和暂存均为空")

    paired = [job("concurrent", low, "photo.png", "imageUpscale", PHOTO) for low in (False, True)]
    execute(paired)
    a, b = [report(entry, (2560, 1728, 1)) for entry in paired]
    need(peak(a, "prediction") == 4 and peak(b, "prediction") == 1 and
         max(a[0]["time"], b[0]["time"]) < min(a[-1]["time"], b[-1]["time"]), "并发队列未重叠或策略串扰")
    print("同进程并发队列共享预测器，普通批量 4，低打扰批量 1。未测功耗或温度。")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin-dir", type=Path, default=ROOT / ".build/release")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir=ROOT / ".build", prefix="energy-") as directory:
        suite(Path(directory), args.bin_dir.resolve(strict=True))
    print("媒体引擎低打扰端到端验收通过")


if __name__ == "__main__":
    main()
