#!/usr/bin/env python3
"""End-to-end acceptance of system interpolation without pictures on disk, and of keeping HDR.

The yardstick is the program before this change (--baseline): same frames, same times, same
pictures, less time. HDR results are compared with their source.
  video-direct-test.py <release jgv-cli outside an app bundle> <Resources dir> --baseline <older jgv-cli> [--only a,b] [--keep]
"""
import array, re, signal, statistics, struct, time
from pathlib import Path
base = next(p for p in (Path(__file__).with_name("video-container-test.py"), Path("scripts/video-container-test.py")) if p.exists()).read_text()
exec(compile(base.split('@case("srt-plain")')[0], "video-container-test.py", "exec")); args.baseline = args.baseline or args.resources + "/jgv-cli"
SYSTEM = ("--interpolation-engine", "system"); TAGS = ("color_primaries", "color_transfer", "color_space", "color_range"); W, H = 320, 128
MASTER = "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50):max-cll=1000,400"
LOCK = ["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock", "/usr/bin/nice", "-n", "10"]
MASTERS = "prores422hq" in subprocess.run([args.baseline, "--help"], capture_output=True, text=True).stdout.lower()


def go(name, source, *options, command="interpolate", cli=None, fails=False, env=None, wrap=()):
    out = ROOT / f"{name}-out"; out.mkdir()
    result = subprocess.run([*LOCK, *wrap, cli or args.cli, command, str(source), "--output", str(out), *options], capture_output=True, text=True, errors="replace", env=env or ENV); log = result.stdout + result.stderr
    files = [f for f in out.iterdir() if not f.name.startswith(".")]
    if fails: need(result.returncode != 0 and not files and "提取画面" not in log, "应在开始处理前拒绝：" + log[-300:]); return None, log
    need(result.returncode == 0, "处理失败：" + " / ".join(log.strip().splitlines()[-3:])[-500:]); need(len(files) == 1, f"应有一个成品，实际 {files}"); return files[0], log


def clip(path, seconds=2, fps=24, size=f"{W}x{H}", extra=(), video="testsrc2"):
    ff("-f", "lavfi", "-i", f"{video}=size={size}:rate={fps}:duration={seconds}", "-f", "lavfi", "-i", f"sine=440:sample_rate=48000:duration={seconds}", *extra, "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "8", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-c:a", "aac", path); return path
def moving(path, transfer=None, frames=24, luma=None, full=False, master=False, extra=(), primaries="bt2020", matrix="bt2020nc"):
    """A bright box moves eight pixels per picture over a slope that needs ten bits."""
    luma = luma or "if(between(X-8*N-16,0,31)*between(Y,40,87),800,100+X*1.3+Y*0.3)"; color = f"geq=lum='{luma}':cb='480+X*0.2':cr='540-Y*0.3'"
    sound = ("-f", "lavfi", "-i", f"sine=440:sample_rate=48000:duration={frames / 24}")
    if transfer is None: ff("-f", "lavfi", "-i", f"color=black:s={W}x{H}:r=24,format=yuv420p10le,{color},format=yuv420p", *sound, "-frames:v", frames, *extra, "-c:v", "libx264", "-crf", "6", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-c:a", "aac", path)
    else: ff("-f", "lavfi", "-i", f"color=black:s={W}x{H}:r=24,format=yuv420p10le,{color}", *sound, "-frames:v", frames, *extra, "-c:v", "libx265", "-tag:v", "hvc1", "-crf", "4", "-preset", "fast", "-color_range", "pc" if full else "tv", "-colorspace", matrix, "-color_primaries", primaries, "-color_trc", transfer, "-x265-params", f"log-level=none:colorprim={primaries}:transfer={transfer}:colormatrix={matrix}:range={'full' if full else 'limited'}" + (":" + MASTER if master else ""), "-c:a", "aac", path)
    return path


def main(path): return next(s for s in streams(path, "video") if not s["disposition"]["attached_pic"])
def tags(path):
    """BT.2020 and BT.709 name the same SDR curve; VideoToolbox writes the older name for both."""
    v = main(path); return [{"bt2020-10": "bt709"}.get(v.get(t), v.get(t)) or ("tv" if t == "color_range" else None) for t in TAGS]
def raw(path, layout, filters=""): return subprocess.run([FFMPEG, "-v", "error", "-i", str(path), "-map", "0:v:0", *(["-vf", filters] if filters else []), "-fps_mode", "passthrough", "-pix_fmt", layout, "-f", "rawvideo", "-"], capture_output=True).stdout
def psnr(a, b, pick="", plane="psnr_y"):
    """Worst luma difference between two files, picture by picture; `pick` chooses pictures of b."""
    log = ROOT / f"psnr-{time.time_ns()}.txt"; same = "scale=out_range=tv:flags=accurate_rnd,format=yuv420p10le,settb=1/24,setpts=N"
    r = subprocess.run([FFMPEG, "-v", "error", "-i", str(a), "-i", str(b), "-lavfi", f"[0:v:0]{same}[x];[1:v:0]{pick}{same}[y];[x][y]psnr=stats_file={log}", "-f", "null", "-"], capture_output=True, text=True); need(r.returncode == 0, r.stderr[-300:])
    values = [float(l.split(plane + ":")[1].split()[0]) for l in log.read_text().splitlines()]; need(values, "没有可比较的画面"); return min(values), values.index(min(values)) + 1, len(values)
def times(path): t = [p[0] for p in packets(path, "v:0")]; return [x - t[0] for x in t]
KEEP = ("--hdr", "keep")  # the only way to the direct path; other jobs go the old way
def equal_job(name, source, *options, least=None, keep=KEEP):
    """The direct path and the old one through picture files: same count, times, sound and pictures."""
    codec = ("--codec", "prores422hq"); least = least or 45
    new, _ = go(name, source, *SYSTEM, *codec, *options, *keep); old, _ = go(name + "-old", source, *SYSTEM, *codec, *options, cli=args.baseline); a, b = times(new), times(old)
    need(len(a) == len(b), f"{name}：旧流程 {len(b)} 帧，直连 {len(a)} 帧"); need(max(abs(x - y) for x, y in zip(a, b)) < 0.0011, f"{name}：时间线不同"); worst, at, _ = psnr(old, new); need(worst >= least, f"{name}：第 {at} 帧与旧流程不同，PSNR {worst:.1f}，至少应为 {least}")
    def heard(p): return subprocess.run([FFMPEG, "-v", "error", "-i", str(p), "-map", "0:a?", "-vn", "-f", "md5", "-"], capture_output=True, text=True).stdout
    need(heard(new) == heard(old), f"{name}：声音不同"); need(tags(new) == tags(old), f"{name}：颜色标记 {tags(new)}，旧流程 {tags(old)}"); return new


@case("same-pictures")
def _():
    s = clip(ROOT / "same.mp4"); ntsc = clip(ROOT / "ntsc.mp4", fps="24000/1001"); equal_job("double", s, "--fps-factor", "2"); equal_job("four", s, "--fps-factor", "4"); equal_job("sixty", ntsc, "--target-fps", "60"); equal_job("slow", s, "--slow-motion", "4"); equal_job("range", s, "--fps-factor", "2", "--start", "0.5", "--end", "1.4")
    cuts = ROOT / "cuts.mp4"; ff("-f", "lavfi", "-i", f"testsrc2=s={W}x{H}:r=24:d=0.7", "-f", "lavfi", "-i", f"mandelbrot=s={W}x{H}:r=24,trim=duration=0.7,setpts=PTS-STARTPTS", "-f", "lavfi", "-i", f"smptebars=s={W}x{H}:r=24:d=0.7", "-lavfi", "[0:v]format=yuv420p,setsar=1[a];[1:v]format=yuv420p,setsar=1[b];[2:v]format=yuv420p,setsar=1[c];[a][b][c]concat=n=3", "-c:v", "libx264", "-crf", "8", cuts); equal_job("cuts", cuts, "--fps-factor", "2")


@case("shapes")
def _():
    s = clip(ROOT / "shape.mp4", 1); turned = ROOT / "turned.mp4"; ff("-display_rotation", "90", "-i", s, "-c", "copy", turned); new = equal_job("turned", turned, "--fps-factor", "2"); need((main(new)["width"], main(new)["height"]) == (H, W), "竖拍方向不对")
    equal_job("sar", clip(ROOT / "sar.mp4", 1, extra=("-vf", "setsar=4/3")), "--fps-factor", "2"); equal_job("odd", clip(ROOT / "odd.mkv", 1, size="318x130"), "--fps-factor", "2")
    vfr = ROOT / "vfr.mkv"; ff("-i", s, "-vf", "select='not(eq(mod(n,7),3))'", "-fps_mode", "vfr", "-c:v", "libx264", "-crf", "8", "-c:a", "copy", vfr); equal_job("vfr", vfr, "--fps-factor", "2")
    fields = ROOT / "fields.mkv"; ff("-f", "lavfi", "-i", f"testsrc2=s={W}x{H}:r=50:d=1", "-vf", "interlace", "-c:v", "libx264", "-flags", "+ildct+ilme", "-crf", "8", fields); equal_job("fields", fields, "--fps-factor", "2")


def middles(path, name):
    """Where the box is in every picture: the new ones lie halfway, which a copy of a neighbour does not."""
    data = array.array("H", raw(path, "gray10le", f"crop={W}:16:0:56,scale=out_range=tv")); size = W * 16; at = []
    for n in range(len(data) // size): row = data[n * size + 8 * W:n * size + 9 * W]; hit = [x for x, v in enumerate(row) if v > 620]; need(hit, f"{name}：第 {n + 1} 帧没有方块"); at.append((hit[0] + hit[-1]) / 2)
    off = max(abs(at[i] - (at[i - 1] + at[i + 1]) / 2) for i in range(1, len(at) - 1, 2)); need(off <= 2, f"{name}：插出来的画面偏离中点 {off:.1f} 像素（照抄相邻画面是 4）"); need(all(6 <= b - a <= 10 for a, b in zip(at[::2], at[2::2])), f"{name}：原画面的位置变了 {at[:8]}")


@case("between")
def _():
    o, _ = go("between", moving(ROOT / "between.mp4"), *SYSTEM, "--fps-factor", "2", "--codec", "hevc"); need(len(times(o)) == 48, f"{len(times(o))} 帧"); middles(o, "SDR")
    for transfer in ("arib-std-b67", "smpte2084"): o, _ = go(f"between-{transfer}", moving(ROOT / f"between-{transfer}.mp4", transfer), *SYSTEM, "--fps-factor", "2", "--hdr", "keep"); middles(o, transfer)


@case("no-images")
def _():
    """No picture file at any time, and only a few pictures in memory at 4K."""
    s = clip(ROOT / "big.mp4", 1, size="3840x2160"); out = ROOT / "big-out"; out.mkdir(); report = ROOT / "big-memory.txt"; seen = set()
    p = subprocess.Popen([*LOCK, "/usr/bin/time", "-l", "-o", str(report), args.cli, "interpolate", str(s), "--output", str(out), *SYSTEM, *KEEP, "--fps-factor", "2"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=ENV)
    while p.poll() is None: seen |= {f.suffix for f in out.rglob("*") if f.suffix.lower() in (".png", ".tif", ".tiff", ".jpg", ".bmp", ".raw", ".yuv")}; time.sleep(0.02)
    need(p.returncode == 0, "4K 补帧失败"); need(not seen, f"处理时写了图片文件：{seen}"); peak = int(re.search(r"(\d+)\s+maximum resident set size", report.read_text())[1]) / 2**30; need(peak < 2.0, f"4K 峰值内存 {peak:.2f} GB")


@case("speed")
def _():
    """Only the picture files are saved: the engine itself takes most of the time either way."""
    s = clip(ROOT / "speed.mp4", 3, size="1920x1080"); spent = {"new": [], "old": []}
    for i, who in enumerate(("new", "old", "new", "old", "new")):
        with open(ROOT / f"speed-{i}.txt", "w") as f: go(f"speed-{i}", s, *SYSTEM, "--fps-factor", "2", "--codec", "prores422hq", *(KEEP if who == "new" else ()), cli=args.cli if who == "new" else args.baseline, wrap=("/usr/bin/time", "-p", "-o", f.name))
        spent[who].append(float(Path(f.name).read_text().split()[1]))
    new, old = statistics.median(spent["new"]), min(spent["old"]); print(f"速度：旧 {spent['old']}，新 {spent['new']} 秒"); need(new <= old * 0.85, f"1080p 三秒：旧流程 {old:.1f} 秒，直连 {new:.1f} 秒，应至少快 15%")


def kept(name, source, *options, codec="hevc10", least=38, frames=48, fps=48, pick="select='not(mod(n,2))',", log_has=("HDR",)):
    o, log = go(name, source, *SYSTEM, "--hdr", "keep", *options); v = main(o); need(tags(o) == tags(source), f"{name}：标记应为 {tags(source)}，实际 {tags(o)}")
    wanted = {"hevc10": ("hevc", "yuv420p10le"), "prores": ("prores", "yuv422p10le")}[codec]; need((v["codec_name"], v["pix_fmt"]) == wanted, f"{name}：编码 {v['codec_name']} {v['pix_fmt']}"); frames_ok(o, frames, fps); need(all(x in log for x in log_has), f"{name}：日志没有说明 {log_has}")
    if pick is not None: worst, at, _ = psnr(source, o, pick); need(worst >= least, f"{name}：原画面第 {at} 帧变了，PSNR {worst:.1f}"); worst, at, _ = psnr(source, o, pick, "psnr_u"); need(worst >= least, f"{name}：第 {at} 帧的颜色变了，PSNR {worst:.1f}")
    return o, log
def light(path):
    found = json.dumps(probe(path, "-show_streams", "-select_streams", "v:0", "-show_frames", "-read_intervals", "%+#1")); return "Mastering display metadata" in found, re.search(r'"max_content": (\d+)', found) and re.search(r'"max_content": (\d+)', found)[1], re.search(r'"max_average": (\d+)', found) and re.search(r'"max_average": (\d+)', found)[1]


@case("hdr-kept")
def _():
    hlg = moving(ROOT / "hlg.mov", "arib-std-b67"); pq = moving(ROOT / "pq.mp4", "smpte2084", master=True); need(light(pq) == (True, "1000", "400"), "素材没有母带信息")
    kept("hlg", hlg, "--fps-factor", "2", log_has=("HDR", "HLG", "10")); o, _ = kept("pq", pq, "--fps-factor", "2", log_has=("HDR", "PQ")); need(light(o) == (True, "1000", "400"), f"HDR10 的母带信息：{light(o)}"); o, _ = kept("pq-mkv", pq, "--fps-factor", "2", "--container", "mkv"); need(light(o) == (True, "1000", "400"), f"MKV 里的母带信息：{light(o)}")
    kept("hlg-prores", hlg, "--fps-factor", "2", "--codec", "prores422hq", codec="prores", least=44); o, log = kept("pq-prores", pq, "--fps-factor", "2", "--codec", "prores422hq", codec="prores", least=44); need(light(o)[0] or "母带" in log, "ProRes 丢了母带信息却没有说明")
    kept("hlg-mkv", hlg, "--fps-factor", "2", "--container", "mkv")
    full = moving(ROOT / "full.mp4", "arib-std-b67", full=True); need(tags(full)[3] == "pc", "素材不是全范围"); kept("full", full, "--fps-factor", "2"); o, _ = go("full-prores", full, *SYSTEM, *KEEP, "--fps-factor", "2", "--codec", "prores422hq"); need(tags(o) == tags(full)[:3] + ["tv"], f"全范围转 ProRes：标记 {tags(o)}"); worst, at, _ = psnr(full, o, "select='not(mod(n,2))',"); need(worst >= 40, f"全范围转 ProRes：第 {at} 帧变了，PSNR {worst:.1f}"); wide = moving(ROOT / "wide.mp4", "bt2020-10"); kept("wide", wide, "--fps-factor", "2", "--codec", "hevc10", log_has=()); p3 = moving(ROOT / "p3.mp4", "bt709", primaries="smpte432", matrix="bt709"); kept("p3", p3, "--fps-factor", "2", "--codec", "hevc10", log_has=())
    data = array.array("H", raw(ROOT / "hlg-out" / next(f.name for f in (ROOT / "hlg-out").iterdir()), "gray10le")); fine = sum(v % 4 != 0 for v in data) / len(data); need(fine > 0.5, f"只有 {fine:.0%} 的亮度值用到 10 位")


@case("hdr-combined")
def _():
    s = moving(ROOT / "combo.mp4", "arib-std-b67", 48, luma="if(between(X-4*N-16,0,31)*between(Y,40,87),800,100+X*1.3+Y*0.3)")
    kept("combo-sixty", s, "--target-fps", "60", frames=120, fps=60, pick=None); kept("combo-slow", s, "--slow-motion", "2", frames=96, fps=24); kept("combo-range", s, "--fps-factor", "2", "--start", "0.5", "--end", "1.5", pick=None)
    turned = ROOT / "combo-turned.mp4"; ff("-display_rotation", "90", "-i", s, "-c", "copy", turned); o, _ = kept("combo-turned", turned, "--fps-factor", "2", frames=96, pick=None); need((main(o)["width"], main(o)["height"]) == (H, W), "竖拍方向不对")


def dolby(source, path, profile, compatible):
    """Adds a Dolby Vision configuration to the video entry of an MP4 whose moov is at the end."""
    data = bytearray(source.read_bytes()); record = bytes([1, 0]) + ((profile << 9) | (4 << 3) | 0b101).to_bytes(2, "big") + bytes([compatible << 4]) + bytes(19); box = struct.pack(">I", 32) + (b"dvvC" if profile > 7 else b"dvcC") + record
    def walk(start, end, names):
        while start < end:
            size, kind = struct.unpack(">I4s", data[start:start + 8])
            if kind == names[0]:
                if kind == b"trak" and b"vide" not in data[start:start + size]: start += size; continue
                here = start + 8 + (8 if kind == b"stsd" else 0); return [start] + (walk(here, start + size, names[1:]) if len(names) > 1 else [])
            start += size
        raise Failure(f"素材里没有 {names[0]}")
    need(data.rfind(b"moov") > data.find(b"mdat"), "素材的 moov 不在最后"); found = walk(0, len(data), [b"moov", b"trak", b"mdia", b"minf", b"stbl", b"stsd", b"hvc1"]); end = found[-1] + struct.unpack(">I", data[found[-1]:found[-1] + 4])[0]
    for at in found: data[at:at + 4] = struct.pack(">I", struct.unpack(">I", data[at:at + 4])[0] + 32)
    data[end:end] = box; path.write_bytes(data); need(any(x.get("dv_profile") == profile for x in main(path).get("side_data_list", [])), "素材没有杜比视界标记"); return path


@case("hdr-refused")
def _():
    s = moving(ROOT / "refuse.mp4", "arib-std-b67"); pq = moving(ROOT / "refuse-pq.mp4", "smpte2084"); two = ("--fps-factor", "2", "--hdr", "keep")
    for name, options, command, words in (("h264", (*SYSTEM, *two, "--codec", "h264"), "interpolate", ("HDR", "hevc10")), ("hevc", (*SYSTEM, *two, "--codec", "hevc"), "interpolate", ("HDR", "hevc10")), ("rife", ("--interpolation-engine", "rife", *two), "interpolate", ("HDR", "系统")), ("upscale", ("--hdr", "keep"), "video-upscale", ("HDR",)), ("enhance", (*SYSTEM, *two), "enhance", ("HDR",))):
        _, log = go(f"refuse-{name}", s, *options, command=command, fails=True); need(all(w.lower() in log.lower() for w in words), f"{name}：没有说明怎么改：{log[-200:]}")
    _, log = go("refuse-dv5", dolby(pq, ROOT / "dv5.mp4", 5, 0), *SYSTEM, *two, fails=True); need("杜比视界" in log, "没有说明是杜比视界：" + log[-200:]); _, log = kept("dv84", dolby(s, ROOT / "dv84.mp4", 8, 4), "--fps-factor", "2"); need("杜比视界" in log and "元数据" in log, "没有说明动态元数据不保留")


@case("hdr-default")
def _():
    """Without the new option HDR becomes SDR exactly as before."""
    for transfer in ("arib-std-b67", "smpte2084"): new = equal_job(f"default-{transfer}", moving(ROOT / f"default-{transfer}.mp4", transfer), "--fps-factor", "2", keep=()); need(tags(new)[:3] == ["bt709"] * 3, f"标记 {tags(new)}")


@case("dark-hdr")
def _():
    """Black and very dark HDR pictures of the source are not taken for damage."""
    dark = "if(lt(N,12),64,if(lt(N,36),if(between(X-4*N,0,31),110,70+X*0.02),64))"
    for transfer in ("arib-std-b67", "smpte2084"): kept(f"dark-{transfer}", moving(ROOT / f"dark-{transfer}.mp4", transfer, 48, dark), "--fps-factor", "2", frames=96, least=40)


class Encoder:
    """Resources whose FFmpeg does something else when it is asked to encode pictures from a pipe."""
    def __init__(self, name, instead):
        self.root = ROOT / f"{name}-resources"; (self.root / "tools").mkdir(parents=True); real = Path(args.resources); self.used = ROOT / f"{name}-used"
        for f in real.iterdir():
            if f.name not in ("tools", "jgv-cli"): (self.root / f.name).symlink_to(f)
        for f in (real / "tools").iterdir():
            t = self.root / "tools" / f.name
            if f.name != "ffmpeg": t.symlink_to(f); continue
            t.write_text(f"""#!/bin/sh
for a in "$@"; do case "$p:$a" in -i:-|-i:pipe:*) piped=1;; esac; [ "$a" = rawvideo ] && bare=1; p="$a"; done
if [ "$piped$bare" = 11 ]; then touch "{self.used}"; {instead}; fi
exec "{f}" "$@"
"""); t.chmod(0o755)
        self.env = dict(ENV, JGV_RESOURCES_DIR=str(self.root))
    def alive(self): return subprocess.run(["pgrep", "-f", str(self.root)], capture_output=True, text=True).stdout.split()


@case("encoder-dies")
def _():
    e = Encoder("dies", 'dd bs=65536 count=8 >/dev/null 2>&1; echo "Synthetic encoder failure 4711" >&2; exit 1'); s = clip(ROOT / "dies.mp4", 4, size="640x360"); out = ROOT / "dies-out"; out.mkdir(); began = time.time()
    r = subprocess.run([*LOCK, "/usr/bin/perl", "-e", "alarm 120; exec @ARGV", args.cli, "interpolate", str(s), "--output", str(out), *SYSTEM, *KEEP, "--fps-factor", "2"], capture_output=True, text=True, errors="replace", env=e.env); log = r.stdout + r.stderr; need(e.used.exists(), "编码没有走管道"); need(r.returncode > 0, f"编码器崩溃后返回 {r.returncode}"); need("4711" in log, "没有给出编码器自己的错误：" + log[-300:]); need(not e.alive(), "还有子进程"); need(not list(out.iterdir()), f"留下 {list(out.iterdir())}")


@case("encoder-stalls")
def _():
    """A stalled encoder holds the decoder back, and stopping works at once."""
    import fcntl
    s = clip(ROOT / "stalls.mp4", 6, size="1920x1080")
    for how in (signal.SIGINT, signal.SIGTERM):
        e = Encoder(f"stalls-{how}", "exec sleep 600"); out = ROOT / f"stalls-{how}-out"; out.mkdir()
        with open("/tmp/jgv-gpu.lock", "a") as f, open(ROOT / f"stalls-{how}.log", "w+") as said:
            fcntl.flock(f, fcntl.LOCK_EX); p = subprocess.Popen(["/usr/bin/nice", "-n", "10", args.cli, "interpolate", str(s), "--output", str(out), *SYSTEM, *KEEP, "--fps-factor", "2"], stdout=said, stderr=subprocess.STDOUT, env=e.env, start_new_session=True); limit = time.time() + 60
            while not e.used.exists() and p.poll() is None and time.time() < limit: time.sleep(0.1)
            try:
                need(e.used.exists(), "编码没有走管道"); time.sleep(6); need(p.poll() is None, "编码器还没有结束，任务却停了"); held = int(subprocess.run(["ps", "-o", "rss=", "-p", str(p.pid)], capture_output=True, text=True).stdout or 0) / 2**20; need(held < 1.0, f"编码停住时内存涨到 {held:.2f} GB，没有背压")
                p.send_signal(how); began = time.time(); p.wait(15); need(p.returncode != 0, "取消后不能报告成功"); time.sleep(0.5); need(not e.alive(), "取消后还有子进程"); need(not list(out.iterdir()), f"取消后留下 {list(out.iterdir())}")
            finally: subprocess.run(["pkill", "-9", "-f", str(e.root)]); p.poll() is None and os.killpg(p.pid, signal.SIGKILL)


@case("counts")
def _():
    """Parts whose border falls between two output pictures, and files that promise more pictures than they hold."""
    long = clip(ROOT / "uneven.mp4", 60, fps="24000/1001", size="160x96"); equal_job("uneven", long, "--target-fps", "60", least=40)
    s = ROOT / "promise.mkv"; ff("-f", "lavfi", "-i", f"testsrc2=size={W}x{H}:rate=24:duration=2", "-f", "lavfi", "-i", "sine=440:sample_rate=48000:duration=3.5", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "8", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-c:a", "aac", s); equal_job("promise", s, "--fps-factor", "2")


@case("not-hdr")
def _():
    """With the setting left on, ordinary videos can still be enlarged; cleaning works together with it, removing repeats does not."""
    s = clip(ROOT / "plain.mp4", 1); go("plain-up", s, *KEEP, command="video-upscale"); hlg = moving(ROOT / "clean-hlg.mp4", "arib-std-b67"); kept("clean-hlg", hlg, "--fps-factor", "2", "--denoise", "light", "--deband", least=30)
    _, log = go("keep-dedupe", hlg, *SYSTEM, *KEEP, "--fps-factor", "2", "--dedupe", fails=True); need("重复" in log and "HDR" in log, "没有说明不能同时使用：" + log[-200:])


@case("slow-encoder")
def _():
    """An encoder that needs 25 seconds before it takes the first picture is slow, not broken."""
    e = Encoder("slowly", "sleep 25"); s = clip(ROOT / "slowly.mp4", 1, size="640x360"); o, _ = go("slowly", s, *SYSTEM, *KEEP, "--fps-factor", "2", env=e.env); need(e.used.exists(), "编码没有走管道"); frames_ok(o, 48, 48)


@case("long")
def _():
    """A task of several parts goes the same way: HDR stays HDR, and no part writes pictures."""
    s = moving(ROOT / "long.mp4", "arib-std-b67", 1440, luma="if(between(X-mod(4*N,240)-16,0,31)*between(Y,40,87),800,100+X*1.3+Y*0.3)"); out = ROOT / "long-out"; out.mkdir(); seen = set()
    with (ROOT / "long.log").open("w+") as log:
        p = subprocess.Popen([*LOCK, args.cli, "interpolate", str(s), "--output", str(out), *SYSTEM, "--fps-factor", "2", "--hdr", "keep"], stdout=log, stderr=subprocess.STDOUT, env=ENV)
        while p.poll() is None: seen |= {f.suffix for f in out.rglob("*") if f.suffix.lower() in (".png", ".tif", ".tiff", ".raw", ".yuv")}; time.sleep(0.02)
        log.seek(0)
        need(p.returncode == 0, "处理失败：" + log.read()[-300:])
    need(not seen, f"处理时写了图片文件：{seen}"); o = next(f for f in out.iterdir() if not f.name.startswith(".")); need(tags(o) == tags(s), f"标记 {tags(o)}"); frames_ok(o, 2880, 48)
    worst, at, _ = psnr(s, o, "select='not(mod(n,2))',"); need(worst >= 36, f"原画面第 {at} 帧变了，PSNR {worst:.1f}")


@case("resume")
def _():
    """Killed in the second part: the finished part is kept and the result is the same as in one go."""
    import fcntl
    s = ROOT / "resume.mp4"; ff("-f", "lavfi", "-i", "testsrc2=size=160x96:rate=24:duration=60", "-c:v", "libx264", "-crf", "10", s); options = (*SYSTEM, *KEEP, "--fps-factor", "2", "--codec", "hevc10"); once, _ = go("once", s, *options); out = ROOT / "resume-out"; out.mkdir(); command = ["/usr/bin/nice", "-n", "10", args.cli, "interpolate", str(s), "--output", str(out), *options, "--resume"]
    with open("/tmp/jgv-gpu.lock", "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX); p = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=ENV, start_new_session=True); made = lambda: [x for x in out.rglob("*") if x.suffix in (".mp4", ".mov", ".mkv") and any(y.startswith(".") for y in x.relative_to(out).parts)]
        while len(made()) < 2 and p.poll() is None: time.sleep(0.02)
        need(p.poll() is None, "没有等到第二段就结束了"); time.sleep(0.3); os.killpg(p.pid, signal.SIGKILL); p.wait(); subprocess.run(["pkill", "-9", "-f", str(out)])
        r = subprocess.run(command, capture_output=True, text=True, env=ENV); log = r.stdout + r.stderr
    need(r.returncode == 0 and "接着" in log, "没有接着做：" + log[-300:]); o = next(x for x in out.iterdir() if not x.name.startswith(".")); frames_ok(o, 2880, 48); worst, at, _ = psnr(once, o); need(worst >= 34, f"第 {at} 帧与一次做完的不同，PSNR {worst:.1f}"); need(len(list(out.iterdir())) == 1, "完成后留下了工作目录")


exec(compile("chosen = args.only" + base.split("\nchosen = args.only")[1], "video-container-test.py", "exec"))
