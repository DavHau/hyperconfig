#!/usr/bin/env python3
"""The agents' shared speech-to-text server (./default.nix): one
faster-whisper model on the CPU behind an OpenAI-compatible
`POST /v1/audio/transcriptions`, so hermes' built-in `openai` STT provider
with a loopback base_url is the client.

Language: a request's own `language` wins; otherwise, with --languages
set, Whisper's language-ID probabilities are compared over those
languages only and the transcription runs in the most likely one (one
extra encoder pass); without --languages Whisper detects freely.

The listening socket comes from systemd (socket activation, fd 3); the
service itself has no network. --listen is for tests outside systemd.
With --idle-exit the server exits (status 0) after that many seconds
without a request and without an open connection; systemd keeps the
socket and starts it again on the next connection, which then waits for
the model to load.
Logs carry durations, languages and timings, never audio or text.
"""
import argparse, asyncio, io, itertools, logging, os, socket, time
from concurrent.futures import ThreadPoolExecutor

import av
import numpy as np
from aiohttp import web
from faster_whisper import WhisperModel

log = logging.getLogger("hermes-stt")
SR = 16000
TEXT_FIELDS = ("model", "language", "prompt", "response_format", "temperature")
# Demuxers FFmpeg may pick for an upload: what voice notes and hermes'
# m4a transcode come in. Fewer parsers for untrusted input.
WHITELIST = "wav,ogg,mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mp3,flac,aac"
# Seconds a request may take to upload its body.
READ_TIMEOUT = 60


class Refused(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status, self.message = status, message


def error(status, message):
    # The OpenAI error shape; hermes transcodes and retries once on a 400
    # whose message says "invalid file" (tools/transcription_cloud.py).
    return web.json_response({"error": {"message": message, "type": "invalid_request_error"}}, status=status)


def decode_bounded(data, max_seconds):
    """16 kHz mono float32 of an upload, streamed: refuses (413) as soon as
    the decoded audio passes max_seconds, so a small, highly compressed file
    can never expand into gigabytes of samples. Demuxers limited to the
    containers voice notes come in (WHITELIST)."""
    limit = int(max_seconds * SR)
    chunks, n, seconds_in = [], 0, 0.0
    try:
        with av.open(io.BytesIO(data), options={"format_whitelist": WHITELIST}) as container:
            stream = next(s for s in container.streams if s.type == "audio")
            # Voice notes are at most 48 kHz stereo; a stream far beyond
            # that only costs memory and CPU per second of audio.
            ctx = stream.codec_context
            if (ctx.sample_rate or 0) > 192000 or (ctx.channels or 0) > 8:
                raise Refused(400, "invalid file: sample rate or channels out of range")
            resampler = av.AudioResampler(format="s16", layout="mono", rate=SR)
            frames = container.decode(stream)
            for frame in itertools.chain(frames, [None]):
                # The input frame's length BEFORE resampling: one huge frame
                # at a low rate (raw PCM) would otherwise resample to
                # gigabytes before the output check below sees it.
                if frame is not None:
                    seconds_in += frame.samples / max(frame.sample_rate or 0, 1)
                    if seconds_in > max_seconds:
                        raise Refused(413, f"audio longer than {max_seconds:.0f} s")
                for out in resampler.resample(frame):
                    pcm = out.to_ndarray().reshape(-1)
                    n += len(pcm)
                    if n > limit:
                        raise Refused(413, f"audio longer than {max_seconds:.0f} s")
                    chunks.append(pcm)
    except Refused:
        raise
    except Exception:
        raise Refused(400, "invalid file: could not decode the audio")
    if not n:
        raise Refused(400, "invalid file: no audio")
    audio = np.concatenate(chunks).astype(np.float32)
    audio /= 32768.0
    return audio


class Engine:
    def __init__(s, a):
        s.model = WhisperModel(a.model_dir, device="cpu", compute_type="int8",
                               cpu_threads=a.threads, num_workers=a.workers, local_files_only=True)
        s.name, s.max_seconds, s.beam = a.model_name, a.max_seconds, a.beam_size
        supported = set(s.model.supported_languages)
        s.languages = [l for l in a.languages.split(",") if l]
        unknown = [l for l in s.languages if l not in supported]
        if unknown:
            raise SystemExit(f"--languages: not Whisper languages: {unknown}")
        s.supported = supported

    def language_of(s, audio, asked):
        asked = (asked or "").strip().lower().replace("_", "-").split("-")[0]
        if asked:
            if asked not in s.supported:
                raise Refused(400, f"unsupported language {asked!r}")
            return asked, "asked"
        if len(s.languages) == 1:
            return s.languages[0], "only"
        if not s.languages:
            return None, "free"
        try:
            _l, _p, probs = s.model.detect_language(audio, vad_filter=True)
        except Exception:  # VAD found no speech: decide on the raw window
            _l, _p, probs = s.model.detect_language(audio)
        sub = {l: p for l, p in probs if l in s.languages}
        return max(sub, key=sub.get), "restricted"

    def transcribe(s, data, fields):
        t0 = time.monotonic()
        audio = decode_bounded(data, s.max_seconds)
        duration = len(audio) / SR
        language, how = s.language_of(audio, fields.get("language"))
        prompt = (fields.get("prompt") or "").strip() or None
        segments, info = s.model.transcribe(
            audio, language=language, beam_size=s.beam, condition_on_previous_text=False,
            vad_filter=True, initial_prompt=prompt)
        text = " ".join(seg.text.strip() for seg in segments).strip()
        log.info("transcribed %.1f s audio, lang=%s (%s), in %.2f s", duration, info.language, how,
                 time.monotonic() - t0)
        return {"text": text, "language": info.language, "duration": round(duration, 2)}


async def read_request(req, max_bytes):
    if not req.content_type.startswith("multipart/"):
        raise Refused(400, "want multipart/form-data with a `file` part")
    data, fields = None, {}
    async for part in await req.multipart():
        if part.name == "file":
            buf = bytearray()
            while chunk := await part.read_chunk(1 << 16):
                buf += chunk
                if len(buf) > max_bytes:
                    raise Refused(413, f"file larger than {max_bytes} bytes")
            data = bytes(buf)
        elif part.name in TEXT_FIELDS:
            fields[part.name] = (await part.read(decode=True))[:4096].decode("utf-8", "replace")
        else:
            await part.release()
    if not data:
        raise Refused(400, "no `file` part")
    return data, fields


def app_for(engine, a, activity):
    pool = ThreadPoolExecutor(a.workers)
    # Bodies being received, and transcriptions running or waiting: a slow
    # upload holds only a receiving slot, never a worker's.
    receiving = asyncio.Semaphore(a.workers + a.queue)
    gate = asyncio.Semaphore(a.workers + a.queue)

    async def transcriptions(req):
        if receiving.locked():
            return error(429, "busy, try again")
        try:
            async with receiving:
                async with asyncio.timeout(READ_TIMEOUT):
                    data, fields = await read_request(req, a.max_bytes)
        except Refused as e:
            return error(e.status, e.message)
        except TimeoutError:
            return error(408, f"upload took longer than {READ_TIMEOUT} s")
        except (ValueError, RuntimeError, AttributeError):  # malformed multipart (aiohttp)
            return error(400, "malformed multipart body")
        if gate.locked():
            return error(429, "busy, try again")
        async with gate:
            # The client gave up while this waited (its timeout covers the
            # queue): don't transcribe for nobody, ahead of the others.
            if req.transport is None or req.transport.is_closing():
                return error(499, "client went away")
            try:
                out = await asyncio.get_running_loop().run_in_executor(pool, engine.transcribe, data, fields)
            except Refused as e:
                return error(e.status, e.message)
        fmt = fields.get("response_format") or "json"
        if fmt == "text":
            return web.Response(text=out["text"])
        if fmt == "verbose_json":
            return web.json_response({**out, "segments": []})
        return web.json_response(out)

    async def health(_req):
        return web.json_response({"model": engine.name, "languages": engine.languages})

    async def models(_req):
        return web.json_response({"object": "list", "data": [{"id": engine.name, "object": "model"}]})

    @web.middleware
    async def track(req, handler):
        activity["busy"] += 1
        try:
            return await handler(req)
        finally:
            activity["busy"] -= 1
            activity["last"] = time.monotonic()

    app = web.Application(client_max_size=a.max_bytes + (1 << 20), middlewares=[track])
    app.add_routes([web.post("/v1/audio/transcriptions", transcriptions),
                    web.get("/health", health), web.get("/v1/models", models)])
    return app


def listening_socket(a):
    if os.environ.get("LISTEN_FDS") == "1" and os.environ.get("LISTEN_PID") == str(os.getpid()):
        return socket.socket(fileno=3)
    if not a.listen:
        raise SystemExit("no socket from systemd and no --listen")
    host, port = a.listen.rsplit(":", 1)
    sock = socket.create_server((host, int(port)))
    return sock


async def serve(a):
    started = time.monotonic()
    engine = Engine(a)
    activity = {"busy": 0, "last": time.monotonic()}
    # An idle keep-alive connection counts as open: cap it (aiohttp's
    # default is an hour) so it cannot hold the idle exit off.
    runner = web.AppRunner(app_for(engine, a, activity), access_log=None,
                           keepalive_timeout=min(75.0, a.idle_exit) if a.idle_exit > 0 else 75.0)
    await runner.setup()
    await web.SockSite(runner, listening_socket(a)).start()
    log.info("serving %s, languages %s, model loaded in %.1f s", a.model_name,
             ",".join(engine.languages) or "free", time.monotonic() - started)
    if a.idle_exit <= 0:
        await asyncio.Event().wait()
    while True:
        await asyncio.sleep(min(30.0, a.idle_exit / 4))
        if (activity["busy"] == 0 and not runner.server.connections
                and time.monotonic() - activity["last"] >= a.idle_exit):
            break
    log.info("idle for %d s, exiting until the next request", a.idle_exit)
    # Stop accepting first (closes only this process's copy of the socket;
    # connections still queued stay with systemd and start the next
    # instance), then serve whatever asyncio had already accepted.
    for site in list(runner.sites):
        await site.stop()
    await asyncio.sleep(0.2)
    while activity["busy"] or runner.server.connections:
        await asyncio.sleep(1)
    await runner.cleanup()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--model-dir", required=True)
    p.add_argument("--model-name", required=True)
    p.add_argument("--languages", default="", help="comma-separated Whisper codes; empty = free detection")
    p.add_argument("--threads", type=int, default=8)
    p.add_argument("--workers", type=int, default=2)
    p.add_argument("--queue", type=int, default=16, help="requests waiting beyond the workers")
    p.add_argument("--beam-size", type=int, default=5)
    p.add_argument("--max-seconds", type=float, default=3600)
    p.add_argument("--max-bytes", type=int, default=64 << 20)
    p.add_argument("--listen", default="")
    p.add_argument("--idle-exit", type=float, default=0,
                   help="exit after this many seconds without requests (0: never)")
    a = p.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    asyncio.run(serve(a))


if __name__ == "__main__":
    main()
