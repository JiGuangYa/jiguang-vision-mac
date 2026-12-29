#!/usr/bin/env python3
"""End-to-end acceptance of continuing an interrupted video (--resume).

The yardstick is the same job done in one go. The engines are wrapped so that
the script knows how many pictures they were really given and can stop the job
at a chosen moment. Where only the order of the work matters, FFmpeg enlarges the
pictures instead of the network, which leaves the GPU to others; "interpolated" and
"range" use the real engines. Chunks hold at most 600 source pictures.
  video-resume-test.py <release jgv-cli outside an app bundle> <Resources dir> [--only a,b] [--keep]
"""
import random, signal, time
from pathlib import Path
shared, runner = (Path(__file__).with_name("video-container-test.py").read_text() if Path(__file__).with_name("video-container-test.py").exists() else Path("scripts/video-container-test.py").read_text()).split('@case("srt-plain")')[0], None
runner = (Path(__file__).with_name("video-container-test.py") if Path(__file__).with_name("video-container-test.py").exists() else Path("scripts/video-container-test.py")).read_text().split("\nchosen = args.only")[1]
exec(compile(shared, "video-container-test.py", "exec"))
BITS = 11
UPSCALE = ("video-upscale", "--scale", "2", "--model", "realesr-animevideov3")


def numbered(path, frames, fps=24, size=(BITS * 16, 32), sound=True):
    """Bar i of picture n is white when bit i of n is set; the lower half moves so that interpolation has work to do."""
    w, h = size
    luma = f"if(lt(Y,{h // 2}),if(mod(floor(N/pow(2,floor(X*{BITS}/{w}))),2),235,16),128+90*sin((X+N*2)/9))"
    ff("-f", "lavfi", "-i", f"color=black:size={w}x{h}:rate={fps},format=gray,geq=lum='{luma}'", *(["-f", "lavfi", "-i", "aevalsrc='0.4*sin(2*PI*(300+9*t)*t)':sample_rate=48000"] if sound else []),
       "-t", frames / fps, "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "12", "-g", "48", "-c:a", "aac", path)


def picture(path):
    raw = subprocess.run([FFMPEG, "-v", "error", "-i", str(path), "-map", "0:v:0", "-vf", f"crop=iw:ih/2:0:0,scale={BITS}:1:flags=area,format=gray", "-fps_mode", "passthrough", "-f", "rawvideo", "-"], capture_output=True).stdout
    return [sum(1 << b for b in range(BITS) if raw[i + b] > 125) for i in range(0, len(raw), BITS)]


def alike(a, b, least=34):
    """Every picture of b looks like the same picture of a. One bad picture is enough to fail."""
    log = ROOT / f"{b.parent.name}-psnr.txt"
    result = subprocess.run([FFMPEG, "-v", "error", "-i", str(a), "-i", str(b), "-lavfi", f"[0:v][1:v]psnr=stats_file={log}", "-f", "null", "-"], capture_output=True, text=True); need(result.returncode == 0, result.stderr[-300:])
    worst = min((float(l.split("psnr_avg:")[1].split()[0]), i) for i, l in enumerate(log.read_text().splitlines())); need(worst[0] >= least, f"第 {worst[1] + 1} 帧与一次做完的成品不同（PSNR {worst[0]:.1f}）")
    def heard(p): return subprocess.run([FFMPEG, "-v", "error", "-i", str(p), "-map", "0:a?", "-f", "md5", "-"], capture_output=True, text=True).stdout
    need(heard(a) == heard(b), "声音与一次做完的成品不同")


class Tools:
    """Resources whose engines write down how many pictures they get and can wait for ever at the nth start."""
    def __init__(self, name, real_network=False):
        self.name = name; self.pid = ROOT / f"{name}-pid"; real = Path(args.resources); self.root = ROOT / f"{name}-resources"; (self.root / "tools").mkdir(parents=True); self.log = ROOT / f"{name}-engine.txt"; self.stop = ROOT / f"{name}-stop"; self.reached = ROOT / f"{name}-reached"; self.log.touch()
        for f in real.iterdir():
            if f.name not in ("tools", "jgv-cli"): (self.root / f.name).symlink_to(f)
        for f in (real / "tools").iterdir():
            t = self.root / "tools" / f.name
            if f.name not in ("realesrgan-ncnn-vulkan", "rife-ncnn-vulkan"): t.symlink_to(f); continue
            network = f'exec "{f}" "$@"' if real_network or f.name.startswith("rife") else f'exec "{FFMPEG}" -v error -i "$d/%08d.png" -vf "scale=iw*$s:ih*$s:flags=neighbor" "$o/%08d.png"'
            t.write_text(f"""#!/bin/sh
for a in "$@"; do case "$p" in -i) d="$a";; -o) o="$a";; -s) s="$a";; esac; p="$a"; done
echo "{f.name.split('-')[0]} $(ls "$d" | wc -l | tr -d ' ')" >> "{self.log}"
if [ -f "{self.stop}" ] && [ "$(grep -c '^{f.name.split('-')[0]} ' "{self.log}")" -ge "$(cat "{self.stop}")" ]; then echo $$ > "{self.pid}"; touch "{self.reached}"; exec sleep 600; fi
{network}
"""); t.chmod(0o755)
    def seen(self, engine="realesrgan"): return [int(l.split()[1]) for l in self.log.read_text().splitlines() if l.startswith(engine)]
    def reset(self):
        if self.pid.exists(): subprocess.run(["kill", "-9", self.pid.read_text().strip()], capture_output=True); self.pid.unlink()
        self.log.write_text(""); self.stop.unlink(missing_ok=True); self.reached.unlink(missing_ok=True)


def start(tools, out, source, command, *options):
    out.mkdir(exist_ok=True); output = open(ROOT / f"{out.name}-{time.time_ns()}.log", "w+", errors="replace")  # a pipe nobody reads would block the job
    process = subprocess.Popen(["/usr/bin/nice", "-n", "10", args.cli, command[0], str(source), *command[1:], "--codec", "h264", "--output", str(out), *options], stdout=output, stderr=subprocess.STDOUT, env=dict(ENV, JGV_RESOURCES_DIR=str(tools.root)), start_new_session=True); process.said = lambda: (output.flush(), output.seek(0), output.read())[2]; return process


def finish(process, tools=None):
    process.wait(300); log = process.said(); need(process.returncode == 0, "处理失败：" + " / ".join(log.strip().splitlines()[-3:])[-500:]); return log


def interrupt(tools, out, source, command, at, how, *options):
    """Runs until the engine is started for the at-th time, then stops the job the given way."""
    tools.reset(); tools.stop.write_text(str(at)); process = start(tools, out, source, command, *options); limit = time.time() + 150
    while not tools.reached.exists():
        need(process.poll() is None and time.time() < limit, "没有到达要中断的位置：" + (process.said()[-400:] if process.poll() is not None else "超时")); time.sleep(0.1)
    if how == signal.SIGKILL: os.killpg(process.pid, how)
    else: process.send_signal(how)
    process.wait(60); need(process.returncode != 0, "被中断的任务不能报告成功"); subprocess.run(["pkill", "-9", "-f", str(tools.root)]); tools.reset()


def left(out): return sorted(p for p in out.iterdir() if p.name.startswith("."))
def product(out):
    found = [p for p in out.iterdir() if p.suffix in (".mp4", ".mkv", ".mov") and not p.name.startswith(".")]; need(len(found) == 1, f"应有一个成品，实际 {[p.name for p in found]}"); return found[0]
def whole(name, source, command, *options, real_network=False):
    t = Tools(name + "-whole", real_network); out = ROOT / f"{name}-whole"; finish(start(t, out, source, command, *options)); return product(out)
def gpu(function):
    """One case at a time uses the GPU, together with the other scripts of the project."""
    def run():
        with video_gpu_lock():
            return function()
    return run


@case("killed")
def _():
    """Killed in the third chunk: only the third chunk is done again."""
    s = ROOT / "killed.mp4"; numbered(s, 1700); once = whole("killed", s, UPSCALE)
    for how in (signal.SIGKILL, signal.SIGINT, signal.SIGTERM):
        t = Tools(f"killed-{how}"); out = ROOT / f"killed-{how}"; interrupt(t, out, s, UPSCALE, 3, how, "--resume"); kept = left(out); need(len(kept) == 1, f"应保留一个工作目录，实际 {kept}")
        if how != signal.SIGKILL: pictures = [p for p in kept[0].rglob("*.png")]; need(len(pictures) <= 2, f"保留的目录里还有 {len(pictures)} 张临时图片")
        log = finish(start(t, out, s, UPSCALE, "--resume")); need(t.seen() == [500], f"应只推理最后 500 帧，实际 {t.seen()}"); need("接着" in log and "2/3" in log, "日志没有说明从哪里接着做")
        o = product(out); need(picture(o) == list(range(1700)), "画面顺序或数量不对"); frames_ok(o, 1700); alike(once, o); need(not left(out), f"完成后留下 {left(out)}")


@case("without-option")
def _():
    """Without --resume nothing is kept and nothing is picked up."""
    s = ROOT / "plain.mp4"; numbered(s, 1300); t = Tools("plain"); out = ROOT / "plain"; interrupt(t, out, s, UPSCALE, 2, signal.SIGINT); need(not left(out), f"中断后留下 {left(out)}")
    interrupt(t, out, s, UPSCALE, 2, signal.SIGINT, "--resume"); need(len(left(out)) == 1, "应保留进度"); finish(start(t, out, s, UPSCALE)); need(t.seen() == [600, 600, 100], f"没有 --resume 时应从头做，实际 {t.seen()}"); need(picture(product(out)) == list(range(1300)), "画面不对")


@case("other-task")
def _():
    """Another setting or another source must not pick up the old chunks."""
    for name, changed in (("quality", ("--video-quality", "high")), ("tile", ("--tile", "64")), ("range", ("--start", "1"))):
        s = ROOT / f"other-{name}.mp4"; numbered(s, 1300); t = Tools(f"other-{name}"); out = ROOT / f"other-{name}"; interrupt(t, out, s, UPSCALE, 2, signal.SIGKILL, "--resume")
        log = finish(start(t, out, s, UPSCALE, "--resume", *changed)); need(sum(t.seen()) == (1276 if name == "range" else 1300), f"{name} 改变后应从头做，实际 {t.seen()}"); need(not left(out), f"{name}：旧进度没有清理 {left(out)}"); need(len(picture(product(out))) == sum(t.seen()), "帧数不对")
    s = ROOT / "other-source.mp4"; numbered(s, 1300); t = Tools("other-source"); out = ROOT / "other-source"; interrupt(t, out, s, UPSCALE, 2, signal.SIGKILL, "--resume"); was = s.stat()
    ff("-f", "lavfi", "-i", f"color=white:size={BITS * 16}x32:rate=24", "-frames:v", "1300", "-c:v", "libx264", "-pix_fmt", "yuv420p", s); data = s.read_bytes(); need(len(data) <= was.st_size, "替换的素材应更小"); s.write_bytes(data + bytes(was.st_size - len(data))); os.utime(s, ns=(was.st_atime_ns, was.st_mtime_ns)); need((s.stat().st_size, s.stat().st_mtime_ns) == (was.st_size, was.st_mtime_ns), "素材的大小和日期应不变")
    finish(start(t, out, s, UPSCALE, "--resume")); need(set(picture(product(out))) == {(1 << BITS) - 1}, "成品混入了旧素材的画面")


@case("damaged")
def _():
    """A damaged chunk and everything after it are done again."""
    s = ROOT / "damaged.mp4"; numbered(s, 1700)
    for name, index, change, wanted in (("cut", 1, lambda f: os.truncate(f, f.stat().st_size // 2), [600, 500]), ("first", 0, lambda f: os.truncate(f, 100), [600, 600, 500]), ("missing", 1, lambda f: f.unlink(), [600, 500]), ("zeros", 1, lambda f: f.write_bytes(bytes(f.stat().st_size)), [600, 500])):
        t = Tools(f"damaged-{name}"); out = ROOT / f"damaged-{name}"; interrupt(t, out, s, UPSCALE, 3, signal.SIGKILL, "--resume"); chunks = sorted(left(out)[0].rglob("segment_*.mp4")); need(len(chunks) >= 2, f"应有两个分段，实际 {chunks}"); change(chunks[index])
        finish(start(t, out, s, UPSCALE, "--resume")); need(t.seen() == wanted, f"{name}：应推理 {wanted}，实际 {t.seen()}"); need(picture(product(out)) == list(range(1700)), f"{name}：画面不对")
    t = Tools("damaged-record"); out = ROOT / "damaged-record"; interrupt(t, out, s, UPSCALE, 3, signal.SIGKILL, "--resume")
    for f in left(out)[0].rglob("*"):
        if f.is_file() and f.suffix == ".json": f.write_bytes(f.read_bytes()[:20])
    finish(start(t, out, s, UPSCALE, "--resume")); need(t.seen() == [600, 600, 500], f"记录损坏时应从头做，实际 {t.seen()}"); need(picture(product(out)) == list(range(1700)), "画面不对"); need(not left(out), "损坏的进度没有清理")


@case("interpolated")
def _():
    """The pictures at the seam of two chunks are those of the uninterrupted job."""
    s = ROOT / "smooth.mp4"; numbered(s, 1300, size=(BITS * 16, 96))
    for name, engine, command in (("rife", "rife", ("interpolate", "--fps-factor", "2")), ("slow", "rife", ("interpolate", "--slow-motion", "2", "--interpolation-engine", "rife")), ("system", "realesrgan", ("enhance", "--scale", "2", "--model", "realesr-animevideov3", "--target-fps", "60", "--interpolation-engine", "system"))):
        once = whole(f"smooth-{name}", s, command, real_network=True); t = Tools(f"smooth-{name}", True); out = ROOT / f"smooth-{name}"; interrupt(t, out, s, command, 3, signal.SIGKILL, "--resume"); finish(start(t, out, s, command, "--resume")); need(len(t.seen(engine)) == 1, f"{name}：应只处理最后一段，实际 {t.seen(engine)}")
        o = product(out); need(len(picture(o)) == len(picture(once)), f"{name}：帧数与一次做完不同"); alike(once, o, 30)


@case("seam")
def _():
    """Killed before, during and after the engine of the last chunks: the seam never loses its neighbour picture."""
    s = ROOT / "seam.mp4"; numbered(s, 1300, size=(BITS * 16, 96)); command = ("interpolate", "--fps-factor", "2"); once = whole("seam", s, command, real_network=True)
    for name, wait in (("after-second", 2), ("encoding", 2), ("last", 3)):
        t = Tools(f"seam-{name}", True); out = ROOT / f"seam-{name}"; process = start(t, out, s, command, "--resume"); limit = time.time() + 100  # the log of a job that writes to a file comes late, so the engines and FFmpeg are watched instead
        def there(): return len(t.seen("rife")) >= wait and (name != "encoding" or subprocess.run(["pgrep", "-f", f"ffmpeg .*{out.name}/"], capture_output=True).returncode == 0)
        while not there(): need(process.poll() is None and time.time() < limit, "没有到达要中断的位置：" + process.said()[-300:]); time.sleep(0.02)
        need(process.poll() is None, f"{name}：任务在中断前已经结束"); os.killpg(process.pid, signal.SIGKILL); process.wait(); subprocess.run(["pkill", "-9", "-f", str(t.root)]); finish(start(t, out, s, command, "--resume")); o = product(out); need(len(picture(o)) == 2600, f"{name}：帧数 {len(picture(o))}"); alike(once, o, 30); need(not left(out), f"{name}：留下 {left(out)}")


@case("untouched-progress")
def _():
    """A job without --resume, such as a short trial, does not cost the progress of the real one."""
    s = ROOT / "trial.mp4"; numbered(s, 1300); t = Tools("trial"); out = ROOT / "trial"; interrupt(t, out, s, UPSCALE, 2, signal.SIGKILL, "--resume"); finish(start(t, out, s, UPSCALE, "--start", "1", "--end", "3")); need(len(left(out)) == 1, "试做删掉了已有进度"); product(out).unlink(); t.reset(); finish(start(t, out, s, UPSCALE, "--resume")); need(t.seen() == [600, 100], f"应接着做，实际 {t.seen()}"); need(picture(product(out)) == list(range(1300)), "画面不对")


@case("storm")
def _():
    """Killed at arbitrary moments again and again, the job still ends with the right pictures and gets on."""
    s = ROOT / "storm.mp4"; numbered(s, 2000); t = Tools("storm"); out = ROOT / "storm"; dice = random.Random(7); began = time.time(); whole("storm", s, UPSCALE); once = time.time() - began; done = 0
    for _ in range(12):
        process = start(t, out, s, UPSCALE, "--resume")
        try: process.wait(dice.uniform(0.15, 0.6) * once)
        except subprocess.TimeoutExpired: pass
        if process.poll() is not None: need(process.returncode == 0, process.said()[-400:]); done = 1; break
        os.killpg(process.pid, signal.SIGKILL); process.wait(); subprocess.run(["pkill", "-9", "-f", str(t.root)])
        if any(not f.name.startswith(".") for f in out.iterdir()): done = 2; break  # hit the instant between the finished file and the end of the program
    if not done: finish(start(t, out, s, UPSCALE, "--resume"))
    need(picture(product(out)) == list(range(2000)), "反复强杀后画面不对"); frames_ok(product(out), 2000); need(done == 2 or not left(out), f"留下 {left(out)}")


@case("prores")
def _():
    """Parts of a ProRes job are MOV files; another ProRes grade is another task."""
    s = ROOT / "prores.mp4"; numbered(s, 1300); once = whole("prores", s, UPSCALE, "--codec", "prores422"); t = Tools("prores"); out = ROOT / "prores"; interrupt(t, out, s, UPSCALE, 3, signal.SIGKILL, "--resume", "--codec", "prores422")
    finish(start(t, out, s, UPSCALE, "--resume", "--codec", "prores422")); need(t.seen() == [100], f"应只做最后 100 帧，实际 {t.seen()}"); o = product(out); need(o.suffix == ".mov" and picture(o) == list(range(1300)), "画面不对"); alike(once, o); need(not left(out), f"留下 {left(out)}")
    t = Tools("prores-hq"); out = ROOT / "prores-hq"; interrupt(t, out, s, UPSCALE, 2, signal.SIGKILL, "--resume", "--codec", "prores422"); finish(start(t, out, s, UPSCALE, "--resume", "--codec", "prores422hq")); need(sum(t.seen()) == 1300, f"换成 HQ 仍沿用旧的分段：{t.seen()}")


@case("range")
def _():
    s = ROOT / "part.mp4"; numbered(s, 2000); options = ("--start", "10", "--end", "70"); t = Tools("part", True); out = ROOT / "part"; once = whole("part", s, UPSCALE, *options, real_network=True); interrupt(t, out, s, UPSCALE, 3, signal.SIGKILL, "--resume", *options)
    finish(start(t, out, s, UPSCALE, "--resume", *options)); need(len(t.seen()) == 1, f"应只处理最后一段，实际 {t.seen()}"); need(picture(product(out)) == list(range(240, 1680)), "画面不对"); alike(once, product(out))


@case("neighbours")
def _():
    """Two jobs at once, and foreign folders, do not disturb each other."""
    s, other = ROOT / "near.mp4", ROOT / "far.mp4"; numbered(s, 1300); numbered(other, 1300, sound=False); out = ROOT / "near"; a, b = Tools("near-a"), Tools("near-b"); interrupt(b, out, other, UPSCALE, 2, signal.SIGKILL, "--resume"); kept = left(out)
    strange = out / ".jgv-video-00000000-0000-0000-0000-000000000000"; strange.mkdir(); (strange / "note.txt").write_text("mine")
    a.stop.write_text("2"); first = start(a, out, s, UPSCALE, "--resume")
    while not a.reached.exists(): need(first.poll() is None, "第一个任务提前结束"); time.sleep(0.1)
    second = start(b, out, s, UPSCALE, "--resume"); finish(second); need(b.seen() == [600, 600, 100], f"正在使用的进度不能被另一个进程拿走，实际 {b.seen()}"); need(picture(product(out)) == list(range(1300)), "第二个任务的画面不对"); need(all(k.exists() for k in kept), "别的素材的进度被删掉了"); need((strange / "note.txt").exists(), "不认识的目录被删掉了")
    need(first.poll() is None, "第一个任务被影响"); os.killpg(first.pid, signal.SIGKILL); first.wait(); a.reset(); product(out).unlink(); log = finish(start(a, out, s, UPSCALE, "--resume")); need(a.seen() == [600, 100], f"第一个任务应从第 2 段接着做，实际 {a.seen()}")


# Even jobs with the FFmpeg stand-in use VideoToolbox for encoding. Acquire
# once per case so neighbours can still exercise two overlapping processes.
CASES = {name: gpu(test) for name, test in CASES.items()}
exec(compile("chosen = args.only" + runner, "video-container-test.py", "exec"))
