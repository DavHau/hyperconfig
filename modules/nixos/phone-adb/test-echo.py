"""Several connections to the adb socket at once, each with bytes of its own that must come back."""
import os, socket, sys, threading

good = []

def one(size):
    data = os.urandom(size)
    s = socket.socket(socket.AF_UNIX)
    s.settimeout(60)
    s.connect(sys.argv[1])
    threading.Thread(target=s.sendall, args=(data,), daemon=True).start()
    got = b""
    while len(got) < size and (more := s.recv(1 << 16)):
        got += more
    good.append(got == data)

threads = [threading.Thread(target=one, args=(n,)) for n in (1, 100, 70_000, 5_000_000)]
[t.start() for t in threads]
[t.join() for t in threads]
sys.exit(0 if good == [True] * 4 else 1)
