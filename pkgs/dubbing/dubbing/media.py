"""ffmpeg helpers, chunk planning and HLS playlist handling (pure functions
where possible, so tests/test_media.py covers them without a server).

Every ffmpeg/ffprobe call goes through `run()`: argv lists only (never a
shell), and inputs that come from a torrent are opened with
SAFE_INPUT in front: the file protocol only and no playlist/concat style
demuxers, so a crafted file cannot make ffmpeg read other files or URLs.
"""
import json
import math
import os
import re
import subprocess

FFMPEG = os.environ.get("DUB_FFMPEG", "ffmpeg")
FFPROBE = os.environ.get("DUB_FFPROBE", "ffprobe")

# The demuxers a torrent's file may be opened as: containers only, none
# that refers to other files or URLs (hls, concat, dash, image2, ...).
SAFE_FORMATS = "matroska,webm,mov,mp4,m4a,3gp,3g2,mj2,avi,mpegts,flv,ogg,flac,wav,mp3,aac,ac3,eac3,dts,truehd,asf,mpeg,mpegvideo,w64"


def run(argv, timeout=None, **kw):
    """Run argv (a list, never a shell); raise with stderr's tail on failure."""
    assert isinstance(argv, list) and all(isinstance(a, str) for a in argv), argv
    p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout, **kw)
    if p.returncode != 0:
        tail = p.stderr.decode(errors="replace")[-2000:]
        raise RuntimeError(f"{os.path.basename(argv[0])} exited {p.returncode}: {tail}")
    return p.stdout


def untrusted_input(path):
    """ffmpeg input arguments for a file that came from a torrent: an
    absolute path (a name starting with '-' or 'proto:' cannot be read as an
    option or a URL), only the file protocol, only container demuxers."""
    path = os.path.abspath(path)
    return ["-protocol_whitelist", "file", "-format_whitelist", SAFE_FORMATS, "-i", "file:" + path]


def worker_audio(path):
    """ffmpeg input arguments for audio the GPU worker made (FLAC/WAV only):
    a compromised worker cannot hand ffmpeg a playlist that reads files."""
    return ["-protocol_whitelist", "file", "-format_whitelist", "flac,wav", "-i", "file:" + os.path.abspath(path)]


def probe(path):
    out = run([FFPROBE, "-v", "error", "-protocol_whitelist", "file", "-format_whitelist", SAFE_FORMATS,
               "-show_format", "-show_streams", "-of", "json", "file:" + os.path.abspath(path)], timeout=300)
    d = json.loads(out)
    streams = d.get("streams", [])
    video = next((s for s in streams if s.get("codec_type") == "video" and not s.get("disposition", {}).get("attached_pic")), None)
    audios = [s for s in streams if s.get("codec_type") == "audio"]
    duration = float(d.get("format", {}).get("duration") or 0)
    # ffmpeg shifts every output so the input's earliest stream starts at 0
    start = float(d.get("format", {}).get("start_time") or 0)
    return {"duration": duration, "video": video, "audio": audios, "start": start}


def pick_audio(audios, prefer=("eng", "en")):
    """The original-language track: an English one if tagged, else the default, else the first."""
    if not audios:
        return None
    for s in audios:
        if (s.get("tags", {}).get("language") or "").lower() in prefer:
            return s
    for s in audios:
        if s.get("disposition", {}).get("default"):
            return s
    return audios[0]


def codec_string(video):
    """RFC 6381 codec of an H.264 stream (best effort; None: leave CODECS out)."""
    if not video or video.get("codec_name") != "h264":
        return None
    prof = {"Baseline": 0x42, "Constrained Baseline": 0x42, "Main": 0x4D, "High": 0x64, "High 10": 0x6E}.get(video.get("profile"))
    level = video.get("level")
    if prof is None or not isinstance(level, int) or level <= 0:
        return None
    return "avc1.%02X00%02X" % (prof, level)


# ---- chunk planning --------------------------------------------------------

def speech_gaps(segments, duration, min_gap=0.3):
    """(midpoint, length) of every pause between speech segments."""
    gaps = []
    end = 0.0
    for s in sorted(segments, key=lambda s: float(s["start"])):
        st, en = float(s["start"]), float(s["end"])
        if st - end >= min_gap:
            gaps.append(((end + st) / 2, st - end))
        end = max(end, en)
    if duration - end >= min_gap:
        gaps.append(((end + duration) / 2, duration - end))
    return gaps


def plan_chunks(duration, segments, target=180.0, lo=120.0, hi=360.0, first_target=60.0, first_lo=30.0):
    """Cut the film into chunks for the voice stage, front to back: each cut
    in a pause between lines, as close to `target` seconds after the last
    cut as a pause allows, never shorter than `lo` nor longer than `hi`
    (no pause in the window: a hard cut at `target`). The first chunk aims
    at `first_target` so the first dubbed minute is playable early.
    Returns [(start, end)] covering [0, duration]."""
    if duration <= 0:
        return []
    gaps = speech_gaps(segments, duration)
    cuts, pos, first = [], 0.0, True
    while True:
        t, l, h = (first_target, first_lo, hi) if first else (target, lo, hi)
        if duration - pos <= (h if not first else max(first_target * 1.5, first_lo)):
            break
        window = [g for g in gaps if pos + l <= g[0] <= pos + h]
        if window:
            # long pauses near the target win; a minute off costs one second of pause
            cut = max(window, key=lambda g: min(g[1], 3.0) - abs(g[0] - (pos + t)) / 60.0)[0]
        else:
            cut = pos + t
        cut = round(cut, 3)
        if duration - cut < 1.0:
            break
        cuts.append(cut)
        pos, first = cut, False
    bounds = [0.0] + cuts + [round(duration, 3)]
    return list(zip(bounds[:-1], bounds[1:]))


def segments_in(segments, start, end):
    """The script lines whose start falls in [start, end)."""
    return [s for s in segments if start <= float(s["start"]) < end]


# ---- HLS ---------------------------------------------------------------------

_SAFE_URI = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_.-]*$")


def parse_media_playlist(text):
    """[(duration, uri, map_uri)] of a media playlist ffmpeg wrote."""
    out, dur, mp = [], None, None
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("#EXT-X-MAP:"):
            m = re.search(r'URI="([^"]+)"', line)
            mp = m.group(1) if m else None
        elif line.startswith("#EXTINF:"):
            dur = float(line[8:].split(",")[0])
        elif line and not line.startswith("#"):
            if dur is None or not _SAFE_URI.match(line) or (mp and not _SAFE_URI.match(mp)):
                raise ValueError(f"unexpected playlist line {line!r}")
            out.append((dur, line, mp))
            dur = None
    return out


def target_duration(entries):
    return max(1, math.ceil(max((d for d, _, _ in entries), default=6) + 0.001))


def render_media_playlist(entries, prefix, complete, until=None, target=None):
    """An EVENT playlist of `entries` (duration, uri, map_uri), URIs under
    `prefix/`; with `until` (seconds) only the segments starting before it.
    `complete`: #EXT-X-ENDLIST (the player stops reloading)."""
    lines = ["#EXTM3U", "#EXT-X-VERSION:7", f"#EXT-X-TARGETDURATION:{target or target_duration(entries)}",
             "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:EVENT", "#EXT-X-INDEPENDENT-SEGMENTS",
             "#EXT-X-START:TIME-OFFSET=0,PRECISE=YES"]
    t, cur_map = 0.0, None
    for d, uri, mp in entries:
        if until is not None and not complete and t >= until - 0.01:
            break
        if mp and mp != cur_map:
            lines.append(f'#EXT-X-MAP:URI="{prefix}/{mp}"')
            cur_map = mp
        lines.append(f"#EXTINF:{d:.6f},")
        lines.append(f"{prefix}/{uri}")
        t += d
    if complete:
        lines.append("#EXT-X-ENDLIST")
    return "\n".join(lines) + "\n"


def render_master(audio_tracks, video_uri, bandwidth, codecs=None):
    """audio_tracks: [(name, lang, uri, default)]."""
    lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"]
    for name, lang, uri, default in audio_tracks:
        d = "YES" if default else "NO"
        lines.append(f'#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="{name}",LANGUAGE="{lang}",'
                     f'DEFAULT={d},AUTOSELECT={d},CHANNELS="2",URI="{uri}"')
    c = f',CODECS="{codecs},mp4a.40.2"' if codecs else ""
    lines.append(f'#EXT-X-STREAM-INF:BANDWIDTH={int(bandwidth)}{c},AUDIO="aud"')
    lines.append(video_uri)
    return "\n".join(lines) + "\n"


def hls_args(seg_prefix, init_name, playlist, ts_offset=None):
    """ffmpeg output arguments for fMP4 HLS (one VOD playlist per call)."""
    a = []
    if ts_offset and ts_offset > 0:
        a += ["-output_ts_offset", f"{ts_offset:.3f}"]
    return a + ["-f", "hls", "-hls_time", "6", "-hls_segment_type", "fmp4", "-hls_playlist_type", "vod",
                "-hls_fmp4_init_filename", init_name, "-hls_segment_filename", seg_prefix + "%03d.m4s",
                "-hls_flags", "independent_segments", playlist]


def encode_chunk_audio(wav, outdir, idx, start):
    """Encode one mixed chunk as AAC fMP4 segments whose timestamps continue
    the film's (decode time = chunk start). Returns parsed entries."""
    name = f"c{idx:04d}"
    run([FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", "file:" + os.path.abspath(wav),
         "-c:a", "aac", "-b:a", "160k", "-ac", "2", "-ar", "48000"]
        + hls_args(os.path.join(outdir, name + "-"), name + "-init.mp4", os.path.join(outdir, name + ".m3u8"), ts_offset=start),
        timeout=1800)
    with open(os.path.join(outdir, name + ".m3u8")) as f:
        return parse_media_playlist(f.read())
