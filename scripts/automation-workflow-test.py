#!/usr/bin/env python3
"""Run with /usr/bin/lockf -k /tmp/jgv-gpu.lock and stdin from /dev/null."""
import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import select
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from urllib.parse import unquote, urlparse

ROOT = Path(__file__).resolve().parents[1]


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def stop(process):
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.wait()


def run(args, root, env, name, timeout=60, expected=0):
    path = root / (name + ".log")
    with path.open("wb") as log:
        process = subprocess.Popen(args, cwd=root, env=env, stdin=subprocess.DEVNULL,
                                   stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            code = process.wait(timeout=timeout)
        except BaseException:
            stop(process)
            raise
    text = path.read_text(errors="replace")
    require(code == expected, f"{name} 退出码 {code}，预期 {expected}\n{text[-6000:]}")
    return text


def build_harness(build, root):
    source = ROOT / "Sources/JiGuangVisionMac"
    entry = source / "JiGuangVisionMacApp.swift"
    code = entry.read_text()
    hook = "appDelegate.connect(to: model, updateController: updateController)"
    require(code.count(hook) == 1, "原生启动入口不唯一")
    main = root / entry.name
    main.write_text(code.replace(hook, hook + "\n                    AutomationFixture.start(model)"))
    # Only the disposable fixture can exit at the real post-journal,
    # pre-acknowledgement boundary. No fabricated stage or queue callback.
    service = source / "WatchFolderService.swift"
    witness = "            history.submit(entry)"
    swift = service.read_text()
    require(swift.count(witness) == 1, "无法唯一定位队列提交边界")
    observed = root / service.name
    observed.write_text(swift.replace(witness, '            if ProcessInfo.processInfo.environment["AUTOMATION_STAGE"]'
                                       ' == "crash" { _exit(83) }\n' + witness))
    sources = sorted(p for p in source.glob("*.swift") if p not in (entry, service)) + [observed]
    bundle = root / "AutomationWorkflow.app/Contents"
    binary = bundle / "MacOS/AutomationWorkflow"
    binary.parent.mkdir(parents=True)
    (bundle / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "local.jgv.automation." + str(uuid.uuid4()), "CFBundleName": "自动化验收",
        "CFBundlePackageType": "APPL", "NSPrincipalClass": "NSApplication",
        "CFBundleExecutable": binary.name, "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
    }))
    core = build / "JiGuangVisionCore.o"
    include = build if core.is_file() else build / "Modules"
    objects = [core] if core.is_file() else sorted((build / "JiGuangVisionCore.build").glob("*.swift.o"))
    require(objects and (include / "JiGuangVisionCore.swiftmodule").exists(), f"缺少已构建的 Core 模块 {build}")
    package = re.sub(r"[^a-z0-9_]", "_", ROOT.name.lower())
    run(["xcrun", "swiftc", "-parse-as-library", "-j", "2", "-whole-module-optimization",
         "-target", f"{platform.machine()}-apple-macosx13.0", "-swift-version", "6",
         "-strict-concurrency=complete", "-warn-concurrency", "-warnings-as-errors",
         "-package-name", package, "-module-name", "AutomationWorkflow", "-I", include,
         *sources, main, Path(__file__).resolve().with_suffix(".swift"), *objects, "-o", binary],
        root, os.environ.copy(), "compile", timeout=300)
    return binary


def unique_object(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "JSON 含重复字段")
    return result


def invalid_number(value):
    raise ValueError("JSON 不是有限数值 " + value)


def stream(cli, args, root, env, name, expected=0, counts=None, cancel=None):
    """Tail the actual stdout file while the process runs. Never deadlock on pipes."""
    path = root / (name + ".ndjson")
    stderr = root / (name + ".stderr")
    command = next((arg for arg in args if arg != "--json"), "help")
    rows, pending = [], b""
    deadline = time.monotonic() + 120
    signalled = False
    last = 0
    with path.open("wb") as out, path.open("rb") as reader, stderr.open("wb") as err:
        proc = subprocess.Popen([cli, *args], cwd=root, env=env, stdin=subprocess.DEVNULL,
                                stdout=out, stderr=err, start_new_session=True)
        try:
            while True:
                require(time.monotonic() < deadline, name + " 执行超时")
                finished = proc.poll() is not None
                chunk = reader.read()
                if not chunk and finished:
                    break
                lines = (pending + chunk).split(b"\n")
                pending = lines.pop()
                for line in lines:
                    row = json.loads(line.decode("utf-8"), object_pairs_hook=unique_object, parse_constant=invalid_number)
                    require(isinstance(row, dict) and type(row["schema"]) is int and row["schema"] == 1
                            and type(row["sequence"]) is int and row["sequence"] == len(rows) + 1
                            and row["command"] == command, f"{name} 序列或版本错误 {row}")
                    event = row["event"]
                    require(event in {"start", "progress", "log", "working_directory", "result", "warning",
                                      "error", "cancelling", "cancelled", "summary"}, f"{name} 未知事件 {event}")
                    if "fraction" in row:
                        require(type(row["fraction"]) in (float, int) and last <= row["fraction"] <= 1,
                                f"{name} 无效进度 {row}")
                        last = row["fraction"]
                    if event == "progress":
                        require("fraction" in row and row["stage"] and isinstance(row["detail"], str),
                                f"{name} 缺少进度字段")
                        if cancel and not signalled and row["fraction"] >= 0.02:
                            require(proc.poll() is None, "进度只在进程退出后可读")
                            proc.send_signal(cancel)
                            signalled = True
                    if event == "cancelling":
                        require(signalled and row["message"] and "fraction" in row, "取消事件缺少实时进度")
                    if event in ("error", "cancelled"):
                        require(row["code"] and row["message"] and row["exitCode"] == expected,
                                f"{name} 错误缺少结构信息")
                    if event == "result":
                        require(row["status"] in ("succeeded", "failed"), f"{name} 未知处理结果")
                        if counts:
                            require(Path(row["input"]).is_absolute(), "单项结果缺少输入绝对路径")
                            if row["status"] == "succeeded":
                                require(Path(row["output"]).is_file(), "单项结果发出时成品尚未提交")
                            else:
                                require(row["code"] and row["message"] and not row.get("output"), "单项失败结果不完整")
                    rows.append(row)
                if not finished:
                    time.sleep(0.015)
        except BaseException:
            stop(proc)
            raise
    errors = stderr.read_text(errors="replace")
    require(proc.returncode == expected and rows and not pending, f"{name} 退出码 {proc.returncode}，"
            f"预期 {expected}，末行 {pending}，{rows[-3:]}，{errors[-1000:]}")
    require(not errors, f"{name} 标准错误不为空 {errors[:1200]}")
    events = [r["event"] for r in rows]
    summary = rows[-1]
    require(events.count("summary") == 1 and events[-1] == "summary" and summary["exitCode"] == expected,
            f"{name} 终态不唯一或退出码错误")
    require(events.count("error") == int(expected in (1, 2)) and events.count("cancelled") == int(bool(cancel))
            and events.count("cancelling") == int(bool(cancel)) and signalled == bool(cancel),
            f"{name} 错误或取消计数错误")
    if cancel:
        require(events.index("cancelling") < events.index("cancelled") and "working_directory" in events,
                "未在实际处理阶段中断或缺少取消过程事件")
    results = [r for r in rows if r["event"] == "result"]
    if counts:
        total, good, bad = counts
        require(events[0] == "start" and rows[0]["total"] == total and summary["total"] == total
                and (summary["succeeded"], summary["failed"], summary["attempted"]) == (good, bad, good + bad)
                and len(results) == good + bad and sum(r["status"] == "succeeded" for r in results) == good,
                f"{name} 单项结果与汇总不一致 {summary}")
        if good or cancel:
            require("progress" in events, f"{name} 缺少真实进度")
    elif expected == 0:
        require(results and isinstance(results[-1]["data"], dict), f"{name} 缺少命令结构化结果")
    print(f"{name} 退出 {expected}，{len(rows)} 行，进度 {events.count('progress')}，结果 {len(results)}", flush=True)
    return results


def disconnect(cli, video, output, root, env):
    """Consume actual NDJSON into a log until the working directory is registered, then hang up."""
    errors = root / "disconnect.stderr"
    with (root / "disconnect.ndjson").open("wb") as log, errors.open("wb") as err:
        proc = subprocess.Popen([cli, "--json", "video-upscale", video, "--preset", "动漫视频 2×", "--output", output],
                                cwd=root, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=err,
                                start_new_session=True, bufsize=0)
        try:
            pending = b""
            deadline = time.monotonic() + 45
            with proc.stdout as reader:
                while True:
                    remaining = deadline - time.monotonic()
                    require(remaining > 0 and select.select([reader], [], [], remaining)[0], "等待管道事件超时")
                    block = os.read(reader.fileno(), 65536)
                    require(block, "管道提前关闭")
                    log.write(block)
                    *lines, pending = (pending + block).split(b"\n")
                    if any(json.loads(line)["event"] == "working_directory" for line in lines):
                        break
            require(proc.wait(timeout=30) == 1, f"读取端消失后进程异常退出 {proc.returncode}")
        except BaseException:
            stop(proc)
            raise
    require(not errors.read_bytes() and (not output.exists() or not list(output.iterdir())),
            "管道断开后有未清理的暂存文件、成品或额外诊断")
    print("管道消费者退出后 CLI 正常清理并返回 1", flush=True)


def exercise(build, root):
    env = {k: v for k, v in os.environ.items() if not k.startswith("JGV_")}
    env.update(JGV_RESOURCES_DIR=str(ROOT / "vendor"), JGV_UI_SMOKE_TEST_ROOT=str(root),
               JGV_CUSTOM_MODELS_DIR=str(root / "models"), JGV_ISOLATED_TOOL_DISCOVERY="1",
               JGV_DISABLE_UPDATES="1", JGV_PRESETS_FILE=str(root / "cli-presets.json"),
               HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root))
    cli = build / "jgv-cli"

    def check(name, *args, **kwargs):
        return stream(cli, args, root, env, name, **kwargs)

    status = check("check", "--json", "check")[0]["data"]
    require(status["coreMLReady"] and Path(status["coreMLModels"]).resolve() == (ROOT / "vendor/models/coreml").resolve()
            and (ROOT / "vendor/models/coreml/span-photo-x2.mlmodelc").is_dir(), "未发现本工作树的 Core ML 模型")
    ffmpeg, ffprobe = status["ffmpeg"], status["ffprobe"]
    plain = run([cli, "check"], root, env, "plain")
    require(f"FFmpeg: {ffmpeg}" in plain and "Core ML 超分: /" in plain and '"event"' not in plain,
            "普通命令行输出不兼容")
    print(plain.strip(), flush=True)
    image, video = root / "原图.png", root / "视频.mp4"

    def generate(target, source, *opts):
        run([ffmpeg, "-nostdin", "-v", "error", "-f", "lavfi", "-i", source, *opts, target],
            root, env, "generate-" + target.stem)

    generate(image, "testsrc2=size=128x96:rate=1", "-frames:v", "1", "-pix_fmt", "rgb24")
    generate(video, "testsrc2=size=96x64:rate=12:duration=1", "-c:v", "libx264", "-pix_fmt", "yuv420p")

    def decode(target, width, height, frames, name):
        raw = root / (name + ".rgb")
        run([ffmpeg, "-nostdin", "-v", "error", "-xerror", "-i", target, "-map", "0:v:0",
             "-pix_fmt", "rgb24", "-fps_mode", "passthrough", "-f", "rawvideo", raw], root, env, name)
        size = run([ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries",
                    "stream=width,height,avg_frame_rate", "-of", "json", target], root, env, name + "-probe")
        info = json.loads(size)["streams"][0]
        require((info["width"], info["height"]) == (width, height) and raw.stat().st_size == width * height * frames * 3
                and (frames == 1 or info["avg_frame_rate"] == "12/1"), f"独立解码不匹配 {target} {info}")
        raw.unlink()

    check("version", "version", "--json")
    check("implicit-help", "--json")
    check("help", "--json", "--help")
    require(len(check("presets", "presets", "--json")[0]["data"]["presets"]) >= 7, "预设报告为空")
    require(check("models", "models", "--json", "list")[0]["data"]["models"] == [], "模型目录未隔离")
    check("import", "models", "import", root / "缺少.param", "--json", expected=1)
    check("remove", "--json", "models", "remove", "未安装", expected=1)
    model_file = ROOT / "vendor/models/realesrgan/realesrgan-x4plus-anime.param"
    imported = check("import-real", "models", "import", model_file, "--json")[0]["data"]["imported"]
    require(len(imported) == 1 and imported[0]["name"] == model_file.stem and imported[0]["nativeScale"] == 4
            and (root / "models/models" / model_file.stem / "model.json").is_file(), "真实自定义模型未导入隔离目录")
    require(check("list-real", "--json", "models", "list")[0]["data"]["models"] == imported, "模型记录无法往返读取")
    removed = check("remove-real", "models", "remove", model_file.stem, "--json")[0]["data"]["removed"]
    require(removed == model_file.stem and check("after-remove", "models", "list", "--json")[0]["data"]["models"] == [],
            "未正确移除临时导入的模型")
    check("install", "install-generative-models", "--json", expected=1)
    with tempfile.TemporaryDirectory(prefix="install-", dir=root) as isolated:
        home = Path(isolated)
        empty = home / "无效模型目录"
        empty.mkdir()
        stream(cli, ["--json", "install-generative-models", empty], home,
               dict(env, HOME=isolated, CFFIXED_USER_HOME=isolated, TMPDIR=isolated, JGV_UI_SMOKE_TEST_ROOT=isolated),
               "install-invalid", expected=1)
        calls = [json.loads(line) for line in (home / "install-invalid.ndjson").read_bytes().splitlines()]
        require(any(row["event"] == "progress" for row in calls)
                and (home / "Library/Application Support/JiGuang Vision Mac/models/.jgv-vosr-install.lock").is_file(),
                "安装预检查未在隔离用户目录内产生真实进度")
    check("unknown", "--json", "not-a-command", expected=1)
    check("invalid", "image", image, "--scale", "99", "--json", expected=1)
    check("missing-number", "image", image, "--scale", "--json", expected=1)
    check("missing-template", "image", image, "--preset", "照片 2× 极速", "--json", "--name-template", expected=1)
    check("unknown-option", "image", image, "--what", "--json", expected=1)
    check("missing-batch", "batch-image", "--", "--json", expected=1)
    check("extra-probe", "probe", video, image, "--json", expected=1)
    probe = check("probe", "probe", video, "--json")[0]["data"]
    require((probe["width"], probe["height"], probe["fps"], probe["frameCount"]) == (96, 64, 12, 12),
            "媒体探测结果错误")
    require(check("recommend", "recommend", "--json", image)[0]["data"]["model"], "推荐模型缺失")
    compare = check("compare", "compare", image, "--json", "--output", root / "对比")[0]["data"]
    require(all(Path(compare[key]).is_file() for key in ("original", "left", "right")), "对比输出缺失")
    check("engines", "compare-engines", image, "--json", "--seed", "-1", expected=1)

    special = root / '中文 "引号"\t反斜杠\\换行\n照片.png'
    special.write_bytes(image.read_bytes())
    out = root / '输出 "目录"'
    recipe = ["--model", "photo-fast", "--scale", "2", "--output", out]
    single = check("image", "--json", "image", special, "--name-template", "--json", *recipe, counts=(1, 1, 0))[0]
    require(single["input"] == str(special) and Path(single["output"]).name == "--json.png", "路径转义或选项值被吞掉")
    decode(single["output"], 256, 192, 1, "image-verify")
    literal = check("literal", "image", image, "--name-template", "--preset", "--preset", "照片 2× 极速",
                    "--output", "--model", "--json", counts=(1, 1, 0))[0]
    require(Path(literal["output"]) == root / "--model/--preset.png", "模板值或输出目录被提前解析为选项")
    audit = check("audit-image", "audit-image", special, single["output"], "--scale", "2", "--json")[0]["data"]
    require(audit["passed"] and audit["width"] == 256 and "lumaCorrelation" in audit, "图像审计字段不完整")
    broken = root / "损坏.png"
    broken.write_bytes(b"not a png")
    check("single-failed", "image", broken, "--json", *recipe, expected=1, counts=(1, 0, 1))
    check("all-failed", "--json", "batch-image", broken, "--", *recipe, expected=1, counts=(1, 0, 1))
    leading = root / "--照片.png"
    leading.write_bytes(image.read_bytes())
    directory = root / "--json"
    directory.mkdir()
    nested = directory / "内部.png"
    nested.write_bytes(image.read_bytes())
    check("models-collision", "models", "list", "--json")
    check("models-first", "models", "--json", "list")
    check("probe-first", "probe", "--json", video)
    check("recommend-last", "recommend", image, "--json")
    check("leading-after-flag", "image", "--json", leading.name, *recipe, counts=(1, 1, 0))
    mixed = check("partial", "batch-image", leading.name, broken, directory.name, "--", *recipe, "--json",
                  expected=2, counts=(3, 2, 1))
    require({r["input"] for r in mixed} == set(map(str, (leading, broken, nested))), "双短横开头的批量输入路径被吞掉")
    for index, row in enumerate(mixed):
        if row["status"] == "succeeded":
            decode(row["output"], 256, 192, 1, f"partial-{index}")
    check("batch", "batch-image", leading.name, image, "--", "--json", *recipe, counts=(2, 2, 0))
    repeated = check("repeated", "--json", "batch-image", leading.name, leading.name, broken, broken, "--",
                     *recipe, expected=2, counts=(4, 2, 2))
    require(len({r["output"] for r in repeated if "output" in r}) == 2, "重复路径成品被覆盖")
    literal_dir = check("output-literal", "--json", "image", image, "--output", "--json",
                        "--preset", "照片 2× 极速", counts=(1, 1, 0))[0]
    require(Path(literal_dir["output"]).parent == directory, "输出目录标记被错误移除")
    grouped = []
    for group in ("并发甲", "并发乙"):
        folder = root / group
        folder.mkdir()
        for source in (image, broken):
            (folder / source.name).write_bytes(source.read_bytes())
        grouped.append(folder)
    multi = check("groups", "batch-image", *grouped, "--", "--model", "photo-fast", "--scale", "2",
                  "--json", expected=2, counts=(4, 2, 2))
    require({Path(r["output"]).parent.parent for r in multi if "output" in r} == set(grouped),
            "跨目录分组计数或输出路径错误")
    directory.rename(root / "已测双短横路径")
    encoded = check("video", "video-upscale", video, "--json", "--preset", "动漫视频 2×",
                    "--output", out, counts=(1, 1, 0))[0]["output"]
    decode(encoded, 192, 128, 12, "video-verify")
    clips = check("intervals", "video-upscale", video, "--model", "realesr-animevideov3", "--scale", "2",
                  "--range", "0-0.5", "--range", "0.5-1", "--output", out, "--json", counts=(2, 2, 0))
    require(len({r["output"] for r in clips}) == 2, "两个区间错误复用了同一输出")
    for index, row in enumerate(clips):
        require(row["videoRange"] == {"index": index, "count": 2, "range": {"start": index / 2, "end": (index + 1) / 2}},
                "区间成品与来源时段不一致")
        decode(row["output"], 192, 128, 6, f"interval-{index}")
    pair = check("video-compare", "compare", video, "--at", "0.25", "--left-model", "photo-fast",
                 "--right-model", "realesr-animevideov3", "--left-deblock", "--json", "--output", root / "参考帧")[0]
    require(pair["data"]["at"] == 0.25 and all(Path(pair["data"][key]).is_file()
            for key in ("original", "left", "right")), "视频局部对比没有输出对应时刻的三份图像")
    check("audit-video", "--json", "audit-video", video, encoded, "--scale", "2",
          "--expected-fps", "12", "--expected-frames", "12")
    long_clip = root / "取消.mp4"
    generate(long_clip, "testsrc2=size=160x96:rate=24:duration=10", "-c:v", "libx264", "-pix_fmt", "yuv420p")
    cancelled = root / "取消输出"
    for name, sig in [("cancel", signal.SIGINT), ("terminate", signal.SIGTERM)]:
        check(name, "--json", "video-upscale", long_clip, "--preset", "动漫视频 2×", "--output", cancelled,
              expected=130, cancel=sig, counts=(1, 0, 0))
        require(not cancelled.exists() or not list(cancelled.iterdir()), "取消遗留未提交成品或暂存目录")
    disconnect(cli, long_clip, cancelled, root, env)
    print("已在进程运行时逐行读取进度并触发中断，退出码 0、1、2、130 全部符合预期", flush=True)

    binary = build_harness(build, root)
    watched = root / "监视"
    destination = watched / "已完成"
    destination.mkdir(parents=True)
    for folder in ["JiGuang Vision Output", "SnowLeopard Output", ".隐藏目录"]:
        (watched / folder).mkdir()
        (watched / folder / "忽略.png").write_bytes(image.read_bytes())
    for name in (".隐藏.png", "上传.part.png", "下载.tmp.png"):
        (watched / name).write_bytes(image.read_bytes())
    (watched / "自循环").symlink_to(watched, target_is_directory=True)
    (watched / "逃逸.png").symlink_to(image)
    (watched / "输出别名").symlink_to(destination, target_is_directory=True)
    for stage in ("first", "restart", "disabled"):
        result = run([binary], root, dict(env, AUTOMATION_STAGE=stage), stage, timeout=240)
        require("WATCH_WORKFLOW_OK" in result, result[-3000:])
        print(result.strip()[-1000:], flush=True)
    support = root / "Library/Application Support/JiGuang Vision Mac"
    for name in ("watch-folder.json", "watch-records.json"):
        require((support / name).stat().st_mode & 0o777 == 0o600, "监视记录权限错误")
    history = json.loads((support / "history.json").read_bytes())
    records = json.loads((support / "watch-records.json").read_bytes())
    require(len(history) == len(records["completed"]) == 6 and not records["held"], "成品、历史和指纹数目不一致")
    outputs = set()
    for index, item in enumerate(history):
        source = Path(unquote(urlparse(item["input"]).path))
        target = Path(unquote(urlparse(item["output"]).path))
        picture = item["mode"] == "imageUpscale"
        require(source.parent == watched and target.parent == destination and target not in outputs,
                f"队列来源或输出异常 {target}")
        require(source.read_bytes() == (image if picture else video).read_bytes(), "原素材被改写")
        require(item["presetName"] == ("照片 2× 极速" if picture else "动漫视频 2×"), "历史配方与监视设置不一致")
        outputs.add(target)
        decode(target, 256 if picture else 192, 192 if picture else 128, 1 if picture else 12, f"watch-{index}")
        print(f"监视成品 {target.name}，{item['presetName']}，{item['elapsedSeconds']:.3f} 秒")
    require(outputs == set(destination.iterdir()) and sum(it["mode"] == "imageUpscale" for it in history) == 4,
            "监视产生重复、漏项或额外输出")
    require(len(records["published"]) == 6 and not records["unassigned"], "成品身份未完整持久化")
    claims = root / "交错恢复"
    auto = claims / "监视/已完成"
    manual = claims / "手动视频成品"
    auto.mkdir(parents=True)
    for media in (image, video):
        (claims / media.name).write_bytes(media.read_bytes())
    for stage in ("claims-cancel", "claims-manual", "claims-resume"):
        result = run([binary], claims, dict(env, AUTOMATION_STAGE=stage, JGV_UI_SMOKE_TEST_ROOT=str(claims),
                     HOME=str(claims), CFFIXED_USER_HOME=str(claims), TMPDIR=str(claims)), stage, timeout=180)
        require("WATCH_WORKFLOW_OK" in result, result[-3000:])
        print(result.strip()[-1000:], flush=True)
    claim_support = claims / "Library/Application Support/JiGuang Vision Mac"
    records = json.loads((claim_support / "watch-records.json").read_bytes())
    history = json.loads((claim_support / "history.json").read_bytes())
    require(len(history) == 3 and len(records["completed"]) == len(records["published"]) == 2 and not records["held"]
            and not (claim_support / "recovery/pending-session.json").exists(), "监视与手动结算互相污染")
    require(len(list(manual.iterdir())) == 1 and len(list(auto.iterdir())) == 2, "手动或监视成品数量错误")
    for index, item in enumerate(history):
        target = Path(unquote(urlparse(item["output"]).path))
        require(target.parent == (manual if index == 2 else auto) and item["presetName"] == "动漫视频 2×",
                f"同路径交错任务的配方或目录错误 {target}")
        decode(target, 192, 128, 12, f"claim-{index}")
    require((auto.parent / "同路径.mp4").read_bytes() == video.read_bytes(), "同路径交错测试改写原素材")
    crash = root / "提交边界"
    (crash / "监视/已完成").mkdir(parents=True)
    (crash / image.name).write_bytes(image.read_bytes())
    crash_env = dict(env, JGV_UI_SMOKE_TEST_ROOT=str(crash), HOME=str(crash), CFFIXED_USER_HOME=str(crash), TMPDIR=str(crash))
    run([binary], crash, dict(crash_env, AUTOMATION_STAGE="crash"), "crash", expected=83)
    recovery = crash / "Library/Application Support/JiGuang Vision Mac"
    journal = recovery / "recovery/pending-session.json.journal"
    entries = [r for r in map(json.loads, journal.read_bytes().splitlines()) if r["kind"] == "completed"]
    held = json.loads((recovery / "watch-records.json").read_bytes())
    require(len(entries) == len(held["held"]) == 1 and not held["completed"] and not (recovery / "history.json").exists(),
            "未在真实发布后、历史和监视确认前退出")
    result = run([binary], crash, dict(crash_env, AUTOMATION_STAGE="after-crash"), "after-crash")
    require("WATCH_WORKFLOW_OK" in result, result[-3000:])
    print(result.strip()[-1000:], flush=True)
    recovered = json.loads((recovery / "watch-records.json").read_bytes())
    records = json.loads((recovery / "history.json").read_bytes())
    require(len(records) == len(recovered["completed"]) == 1 and not recovered["held"] and not journal.exists()
            and records[0]["id"] == entries[0]["history"]["id"] and len(list((crash / "监视/已完成").iterdir())) == 1,
            "提交边界重启时成品、历史、监视认领不一致")
    decode(Path(unquote(urlparse(records[0]["output"]).path)), 256, 192, 1, "crash-recovered")
    require(not list(root.rglob(".jgv-*")) and not (support / "recovery/pending-session.json").exists(),
            "验收后有未清理的暂存文件或队列恢复记录")
    print("自动化工作流验收通过，已独立解码 5 张监视图片、4 段监视视频和 1 段同路径手动视频", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin-dir", type=Path, default=ROOT / ".build/release",
                        help="包含 jgv-cli、JiGuangVisionMac 和对应 Core 模块的构建目录")
    build = parser.parse_args().bin_dir.resolve()
    require(all((build / name).is_file() for name in ("jgv-cli", "JiGuangVisionMac")), f"缺少构建产物 {build}")
    with tempfile.TemporaryDirectory(prefix="automation-", dir=ROOT / ".build") as work:
        exercise(build, Path(work).resolve())


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.TimeoutExpired, StopIteration) as exc:
        print("验收失败", exc, file=sys.stderr)
        sys.exit(1)
