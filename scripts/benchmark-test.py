#!/usr/bin/env python3
"""Run the installed engines under /usr/bin/lockf -k /tmp/jgv-gpu.lock."""
import argparse
import json
import math
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]


def require(value, message):
    if not value:
        raise RuntimeError(message)


def test(root, cli):
    env = dict(os.environ, JGV_RESOURCES_DIR=str(ROOT / "vendor"), JGV_ISOLATED_TOOL_DISCOVERY="1",
               JGV_UI_SMOKE_TEST_ROOT=str(root), TMPDIR=str(root))
    env.pop("JGV_DISABLE_COREML_UPSCALE", None)
    env.pop("JGV_PHOTO_PROFILE", None)

    def run(args, code=0, cancel=None):
        with (root / "stdout").open("w+") as output, (root / "stderr").open("w+") as errors:
            launch = env
            if cancel == "Core ML":
                fresh = root / "cold"
                fresh.mkdir()
                launch = dict(env, HOME=str(fresh), CFFIXED_USER_HOME=str(fresh),
                              CFPREFERENCES_AVOID_DAEMON="1", JGV_PHOTO_PROFILE="1")
            with subprocess.Popen([cli, *args], cwd=ROOT, env=launch, stdin=subprocess.DEVNULL,
                                  stdout=output, stderr=errors, start_new_session=True) as task:
                try:
                    if cancel:
                        deadline = time.monotonic() + 100
                        def started():
                            if cancel == "RIFE":
                                return any(root.glob("jgv-benchmark-*/rife/*.png"))
                            return "JGV_PROFILE benchmarkLoadStart " in (root / "stderr").read_text(errors="replace")
                        while not started():
                            require(time.monotonic() < deadline and task.poll() is None, f"未进入 {cancel} 计算")
                            time.sleep(0.02)
                        if cancel == "Core ML":
                            time.sleep(0.05)
                        cancelled_at = time.monotonic()
                        task.send_signal(signal.SIGINT)
                    actual = task.wait(timeout=8 if cancel else 150)
                    if cancel:
                        elapsed = time.monotonic() - cancelled_at
                        require(elapsed <= 1, f"{cancel} 取消超过一秒")
                        print(f"{cancel} 取消耗时 {elapsed:.3f} 秒", flush=True)
                finally:
                    if task.poll() is None:
                        os.killpg(task.pid, signal.SIGKILL)
                        task.wait()
            output.seek(0)
            errors.seek(0)
            stdout, stderr = output.read(), errors.read()
            require(actual == code, f"基准命令退出码 {actual}，预期 {code}")
            require(not list(root.glob("jgv-benchmark-*")), "测试临时帧残留")
            return stdout, stderr

    status, _ = run(["check"])
    require("未启用或缺少模型" not in status and "RIFE 模型: 缺少" not in status, "缺少本机基准工具")
    manifest = json.loads((ROOT / "vendor/models/coreml/manifest.json").read_text())["models"]
    require(len(manifest) == 9 and all((ROOT / "vendor/models/coreml" / m["path"]).is_dir()
                                       for m in manifest.values()), "未发现完整的 9 个模型")
    require("benchmark" in run(["--help"])[0], "缺少帮助")
    require("只接受" in run(["benchmark", "--unknown"], 1)[1], "不应接受未知参数")
    require("没有可用" in run(["benchmark", "--show"], 1)[1], "隔离目录读取了用户数据")
    stdout, _ = run(["benchmark"])
    report = json.loads(stdout)
    require(report["schemaVersion"] == 1 and report["chip"] and report["measuredAt"]
            and report["calibrationSaved"] and 0 < report["elapsedSeconds"] < 150, "报告字段或保存状态错误")
    require("/Users/" not in stdout and str(root) not in stdout, "报告含路径")
    models = {item["id"]: item for item in report["models"]}
    require(set(models) == set(manifest) and len(report["models"]) == 9, "未测全核心模型")
    for name, measurement in models.items():
        speed = measurement["megapixelsPerSecond"]
        sample = (manifest[name]["tile"] - 32) ** 2 * measurement["count"] / 1_000_000
        require(measurement["status"] == "measured" and measurement["count"] >= 2
                and measurement["seconds"] > 0 and math.isclose(speed, sample / measurement["seconds"]),
                "Core ML 计时数据无效")
    rates = {item["id"]: item for item in report["interpolation"]}
    require(set(rates) == {"rife", "system"}, "缺少补帧项")
    estimates = report["estimatesSeconds"]
    for name, item in rates.items():
        if name == "system" and "系统补帧引擎: 可用" not in status:
            require(item["status"] == "unavailable" and item["reason"] and "framesPerSecond" not in item,
                    "系统不支持时不得伪造校准")
            continue
        require(item["status"] == "measured" and item["seconds"] > 0
                and item["count"] >= 12 and math.isclose(item["framesPerSecond"], item["count"] / item["seconds"]),
                "补帧未真实出帧")
        require(math.isclose(estimates[name + "2x720p300Frames"], 600 / item["framesPerSecond"]), "补帧估时未使用校准")
    span = models["span-photo-x2"]["megapixelsPerSecond"]
    require(math.isclose(estimates["photoFast2x6048x4032"], 6048 * 4032 / 1e6 / span)
            and math.isclose(estimates["photoFast2x720p300Frames"], 300 * 1280 * 720 / 1e6 / span),
            "图片和视频估时未使用实际吞吐")
    saved, = root.rglob("benchmark-v1.json")
    data = saved.read_bytes()
    require(json.loads(run(["benchmark", "--show"])[0]) == report, "新进程无法读取相同校准")
    shown, errors = run(["benchmark", "--show", "--json"])
    events = [json.loads(line) for line in shown.splitlines()]
    require(not errors and [e["event"] for e in events] == ["result", "summary"]
            and events[-1]["exitCode"] == 0, "读取校准未按行输出结构化结果")
    displayed = events[0]["data"].copy()
    displayed.update(displayed.pop("report"))
    require(displayed == report, "逐行报告和完整校准内容不一致")
    for engine in ("Core ML", "RIFE"):
        cancelled, _ = run(["benchmark", "--json"], 130, cancel=engine)
        events = [json.loads(line) for line in cancelled.splitlines()]
        require(events[-2]["event"] == "cancelled" and "已取消" in events[-2]["message"]
                and events[-1]["event"] == "summary" and events[-1]["exitCode"] == 130
                and saved.read_bytes() == data, "取消事件不完整或覆盖了上次校准")
    for defect in ("fps", "throughput", "duplicate", "date", "foreign"):
        invalid = json.loads(data)
        if defect == "fps":
            invalid["interpolation"][0]["framesPerSecond"] = -1
        elif defect == "throughput":
            invalid["models"][0]["megapixelsPerSecond"] *= 2
        elif defect == "duplicate":
            invalid["models"][0]["id"] = invalid["models"][1]["id"]
        elif defect == "date":
            invalid["measuredAt"] = "2999-01-01T00:00:00Z"
        else:
            invalid["chip"] = "other"
        saved.write_text(json.dumps(invalid))
        require("没有可用" in run(["benchmark", "--show"], 1)[1], f"接受了无效校准 {defect}")
    saved.write_bytes(data[:100])
    require("没有可用" in run(["benchmark", "--show"], 1)[1], "未拒绝截断的校准表")
    print(json.dumps(report, ensure_ascii=False, sort_keys=True))
    print("基准实测、报告、跨进程校准、取消与损坏恢复检查通过")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cli", type=Path, default=ROOT / ".build/release/jgv-cli")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir=ROOT / ".build", prefix="perf-benchmark-") as folder:
        test(Path(folder), args.cli.resolve(strict=True))


if __name__ == "__main__":
    main()
