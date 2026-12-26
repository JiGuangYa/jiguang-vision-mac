#!/usr/bin/env python3
"""End-to-end acceptance of processing only a part of a video (--start/--end).

The yardstick is the same job without a range: the pictures of a range job must
be exactly the matching slice of the full job. Every source picture carries its
number as black and white bars. Shares the helpers of video-container-test.py.
  video-range-test.py <jgv-cli> <Resources dir> --baseline <v1.9.0 jgv-cli> [--only a,b] [--keep]
"""
import array, math, re, time
from pathlib import Path
shared, runner = (Path(__file__).with_name("video-container-test.py").read_text().split(mark)[part] for mark, part in (('@case("srt-plain")', 0), ("\nchosen = args.only", 1)))
exec(compile(shared, "video-container-test.py", "exec"))
X264 = ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "12"]
BITS = 10


def numbered(path, seconds, fps=FPS, extra=(), maps=("-map", "0"), filters="", codec=("-c:a", "aac")):
    """Bar i of picture n is white when bit i of n is set; a chirp makes every moment of the sound different."""
    bars = f"color=black:size={BITS * 16}x32:rate={fps}:duration={seconds},format=gray,geq=lum='if(mod(floor(N/pow(2,floor(X/16))),2),235,16)'"
    ff("-f", "lavfi", "-i", bars, *extra, *maps, *(["-vf", filters, "-fps_mode", "vfr"] if filters else []), *X264, "-g", "48", *codec, path)
def chirp(seconds): return ["-f", "lavfi", "-i", f"aevalsrc='0.5*sin(2*PI*(300+40*t)*t)':sample_rate=48000:duration={seconds}"]


def numbers(path):
    raw = subprocess.run([FFMPEG, "-v", "error", "-i", str(path), "-map", "0:v:0", "-vf", f"scale={BITS}:1:flags=area,format=gray", "-fps_mode", "passthrough", "-f", "rawvideo", "-"], capture_output=True).stdout
    return [sum(1 << b for b in range(BITS) if raw[i + b] > 125) for i in range(0, len(raw), BITS)]


def sound(path):
    """8 kHz samples counted from the first picture. Decoded frames, unlike packets, leave out the encoder's priming samples."""
    origin = packets(path, "v:0")[0][0]; first = float(probe(path, "-select_streams", "a:0", "-read_intervals", "%+#4", "-show_frames")["frames"][0]["pts_time"]) - origin
    raw = subprocess.run([FFMPEG, "-v", "error", "-i", str(path), "-map", "0:a:0", "-ac", "1", "-ar", "8000", "-f", "s16le", "-"], capture_output=True).stdout
    samples = array.array("h", raw); shift = round(first * 8000)
    return array.array("h", [0] * shift) + samples if shift > 0 else samples[-shift:]


def in_sync(source, output, start, length):
    """The sound of the range lies under the same pictures as in the source."""
    a, b = sound(source), sound(output); need(abs(len(b) / 8000 - length) <= 0.06, f"声音应为 {length:.2f} 秒，实际 {len(b) / 8000:.2f}")
    for at in (0.15, length / 2, length - 0.35):
        piece = b[int(at * 8000):int(at * 8000) + 1200]; begin = int((start + at) * 8000); scores = {}
        for lag in range(-480, 481, 4):
            other = a[max(0, begin + lag):begin + lag + 1200]; scores[lag] = sum(abs(x - y) for x, y in zip(piece, other)) / len(piece)
        lag = min(scores, key=scores.get); need(abs(lag) <= 160, f"{at:.2f} 秒处声音与画面错开 {lag / 8:.0f} ms")


def seconds_of(path): return float(probe(path, "-show_format")["format"]["duration"])
def span(a, b): return ("--start", str(a), "--end", str(b))
def same(found, wanted):
    need(found == wanted, f"画面应为 {wanted[:1]}…{wanted[-1:]} 共 {len(wanted)} 帧，实际 {found[:1]}…{found[-1:]} 共 {len(found)} 帧" + next((f"，第 {i + 1} 帧应为 {b} 实为 {a}" for i, (a, b) in enumerate(zip(found, wanted)) if a != b), ""))


@case("middle")
def _():
    """Pictures, sound, subtitles and chapters are cut alike and start at zero."""
    meta = ROOT / "middle.txt"; meta.write_text(";FFMETADATA1\n" + "".join(f"[CHAPTER]\nTIMEBASE=1/1000\nSTART={a}\nEND={b}\ntitle={t}\n" for a, b, t in ((0, 2000, "One"), (2000, 4000, "Two"), (4000, 7000, "Three"), (7000, 10000, "Four"))))
    lines = srt("middle", (0.5, 1.5, "before"), (2.0, 3.0, "across the start"), (4.0, 4.5, "inside"), (5.5, 7.5, "across the end"), (8.0, 9.0, "after"))
    s = ROOT / "middle.mkv"; numbered(s, 10, extra=[*chirp(10), "-i", lines, "-i", meta], maps=("-map", "0", "-map", "1", "-map", "2", "-map_metadata", "3", "-map_chapters", "3"), codec=("-c:a", "aac", "-c:s", "srt"))
    for container in ("mp4", "mkv"):
        o, _ = job(f"middle-{container}", s, *span(2.5, 6), "--container", container); same(numbers(o), list(range(60, 144))); frames_ok(o, 84); in_sync(s, o, 2.5, 3.5)
        found = cues(o); need(len(found) == 3 and all(abs(x - y) <= 0.05 for f, w in zip(found, ((0, 0.5), (1.5, 2.0), (3.0, 3.5))) for x, y in zip(f, w)), f"字幕时间：{found}")
        found = [(round(float(c["start_time"]), 1), round(float(c["end_time"]), 1), c["tags"].get("title")) for c in probe(o, "-show_chapters")["chapters"]]
        need(found == [(0.0, 1.5, "Two"), (1.5, 3.5, "Three")], f"章节：{found}"); need(seconds_of(o) <= 3.6, f"成品长 {seconds_of(o)} 秒")


@case("open-ends")
def _():
    s = ROOT / "open.mp4"; numbered(s, 6, extra=chirp(6), maps=("-map", "0", "-map", "1"))
    o, _ = job("open-start", s, "--start", "4"); same(numbers(o), list(range(96, 144))); in_sync(s, o, 4, 2)
    o, _ = job("open-end", s, "--end", "00:00:01.5"); same(numbers(o), list(range(36))); in_sync(s, o, 0, 1.5)
    o, _ = job("past-end", s, *span(5, 99)); same(numbers(o), list(range(120, 144)))


@case("silent-one-frame")
def _():
    s = ROOT / "silent.mp4"; numbered(s, 3); o, _ = job("one-frame", s, *span(1, 1.04)); same(numbers(o), [24]); o, _ = job("few-frames", s, *span(1.01, 1.2)); same(numbers(o), list(range(25, 29)))


@case("whole-unchanged")
def _():
    """Without a range nothing changes; the range 0…length is the whole video."""
    s = ROOT / "whole.mp4"; numbered(s, 3, extra=chirp(3), maps=("-map", "0", "-map", "1")); old, _ = job("whole-old", s, cli=args.baseline); new, _ = job("whole-new", s); full, _ = job("whole-range", s, *span(0, 3))
    def content(p): return [subprocess.run([FFMPEG, "-v", "error", "-i", str(p), "-map", m, "-f", "md5", "-"], capture_output=True, text=True).stdout for m in ("0:v", "0:a")]
    need(content(old) == content(new), "没有设范围时成品与 v1.9.0 不同"); same(numbers(full), list(range(72)))


@case("rates")
def _():
    """Uneven rates and 59.94 fps: the range is the slice of the full job."""
    uneven = ROOT / "uneven.mp4"; numbered(uneven, 8, filters="select='not(mod(n,3))+between(mod(n,50),0,20)'"); ntsc = ROOT / "ntsc.mp4"; numbered(ntsc, 6, fps="60000/1001")
    for s in (uneven, ntsc):
        f, _ = job(f"full-{s.stem}", s); full = numbers(f); rate = eval(streams(f, "video")[0]["avg_frame_rate"])
        for a, b in ((2.2, 4.7), (3.0, 5.0)):
            o, _ = job(f"part-{s.stem}-{a}", s, *span(a, b)); first, last = math.ceil(a * rate - 1e-3), math.ceil(b * rate - 1e-3); same(numbers(o), full[first:last]); frames_ok(o, last - first, rate)


@case("interpolated")
def _():
    s = ROOT / "smooth.mp4"; numbered(s, 5, extra=chirp(5), maps=("-map", "0", "-map", "1"))
    for name, options, command, factor in (("double", ("--fps-factor", "2"), "interpolate", 1), ("enhance", ("--scale", "2", "--model", "realesr-animevideov3", "--fps-factor", "2"), "enhance", 1), ("slow", ("--slow-motion", "2", "--interpolation-engine", "rife"), "interpolate", 2)):
        o, _ = job(f"smooth-{name}", s, *options, *span(2, 3.5), command=command); found = numbers(o); same(found[::2], list(range(48, 84))); need(len(found) == 72, f"应有 72 帧，实际 {len(found)}")
        need(abs(seconds_of(o) - 1.5 * factor) <= 0.06, f"成品长 {seconds_of(o)} 秒")
        if factor == 1: in_sync(s, o, 2, 1.5)


@case("late-streams")
def _():
    """Times count from the first picture even when sound or picture starts late."""
    base = ROOT / "late-base.mp4"; numbered(base, 5)
    for name, before, after in (("picture", ["-itsoffset", "0.7"], []), ("sound", [], ["-itsoffset", "0.7"])):
        s = ROOT / f"late-{name}.mkv"; ff(*before, "-i", base, *after, *chirp(6), "-map", "0", "-map", "1", "-c:v", "copy", "-c:a", "aac", s)
        o, _ = job(f"late-{name}", s, *span(2, 4)); same(numbers(o), list(range(48, 96))); in_sync(s, o, 2, 2)


@case("sound-sources")
def _():
    """No codec, sample rate or late start of the sound may shift it."""
    for codec, rate, offset, start, length, extension in (("libmp3lame", 44100, 0.3, 1.375, 2.25, "mkv"), ("libopus", 48000, 1.1, 2, 1.875, "mkv"), ("ac3", 48000, 0, 1.75, 2, "mkv"), ("aac", 44100, 0, 0.875, 2, "mp4"), ("flac", 48000, 0.45, 2.625, 1.5, "mkv")):
        base = ROOT / f"sound-{codec}-base.mp4"; numbered(base, 6); s = ROOT / f"sound-{codec}.{extension}"
        ff("-i", base, "-itsoffset", offset, *chirp(7), "-itsoffset", offset, *chirp(7), "-map", "0", "-map", "1", "-map", "2", "-c:v", "copy", "-c:a", codec, "-ar", rate, "-metadata:s:a:1", "language=jpn", "-t", "6", s)
        o, _ = job(f"sound-{codec}", s, *span(start, start + length)); need(len(streams(o, "audio")) == 2 and streams(o, "audio")[1]["tags"].get("language") == "jpn", "第二条音轨或它的语言丢失")
        same(numbers(o), list(range(round(start * 24), round((start + length) * 24)))); in_sync(s, o, start, length)
        second = ROOT / f"sound-{codec}-second.mkv"; ff("-i", o, "-map", "0:v", "-map", "0:a:1", "-c", "copy", second); in_sync(s, second, start, length)


@case("two-subtitles")
def _():
    """Every track keeps its own lines, language and title."""
    s = ROOT / "tracks.mkv"; one = srt("tracks", (0.5, 1.0, "before"), (1.5, 2.5, "first across"), (3.0, 3.5, "first inside")); two = ass("tracks", (2.2, 2.8, "second inside"), (3.8, 5.0, "second across"))
    numbered(s, 6, extra=["-i", one, "-i", two], maps=("-map", "0", "-map", "1", "-map", "2", "-metadata:s:s:0", "language=chi", "-metadata:s:s:1", "language=eng", "-metadata:s:s:1", "title=Signs"), codec=("-c:s", "copy"))
    o, _ = job("tracks", s, *span(2, 4)); found = [cues(o, 0), cues(o, 1)]; tags = [t["tags"] for t in streams(o, "subtitle")]
    need([t.get("language") for t in tags] == ["chi", "eng"] and tags[1].get("title") == "Signs", f"字幕语言或标题：{tags}")
    for f, w in zip(found, (((0, 0.5), (1.0, 1.5)), ((0.2, 0.8), (1.8, 2.0)))): need(len(f) == len(w) and all(abs(x - y) <= 0.05 for a, b in zip(f, w) for x, y in zip(a, b)), f"字幕时间：{found}")
    for i, (words, absent) in enumerate((("first inside", "second"), ("second inside", "first"))):
        text = subprocess.run([FFMPEG, "-v", "error", "-i", str(o), "-map", f"0:s:{i}", "-f", "srt", "-"], capture_output=True, text=True).stdout; need(words in text and absent not in text and "before" not in text, f"第 {i + 1} 条字幕的内容：{text}")


@case("styled-subtitles")
def _():
    font = ROOT / "Fixture.ttf"; font.write_bytes(b"\0\1\0\0" + bytes(200)); s = ROOT / "styled.mkv"
    numbered(s, 6, extra=["-i", ass("styled", (0.5, 1.0, "before"), (1.5, 2.5, "{\\i1}across"), (3.0, 3.5, "inside"))], maps=("-map", "0", "-map", "1", "-attach", font, "-metadata:s:t", "mimetype=application/x-truetype-font"), codec=("-c:s", "ass"))
    o, _ = job("styled", s, *span(2, 4)); need(o.suffix == ".mkv" and streams(o, "attachment") and tracks(o)[0][0] == "ass", "样式字幕或字体没有保留"); found = cues(o)
    need(len(found) == 2 and abs(found[0][0]) <= 0.05 and abs(found[0][1] - 0.5) <= 0.05 and abs(found[1][0] - 1) <= 0.05, f"字幕时间：{found}")


@case("only-the-part")
def _():
    """Two seconds at the end of a long video cost about two seconds of work."""
    s = ROOT / "long.mp4"; numbered(s, 1200, extra=chirp(1200), maps=("-map", "0", "-map", "1")); began = time.time()
    o, log = job("long", s, *span(1190, 1192)); same(numbers(o), [n % (1 << BITS) for n in range(28560, 28608)]); need("48" in log and "28800" not in log.split("分段")[-1], "处理时按整个视频计算帧数")
    began = time.time(); job("short", s, *span(2, 4)); short = time.time() - began; began = time.time(); job("long-again", s, *span(1190, 1192)); need(time.time() - began <= short + 6, f"结尾 2 秒用了 {time.time() - began:.0f} 秒，开头 2 秒只用 {short:.0f} 秒")


@case("refused")
def _():
    s = ROOT / "refused.mp4"; numbered(s, 2); picture = ROOT / "refused.png"; ff("-i", s, "-frames:v", "1", picture); out = ROOT / "refused-out"; out.mkdir()
    for command, source, options in [("video-upscale", s, o) for o in (span(1, 1), span(1.5, 1), ("--start", "2.5"), ("--start", "-1"), ("--end", "abc"), ("--end", "0"), ("--start", "nan"), ("--start", "1:75"))] + [("image", picture, ("--start", "1"))]:
        result = subprocess.run([args.cli, command, str(source), "--output", str(out), *options], capture_output=True, text=True, env=ENV); log = result.stdout + result.stderr
        need(result.returncode != 0 and not list(out.iterdir()) and re.search("范围|--start|--end", log) and "未知选项" not in log, f"{command} {options}：返回 {result.returncode}，{log[-200:]}")


@case("chunks")
def _():
    """A range longer than one working chunk, in the middle and up to the end; interpolation sees no seam."""
    s = ROOT / "chunks.mp4"; numbered(s, 40, extra=chirp(40), maps=("-map", "0", "-map", "1"))
    for name, options, wanted in (("middle", span(3.5, 36), range(84, 864)), ("tail", ("--start", "4"), range(96, 960))):
        o, log = job(f"chunks-{name}", s, *options); need("分段 2/2" in log, "素材没有分段，用例失去意义"); same(numbers(o), list(wanted)); frames_ok(o, len(wanted)); in_sync(s, o, wanted[0] / 24, len(wanted) / 24)
    o, _ = job("chunks-smooth", s, "--target-fps", "60", *span(3.5, 36), command="interpolate"); found = numbers(o); need(abs(len(found) - 1950) <= 2, f"应有 1950 帧，实际 {len(found)}"); same(found[:1945:5], list(range(84, 862, 2))); in_sync(s, o, 3.5, 32.5)


@case("mp4-subtitles")
def _():
    """MP4 text subtitles, which Matroska cannot hold as they are."""
    s = ROOT / "timed.mp4"; numbered(s, 6, extra=[*chirp(6), "-i", srt("timed", (0.5, 1.0, "before"), (1.5, 2.5, "<i>across</i>"), (3.0, 3.5, "inside"))], maps=("-map", "0", "-map", "1", "-map", "2", "-metadata:s:s:0", "language=fra"), codec=("-c:a", "aac", "-c:s", "mov_text"))
    for container, codec in (("mp4", "mov_text"), ("mkv", "subrip")):
        o, _ = job(f"timed-{container}", s, *span(2, 4), "--container", container); same(numbers(o), list(range(48, 96))); found = cues(o); need(tracks(o)[0][:2] == (codec, "fra"), f"字幕：{tracks(o)}")
        need(len(found) == 2 and all(abs(x - y) <= 0.05 for f, w in zip(found, ((0, 0.5), (1.0, 1.5))) for x, y in zip(f, w)), f"字幕时间：{found}")
        text = subprocess.run([FFMPEG, "-v", "error", "-i", str(o), "-map", "0:s:0", "-f", "srt", "-"], capture_output=True, text=True).stdout; need("<i>across</i>" in text and "inside" in text and "before" not in text, f"字幕内容：{text}")


@case("long-line")
def _():
    """A line that appeared long before the range is still on screen."""
    s = ROOT / "long-line.mkv"; numbered(s, 12, extra=[*chirp(12), "-i", srt("long-line", (0.5, 11.0, "long"), (9.5, 10.0, "short"))], maps=("-map", "0", "-map", "1", "-map", "2"), codec=("-c:a", "aac", "-c:s", "srt"))
    o, _ = job("long-line", s, *span(9, 10.5), "--container", "mkv"); found = cues(o); need(len(found) == 2 and all(abs(x - y) <= 0.05 for f, w in zip(found, ((0, 1.5), (0.5, 1.0))) for x, y in zip(f, w)), f"字幕时间：{found}")


@case("silent-sources")
def _():
    """Without sound nothing else fixes the zero of subtitles and chapters."""
    meta = ROOT / "quiet.txt"; meta.write_text(";FFMETADATA1\n" + "".join(f"[CHAPTER]\nTIMEBASE=1/1000\nSTART={a}\nEND={b}\ntitle={t}\n" for a, b, t in ((0, 3000, "One"), (3000, 6000, "Two \\= 2"))))
    lines = ROOT / "quiet-lines.mkv"; numbered(lines, 6, extra=["-i", srt("quiet", (0.5, 1.0, "before"), (3.2, 3.6, "inside")), "-i", meta], maps=("-map", "0", "-map", "1", "-map_metadata", "2", "-map_chapters", "2"), codec=("-c:s", "srt"))
    bare = ROOT / "quiet-bare.mp4"; numbered(bare, 6, extra=["-i", meta], maps=("-map", "0:v", "-map_metadata", "1", "-map_chapters", "1"))
    for s, container in ((lines, "mp4"), (lines, "mkv"), (bare, "mp4"), (bare, "mkv")):
        o, _ = job(f"{s.stem}-{container}", s, *span(2, 4), "--container", container); same(numbers(o), list(range(48, 96))); need(not streams(o, "audio"), "多出了一条音轨")
        found = [(round(float(c["start_time"]), 1), round(float(c["end_time"]), 1), c["tags"].get("title")) for c in probe(o, "-show_chapters")["chapters"]]; need(found == [(0.0, 1.0, "One"), (1.0, 2.0, "Two = 2")], f"章节：{found}")
        if s == lines: found = cues(o); need(len(found) == 1 and abs(found[0][0] - 1.2) <= 0.05 and abs(found[0][1] - 1.6) <= 0.05, f"字幕时间：{found}")


@case("nothing-there")
def _():
    """A track without a line in the range is left out and said to be; sound that ended earlier becomes silence."""
    s = ROOT / "gone.mkv"; numbered(s, 8, extra=[*chirp(3), *chirp(8), "-i", srt("gone", (0.5, 1.0, "before")), "-i", srt("stays", (5.5, 6.0, "inside"))], maps=("-map", "0", "-map", "1", "-map", "2", "-map", "3", "-map", "4", "-metadata:s:s:1", "language=eng"), codec=("-c:a", "aac", "-c:s", "srt"))
    for container in ("mp4", "mkv"):
        o, log = job(f"gone-{container}", s, *span(5, 7), "--container", container); same(numbers(o), list(range(120, 168))); need("没有字幕" in log, "没有说明略过了字幕"); found = cues(o); need(len(streams(o, "subtitle")) == 1 and tracks(o)[0][1] == "eng" and len(found) == 1 and abs(found[0][0] - 0.5) <= 0.05, f"字幕：{tracks(o)} {found}")
        need(len(streams(o, "audio")) == 2, "音轨数量不对"); quiet = sound(o); need(max(map(abs, quiet)) < 200 and abs(len(quiet) / 8000 - 2) < 0.06, "已结束的音轨应是静音"); second = ROOT / f"gone-second-{container}.mkv"; ff("-i", o, "-map", "0:v", "-map", "0:a:1", "-c", "copy", second)
        plain = ROOT / f"gone-plain-{container}.mkv"; ff("-i", s, "-map", "0:v", "-map", "0:a:1", "-c", "copy", plain); in_sync(plain, second, 5, 2)


@case("far-clock")
def _():
    """A recording whose clock starts at an hour, as camcorders and broadcasts write it."""
    s = ROOT / "far.ts"; numbered(s, 10, extra=[*chirp(10), "-output_ts_offset", "3600"], maps=("-map", "0", "-map", "1")); need(packets(s, "v:0")[0][0] > 3000, "素材的时钟应从一小时开始")
    o, _ = job("far", s, *span(7, 9)); same(numbers(o), list(range(168, 216))); in_sync(s, o, 7, 2)


@case("picture-subtitles")
def _():
    """Picture subtitles cannot be cut: said before the work starts, and the other tracks stay."""
    s = ROOT / "bitmap.mkv"; numbered(s, 6, extra=["-i", pgs("bitmap", (2.5, 3.0), width=160, height=128), "-i", srt("bitmap", (2.5, 3.0, "text"))], maps=("-map", "0", "-map", "1", "-map", "2"), codec=("-c:s:0", "copy", "-c:s:1", "srt"))
    o, log = job("bitmap", s, *span(2, 4)); need(o.suffix == ".mp4" and [t[0] for t in tracks(o)] == ["mov_text"], f"字幕：{o.suffix} {tracks(o)}"); need("图形字幕" in log and log.index("图形字幕") < log.index("提取画面"), "应在处理前说明图形字幕不保留"); found = cues(o); need(len(found) == 1 and abs(found[0][0] - 0.5) <= 0.05, f"字幕时间：{found}")


@case("labels")
def _():
    """The labels of the file and of its tracks are those of the job without a range."""
    for extension in ("mp4", "mkv"):
        s = ROOT / f"labels.{extension}"; numbered(s, 4, extra=[*chirp(4), *chirp(4)], maps=("-map", "0", "-map", "1", "-map", "2", "-metadata", "title=Holiday", "-metadata", "comment=shot by hand", "-metadata", "creation_time=2020-01-02T03:04:05Z", "-metadata", "artist=Someone", "-metadata:s:a:0", "language=jpn", "-metadata:s:a:1", "language=eng", "-metadata:s:a:1", "title=Commentary", "-metadata:s:a:1", "handler_name=Commentary", "-disposition:a:0", "0", "-disposition:a:1", "default"))
        def labels(p):
            d = probe(p, "-show_streams", "-show_format"); skip = ("DURATION", "encoder", "ENCODER", "vendor_id")
            return [{k: v for k, v in x.get("tags", {}).items() if k not in skip} for x in [d["format"], *d["streams"]]] + [(x["disposition"]["default"], x["disposition"]["forced"]) for x in d["streams"]]
        for container in ("mp4", "mkv"):
            whole, _ = job(f"labels-{extension}-{container}-whole", s, "--container", container); part, _ = job(f"labels-{extension}-{container}-part", s, *span(1, 3), "--container", container); need(labels(whole) == labels(part), f"{extension}→{container} 标签不同：\n整段 {labels(whole)}\n范围 {labels(part)}")


@case("still-passage")
def _():
    """A passage that really stands still is not taken for a fault, wherever the range begins."""
    gap = "select='not(between(t,6.02,9.98))'"
    for name, filters in (("repeated", gap + ",fps=24"), ("gap", gap)):
        s = ROOT / f"still-{name}.mp4"; numbered(s, 12, extra=chirp(12), maps=("-map", "0", "-map", "1"), filters=filters)
        for a, b in ((5, 11.5), (7, 11)):
            o, _ = job(f"still-{name}-{a}", s, *span(a, b)); found = numbers(o); need(abs(len(found) - (b - a) * 24) <= 1 and len(set(found)) < len(found) / 1.5 and found[-1] >= 262, f"画面：{found}"); in_sync(s, o, a, b - a)


@case("unequal-tracks")
def _():
    """Sound that outlasts the pictures, or a track that starts late, does not change how long the pictures are said to be."""
    def job_of(name, s, wanted, *options, synced=None):
        o, _ = job(name, s, *options); same(numbers(o), list(wanted)); frames_ok(o, len(wanted))
        if synced: in_sync(s, o, *synced)
    base, long = ROOT / "unequal-base.mp4", ROOT / "unequal-long.mp4"; numbered(base, 5); numbered(long, 30); untagged = {}
    for name, pictures, seconds in (("short", base, 10), ("chunks", long, 40)):
        whole = ROOT / f"unequal-{name}-tagged.mkv"; ff("-i", pictures, *chirp(seconds), "-map", "0", "-map", "1", "-c:v", "copy", "-c:a", "aac", whole); data = whole.read_bytes(); at = data.index(b"DURATION")
        s = untagged[name] = ROOT / f"unequal-{name}.mkv"; s.write_bytes(data[:at] + b"XXXXXXXX" + data[at + 8:]); need("DURATION" not in streams(s, "video")[0]["tags"], "素材的画面轨仍有时长标签")
    job_of("unequal-past-end", untagged["short"], range(96, 120), *span(4, 8)); job_of("unequal-tail", untagged["short"], range(48, 120), "--start", "2", synced=(2, 3)); job_of("unequal-whole", untagged["short"], range(120)); job_of("unequal-chunks", untagged["chunks"], range(720))
    live = ROOT / "unequal-live.mkv"; ff("-i", base, *chirp(5), "-map", "0", "-map", "1", "-c:v", "copy", "-c:a", "aac", "-f", "matroska", "-live", "1", live); need("duration" not in probe(live, "-show_format")["format"], "素材应没有总时长"); job_of("unequal-live", live, range(24, 72), *span(1, 3), synced=(1, 2))
    for late in (0.7, 3):
        s = ROOT / f"unequal-picture-{late}.mkv"; ff("-itsoffset", late, "-i", base, *chirp(9), "-map", "0", "-map", "1", "-c:v", "copy", "-c:a", "aac", s); job_of(f"unequal-picture-{late}-whole", s, range(120)); job_of(f"unequal-picture-{late}-part", s, range(96, 120), *span(4, 5.5))
    for seconds in (2, 6):
        s = ROOT / f"unequal-sound-{seconds}.mkv"; ff("-i", base, "-itsoffset", "2", *chirp(seconds), "-map", "0", "-map", "1", "-c:v", "copy", "-c:a", "aac", "-t", "5", s)
        for container in ("mp4", "mkv"): job_of(f"unequal-sound-{seconds}-{container}", s, range(120), "--container", container)


exec(compile("chosen = args.only" + runner, "video-container-test.py", "exec"))
