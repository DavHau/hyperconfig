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


def pick_audio(audios, prefer=("eng", "en"), strict=False):
    """The original-language track: an English one if tagged, else the
    default, else the first. `strict`: a stream tagged `prefer` or None (a
    reference track; commentary tracks are skipped by their title)."""
    if not audios:
        return None
    tagged = [s for s in audios if (s.get("tags", {}).get("language") or "").lower() in prefer]
    plain = [s for s in tagged if "comment" not in (s.get("tags", {}).get("title") or "").lower()]
    if plain or tagged:
        return (plain or tagged)[0]
    if strict:
        return None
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


# ---- clip jobs ---------------------------------------------------------------

CLIP_MARGIN = 10.0   # seconds read around a section (the cut is frame-exact later)
CLIP_CODECS = "avc1.64002A"   # what video_encode_args writes: High, level 4.2
HDR_TRANSFERS = ("smpte2084", "arib-std-b67")


def cut_remote(url, start, length, dst, progress=None, errlog=None, timeout=4 * 3600):
    """Read [start, start+length) of the film at `url` (Webtor's link on its
    local front: http only, container demuxers only) into `dst` (Matroska,
    stream copy, every stream but data/attachments, the film's timestamps
    kept with -copyts). The seek is by the container's index, so only the
    byte ranges around the section are requested. `progress(fraction)`
    returning False stops ffmpeg (the job was paused or deleted): returns
    False then, True when the section is complete. ffmpeg's messages go to
    `errlog` (a file: a pipe nobody reads could fill and stall it)."""
    tmp = dst + ".part.mkv"
    argv = [FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
            "-protocol_whitelist", "http,tcp", "-format_whitelist", SAFE_FORMATS,
            "-rw_timeout", "600000000", "-reconnect", "1", "-reconnect_on_network_error", "1",
            "-reconnect_delay_max", "30", "-ss", f"{max(0.0, start):.3f}", "-i", url, "-copyts",
            # with -copyts an output -t counts from the film's 0: -to is absolute
            "-to", f"{max(0.0, start) + length:.3f}", "-map", "0:v:0", "-map", "0:a", "-c", "copy",
            # the streams' language tags pick the original and the reference
            "-map_metadata:g", "-1",
            "-progress", "pipe:1", "-f", "matroska", "file:" + os.path.abspath(tmp)]
    errlog = errlog or os.devnull
    with open(errlog, "wb") as ef:
        p = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=ef)
        try:
            for line in p.stdout:
                k, _, v = line.decode(errors="replace").strip().partition("=")
                if k == "out_time_us" and v.isdigit() and progress:
                    # with -copyts out_time counts from the film's 0
                    if progress(min(1.0, max(0.0, (int(v) / 1e6 - start) / length))) is False:
                        p.kill()
                        p.wait()
                        return False
            rc = p.wait(timeout)
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
    if rc != 0:
        err = ""
        if errlog != os.devnull:
            with open(errlog, "rb") as f:
                err = f.read()[-2000:].decode(errors="replace")
        raise RuntimeError(f"ffmpeg exited {rc}: {err}")
    os.replace(tmp, dst)
    return True


def video_encode_args(video):
    """Encoder arguments for a clip's video: H.264 High, SDR, at most 1080
    lines, a key frame every 6 s (the HLS segment length): plays in every
    browser and on the TV whatever the release (AV1, HEVC, HDR) was."""
    vf = []
    if (video.get("color_transfer") or "") in HDR_TRANSFERS:
        vf += ["zscale=t=linear:npl=100", "format=gbrpf32le", "zscale=p=bt709",
               "tonemap=tonemap=hable:desat=0", "zscale=t=bt709:m=bt709:r=tv"]
    if int(video.get("height") or 0) > 1080 or int(video.get("width") or 0) > 1920:
        # inside 1920x1080 whatever the aspect (scope 3840x1600 -> 1920x800)
        vf.append("scale=w='min(1920,iw)':h='min(1080,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2")
    vf.append("format=yuv420p")
    return ["-vf", ",".join(vf), "-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-profile:v", "high",
            "-level:v", "4.2", "-maxrate", "12M", "-bufsize", "24M", "-force_key_frames", "expr:gte(t,n_forced*6)",
            "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709"]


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


def hls_args(seg_prefix, init_name, playlist):
    """ffmpeg output arguments for fMP4 HLS (one VOD playlist per call)."""
    return ["-f", "hls", "-hls_time", "6", "-hls_segment_type", "fmp4", "-hls_playlist_type", "vod",
            "-hls_fmp4_init_filename", init_name, "-hls_segment_filename", seg_prefix + "%03d.m4s",
            "-hls_flags", "independent_segments", playlist]


# ---- fMP4 timestamps -----------------------------------------------------------
#
# The dub track is encoded chunk by chunk, but players place a fragment by
# its decode time (tfdt), not by the playlist: every chunk's fragments must
# carry film time. ffmpeg's -output_ts_offset does NOT do that for fMP4 HLS:
# it keeps tfdt from 0 and writes the offset as an empty edit (elst) into the
# chunk's init segment, which hls.js and MSE ignore, so each chunk played
# from 0 again (seeking and A/V sync broke after the first chunk). Instead
# the fragments' tfdt (and sidx) are shifted here, and the edit lists are
# dropped from the init, so every chunk shares one init (DUB_INIT).

DUB_INIT = "dub-init.mp4"


def mp4_boxes(b, off=0, end=None):
    """(type, offset, header length, size) of the boxes in b[off:end]."""
    end = len(b) if end is None else end
    while off + 8 <= end:
        size = int.from_bytes(b[off:off + 4], "big")
        typ = b[off + 4:off + 8].decode("latin1")
        hdr = 8
        if size == 1:
            size, hdr = int.from_bytes(b[off + 8:off + 16], "big"), 16
        elif size == 0:
            size = end - off
        if size < hdr or off + size > end:
            raise ValueError(f"bad mp4 box {typ!r} at {off}")
        yield typ, off, hdr, size
        off += size


def _find(b, path, off=0, end=None):
    """Payload (start, end) of every box at `path` (a list of types)."""
    for typ, o, hdr, size in mp4_boxes(b, off, end):
        if typ == path[0]:
            if len(path) == 1:
                yield o + hdr, o + size
            else:
                yield from _find(b, path[1:], o + hdr, o + size)


def mp4_timescale(init):
    """The (first) track's media timescale of an init segment."""
    for s, _ in _find(init, ["moov", "trak", "mdia", "mdhd"]):
        return int.from_bytes(init[s + 20:s + 24] if init[s] == 1 else init[s + 12:s + 16], "big")
    raise ValueError("no mdhd in init segment")


def fragment_times(frag):
    """The tfdt (decode time, track timescale) of every traf in a fragment."""
    return [int.from_bytes(frag[s + 4:s + 12] if frag[s] == 1 else frag[s + 4:s + 8], "big")
            for s, _ in _find(frag, ["moof", "traf", "tfdt"])]


def shift_fragment(frag, ticks, timescale=None):
    """The fragment with `ticks` added to every tfdt and to the sidx's
    earliest presentation time (same size: the fields are patched in place;
    a sidx in another timescale than `timescale` is refused)."""
    b = bytearray(frag)

    def add(pos, width):
        v = int.from_bytes(b[pos:pos + width], "big") + ticks
        if not 0 <= v < 1 << (8 * width):
            raise ValueError("timestamp out of range")
        b[pos:pos + width] = v.to_bytes(width, "big")

    n = 0
    for s, _ in _find(b, ["moof", "traf", "tfdt"]):
        add(s + 4, 8 if b[s] == 1 else 4)
        n += 1
    if not n:
        raise ValueError("fragment without tfdt")
    for s, _ in _find(b, ["sidx"]):
        if timescale is not None and int.from_bytes(b[s + 8:s + 12], "big") != timescale:
            raise ValueError("sidx timescale differs from the track's")
        add(s + 12, 8 if b[s] == 1 else 4)
    return bytes(b)


def strip_edit_lists(init):
    """The init segment without its edts boxes (moov/trak sizes adjusted):
    decode time = presentation time, the way hls.js reads it anyway."""
    def rebuild(b, off, end):
        out = bytearray()
        for typ, o, hdr, size in mp4_boxes(b, off, end):
            if typ == "edts":
                continue
            if typ in ("moov", "trak") and hdr == 8:
                body = rebuild(b, o + 8, o + size)
                out += (len(body) + 8).to_bytes(4, "big") + typ.encode("latin1") + body
            else:
                out += b[o:o + size]
        return bytes(out)
    return rebuild(init, 0, len(init))


def write_atomic(path, data):
    tmp = path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    d = os.open(os.path.dirname(os.path.abspath(path)), os.O_RDONLY)
    try:
        os.fsync(d)
    finally:
        os.close(d)


def film_timeline(outdir, idx, entries, start, init_path, prefix="f", duration=None):
    """Move one encoded chunk onto the film's timeline: every fragment of
    `entries` (parsed from the chunk's ffmpeg playlist, files in outdir)
    is rewritten as `<prefix><idx>-NNN.m4s`, shifted so the first one's
    tfdt is `start` (seconds; whatever it was before, so a chunk that is
    already on the timeline stays put); the init (edit lists dropped) becomes the shared
    DUB_INIT when equal to it (the first chunk writes it), else its own
    `<prefix><idx>-init.mp4`. With `duration` (the chunk's length), the
    last EXTINF absorbs the encoder's priming, so the playlist's running
    time equals the decode time at every chunk boundary. Returns the
    entries under their new names; the old files are left to the caller."""
    with open(init_path, "rb") as f:
        init = strip_edit_lists(f.read())
    if not entries:
        return []
    with open(os.path.join(outdir, entries[0][1]), "rb") as f:
        first = fragment_times(f.read())[0]
    scale = mp4_timescale(init)
    ticks = round(max(0.0, start) * scale) - first
    shared = os.path.join(outdir, DUB_INIT)
    if not os.path.exists(shared):
        write_atomic(shared, init)
    with open(shared, "rb") as f:
        map_name = DUB_INIT if f.read() == init else f"{prefix}{idx:04d}-init.mp4"
    if map_name != DUB_INIT:
        write_atomic(os.path.join(outdir, map_name), init)
    out = []
    for n, (d, uri, _) in enumerate(entries):
        new = f"{prefix}{idx:04d}-{n:03d}.m4s"
        with open(os.path.join(outdir, uri), "rb") as f:
            write_atomic(os.path.join(outdir, new), shift_fragment(f.read(), ticks, scale))
        out.append((d, new, map_name))
    if duration is not None and out:
        last = duration - sum(d for d, _, _ in out[:-1])
        if 0 < last and abs(last - out[-1][0]) < 0.2:
            out[-1] = (round(last, 6), out[-1][1], out[-1][2])
    return out


def encode_chunk_audio(wav, outdir, idx, start, duration=None, prefix="f"):
    """Encode one mixed chunk as AAC fMP4 segments on the film's timeline
    (decode time = `start` seconds, ./film_timeline), named `<prefix><idx>-NNN.m4s`
    (a re-dub's prefix tells its fragments from the old ones). Returns parsed entries."""
    name = f"c{idx:04d}"
    run([FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", "file:" + os.path.abspath(wav),
         "-c:a", "aac", "-b:a", "160k", "-ac", "2", "-ar", "48000"]
        + hls_args(os.path.join(outdir, name + "-"), name + "-init.mp4", os.path.join(outdir, name + ".m3u8")),
        timeout=1800)
    with open(os.path.join(outdir, name + ".m3u8")) as f:
        raw = parse_media_playlist(f.read())
    out = film_timeline(outdir, idx, raw, start, os.path.join(outdir, name + "-init.mp4"), prefix=prefix, duration=duration)
    for _, uri, _ in raw:
        os.unlink(os.path.join(outdir, uri))
    for n in (name + "-init.mp4", name + ".m3u8"):
        os.unlink(os.path.join(outdir, n))
    return out
