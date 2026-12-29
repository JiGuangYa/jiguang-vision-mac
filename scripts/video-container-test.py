#!/usr/bin/env python3
"""End-to-end acceptance of containers, subtitles, attachments and chapters.

Synthesises every input, runs the production CLI and checks the finished file
with ffprobe. A case that cannot build its input or run its job is a failure;
nothing is skipped. Usage:
  video-container-acceptance.py <jgv-cli> <Resources dir> [--baseline <older jgv-cli>] [--only a,b] [--keep]
"""
import argparse, hashlib, json, os, shutil, struct, subprocess, sys, tempfile, traceback
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("cli"); parser.add_argument("resources")
parser.add_argument("--baseline"); parser.add_argument("--only"); parser.add_argument("--keep", action="store_true")
args = parser.parse_args()
FFMPEG = shutil.which("ffmpeg", path="/opt/homebrew/bin:/usr/local/bin:/usr/bin")
FFPROBE = shutil.which("ffprobe", path="/opt/homebrew/bin:/usr/local/bin:/usr/bin")
if not (FFMPEG and FFPROBE): sys.exit("缺少 FFmpeg/FFprobe")
ROOT = Path(tempfile.mkdtemp(prefix="jgv-container-acceptance."))
ENV = dict(os.environ, JGV_ISOLATED_TOOL_DISCOVERY="1", JGV_RESOURCES_DIR=args.resources,
           JGV_PRESETS_FILE=str(ROOT / "presets.json"))
FPS = 24
CASES = {}


class Failure(Exception): pass


def need(condition, message):
    if not condition: raise Failure(message)


@contextmanager
def video_gpu_lock():
    """Keep the real CLI as the direct child when a case signals it by PID."""
    # lockf starts the helper only after acquiring the lock. A single byte
    # signals readiness. EOF releases it even if the test process crashes.
    with subprocess.Popen(
        ["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock", "/bin/sh", "-c",
         "printf 1; exec /bin/cat >/dev/null"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE,
    ) as lease:
        need(lease.stdout.read(1) == b"1", "无法获取视频测试所需的 GPU 锁")
        try:
            yield
        finally:
            lease.stdin.close()
            need(lease.wait() == 0, "视频测试期间 GPU 锁意外退出")


def case(name):
    def add(function): CASES[name] = function; return function
    return add


def ff(*arguments):
    result = subprocess.run([FFMPEG, "-hide_banner", "-v", "error", "-y", *map(str, arguments)], capture_output=True, text=True)
    need(result.returncode == 0, "素材生成失败：" + result.stderr[-600:])


def probe(path, *arguments):
    result = subprocess.run([FFPROBE, "-v", "error", "-of", "json", *arguments, str(path)], capture_output=True, text=True)
    need(result.returncode == 0, f"ffprobe 失败：{result.stderr[-300:]}")
    return json.loads(result.stdout)


def streams(path, kind):
    return [s for s in probe(path, "-show_streams")["streams"] if s["codec_type"] == kind]


def packets(path, selector):
    found = []
    for p in probe(path, "-select_streams", selector, "-show_packets")["packets"]:
        if "pts_time" in p: found.append((float(p["pts_time"]), float(p.get("duration_time", 0)), int(p["size"])))
    return sorted(found)


def job(name, source, *options, command="video-upscale", cli=None, expect_failure=False):
    out = ROOT / f"{name}-out"; out.mkdir()
    base = ["--scale", "2", "--model", "realesr-animevideov3"] if command == "video-upscale" else []
    result = subprocess.run(["/usr/bin/lockf", "-k", "/tmp/jgv-gpu.lock", "/usr/bin/nice", "-n", "10", cli or args.cli, command,
                             str(source), *base, "--codec", "h264", "--output", str(out), *options],
                            capture_output=True, text=True, env=ENV)
    log = result.stdout + result.stderr
    if result.returncode != 0:
        raise Failure("处理失败：" + " / ".join(log.strip().splitlines()[-2:])[-400:])
    files = [f for f in out.iterdir() if f.suffix in (".mp4", ".mkv")]
    need(len(files) == 1, f"应有一个成品，实际 {files}")
    return files[0], log


def frames_ok(path, count, fps=FPS):
    times = [p[0] for p in packets(path, "v:0")]
    need(len(times) == count, f"画面应为 {count} 帧，实际 {len(times)}")
    worst = max(abs(t - times[0] - i / fps) for i, t in enumerate(times))
    need(worst <= 0.0011, f"画面时间戳最大偏差 {worst * 1000:.2f} ms")
    return times[0]


def cues(path, ordinal=0):
    """Subtitle times relative to the first video frame, without mov_text gaps."""
    origin = packets(path, "v:0")[0][0]
    empty = 2 if streams(path, "subtitle")[ordinal]["codec_name"] == "mov_text" else 0
    return [(round(p - origin, 3), round(p + d - origin, 3)) for p, d, size in packets(path, f"s:{ordinal}") if size > empty]


def same_cues(source, output, count, so=0, oo=0, ends=True, end_limit=None):
    a, b = cues(source, so), cues(output, oo)
    need(len(a) == count, f"素材应有 {count} 条字幕包，实际 {len(a)}：{a}")
    need(len(b) == count, f"成品应有 {count} 条字幕包，实际 {len(b)}：{b}")
    for (s1, e1), (s2, e2) in zip(a, b):
        need(abs(s1 - s2) <= 0.05, f"字幕起点 {s1} 变成 {s2}")
        if ends:
            wanted = e1 if end_limit is None else min(e1, end_limit)
            need(abs(wanted - e2) <= 0.05, f"字幕终点应为 {wanted}，实际 {e2}")


def tracks(path):
    result = []
    for s in streams(path, "subtitle"):
        tags = s.get("tags", {})
        title = tags.get("title") or (tags.get("handler_name") if tags.get("handler_name") != "SubtitleHandler" else None)
        result.append((s["codec_name"], tags.get("language"), title, s["disposition"]["default"], s["disposition"]["forced"]))
    return result


def srt(name, *lines):
    def stamp(t): return f"{int(t // 3600):02}:{int(t // 60) % 60:02}:{int(t) % 60:02},{round(t % 1 * 1000):03}"
    path = ROOT / f"{name}.srt"
    path.write_text("".join(f"{i}\n{stamp(a)} --> {stamp(b)}\n{t}\n\n" for i, (a, b, t) in enumerate(lines, 1)), encoding="utf-8")
    return path


def ass(name, *lines):
    path = ROOT / f"{name}.ass"
    path.write_text("[Script Info]\nScriptType: v4.00+\nPlayResX: 320\nPlayResY: 240\n\n[V4+ Styles]\n"
                    "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n"
                    "Style: Default,Fixture,18,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1\n\n[Events]\n"
                    "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
                    + "".join(f"Dialogue: 0,0:00:{a:05.2f},0:00:{b:05.2f},Default,,0,0,0,,{t}\n" for a, b, t in lines), encoding="utf-8")
    return path


def pgs(name, *spans, width=128, height=128):
    """A minimal Blu-ray bitmap subtitle stream: one 32x16 box per span."""
    w, h, x, y, data = 32, 16, 48, 100, b""
    window = struct.pack(">BBHHHH", 1, 0, x, y, w, h)
    rle = (b"\x00" + bytes([0x80 | w]) + b"\x01" + b"\x00\x00") * h
    def segment(t, kind, payload):
        return b"PG" + struct.pack(">IIBH", round(t * 90000), 0, kind, len(payload)) + payload
    number = 0
    for start, end in spans:
        head = struct.pack(">HHBHBBBB", width, height, 0x10, number, 0x80, 0, 0, 1) + struct.pack(">HBBHH", 0, 0, 0, x, y)
        data += segment(start, 0x16, head) + segment(start, 0x17, window)
        data += segment(start, 0x14, b"\x00\x00" + bytes([1, 235, 128, 128, 255]))
        data += segment(start, 0x15, struct.pack(">HBB", 0, 0, 0xC0) + (len(rle) + 4).to_bytes(3, "big") + struct.pack(">HH", w, h) + rle)
        data += segment(start, 0x80, b"")
        data += segment(end, 0x16, struct.pack(">HHBHBBBB", width, height, 0x10, number + 1, 0, 0, 0, 0)) + segment(end, 0x17, window) + segment(end, 0x80, b"")
        number += 2
    path = ROOT / f"{name}.sup"; path.write_bytes(data)
    return path


def video(seconds, fps=FPS, size="64x64"): return ["-f", "lavfi", "-i", f"testsrc2=size={size}:rate={fps}:duration={seconds}"]
def tone(seconds): return ["-f", "lavfi", "-i", f"sine=frequency=440:sample_rate=48000:duration={seconds}"]
X264 = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"]


@case("srt-plain")
def _():
    """Ordinary MKV: one SRT without a default flag, two-letter language tag."""
    s = ROOT / "plain.mkv"
    ff(*video(3), *tone(3), "-i", srt("plain", (0.5, 1.0, "one"), (1.5, 2.25, "two")), "-map", "0", "-map", "1", "-map", "2",
       *X264, "-c:a", "aac", "-c:s", "srt", "-metadata:s:s:0", "language=zh", "-disposition:s:0", "0", s)
    o, _ = job("srt-plain", s); need(o.suffix == ".mp4", "纯文本字幕应输出 MP4"); frames_ok(o, 72); same_cues(s, o, 2)
    need(tracks(o)[0][0] == "mov_text", tracks(o))
    k, _ = job("srt-plain-mkv", s, "--container", "mkv"); frames_ok(k, 72); same_cues(s, k, 2)
    need(tracks(k) == [("subrip", "zh", None, 0, 0)], tracks(k))


@case("srt-no-audio")
def _():
    """No audio and the subtitles end long before the picture."""
    s = ROOT / "noaudio.mkv"
    ff(*video(4), "-i", srt("noaudio", (0.5, 1.0, "only")), "-map", "0", "-map", "1", *X264, "-c:s", "srt", s)
    for c in ("mp4", "mkv"):
        o, _ = job(f"srt-no-audio-{c}", s, "--container", c); frames_ok(o, 96); same_cues(s, o, 1)


@case("ass-fonts")
def _():
    """ASS with two attached fonts, one of them without a file name match."""
    font = ROOT / "fixture.ttf"; font.write_bytes(b"\x00\x01\x00\x00" + os.urandom(4096))
    s = ROOT / "ass.mkv"
    ff(*video(3), *tone(3), "-i", ass("ass", (0.5, 1.5, r"{\an8\b1}styled"), (1.6, 2.4, r"{\p1}m 0 0 l 100 0 100 100{\p0}")),
       "-attach", font, "-map", "0", "-map", "1", "-map", "2", *X264, "-c:a", "aac", "-c:s", "ass",
       "-metadata:s:t:0", "mimetype=application/x-truetype-font", "-metadata:s:t:0", "filename=fixture.ttf", s)
    o, log = job("ass-fonts", s); need(o.suffix == ".mkv", "ASS 应自动选择 MKV"); frames_ok(o, 72); same_cues(s, o, 2)
    need(tracks(o)[0][0] == "ass", tracks(o)); need("QuickTime" in log, "处理日志没有说明 QuickTime 不能播放 MKV")
    dumped = ROOT / "dumped.ttf"
    subprocess.run([FFMPEG, "-v", "quiet", "-y", "-dump_attachment:t:0", str(dumped), "-i", str(o)], capture_output=True)
    need(dumped.exists() and dumped.read_bytes() == font.read_bytes(), "字体附件内容不一致")
    text = subprocess.run([FFMPEG, "-v", "error", "-i", str(o), "-map", "0:s:0", "-f", "ass", "-"], capture_output=True, text=True).stdout
    need(r"{\an8\b1}styled" in text and "Style: Default,Fixture" in text, "ASS 样式丢失")


@case("ass-to-mp4")
def _():
    """MP4 forced on an ASS source: no drawing commands may become text."""
    s = ROOT / "assmp4.mkv"
    ff(*video(3), *tone(3), "-i", ass("assmp4", (0.5, 1.5, "plain words"), (1.6, 2.4, r"{\p1}m 0 0 l 100 0 100 100{\p0}")),
       "-map", "0", "-map", "1", "-map", "2", *X264, "-c:a", "aac", "-c:s", "ass", s)
    o, log = job("ass-to-mp4", s, "--container", "mp4"); need(o.suffix == ".mp4", "应为 MP4"); frames_ok(o, 72)
    if streams(o, "subtitle"):
        text = subprocess.run([FFMPEG, "-v", "error", "-i", str(o), "-map", "0:s:0", "-f", "srt", "-"], capture_output=True, text=True).stdout
        need("plain words" in text and "0 0 l" not in text, text)
    else: need("略过" in log, "丢弃字幕时没有说明")


@case("bilingual")
def _():
    s = ROOT / "bi.mkv"
    ff(*video(3), *tone(3), "-i", srt("en", (0.5, 1.5, "English")), "-i", srt("zh", (0.75, 1.75, "中文")),
       "-map", "0", "-map", "1", "-map", "2", "-map", "3", *X264, "-c:a", "aac", "-c:s", "srt",
       "-metadata:s:s:0", "language=eng", "-metadata:s:s:0", "title=English SDH", "-metadata:s:s:1", "language=chi", "-metadata:s:s:1", "title=简体中文",
       "-disposition:s:0", "0", "-disposition:s:1", "default+forced", s)
    k, _ = job("bilingual-mkv", s, "--container", "mkv"); frames_ok(k, 72)
    need(tracks(k) == [("subrip", "eng", "English SDH", 0, 0), ("subrip", "chi", "简体中文", 1, 1)], tracks(k))
    m, _ = job("bilingual-mp4", s); frames_ok(m, 72); found = tracks(m)
    need([t[:4] for t in found] == [("mov_text", "eng", "English SDH", 0), ("mov_text", "chi", "简体中文", 1)], found)
    same_cues(s, k, 1, 1, 1); same_cues(s, m, 1, 1, 1)


@case("mov-text")
def _():
    s = ROOT / "movtext.mp4"
    ff(*video(3), *tone(3), "-i", srt("movtext", (0.5, 1.0, "a"), (1.5, 2.0, "b")), "-map", "0", "-map", "1", "-map", "2",
       *X264, "-c:a", "aac", "-c:s", "mov_text", "-metadata:s:s:0", "language=eng", s)
    m, _ = job("mov-text-mp4", s); need(m.suffix == ".mp4", m); frames_ok(m, 72); same_cues(s, m, 2)
    k, _ = job("mov-text-mkv", s, "--container", "mkv"); frames_ok(k, 72); same_cues(s, k, 2); need(tracks(k)[0][0] == "subrip", tracks(k))


@case("webvtt")
def _():
    s = ROOT / "vtt.webm"
    ff(*video(3), "-i", srt("vtt", (0.5, 1.0, "a"), (1.5, 2.0, "b")), "-map", "0", "-map", "1", "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-c:s", "webvtt", s)
    m, _ = job("webvtt-mp4", s); need(m.suffix == ".mp4", m); frames_ok(m, 72); same_cues(s, m, 2)
    k, _ = job("webvtt-mkv", s, "--container", "mkv"); frames_ok(k, 72); same_cues(s, k, 2)


def bitmap(name, codec, extension, *options):
    s = ROOT / f"{name}.{extension}"
    ff(*video(3), *tone(3), "-i", pgs(name, (0.5, 1.0), (1.5, 2.25)), "-map", "0", "-map", "1", "-map", "2",
       *X264, "-c:a", "aac", "-c:s", codec, "-metadata:s:s:0", "language=eng", *options, s)
    return s


@case("pgs")
def _():
    s = bitmap("pgs", "copy", "mkv")
    o, _ = job("pgs", s); need(o.suffix == ".mkv", "PGS 应自动选择 MKV"); frames_ok(o, 72)
    need(tracks(o)[0][0] == "hdmv_pgs_subtitle", tracks(o)); same_cues(s, o, 4, ends=False)
    m, log = job("pgs-mp4", s, "--container", "mp4"); frames_ok(m, 72)
    need(not streams(m, "subtitle") and "略过" in log, "强制 MP4 时应略过图形字幕并说明")


@case("dvdsub")
def _():
    s = bitmap("dvdsub", "dvdsub", "mkv", "-s:s", "128x128", "-bsf:s", "setts=duration=0.5/TB")
    o, _ = job("dvdsub", s); need(o.suffix == ".mkv", o); frames_ok(o, 72); need(tracks(o)[0][0] == "dvd_subtitle", tracks(o))
    same_cues(s, o, len(cues(s)), ends=False)


@case("dvbsub-ts")
def _():
    """Broadcast stream: timestamps start at 1.4 s, not at zero."""
    s = bitmap("dvbsub", "dvbsub", "ts")
    need(float(probe(s, "-show_format")["format"]["start_time"]) > 1, "素材起点应大于 1 秒")
    o, _ = job("dvbsub-ts", s); need(o.suffix == ".mkv", o); frames_ok(o, 72); need(tracks(o)[0][0] == "dvb_subtitle", tracks(o))
    same_cues(s, o, len(cues(s)), ends=False)


@case("chapters")
def _():
    meta = ROOT / "chapters.txt"
    meta.write_text(";FFMETADATA1\ntitle=Fixture title\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=1200\ntitle=One\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=1200\nEND=3000\ntitle=Two\n")
    s = ROOT / "chapters.mkv"
    ff(*video(3), *tone(3), "-i", meta, "-map", "0", "-map", "1", "-map_metadata", "2", "-map_chapters", "2", *X264, "-c:a", "aac", s)
    def chapters(p): return [(round(float(c["start_time"]), 2), c["tags"].get("title")) for c in probe(p, "-show_chapters")["chapters"]]
    for c in ("mp4", "mkv"):
        o, _ = job(f"chapters-{c}", s, "--container", c); found = chapters(o); need([t for _, t in found] == ["One", "Two"] and abs(found[0][0]) <= 0.05 and abs(found[1][0] - 1.2) <= 0.05, found)
        o, _ = job(f"chapters-off-{c}", s, "--container", c, "--strip-metadata"); need(chapters(o) == [], chapters(o)); frames_ok(o, 72)
    o, _ = job("slow-metadata", s, "--slow-motion", "2", "--interpolation-engine", "rife", command="interpolate")
    need(chapters(o) == [], "慢动作的章节时间已失效，不应写入")
    title = probe(o, "-show_format")["format"].get("tags", {}).get("title")
    need(title == "Fixture title", f"慢动作应与 v1.9.0 一样保留标题，实际 {title}")


@case("late-video")
def _():
    """The picture starts 0.5 s after the container, with and without audio."""
    base = ROOT / "late-base.mp4"; ff(*video(3), *X264, base)
    sub = srt("late", (0.1, 0.4, "before the picture"), (1.0, 2.0, "during"))
    for name, extra in (("audio", tone(3.5)), ("silent", [])):
        s = ROOT / f"late-{name}.mkv"
        maps = ["-map", "0", "-map", "1"] + (["-map", "2"] if extra else [])
        ff("-itsoffset", "0.5", "-i", base, "-i", sub, *extra, *maps, "-c:v", "copy", "-c:s", "srt", "-c:a", "aac", s)
        for c in ("mp4", "mkv"):
            o, _ = job(f"late-{name}-{c}", s, "--container", c); frames_ok(o, 72); same_cues(s, o, 2)


@case("sub-crosses-end")
def _():
    s = ROOT / "cross.mkv"
    ff(*video(3), *tone(3), "-i", srt("cross", (0.5, 1.0, "a"), (2.5, 6.0, "past the end")), "-map", "0", "-map", "1", "-map", "2", *X264, "-c:a", "aac", "-c:s", "srt", s)
    for c in ("mp4", "mkv"):
        o, _ = job(f"cross-{c}", s, "--container", c); frames_ok(o, 72); a, b = cues(s), cues(o)
        need(len(b) == 2 and abs(a[1][0] - b[1][0]) <= 0.05, b)
        need(float(probe(o, "-show_format")["format"]["duration"]) < 6.1, "成品被字幕拉长")


@case("sparse")
def _():
    s = ROOT / "sparse.mkv"
    ff(*video(20, size="32x32"), *tone(20), "-i", srt("sparse", (0.2, 0.7, "first"), (19.0, 19.5, "last")), "-map", "0", "-map", "1", "-map", "2", *X264, "-c:a", "aac", "-c:s", "srt", s)
    for c in ("mp4", "mkv"):
        o, _ = job(f"sparse-{c}", s, "--container", c); frames_ok(o, 480); same_cues(s, o, 2)


@case("slow-motion")
def _():
    """Slow motion carries no subtitles, so ASS must not force MKV."""
    s = ROOT / "slowass.mkv"
    ff(*video(2), *tone(2), "-i", ass("slowass", (0.5, 1.5, "x")), "-map", "0", "-map", "1", "-map", "2", *X264, "-c:a", "aac", "-c:s", "ass", s)
    o, log = job("slow-motion", s, "--slow-motion", "2", "--interpolation-engine", "rife", command="interpolate")
    need(not streams(o, "subtitle") and not streams(o, "audio"), "慢动作不应带字幕或原声")
    need(o.suffix == ".mp4", "没有字幕可保留时不应选择 MKV"); need("原样复制" not in log, "日志说字幕原样复制，实际没有字幕")


@case("audio-codecs")
def _():
    for codec, options in (("flac", []), ("opus", ["-c:a", "libopus"]), ("pcm_s16le", ["-c:a", "pcm_s16le"]), ("vorbis", ["-c:a", "libvorbis"])):
        s = ROOT / f"audio-{codec}.mkv"
        ff(*video(2), *tone(2), "-map", "0", "-map", "1", *X264, *(options or ["-c:a", codec]), s)
        o, _ = job(f"audio-{codec}", s, "--container", "mkv"); frames_ok(o, 48)
        need(streams(o, "audio")[0]["codec_name"] == codec, f"{codec} 没有原样保留")


@case("refused-early")
def _():
    """A track the muxer refuses is reported before any upscaling. No known
    input gets past the codec list, so FFmpeg is wrapped to refuse stream 3."""
    s = ROOT / "refused.mkv"
    ff(*video(2), *tone(2), "-i", srt("refused-a", (0.5, 1.0, "fine")), "-i", srt("refused-b", (0.5, 1.0, "refused")), "-map", "0", "-map", "1", "-map", "2", "-map", "3",
       *X264, "-c:a", "aac", "-c:s", "srt", s)
    fake = ROOT / "refusing-resources"; (fake / "tools").mkdir(parents=True); real = Path(args.resources)
    for item in list(real.iterdir()) + list((real / "tools").iterdir()):
        target = fake / item.relative_to(real)
        if item.name not in ("tools", "ffmpeg"): target.symlink_to(item)
    wrapper = fake / "tools/ffmpeg"
    wrapper.write_text(f"""#!/bin/sh
case "$*" in *"-map 0:3 "*"-t 0 "*"/dev/null") echo "codec not currently supported in container" >&2; exit 1;; esac
exec "{real}/tools/ffmpeg" "$@"
""")
    wrapper.chmod(0o755); out = ROOT / "refused-out"; out.mkdir()
    result = subprocess.run([args.cli, "video-upscale", str(s), "--scale", "2", "--model", "realesr-animevideov3", "--output", str(out)],
                            capture_output=True, text=True, env=dict(ENV, JGV_RESOURCES_DIR=str(fake)))
    log = result.stdout + result.stderr
    need(result.returncode != 0 and "处理没有开始" in log and "第 2 条" in log and "关闭“保留字幕”" in log, log[-400:])
    need("分段 1/" not in log and not list(out.iterdir()), "拒绝之前已经开始处理")


@case("chunks-5994")
def _():
    s = ROOT / "rate.mkv"
    ff(*video(5, fps="60000/1001"), *tone(5), "-i", srt("rate", (0.5, 1.0, "a"), (4.0, 4.5, "b")), "-map", "0", "-map", "1", "-map", "2", *X264, "-c:a", "aac", "-c:s", "srt", s)
    count = len(packets(s, "v:0")); o, _ = job("chunks-5994", s, "--container", "mkv"); frames_ok(o, count, 60000 / 1001); same_cues(s, o, 2)


@case("long-mkv-audit")
def _():
    """Half an hour of picture must not overflow the audit's packet list."""
    s = ROOT / "long.mkv"; ff("-f", "lavfi", "-i", "testsrc2=size=32x32:rate=30:duration=2000", *X264, "-g", "300", s)
    result = subprocess.run([args.cli, "audit-video", str(s), str(s), "--scale", "1", "--expected-fps", "30", "--expected-frames", "60000"], capture_output=True, text=True, env=ENV)
    need(result.returncode == 0, (result.stdout + result.stderr).strip()[-300:])


@case("strip-then-audit")
def _():
    """audit-video must not demand subtitles or chapters the user turned off."""
    s = ROOT / "off.mkv"
    ff(*video(2), *tone(2), "-i", srt("off", (0.5, 1.0, "a")), "-map", "0", "-map", "1", "-map", "2", *X264, "-c:a", "aac", "-c:s", "srt", s)
    o, log = job("strip-then-audit", s, "--no-subtitles"); need(not streams(o, "subtitle"), "关闭后仍有字幕"); need("转换为 mov_text" not in log, "日志说字幕已转换，实际没有字幕")
    result = subprocess.run([args.cli, "audit-video", str(s), str(o), "--scale", "2", "--expected-fps", "24"], capture_output=True, text=True, env=ENV)
    need(result.returncode == 0, (result.stdout + result.stderr).strip()[-300:])


@case("omitted-streams")
def _():
    """What the result cannot hold is named before the work starts; what it keeps is not reported as lost."""
    picture = ROOT / "cover.png"; ff("-f", "lavfi", "-i", "color=red:size=80x80", "-frames:v", "1", picture); plain = ROOT / "plain.mp4"; ff(*video(1), *X264, plain)
    cover = ROOT / "cover.mp4"; ff("-i", plain, "-i", picture, "-map", "0", "-map", "1", "-c", "copy", "-disposition:v:1", "attached_pic", cover)
    clock = ROOT / "clock.mp4"; ff("-i", plain, "-c", "copy", "-timecode", "01:02:03:00", clock)
    second = ROOT / "second.mp4"; ff("-i", plain, "-i", plain, "-map", "0", "-map", "1", "-c", "copy", second)
    for s, words in ((second, "成品不带原有的另外 1 条视频轨"), (cover, None), (clock, None), (plain, None)):
        o, log = job(f"omitted-{s.stem}", s); frames_ok(o, 24); need(words in log and log.index(words) < log.index("提取画面") if words else "成品不带" not in log, f"{s.name} 的日志：{log[-300:]}")


@case("baseline")
def _():
    """Sources without subtitles give the same file parameters as the older release."""
    if not args.baseline: return
    vfr = ROOT / "vfr.mp4"; ff(*video(3), "-vf", "select='not(eq(mod(n,7),3))'", "-fps_mode", "vfr", *X264, vfr)
    cfr = ROOT / "cfr.mp4"; ff(*video(3), *X264, cfr)
    mkv = ROOT / "in.mkv"; ff(*video(3), *tone(3), "-map", "0", "-map", "1", *X264, "-c:a", "flac", mkv)
    late = ROOT / "ts.ts"; ff(*video(3), *tone(3), "-map", "0", "-map", "1", *X264, "-c:a", "aac", late)
    def facts(p):
        d = probe(p, "-show_streams", "-show_format", "-count_packets")
        keys = ("codec_name", "profile", "width", "height", "pix_fmt", "r_frame_rate", "avg_frame_rate", "nb_read_packets", "start_time", "duration", "sample_rate", "channels", "disposition", "tags")
        return [[s.get(k) for k in keys] for s in d["streams"]] + [[d["format"][k] for k in ("format_name", "nb_streams", "start_time", "duration")]]
    for s in (cfr, vfr, mkv, late):
        a, _ = job(f"base-old-{s.stem}", s, cli=args.baseline); b, _ = job(f"base-new-{s.stem}", s)
        need(a.suffix == b.suffix and facts(a) == facts(b), f"{s.name} 与旧版不同：\n旧 {facts(a)}\n新 {facts(b)}")


chosen = args.only.split(",") if args.only else list(CASES)
def run(name):
    try: CASES[name](); return name, None
    except Failure as error: return name, str(error)
    except Exception: return name, "脚本异常：" + traceback.format_exc()[-500:]
with ThreadPoolExecutor(4) as pool: results = list(pool.map(run, chosen))
failed = [r for r in results if r[1]]
for name, error in results: print(("失败" if error else "通过"), name, "" if not error else "· " + error.replace("\n", " "))
print(f"{len(results) - len(failed)}/{len(results)} 通过" + (f"；文件在 {ROOT}" if args.keep else ""))
if not args.keep: shutil.rmtree(ROOT)
sys.exit(1 if failed else 0)
