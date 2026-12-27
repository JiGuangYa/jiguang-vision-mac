#!/usr/bin/env python3
"""End-to-end acceptance of cleaning a video before enlarging it, and of removing repeated animation pictures.

Cleaning is judged against the clean picture the noise was added to. FFmpeg enlarges the pictures in place of
the network there, so only "dedupe…" cases use the GPU (through the lock).
  video-cleanup-test.py <release jgv-cli outside an app bundle> <Resources dir> --baseline <older jgv-cli> [--only a,b] [--keep]
"""
import os, re, signal, time
from pathlib import Path
import numpy as np
front = next(p for p in (Path(__file__).with_name("video-resume-test.py"), Path("scripts/video-resume-test.py")) if p.exists()).read_text().split('@case("killed")')[0]
exec(compile(front, str(Path(__file__).with_name("video-resume-test.py")), "exec")); args.baseline = args.baseline or args.resources + "/jgv-cli"
SYSTEM = ("--interpolation-engine", "system", "--fps-factor", "2"); W, H = 320, 180


def go(name, source, *options, command=UPSCALE, cli=None, fails=False, real=False, tools=None):
    """One job with the FFmpeg stand-in for the network, or with the real engines behind the GPU lock."""
    t = tools or (None if real else Tools(name)); out = ROOT / f"{name}-out"; out.mkdir()
    result = subprocess.run([*(["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock"] if real else []), "/usr/bin/nice", "-n", "10", cli or args.cli, command[0], str(source), *command[1:], "--output", str(out), *options], capture_output=True, text=True, errors="replace", env=dict(ENV, JGV_RESOURCES_DIR=str(t.root)) if t else ENV)
    log = result.stdout + result.stderr; files = [f for f in out.iterdir() if not f.name.startswith(".")]
    if fails: need(result.returncode != 0 and not files and "提取画面" not in log, "应在开始处理前拒绝：" + log[-300:]); return None, log
    need(result.returncode == 0, "处理失败：" + " / ".join(log.strip().splitlines()[-3:])[-500:]); need(len(files) == 1, f"应有一个成品，实际 {files}"); return files[0], log


def luma(path, size=(W, H), layout="gray", filters=""):
    """Pictures as numbers; enlarged ones are brought back by leaving out every second pixel."""
    w, h = size; raw = subprocess.run([FFMPEG, "-v", "error", "-i", str(path), "-map", "0:v:0", "-vf", f"{filters}scale={w}:{h}:flags=neighbor", "-fps_mode", "passthrough", "-pix_fmt", layout, "-f", "rawvideo", "-"], capture_output=True).stdout
    return np.frombuffer(raw, np.uint8 if layout == "gray" else "<u2").reshape(-1, h, w).astype(float)
def close(a, b): n = min(len(a), len(b)); return [10 * np.log10(255**2 / max(((x - y)**2).mean(), 1e-6)) for x, y in zip(a[:n], b[:n])]
def clean(path, frames=36, size=(W, H)):
    """Fine detail that stands still on the left and passes by on the right."""
    still = ROOT / f"{path.stem}.png"; w, h = size; ff("-f", "lavfi", "-i", f"mandelbrot=s={w * 2 + 80}x{h}:start_x=-0.7436:start_y=0.1318:start_scale=0.06:end_scale=0.06:rate=1", "-frames:v", "1", still)
    ff("-loop", "1", "-framerate", "24", "-i", still, "-lavfi", f"[0:v]split[a][b];[a]crop={w // 2}:{h}:0:0[l];[b]crop={w // 2}:{h}:'{w // 2}+mod(n+20,40)':0[r];[l][r]hstack,format=yuv420p", "-frames:v", frames, "-c:v", "libx264", "-crf", "3", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", path); return path
def noisy(source, path, amount): ff("-i", source, "-vf", f"noise=alls={amount}:allf=t", "-c:v", "libx264", "-crf", "6", path); return path


class Watched(Tools):
    """Also writes down how FFmpeg is called to take pictures out of the video."""
    def __init__(self, name):
        super().__init__(name); self.calls = ROOT / f"{name}-calls.txt"; t = self.root / "tools" / "ffmpeg"; real = t.resolve(); t.unlink(); self.calls.touch()
        t.write_text(f"""#!/bin/sh\nfor a in "$@"; do l="$a"; done\ncase "$l" in *.png) printf '%s\\037' "$@" >> "{self.calls}"; echo >> "{self.calls}";; esac\nexec "{real}" "$@"\n"""); t.chmod(0o755)
    def said(self): return [[re.sub(r"/\S*/", "/", a) for a in l.split("\037")] for l in self.calls.read_text().splitlines()]


@case("off-unchanged")
def _():
    s = clean(ROOT / "off.mp4", 24); hdr = ROOT / "off-hdr.mp4"; ff("-i", s, "-pix_fmt", "yuv420p10le", "-c:v", "libx265", "-x265-params", "log-level=none:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", hdr)
    fields = ROOT / "off-fields.mkv"; ff("-f", "lavfi", "-i", f"testsrc2=s={W}x{H}:r=50:d=1", "-vf", "interlace", "-c:v", "libx264", "-flags", "+ildct+ilme", fields)
    for n, source in enumerate((s, hdr, fields)):
        for label, options in (("plain", ()), ("spelled", ("--denoise", "off"))):
            a, b = Watched(f"off-{n}-{label}"), Watched(f"off-{n}-{label}-old"); go(f"off-{n}-{label}", source, *options, tools=a); go(f"off-{n}-{label}-old", source, cli=args.baseline, tools=b); need(a.said() and a.said() == b.said(), f"{source.name}：关闭时的提取参数变了：{a.said()[:1]}，原来 {b.said()[:1]}")


@case("denoise")
def _():
    """Closer to the clean picture than without, at every strength, and clean material keeps its detail."""
    s = clean(ROOT / "denoise.mp4"); truth = luma(s); report = []
    def result(name, source, *options): o, _ = go(f"denoise-{name}", source, "--codec", "prores422hq", *options); frames_ok(o, 36); return float(np.mean(close(luma(o), truth)))
    for amount, wanted in ((8, {"light": 0.7, "medium": 2}), (16, {"medium": 2.5, "strong": 3}), (30, {"strong": 3})):
        n = noisy(s, ROOT / f"noise-{amount}.mp4", amount); off = result(f"{amount}-off", n)
        for level, gain in wanted.items(): got = result(f"{amount}-{level}", n, "--denoise", level); report.append(f"噪声 {amount}：不清理 {off:.1f}，{level} {got:.1f}"); need(got >= off + gain, f"{report[-1]} dB，至少应提高 {gain}")
    for level, least in (("light", 42), ("medium", 39), ("strong", 35)): got = result(f"clean-{level}", s, "--denoise", level); report.append(f"干净素材 {level} {got:.1f}"); need(got >= least, f"{report[-1]} dB，至少应为 {least}")
    print("降噪：" + "；".join(report))


@case("deblock")
def _():
    s, low = ROOT / "smooth.mp4", ROOT / "blocks.mkv"; ff("-f", "lavfi", "-i", f"color=black:s={W}x{H}:r=24:d=1,format=yuv420p,geq=lum='110+60*sin((X+N)/45)*cos(Y/38)':cb=128:cr=128", "-map", "0", "-c:v", "libx264", "-crf", "3", s, "-map", "0", "-c:v", "mpeg2video", "-q:v", "24", "-g", "12", low); truth = luma(s)
    def blocks(a): d = np.abs(np.diff(a, axis=2)).mean(axis=(0, 1)); return d[7::8].mean() / np.delete(d, np.arange(7, W - 1, 8)).mean()
    off = luma(go("deblock-off", low, "--codec", "prores422hq")[0]); on = luma(go("deblock-on", low, "--codec", "prores422hq", "--deblock")[0]); need(blocks(off) > 3, "素材没有方块"); need(blocks(on) < 1.6, f"方块边界强度 {blocks(off):.1f} → {blocks(on):.1f}"); a, b = np.mean(close(off, truth)), np.mean(close(on, truth)); need(b >= a + 0.4, f"去方块后与干净画面的 PSNR {a:.1f} → {b:.1f}")
    d = clean(ROOT / "deblock-detail.mp4", 12); got = np.mean(close(luma(go("deblock-detail", d, "--codec", "prores422hq", "--deblock")[0]), luma(d))); need(got >= 36, f"去方块损伤了干净素材：{got:.1f} dB")


@case("deband")
def _():
    s = ROOT / "bands.mp4"; ff("-f", "lavfi", "-i", f"color=black:s={W}x{H}:r=24:d=1,format=yuv420p,geq=lum='60+floor(X/20)*2':cb=128:cr=128", "-c:v", "libx264", "-crf", "3", s)
    def run_length(a): return np.mean([max(len(r) for r in np.split(line, np.flatnonzero(np.diff(line)) + 1)) for line in a[len(a) // 2][20:160:10]])
    off, on = (luma(go(f"deband-{n}", s, "--codec", "prores422hq", *o)[0]) for n, o in (("off", ()), ("on", ("--deband",)))); need(run_length(off) >= 16, "素材没有色带"); need(run_length(on) <= run_length(off) * 0.7, f"同一亮度最长连续 {run_length(off):.0f} → {run_length(on):.0f} 像素"); ideal = 59 + np.arange(W) / 10; rough = lambda a: np.abs(a.mean(axis=(0, 1)) - a.mean(axis=(0, 1)).mean() - ideal + ideal.mean())[20:-20].mean(); need(rough(on) < rough(off), f"与平滑渐变的平均差 {rough(off):.2f} → {rough(on):.2f}")


@case("chunk-seam")
def _():
    """A filter that remembers earlier pictures must not start afresh in the next chunk. ProRes, so that a new encoder start does not show."""
    s = clean(ROOT / "seam.mp4", 1300, (160, 96)); n = noisy(s, ROOT / "seam-noisy.mp4", 12); truth = luma(s, (160, 96))
    for level in ("light", "medium", "strong"):
        t = Watched(f"seam-{level}"); got = close(luma(go(f"seam-{level}", n, "--codec", "prores422hq", "--denoise", level, tools=t)[0], (160, 96)), truth); starts = [float(c[c.index("-ss") + 1]) if "-ss" in c else 0 for c in t.said()]; need(len(starts) == 3 and 10 <= starts[1] < 25 and 35 <= starts[2] < 50, f"{level}：后面的分段从 {starts} 秒开始解码，应从分段前几秒开始，不能从头再来"); need(len(got) == 1300, f"{len(got)} 帧")
        for at in (600, 1200): around = np.median(got[at - 40:at] + got[at + 20:at + 40]); worst = min(got[at:at + 4]); need(worst >= around - 0.6, f"{level}：分段处第 {at + 1} 帧起的 PSNR {worst:.1f}，附近是 {around:.1f}")


@case("cleanup-combined")
def _():
    s = noisy(clean(ROOT / "mix-clean.mp4", 48), ROOT / "mix.mp4", 16); options = ("--denoise", "medium", "--deblock", "--deband")
    o, _ = go("mix-range", s, *options, "--start", "0.5", "--end", "1.5"); frames_ok(o, 24); turned = ROOT / "mix-turned.mp4"; ff("-display_rotation", "90", "-i", s, "-c", "copy", turned); o, _ = go("mix-turned", turned, *options); v = streams(o, "video")[0]; need((v["width"], v["height"]) == (H * 2, W * 2), f"竖拍尺寸 {v['width']}x{v['height']}"); frames_ok(o, 48)
    fields = ROOT / "mix-fields.mkv"; ff("-f", "lavfi", "-i", f"testsrc2=s={W}x{H}:r=50:d=1", "-vf", "noise=alls=10:allf=t,interlace", "-c:v", "libx264", "-flags", "+ildct+ilme", fields); a, _ = go("mix-fields", fields, *options); b, _ = go("mix-fields-off", fields); need(len(packets(a, "v:0")) == len(packets(b, "v:0")), "隔行素材的帧数变了")
    vfr = ROOT / "mix-vfr.mkv"; ff("-i", s, "-vf", "select='not(eq(mod(n,7),3))'", "-fps_mode", "vfr", "-c:v", "libx264", vfr); a, _ = go("mix-vfr", vfr, *options); b, _ = go("mix-vfr-off", vfr); need([p[0] for p in packets(a, "v:0")] == [p[0] for p in packets(b, "v:0")], "可变帧率素材的时间线变了")
    hdr = ROOT / "mix-hdr.mp4"; ff("-i", s, "-pix_fmt", "yuv420p10le", "-c:v", "libx265", "-x265-params", "log-level=none:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", hdr); a, _ = go("mix-hdr", hdr, *options); b, _ = go("mix-hdr-off", hdr); v = streams(a, "video")[0]; need((v.get("color_transfer"), v.get("color_primaries")) == ("bt709", "bt709"), "HDR 没有转成 SDR"); shift = abs(luma(a).mean() - luma(b).mean()); need(shift < 1.5, f"清理后整体亮度变了 {shift:.1f}")
    o, _ = go("mix-interpolate", s, *options, "--interpolation-engine", "system", "--fps-factor", "2", command=("interpolate",), real=True); frames_ok(o, 96, 48)


@case("resume-signature")
def _():
    """Finished parts are used again only with the same cleaning."""
    s = clean(ROOT / "sign.mp4", 1300, (160, 96)); t = Tools("sign"); out = ROOT / "sign"; interrupt(t, out, s, UPSCALE, 2, signal.SIGKILL, "--resume", "--denoise", "light"); finish(start(t, out, s, UPSCALE, "--resume", "--denoise", "medium")); need(sum(t.seen()) == 1300, f"换了降噪强度仍沿用旧的分段：{t.seen()}")
    t = Tools("sign-same"); out = ROOT / "sign-same"; interrupt(t, out, s, UPSCALE, 2, signal.SIGKILL, "--resume", "--denoise", "light"); finish(start(t, out, s, UPSCALE, "--resume", "--denoise", "light")); need(sum(t.seen()) == 700, f"同样的设置应只做剩下的 700 帧：{t.seen()}")


@case("refused")
def _():
    s = clean(ROOT / "refused.mp4", 12); png = ROOT / "refused.png"
    for name, options, command, words in (("level", ("--denoise", "heavy"), UPSCALE, ("--denoise",)), ("rife", ("--dedupe", "--fps-factor", "2", "--interpolation-engine", "rife"), ("interpolate",), ("系统",)), ("upscale", ("--dedupe",), UPSCALE, ("--dedupe",)), ("image", ("--denoise", "light"), ("image",), ("--denoise",))):
        _, log = go(f"refused-{name}", png if name == "image" else s, *options, command=command, fails=True); need(all(w in log for w in words), f"{name}：没有说明原因：{log[-200:]}")


def boxes(path, at, frames, size=(320, 128), background="100+X*0.2", box=32, codec=("-crf", "14")):
    """A bright box whose left edge in picture N is given by `at`, an FFmpeg expression."""
    w, h = size; ff("-f", "lavfi", "-i", f"color=black:s={w}x{h}:r=24,format=gray,geq=lum='if(between(X-({at}),0,{box - 1})*between(Y,40,87),215,{background})',format=yuv420p", "-f", "lavfi", "-i", f"sine=440:sample_rate=48000:duration={frames / 24}", "-frames:v", frames, "-c:v", "libx264", *codec, "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-c:a", "aac", path); return path
def places(path):
    row = luma(path, (320, 128), "gray", )[:, 60:68].mean(axis=1); out = []
    for i, line in enumerate(row): hit = np.flatnonzero(line > 185); need(len(hit), f"第 {i + 1} 帧没有方块"); out.append((hit[0] + hit[-1]) / 2 - 15.5)
    return np.array(out)
def steady(keys, total):
    """Where the box belongs in every doubled picture when it moves evenly from one key picture to the next."""
    frames = np.arange(total) / 2; return np.interp(frames, [k for k, _ in keys], [p for _, p in keys])
def smooth(name, path, keys, total, allowed=2.5, skip=()):
    got = places(path); need(len(got) == total, f"{name}：{len(got)} 帧，应为 {total}"); off = np.abs(got - steady(keys, total)); off[list(skip)] = 0; need(off.max() <= allowed, f"{name}：第 {off.argmax() + 1} 帧偏离匀速运动 {off.max():.1f} 像素"); return got
def same(name, a, b, least=40): got = close(luma(a, (320, 128)), luma(b, (320, 128))); need(len(got) == len(packets(a, "v:0")) and min(got) >= least, f"{name}：第 {int(np.argmin(got)) + 1} 帧与不开时不同，PSNR {min(got):.1f}")


@case("dedupe-motion")
def _():
    """On twos, threes and mixed: even motion, unchanged length and sound."""
    order = [0, 2, 4, 7, 10, 12, 15, 16, 17, 19, 22, 24, 27, 29, 32]; mixed = "+".join(f"8*gte(N,{k})" for k in order[1:])
    for name, at, keys, frames in (("twos", "8+8*floor(N/2)", [(2 * k, 8 + 8 * k) for k in range(24)], 48), ("threes", "8+12*floor(N/3)", [(3 * k, 8 + 12 * k) for k in range(16)], 48), ("mixed", f"8+{mixed}", [(k, 8 + 8 * i) for i, k in enumerate(order)], 35)):
        s = boxes(ROOT / f"{name}.mp4", at, frames); held = 2 * (frames - keys[-1][0]); o, log = go(name, s, *SYSTEM, "--dedupe", command=("interpolate",), real=True); frames_ok(o, frames * 2, 48); smooth(name, o, keys, frames * 2); need(re.search(r"重复.*\d+ ?%|\d+ ?%.*重复", log), f"{name}：日志没有说明合并了多少"); need(abs(float(streams(o, "audio")[0]["duration"]) - frames / 24) < 0.1, "声音长度变了")
        if name == "twos": plain, _ = go("twos-off", s, *SYSTEM, command=("interpolate",), real=True); uneven = np.abs(places(plain) - steady(keys, frames * 2)).max(); need(uneven > 3, "对照组本来就是匀速的，测不出效果")


@case("dedupe-rate")
def _():
    """24 to 60 pictures a second, where a key picture does not always fall on an output picture; pairs and mixed runs."""
    order = [0, 2, 4, 7, 10, 12, 15, 16, 17, 19, 22, 24, 27, 29, 32]; mixed = "+".join(f"8*gte(N,{k})" for k in order[1:])
    for name, at, keys, frames in (("rate-twos", "8+8*floor(N/2)", [(2 * k, 8 + 8 * k) for k in range(24)], 48), ("rate-mixed", f"8+{mixed}", [(k, 8 + 8 * i) for i, k in enumerate(order)], 36)):
        s = boxes(ROOT / f"{name}.mp4", at, frames); total = frames * 5 // 2; o, _ = go(name, s, "--interpolation-engine", "system", "--target-fps", "60", "--dedupe", command=("interpolate",), real=True); frames_ok(o, total, 60); got = places(o); off = np.abs(got - np.interp(np.arange(total) * 0.4, [k for k, _ in keys], [p for _, p in keys])); need(off.max() <= 2.5, f"{name}：第 {off.argmax() + 1} 帧偏离匀速运动 {off.max():.1f} 像素")


@case("dedupe-hold")
def _():
    """A real pause stays a pause; a cut is never blended."""
    s = boxes(ROOT / "hold.mp4", "if(lt(N,12),8+8*floor(N/2),if(lt(N,32),48,48+8*floor((N-30)/2)))", 48); o, _ = go("hold", s, *SYSTEM, "--dedupe", command=("interpolate",), real=True); frames_ok(o, 96, 48); got = places(o); need(np.abs(got[22:54] - 48).max() <= 1, f"停顿期间方块在动：{got[20:64:4]}")
    a, b = boxes(ROOT / "cut-a.mp4", "8+8*floor(N/2)", 24), boxes(ROOT / "cut-b.mp4", "250-8*floor(N/2)", 24, background="250-X*0.1"); s = ROOT / "cut.mp4"; ff("-i", a, "-i", b, "-lavfi", "[0:v][1:v]concat=n=2", "-c:v", "libx264", "-crf", "12", s); o, _ = go("cut", s, *SYSTEM, "--dedupe", command=("interpolate",), real=True); frames_ok(o, 96, 48); level = luma(o, (320, 128))[:, 4:30].mean(axis=(1, 2)); low, high = level[4], level[-4]; mixed = [i + 1 for i, v in enumerate(level) if min(abs(v - low), abs(v - high)) > 4]; need(high - low > 15, "切镜素材两边一样亮"); need(not mixed, f"切镜处混合了两个镜头：第 {mixed} 帧")


@case("dedupe-not-fooled")
def _():
    """Slow pans, slow fades and a small moving mouth are not repeats: the result is the same as without the option."""
    pan = ROOT / "pan.mp4"; still = ROOT / "pan.png"; ff("-f", "lavfi", "-i", "mandelbrot=s=2720x1024:start_x=-0.7436:start_y=0.1318:start_scale=0.06:end_scale=0.06:rate=1", "-frames:v", "1", still); ff("-loop", "1", "-framerate", "24", "-i", still, "-vf", "crop=2560:1024:x='2*n':y=0,scale=320:128:flags=area,format=yuv420p", "-frames:v", "48", "-c:v", "libx264", "-crf", "20", pan)
    fade = ROOT / "fade.mp4"; ff("-f", "lavfi", "-i", "testsrc=s=320x128:r=24:d=4,trim=end_frame=1,loop=95:1,setpts=N/24/TB,fade=t=in:st=0:d=4,format=yuv420p", "-frames:v", "96", "-c:v", "libx264", "-crf", "18", fade)
    mouth = ROOT / "mouth.mp4"; ff("-f", "lavfi", "-i", "color=black:s=320x128:r=24,format=gray,geq=lum='if(between(X,150,165)*between(Y,60,60+2+4*(1+sin(N*1.3))),40,120+40*sin(X/20)*cos(Y/15))',format=yuv420p", "-frames:v", "48", "-c:v", "libx264", "-crf", "20", mouth)
    quick = ROOT / "quick.mp4"; ff("-loop", "1", "-framerate", "24", "-i", still, "-vf", "crop=1280:512:x='24*n':y=200,scale=320:128:flags=area,format=yuv420p", "-frames:v", "48", "-c:v", "libx264", "-crf", "14", quick)
    for name, s in (("pan", pan), ("quick", quick)): new, _ = go(f"plain-{name}", s, *SYSTEM, "--codec", "prores422hq", command=("interpolate",), real=True); old, _ = go(f"plain-{name}-old", s, *SYSTEM, "--codec", "prores422hq", command=("interpolate",), real=True, cli=args.baseline); same(f"{name}（不去重复帧，与旧版比）", new, old, 45)
    for name, s in (("pan", pan), ("fade", fade), ("mouth", mouth)): on, _ = go(f"fooled-{name}", s, *SYSTEM, "--dedupe", command=("interpolate",), real=True); off, _ = go(f"fooled-{name}-off", s, *SYSTEM, command=("interpolate",), real=True); same(name, on, off)


@case("dedupe-seam")
def _():
    """Pairs that lie across a chunk boundary, or end right before it, low-rate encoding, and a processed range."""
    period = 50; frames = 1300; place = lambda n, first: 20 + 8 * abs(((n + first) // 2) % period - period // 2)
    for name, first in (("across", 1), ("before", 0)):  # pictures 599 and 600 are a pair, or 598 and 599
        s = boxes(ROOT / f"{name}.mp4", f"20+8*abs(mod(floor((N+{first})/2),{period})-{period // 2})", frames); o, _ = go(name, s, *SYSTEM, "--dedupe", command=("interpolate",), real=True); frames_ok(o, frames * 2, 48)
        keys = [(n, place(n, first)) for n in range(frames) if n == 0 or (n + first) % 2 == 0]; off = np.abs(places(o) - steady(keys, frames * 2)); near = [i for i in range(len(off)) if abs(i % 1200) <= 8 or i % 1200 >= 1192]; bad = [i + 1 for i in near if off[i] > 2.5]; need(not bad, f"{name}：接缝附近第 {bad} 帧偏离匀速运动 {off.max():.1f} 像素"); need(np.mean(off > 2.5) <= 0.03, f"{name}：{np.mean(off > 2.5):.0%} 的画面不匀速")
    s = boxes(ROOT / "lowrate.mp4", f"20+8*abs(mod(floor(N/2),{period})-{period // 2})", 480, codec=("-crf", "23")); o, _ = go("lowrate", s, *SYSTEM, "--dedupe", command=("interpolate",), real=True); off = np.abs(places(o) - steady([(n, place(n, 0)) for n in range(0, 480, 2)], 960)); need(np.mean(off > 2.5) <= 0.1, f"普通码率下 {np.mean(off > 2.5):.0%} 的画面不匀速")
    o, _ = go("range", ROOT / "across.mp4", *SYSTEM, "--dedupe", "--start", "2", "--end", "4", command=("interpolate",), real=True); frames_ok(o, 96, 48); keys = [(0, place(48, 1))] + [(n - 48, place(n, 1)) for n in range(49, 96, 2)]; smooth("range", o, keys, 96, skip=(0, 1, 94, 95))


@case("dedupe-resume")
def _():
    """Killed after the first part, whose border lies inside a pair: going on gives the same even motion."""
    import fcntl
    frames = 1300; place = lambda n: 20 + 8 * abs((n // 2) % 50 - 25); s = boxes(ROOT / "again.mp4", "20+8*abs(mod(floor(N/2),50)-25)", frames); out = ROOT / "again-out"; out.mkdir(); command = ["/usr/bin/nice", "-n", "10", args.cli, "interpolate", str(s), "--output", str(out), *SYSTEM, "--dedupe", "--resume"]
    with open("/tmp/jgv-gpu.lock", "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX); p = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=ENV, start_new_session=True); limit = time.time() + 90
        while p.poll() is None and time.time() < limit and not list(out.rglob("context_00000.png")): time.sleep(0.02)
        time.sleep(1); need(p.poll() is None, "没有在处理途中停下"); os.killpg(p.pid, signal.SIGKILL); p.wait(); subprocess.run(["pkill", "-9", "-f", str(out)]); r = subprocess.run(command, capture_output=True, text=True, env=ENV)
    need(r.returncode == 0 and "接着" in r.stdout + r.stderr, "没有接着做：" + (r.stdout + r.stderr)[-300:]); o = next(x for x in out.iterdir() if not x.name.startswith(".")); frames_ok(o, frames * 2, 48)
    off = np.abs(places(o) - steady([(n, place(n)) for n in range(0, frames, 2)], frames * 2)); near = [i + 1 for i in range(len(off)) if (i % 1200 <= 8 or i % 1200 >= 1192) and off[i] > 2.5]; need(not near, f"接缝附近第 {near} 帧偏离匀速运动"); need(np.mean(off > 2.5) <= 0.03, "继续后画面不匀速")


@case("dedupe-still")
def _():
    """A long still passage fills whole chunks: nothing to merge there, and no failure."""
    s = boxes(ROOT / "still.mp4", "8+8*min(floor(N/2),100/8)", 1300); o, _ = go("still", s, *SYSTEM, "--dedupe", command=("interpolate",), real=True); frames_ok(o, 2600, 48); got = places(o); need(np.abs(got[60:] - got[-1]).max() <= 1, "静止的画面在动")


exec(compile("chosen = args.only" + runner, "video-container-test.py", "exec"))
