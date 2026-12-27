#!/usr/bin/env python3
"""End-to-end acceptance of imported ncnn models.

The bundled networks under other names are the yardstick: an imported copy must
give the very pixels of the built-in one. Small networks written here cover what
the engine does not report by itself: wrong scale, swapped colors, black output.
  custom-model-test.py <release jgv-cli outside an app bundle> <Resources dir> [--only a,b] [--keep]
"""
import argparse, os, shutil, struct, subprocess, sys, tempfile, traceback
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import numpy as np
from PIL import Image
parser = argparse.ArgumentParser(); parser.add_argument("cli"); parser.add_argument("resources"); parser.add_argument("--only"); parser.add_argument("--keep", action="store_true"); args = parser.parse_args()
ROOT = Path(tempfile.mkdtemp(prefix="jgv-custom-models.")); BUILTIN = Path(args.resources) / "models/realesrgan"; CASES = {}; REAL = Path.home() / "Library/Application Support/JiGuang Vision Mac/custom-models"
class Failure(Exception): pass
def need(condition, message):
    if not condition: raise Failure(str(message))
def case(name):
    def add(function): CASES[name] = function; return function
    return add


class Place:
    """One isolated set of imported models."""
    def __init__(self, name): self.name = name; self.store = ROOT / f"{name}-store"; self.bring = ROOT / f"{name}-files"; self.bring.mkdir(); self.jobs = 0
    def cli(self, *arguments, fails=False, resources=None):
        env = dict(os.environ, JGV_ISOLATED_TOOL_DISCOVERY="1", JGV_RESOURCES_DIR=str(resources or args.resources), JGV_PRESETS_FILE=str(ROOT / f"{self.name}-presets.json"), JGV_CUSTOM_MODELS_DIR=str(self.store))
        r = subprocess.run(["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock", "/usr/bin/perl", "-e", "alarm 240; exec @ARGV", "/usr/bin/nice", "-n", "10", args.cli, *map(str, arguments)], capture_output=True, text=True, errors="replace", env=env); log = r.stdout + r.stderr
        need((r.returncode != 0) == fails, ("应当失败：" if fails else "失败：") + " / ".join(log.strip().splitlines()[-3:])[-400:]); return log
    def model(self, name, of=None, edit=None, param=None, weights=None):
        p, b = self.bring / f"{name}.param", self.bring / f"{name}.bin"; text = param if param is not None else (BUILTIN / f"{of}.param").read_text(); p.write_text(edit(text) if edit else text); b.write_bytes(weights if weights is not None else (BUILTIN / f"{of}.bin").read_bytes()); return p
    def picture(self, *options, source=None, command="image", resources=None):
        self.jobs += 1; out = ROOT / f"{self.name}-out{self.jobs}"; out.mkdir(); self.log = self.cli(command, *(source if isinstance(source, list) else [source or PICTURE]), *(["--"] if command == "batch-image" else []), "--output", out, *options, resources=resources); files = sorted(f for f in out.iterdir() if not f.name.startswith(".")); return files if isinstance(source, list) else files[0]
    def rejected(self, *what, says=()):
        log = self.cli("models", "import", *what, fails=True); need(any(w in log for w in says), f"没有说明原因（应提到 {says}）：{log[-300:]}"); need("我的坏模型" not in self.cli("models", "list"), "坏模型被列了出来"); left = [f for f in self.store.rglob("*") if f.suffix in (".bin", ".param")] if self.store.exists() else []; need(not left, f"留下了文件：{left}"); return log
def pixels(p): return np.asarray(Image.open(p).convert("RGB")).astype(int)
def equal(a, b, what): need(pixels(a).shape == pixels(b).shape and np.array_equal(pixels(a), pixels(b)), f"{what}：与内置模型的成品不同 {pixels(a).shape} {pixels(b).shape}")
def net(*layers, blobs): return f"7767517\n{len(layers)} {blobs}\n" + "\n".join(layers) + "\n"
def conv(matrix): return struct.pack("<I", 0) + np.asarray(matrix, "<f4").tobytes() + np.zeros(3, "<f4").tobytes()
POINT = "Convolution conv 1 1 {} {} 0=3 1=1 5=1 6=9"; EYE = np.eye(3)
def grown(factor): return net("Input in 0 1 data", POINT.format("data", "a"), f"Interp up 1 1 a output 0=2 1={factor}.0 2={factor}.0", blobs=3)
y, x = np.mgrid[0:90, 0:131]; PICTURE = ROOT / "picture.png"; Image.fromarray(np.dstack([x * 255 // 131, y * 255 // 90, ((x // 9 + y // 9) % 2) * 160 + 40]).astype(np.uint8)).save(PICTURE)


@case("same-as-built-in")
def _():
    p = Place("same"); p.cli("models", "import", p.model("4x_我的模型", "realesrgan-x4plus-anime")); listed = p.cli("models", "list"); need("4x_我的模型" in listed and "4" in listed, listed); use = ("--model", "custom:4x_我的模型"); own = ("--model", "realesrgan-x4plus-anime")
    for options in (("--scale", "4"), ("--scale", "2"), ("--scale", "3"), ("--scale", "4", "--tile", "64"), ("--scale", "4", "--ai-strength", "0.5"), ("--long-edge", "300")): equal(p.picture(*options, *use), p.picture(*options, *own), options)
    many = [ROOT / f"same-{i}.png" for i in range(3)]
    for i, f in enumerate(many): Image.fromarray(np.roll(pixels(PICTURE), i * 20, 1).astype(np.uint8)).save(f)
    for a, b in zip(p.picture("--scale", "2", *use, source=many, command="batch-image"), p.picture("--scale", "2", *own, source=many, command="batch-image")): equal(a, b, "批量")
    need(sorted(f.name for f in p.bring.iterdir()) == ["4x_我的模型.bin", "4x_我的模型.param"], "原文件被改动")


@case("scale-from-network")
def _():
    """Names lie; the network does not."""
    p = Place("scale"); renamed = lambda t: t.replace(" data", " in0").replace(" output", " out0")
    p.model("4x_really_two", "realesrgan-x2plus"); p.model("three", "realesr-animevideov3-x3"); p.model("two", "realesr-animevideov3-x2"); p.model("renamed", "realesr-general-wdn-x4v3", edit=renamed); p.cli("models", "import", p.bring)
    listed = p.cli("models", "list"); need(all(n in listed for n in ("4x_really_two", "three", "two", "renamed")), listed)
    equal(p.picture("--scale", "2", "--model", "custom:4x_really_two"), p.picture("--scale", "2", "--model", "photo-fast"), "2× 模型"); equal(p.picture("--scale", "4", "--model", "custom:renamed"), p.picture("--scale", "4", "--model", "photo-fast"), "层名改过的模型")
    for n, s in (("three", "3"), ("two", "2")): equal(p.picture("--scale", s, "--model", f"custom:{n}"), p.picture("--scale", s, "--model", "realesr-animevideov3"), n)
    need(pixels(p.picture("--scale", "4", "--model", "custom:two")).shape == (360, 524, 3), "2× 模型做 4× 的尺寸不对")


@case("one-times")
def _():
    """A cleaning network keeps the size, and may then be enlarged."""
    p = Place("one"); p.cli("models", "import", p.model("clean", param=net("Input in 0 1 data", POINT.format("data", "output"), blobs=2), weights=conv(EYE))); same = pixels(p.picture("--scale", "1", "--model", "custom:clean")); need(same.shape == (90, 131, 3) and np.abs(same - pixels(PICTURE)).max() <= 2, f"1× 模型改变了画面 {same.shape}")
    need(pixels(p.picture("--scale", "2", "--model", "custom:clean")).shape == (180, 262, 3), "1× 模型放大 2× 的尺寸不对"); log = p.cli("image", PICTURE, "--scale", "1", "--model", "realesr-animevideov3", "--output", ROOT, fails=True)


@case("small-networks")
def _():
    p = Place("small")
    for f in (2, 4): p.cli("models", "import", p.model(f"grow{f}", param=grown(f), weights=conv(EYE))); need(pixels(p.picture("--scale", str(f), "--model", f"custom:grow{f}")).shape == (90 * f, 131 * f, 3), f"{f}× 尺寸不对")


@case("refused")
def _():
    good = (BUILTIN / "realesrgan-x4plus-anime.bin").read_bytes(); n = "我的坏模型"
    for title, files, says in (("truncated", dict(of="realesrgan-x4plus-anime", weights=good[:300000]), ("损坏", "不完整", "无法")), ("mismatch", dict(of="realesrgan-x4plus-anime", weights=(BUILTIN / "realesr-animevideov3-x4.bin").read_bytes()), ("损坏", "不匹配", "不完整", "无法")), ("garbage", dict(param="hello\n1 2\n", weights=b"x"), ("ncnn",)), ("counts", dict(param=net("Input in 0 1 data", POINT.format("data", "output"), blobs=9).replace("\n2 ", "\n7 "), weights=conv(EYE)), ("ncnn", "损坏", "不一致")),
            ("swapped", dict(param=net("Input in 0 1 data", POINT.format("data", "output"), blobs=2), weights=conv(EYE[::-1])), ("颜色", "色彩")), ("black", dict(param=grown(2), weights=conv(EYE * 0)), ("全黑", "空白", "画面")), ("eight", dict(param=grown(8), weights=conv(EYE)), ("倍率", "8")), ("nan", dict(param=grown(2), weights=conv(EYE * np.nan)), ("画面", "无效", "全黑", "空白")),
            ("two-inputs", dict(param=net("Input in 0 1 data", "Input in2 0 1 other", "BinaryOp add 2 1 data other output 0=0", blobs=3), weights=b""), ("输入",))): p = Place(f"refused-{title}"); p.rejected(p.model(n, **files), says=says)
    p = Place("refused-lonely"); q = p.model(n, "realesrgan-x4plus-anime"); q.with_suffix(".bin").unlink(); p.rejected(q, says=(".bin",))
    for extension in ("pth", "safetensors", "onnx", "param.bin"): p = Place(f"refused-{extension.replace('.', '-')}"); f = p.bring / f"{n}.{extension}"; f.write_bytes(os.urandom(5000)); p.rejected(f, says=("ncnn",))


@case("some-good-some-bad")
def _():
    """A folder with one broken pair still brings in the others and says which one failed."""
    p = Place("mixed"); p.model("good", param=grown(2), weights=conv(EYE)); p.model("broken", param="nothing", weights=b""); r = subprocess.run([args.cli, "models", "import", str(p.bring)], capture_output=True, text=True, env=dict(os.environ, JGV_ISOLATED_TOOL_DISCOVERY="1", JGV_RESOURCES_DIR=args.resources, JGV_CUSTOM_MODELS_DIR=str(p.store))); need("broken" in r.stdout + r.stderr, "没有说明哪个失败"); listed = p.cli("models", "list"); need("good" in listed and "broken" not in listed, listed)


@case("life-cycle")
def _():
    p = Place("life"); m = p.model("mine", param=grown(2), weights=conv(EYE)); p.cli("models", "import", m); log = p.cli("models", "import", m, fails=True); need("replace" in log or "替换" in log, log[-200:]); p.cli("models", "import", m, "--replace"); before = p.picture("--scale", "2", "--model", "custom:mine")
    stored = [f for f in p.store.rglob("*.bin")]; need(len(stored) == 1, stored); data = bytearray(stored[0].read_bytes()); data[6] ^= 0x40; stored[0].write_bytes(data); out = ROOT / "life-tampered"; out.mkdir(); log = p.cli("image", PICTURE, "--scale", "2", "--model", "custom:mine", "--output", out, fails=True); need("重新导入" in log and not list(out.iterdir()), f"文件被改动后应拒绝并建议重新导入：{log[-200:]}")
    p.cli("models", "remove", "mine"); need("mine" not in p.cli("models", "list") and not list(p.store.rglob("*.bin")), "没有删除干净"); log = p.cli("image", PICTURE, "--scale", "2", "--model", "custom:mine", "--output", out, fails=True); need("mine" in log and not list(out.iterdir()), f"模型缺失时应说明缺哪个：{log[-200:]}"); p.cli("models", "remove", "mine", fails=True); need(pixels(before).shape == (180, 262, 3), "成品尺寸不对"); need(not REAL.exists(), f"测试写进了真实目录 {REAL}")


@case("hostile")
def _():
    """Names and links cannot lead out of the store."""
    p = Place("hostile"); secret = ROOT / "outside.bin"; secret.write_bytes(conv(EYE)); m = p.model("linked", param=grown(2), weights=b""); m.with_suffix(".bin").unlink(); m.with_suffix(".bin").symlink_to(secret); p.cli("models", "import", m); inside = [f for f in p.store.rglob("*.bin")]; need(inside and not inside[0].is_symlink(), "链接被原样放进了模型目录"); need(secret.exists(), "原文件不见了")
    for name in ("../../escape", "a/../../b", "/etc/hosts", ""): p.cli("models", "remove", name, fails=True); p.cli("image", PICTURE, "--scale", "2", "--model", f"custom:{name}", "--output", ROOT, fails=True)
    need(secret.exists() and PICTURE.exists(), "目录外的文件被删除"); odd = p.model("odd\u202e\u0007name", param=grown(2), weights=conv(EYE)); p.cli("models", "import", odd); listed = p.cli("models", "list"); need("\u202e" not in listed and "\u0007" not in listed, "名称里的控制字符没有清理")


@case("video")
def _():
    """The engine is really given every picture and the imported network."""
    p = Place("video"); p.cli("models", "import", p.model("moving", "realesr-animevideov3-x2")); s = ROOT / "video.mp4"; need(subprocess.run(["/opt/homebrew/bin/ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=96x64:r=24:d=1", "-pix_fmt", "yuv420p", str(s)]).returncode == 0, "素材生成失败")
    real = Path(args.resources); fake = ROOT / "video-resources"; (fake / "tools").mkdir(parents=True); note = ROOT / "video-engine.txt"
    for f in real.iterdir():
        if f.name not in ("tools", "jgv-cli"): (fake / f.name).symlink_to(f)
    for f in (real / "tools").iterdir():
        if f.name != "realesrgan-ncnn-vulkan": (fake / "tools" / f.name).symlink_to(f)
    w = fake / "tools/realesrgan-ncnn-vulkan"; w.write_text(f'#!/bin/sh\nfor a in "$@"; do [ "$q" = -i ] && d="$a"; [ "$q" = -n ] && n="$a"; [ "$q" = -m ] && m="$a"; q="$a"; done\necho "$(ls "$d" | wc -l | tr -d " ")|$m/$n" >> "{note}"\nexec "{real}/tools/realesrgan-ncnn-vulkan" "$@"\n'); w.chmod(0o755)
    def md5(f): return subprocess.run(["/opt/homebrew/bin/ffmpeg", "-v", "error", "-i", str(f), "-f", "md5", "-"], capture_output=True, text=True).stdout
    for command, extra in (("video-upscale", ()), ("enhance", ("--fps-factor", "2"))):
        note.write_text(""); a = p.picture("--scale", "2", "--codec", "h264", "--model", "custom:moving", *extra, source=s, command=command, resources=fake); lines = note.read_text().split(); need(len(lines) == 1 and lines[0].startswith("24|") and not lines[0].split("|")[1].startswith(str(BUILTIN)), f"引擎收到的是 {lines}"); b = p.picture("--scale", "2", "--codec", "h264", "--model", "realesr-animevideov3", *extra, source=s, command=command); need(md5(a) == md5(b), f"{command} 的成品与同一个内置模型不同")


@case("built-in-unchanged")
def _():
    p = Place("own"); old = args.resources + "/jgv-cli"
    for m in ("realesrgan-x4plus-anime", "realesr-animevideov3", "photo-fast"):
        a = p.picture("--scale", "2", "--model", m); out = ROOT / f"own-old-{m}"; out.mkdir(); subprocess.run(["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock", old, "image", str(PICTURE), "--scale", "2", "--model", m, "--output", str(out)], check=True, capture_output=True, env=dict(os.environ, JGV_ISOLATED_TOOL_DISCOVERY="1")); b = next(out.iterdir()); need(a.name == b.name and a.read_bytes() == b.read_bytes(), f"{m} 的成品与 v1.10.0 不同")


chosen = args.only.split(",") if args.only else list(CASES)
def run(name):
    try: CASES[name](); return name, None
    except Failure as error: return name, str(error)
    except Exception: return name, "脚本异常：" + traceback.format_exc()[-600:]
with ThreadPoolExecutor(4) as pool: results = list(pool.map(run, chosen))
for name, error in results: print("失败" if error else "通过", name, "· " + error.replace("\n", " ") if error else "")
failed = sum(1 for _, error in results if error); print(f"{len(results) - failed}/{len(results)} 通过" + (f"；文件在 {ROOT}" if args.keep else ""))
if not args.keep: shutil.rmtree(ROOT)
sys.exit(1 if failed else 0)
