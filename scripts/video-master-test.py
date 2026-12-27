#!/usr/bin/env python3
"""End-to-end acceptance of ProRes, 10-bit HEVC, MOV, cover art and timecode.

  video-master-test.py <release jgv-cli> <Resources dir> [--baseline <v1.10.0 jgv-cli>] [--only a,b] [--keep]
Shares the helpers of video-container-test.py; every job takes the GPU lock itself.
"""
import array, re
from pathlib import Path
base = next(p for p in (Path(__file__).with_name("video-container-test.py"), Path("scripts/video-container-test.py")) if p.exists()).read_text()
exec(compile(base.split('@case("srt-plain")')[0], "video-container-test.py", "exec")); args.baseline = args.baseline or args.resources + "/jgv-cli"
FAST = ("--scale", "2", "--model", "realesr-animevideov3"); TAGS = ("color_space", "color_transfer", "color_primaries", "color_range")


def run(name, source, *options, command="video-upscale", cli=None, fails=False):
    out = ROOT / f"{name}-out"; out.mkdir()
    result = subprocess.run(["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock", "/usr/bin/nice", "-n", "10", cli or args.cli, command, str(source), *(FAST if command != "interpolate" else ()), "--output", str(out), *options], capture_output=True, text=True, errors="replace", env=ENV); log = result.stdout + result.stderr
    files = [f for f in out.iterdir() if not f.name.startswith(".")]
    if fails: need(result.returncode != 0 and not files and "提取画面" not in log, "应在开始处理前拒绝：" + log[-300:]); return None, log
    need(result.returncode == 0, "处理失败：" + " / ".join(log.strip().splitlines()[-3:])[-500:]); need(len(files) == 1, f"应有一个成品，实际 {files}"); return files[0], log


def clip(path, seconds=2, fps=FPS, size="160x96", video="testsrc2", audio=("-c:a", "aac"), extra=(), maps=(), codec=("-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "10", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709")):
    ff("-f", "lavfi", "-i", f"{video}=size={size}:rate={fps}:duration={seconds}", "-f", "lavfi", "-i", f"sine=440:sample_rate=48000:duration={seconds}", *extra, "-map", "0:v", *(["-map", "1:a"] if audio else []), *maps, *codec, *audio, path); return path
def main(path): return next(s for s in streams(path, "video") if not s["disposition"]["attached_pic"])
def rgb(path, size=(320, 192)): raw = subprocess.run([FFMPEG, "-v", "error", "-i", str(path), "-map", "0:v:0", "-frames:v", "1", "-vf", "scale=in_color_matrix=bt709:in_range=tv,format=rgb24", "-f", "rawvideo", "-"], capture_output=True).stdout; return raw
def looks(path, expect):
    v = main(path); got = (v["codec_tag_string"], v["pix_fmt"]); need(got[1] == expect[1] and (path.suffix == ".mkv" or got[0] == expect[0]), f"编码应为 {expect}，实际 {got}"); need(v.get("color_space") == "bt709" and v.get("color_transfer") == "bt709" and v.get("color_primaries") == "bt709" and v.get("color_range", "tv") == "tv", f"颜色标记：{[v.get(t) for t in TAGS]}")
HQ, STANDARD, TEN = ("apch", "yuv422p10le"), ("apcn", "yuv422p10le"), ("hvc1", "yuv420p10le")


@case("codecs")
def _():
    s = clip(ROOT / "codecs.mp4"); plain, _ = run("codecs-plain", s, "--codec", "hevc", "--video-quality", "high"); want = rgb(plain)
    for codec, expect, suffix in (("prores422hq", HQ, ".mov"), ("prores422", STANDARD, ".mov"), ("hevc10", TEN, ".mp4")):
        o, _ = run(f"codecs-{codec}", s, "--codec", codec); need(o.suffix == suffix, o.name); looks(o, expect); frames_ok(o, 48); a = streams(o, "audio"); need(len(a) == 1 and a[0]["codec_name"] == "aac", f"AAC 应原样复制，实际 {a and a[0]['codec_name']}")
        got = rgb(o); need(len(got) == len(want), "尺寸不对"); error = sum(abs(x - y) for x, y in zip(got, want)) / len(got); need(error < 3, f"{codec} 的颜色与 HEVC 成品平均相差 {error:.1f}")
    o, _ = run("codecs-mkv", s, "--codec", "prores422hq", "--container", "mkv"); need(o.suffix == ".mkv" and main(o)["codec_name"] == "prores", o.name); frames_ok(o, 48)
    for codec in ("prores422", "prores422hq"): _, log = run(f"codecs-refuse-{codec}", s, "--codec", codec, "--container", "mp4", fails=True); need("MP4" in log and "ProRes" in log, "没有说明 ProRes 不能放进 MP4：" + log[-200:])


@case("ten-bits")
def _():
    """The numbers in the file use the two extra bits instead of padding 8-bit ones."""
    s = ROOT / "gradient.mp4"; ff("-f", "lavfi", "-i", "color=black:s=320x96:r=24:d=1,format=gbrp,geq=r='X*0.7+20':g='X*0.5+Y*0.4+10':b='200-X*0.4'", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "8", s)
    for codec, layout in (("prores422hq", "yuv422p10le"), ("hevc10", "yuv420p10le")):
        o, _ = run(f"ten-{codec}", s, "--codec", codec); raw = array.array("H", subprocess.run([FFMPEG, "-v", "error", "-i", str(o), "-map", "0:v:0", "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", layout, "-"], capture_output=True).stdout)[:640 * 192]; between = sum(v % 4 != 0 for v in raw) / len(raw); need(between > 0.5, f"{codec}：只有 {between:.0%} 的亮度值用到 10 位")


@case("default-unchanged")
def _():
    """Existing codecs, containers and automatic choices give the same pictures and sound as v1.10.0 (the encoder puts random marks into its packets, so those are not compared)."""
    s = clip(ROOT / "same.mp4"); m = ROOT / "same.mkv"; ff("-i", s, "-i", ass("same", (0.2, 0.9, "{\\i1}styled")), "-map", "0", "-map", "1", "-c", "copy", m)
    def content(p): return [subprocess.run([FFMPEG, "-v", "error", "-i", str(p), "-map", x, "-f", "md5", "-"], capture_output=True, text=True).stdout for x in ("0:v:0", "0:a:0")] + [p.suffix, tracks(p), p.stat().st_size // 200, [(s["codec_name"], s.get("profile"), s.get("pix_fmt"), [s.get(c) for c in TAGS]) for s in probe(p, "-show_streams")["streams"]]]
    for source in (s, m):
        for options in ((), ("--codec", "h264"), ("--codec", "hevc", "--video-quality", "high")): name = f"same-{source.suffix[1:]}-{len(options)}-{options[1:2]}"; new, _ = run(name, source, *options); old, _ = run(name + "-old", source, *options, cli=args.baseline); need(content(new) == content(old), f"{source.suffix} {options} 的成品与 v1.10.0 不同")


@case("sound-in-mov")
def _():
    for codec, wanted in (("aac", "aac"), ("ac3", "ac3"), ("libmp3lame", "mp3"), ("alac", "alac"), ("pcm_s24le", "pcm_s24le"), ("libopus", None), ("flac", None), ("libvorbis", None)):
        s = clip(ROOT / f"sound-{codec}.mkv", 1, audio=("-c:a", codec, *(["-strict", "-2"] if codec == "opus" else [])), extra=(), maps=("-metadata:s:a:0", "language=jpn", "-metadata:s:a:0", "title=Main"))
        for video, other in (("prores422", "pcm_s24le"), ("h264", "aac")):
            o, _ = run(f"sound-{codec}-{video}", s, "--codec", video, "--container", "mov"); need(o.suffix == ".mov", o.name); a = streams(o, "audio"); need(len(a) == 1 and a[0]["codec_name"] == (wanted or other) and a[0]["tags"].get("language") == "jpn", f"{codec} → {video} MOV：应为 {wanted or other}，实际 {[(x['codec_name'], x['tags']) for x in a]}"); need(abs(float(a[0]["duration"]) - 1) < 0.12, f"{codec}：声音长 {a[0]['duration']}"); frames_ok(o, 24)


@case("mov-tracks")
def _():
    meta = ROOT / "mov.txt"; meta.write_text(";FFMETADATA1\ntitle=Holiday\n" + "".join(f"[CHAPTER]\nTIMEBASE=1/1000\nSTART={a}\nEND={b}\ntitle={t}\n" for a, b, t in ((0, 1000, "One"), (1000, 2000, "Two")))); s = ROOT / "mov.mkv"
    clip(s, 2, extra=("-i", srt("mov", (0.5, 1.2, "hello")), "-i", meta), maps=("-map", "2", "-map_metadata", "3", "-map_chapters", "3", "-metadata:s:s:0", "language=chi", "-c:s", "srt")); o, _ = run("mov-tracks", s, "--codec", "prores422")
    need([(t[0], t[1]) for t in tracks(o)] == [("mov_text", "chi")], f"字幕：{tracks(o)}"); same_cues(s, o, 1); chapters = probe(o, "-show_chapters")["chapters"]; need([c["tags"]["title"] for c in chapters] == ["One", "Two"], f"章节：{chapters}"); need(probe(o, "-show_format")["format"]["tags"].get("title") == "Holiday", "标题丢失")
    p = ROOT / "mov-pgs.mkv"; ff("-i", s, "-i", pgs("mov", (0.5, 1.2)), "-map", "0:v", "-map", "0:a", "-map", "1", "-c", "copy", p); o, log = run("mov-pgs", p, "--codec", "prores422"); need(not tracks(o) and "字幕" in log and log.index("字幕") < log.index("提取画面"), "放不进 MOV 的字幕应在处理前说明")


def with_cover(path, *covers, container=None):
    v = clip(ROOT / f"{path.stem}-base.mp4", 1)
    if path.suffix == ".mkv": ff("-i", v, "-map", "0", "-c", "copy", *[x for i, c in enumerate(covers) for x in ("-attach", c, f"-metadata:s:t:{i}", "mimetype=image/" + ("png" if c.suffix == ".png" else "jpeg"), f"-metadata:s:t:{i}", f"filename={'cover' if i == 0 else 'small_cover'}{c.suffix}")], path)
    else: ff("-i", v, *[x for c in covers for x in ("-i", c)], "-map", "0", *[x for i in range(len(covers)) for x in ("-map", str(i + 1))], "-c", "copy", *[x for i in range(len(covers)) for x in (f"-disposition:v:{i + 1}", "attached_pic")], path)
    return path
def pictures(path):
    found = [s["index"] for s in probe(path, "-show_streams")["streams"] if s["disposition"].get("attached_pic") or (s["codec_type"] == "attachment" and s.get("tags", {}).get("mimetype", "").startswith("image/"))]; out = []
    for i in found:
        s = next(x for x in probe(path, "-show_streams")["streams"] if x["index"] == i)
        if s["codec_type"] == "attachment": f = ROOT / f"{path.parent.name}-{i}.bin"; subprocess.run([FFMPEG, "-v", "error", "-y", f"-dump_attachment:{i}", str(f), "-i", str(path)], capture_output=True); out.append(f.read_bytes())
        else: out.append(subprocess.run([FFMPEG, "-v", "error", "-i", str(path), "-map", f"0:{i}", "-c", "copy", "-f", "image2pipe", "-"], capture_output=True).stdout)
    return out


@case("cover")
def _():
    """Cover pictures arrive byte for byte, and never pass for the picture track."""
    a, b = ROOT / "a.png", ROOT / "b.jpg"; ff("-f", "lavfi", "-i", "testsrc=s=300x300", "-frames:v", "1", a); ff("-f", "lavfi", "-i", "mandelbrot=s=200x300", "-frames:v", "1", "-update", "1", b); wanted = [a.read_bytes(), b.read_bytes()]
    for suffix in ("mp4", "m4v", "mkv"):
        s = with_cover(ROOT / f"cover.{suffix}", a, b)
        for container in ("mp4", "mkv"):
            o, log = run(f"cover-{suffix}-{container}", s, "--container", container); got = pictures(o); need(sorted(got) == sorted(wanted), f"{suffix}→{container}：封面 {[len(x) for x in got]}，应为 {[len(x) for x in wanted]}"); videos = [v for v in streams(o, "video") if not v["disposition"]["attached_pic"] and v["codec_name"] not in ("png", "mjpeg")]; need(len(videos) == 1, "画面轨数量不对"); frames_ok(o, 24)
            need(all(v["disposition"]["attached_pic"] for v in streams(o, "video") if v["codec_name"] in ("png", "mjpeg")), "封面变成了普通视频轨"); need("封面" not in log or "保留" in log, "保留了封面却说会丢")
    o, log = run("cover-mov", s, "--container", "mov"); need(not pictures(o) and "封面" in log and log.index("封面") < log.index("提取画面"), "MOV 放不进封面，应在处理前说明"); frames_ok(o, 24)
    o, _ = run("cover-strip", s, "--strip-metadata"); need(not pictures(o), "关闭保留元数据后不应有封面"); o, _ = run("cover-double", s, "--fps-factor", "2", command="interpolate"); need(sorted(pictures(o)) == sorted(wanted), "补帧后封面丢失"); frames_ok(o, 48, 48); o, _ = run("cover-range", s, "--start", "0.5"); need(sorted(pictures(o)) == sorted(wanted), "设范围后封面丢失"); frames_ok(o, 12)


def timecode(path):
    d = probe(path, "-show_streams", "-show_format"); return next((s["tags"]["timecode"] for s in d["streams"] if "timecode" in s.get("tags", {})), d["format"].get("tags", {}).get("timecode") or d["format"].get("tags", {}).get("TIMECODE"))
@case("timecode")
def _():
    def source(name, code, fps="24"): return clip(ROOT / name, 2, fps=fps, maps=("-metadata:s:v:0", f"timecode={code}"))
    s = source("tc.mov", "01:00:00:10"); drop = source("tc-drop.mp4", "00:59:59;28", "30000/1001"); minute = source("tc-minute.mov", "00:00:59;29", "30000/1001")
    for name, clip_, options, command, wanted in (("same", s, (), "video-upscale", "01:00:00:10"), ("mov", s, ("--codec", "prores422"), "video-upscale", "01:00:00:10"), ("mkv", s, ("--container", "mkv"), "video-upscale", "01:00:00:10"), ("double", s, ("--fps-factor", "2"), "interpolate", "01:00:00:20"), ("range", s, ("--start", "1"), "video-upscale", "01:00:01:10"), ("range-double", s, ("--fps-factor", "2", "--start", "1"), "interpolate", "01:00:01:20"),
            ("drop", drop, (), "video-upscale", "00:59:59;28"), ("drop-double", drop, ("--fps-factor", "2"), "interpolate", "00:59:59;56"), ("drop-range", minute, ("--start", "0.034"), "video-upscale", "00:01:00;03")):
        o, _ = run(f"tc-{name}", clip_, *options, command=command); need(timecode(o) == wanted, f"{name}：时间码应为 {wanted}，实际 {timecode(o)}"); need(o.suffix == ".mkv" or any(x["codec_tag_string"] == "tmcd" for x in probe(o, "-show_streams")["streams"]), f"{name}：没有时间码轨")
    o, log = run("tc-slow", s, "--slow-motion", "2", command="interpolate"); need(not timecode(o) and "时间码" in log, "慢动作不写时间码，并且要说明"); o, _ = run("tc-strip", s, "--strip-metadata"); need(not timecode(o), "关闭保留元数据后不应有时间码")


@case("combinations")
def _():
    """Turned, non-square, 59.94, several chunks, slow motion and range, all into ProRes."""
    turned = ROOT / "turned.mp4"; b = clip(ROOT / "turned-base.mp4", 1); ff("-display_rotation", "90", "-i", b, "-c", "copy", turned); o, _ = run("combo-turned", turned, "--codec", "prores422"); v = main(o); need((v["width"], v["height"]) == (192, 320) and not v.get("side_data_list"), f"竖拍尺寸 {v['width']}x{v['height']}"); looks(o, STANDARD)
    wide = clip(ROOT / "wide.mp4", 1, maps=("-vf", "setsar=4/3")); o, _ = run("combo-sar", wide, "--codec", "prores422hq"); need(main(o).get("sample_aspect_ratio") == "4:3" or main(o)["width"] * 96 == main(o)["height"] * 160 * 4 / 3, f"像素比例：{main(o).get('sample_aspect_ratio')} {main(o)['width']}"); looks(o, HQ)
    ntsc = clip(ROOT / "ntsc.mp4", 2, fps="60000/1001"); o, _ = run("combo-ntsc", ntsc, "--codec", "prores422"); need(main(o)["avg_frame_rate"] == "60000/1001", main(o)["avg_frame_rate"]); frames_ok(o, len(packets(ntsc, "v:0")), 60000 / 1001)
    long = clip(ROOT / "long.mp4", 55, size="96x64"); o, _ = run("combo-long", long, "--codec", "prores422hq"); frames_ok(o, 1320); looks(o, HQ); need(abs(float(streams(o, "audio")[0]["duration"]) - 55) < 0.2, "声音长度不对")
    o, _ = run("combo-enhance", b, "--codec", "prores422", "--fps-factor", "2", "--start", "0.5", command="enhance"); frames_ok(o, 24, 48); looks(o, STANDARD); o, _ = run("combo-slow", b, "--codec", "hevc10", "--slow-motion", "2", command="interpolate"); frames_ok(o, 48); looks(o, TEN)


exec(compile("chosen = args.only" + base.split("\nchosen = args.only")[1].replace("def run(name)", "def attempt(name)").replace("pool.map(run,", "pool.map(attempt,"), "video-container-test.py", "exec"))
