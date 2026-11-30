# One raw-PCM packet of 16M samples at 1000 Hz (4.4 h) in Matroska, ~32 MB:
# resampled to 16 kHz at once it would be 256M samples (GBs). The server
# must refuse it from the input frame's length, before resampling.
import io, sys
import av
import numpy as np

rate, n = 1000, 16_000_000
buf = io.BytesIO()
out = av.open(buf, "w", format="matroska")
stream = out.add_stream("pcm_s16le", rate=rate, layout="mono")
frame = av.AudioFrame.from_ndarray(np.zeros((1, n), dtype=np.int16), format="s16", layout="mono")
frame.sample_rate, frame.pts = rate, 0
for packet in stream.encode(frame):
    out.mux(packet)
for packet in stream.encode(None):
    out.mux(packet)
out.close()
open(sys.argv[1], "wb").write(buf.getvalue())
