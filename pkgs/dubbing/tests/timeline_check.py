"""Check a served dub playlist: one EXT-X-MAP, and every fragment's decode
time (tfdt) equals the playlist's running time (within one AAC frame), so
players place each chunk where the film is.

Usage: timeline_check.py PLAYLIST_URL [--map FROM=TO] [--header 'K: V'] [--offset S]
Exit 0: the track is on the film's timeline. Live jobs so far have
av_offset 0 (dubd's job meta; not in the API): pass it with --offset otherwise.
"""
import argparse
import sys
import urllib.request

from dubbing import media


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("url")
    ap.add_argument("--map", action="append", default=[])
    ap.add_argument("--header", action="append", default=[])
    ap.add_argument("--offset", type=float, default=0.0,
                    help="the job's av_offset (s): the dub sits where the source put its audio")
    a = ap.parse_args()
    headers = dict(h.split(": ", 1) for h in a.header)
    maps = [m.split("=", 1) for m in a.map]

    def get(url):
        for src, dst in maps:
            if url.startswith(src):
                url = dst + url[len(src):]
        with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=60) as r:
            return r.read()

    pl = get(a.url).decode()
    maps_ = [l for l in pl.splitlines() if l.startswith("#EXT-X-MAP")]
    if not maps_:
        sys.exit("no EXT-X-MAP")
    init_url = maps_[0].split('URI="')[1].split('"')[0]
    scale = media.mp4_timescale(get(init_url))
    t, dur, bad, n = max(0.0, a.offset), 0.0, [], 0
    for line in pl.splitlines():
        if line.startswith("#EXTINF:"):
            dur = float(line[8:].split(",")[0])
        elif line and not line.startswith("#"):
            (tf,) = media.fragment_times(get(line))
            if abs(tf / scale - t) > 1024 / 48000 + 1e-3:
                bad.append((line.rsplit("/", 1)[-1], round(tf / scale, 3), round(t, 3)))
            t += dur
            n += 1
    print(f"{n} fragments, {len(maps_)} EXT-X-MAP, running time {t:.3f} s, off the timeline: {bad[:5]}")
    sys.exit(0 if n and len(maps_) == 1 and not bad else 1)


if __name__ == "__main__":
    main()
