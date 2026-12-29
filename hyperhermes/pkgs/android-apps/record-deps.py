"""The network of a recordedDeps build (./builder.nix): the app's gradle runs in a
network namespace of its own and gets out only to the addresses of the hosts named here, port 443.
The TLS name is not checked: other sites on the same CDN addresses stay reachable.

    record-deps.py outside SOCKET HOST...   in the build's network, one connection per request
    record-deps.py inside SOCKET HOST...    in the namespace: HOST n is 127.0.1.n:443, prints /etc/hosts
"""

import os
import socket
import sys
import threading

mode, path, hosts = sys.argv[1], sys.argv[2], sys.argv[3:]


def pipe(a, b):
    try:
        while data := a.recv(65536):
            b.sendall(data)
        b.shutdown(socket.SHUT_WR)
    except OSError:
        for s in (a, b):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def join(a, b):
    t = threading.Thread(target=pipe, args=(a, b), daemon=True)
    t.start()
    pipe(b, a)
    t.join()
    a.close()
    b.close()


def outward(client):
    # one byte names the host, so no other address can be asked for
    n = client.recv(1)
    if n and n[0] < len(hosts):
        try:
            join(client, socket.create_connection((hosts[n[0]], 443), 30))
        except OSError as e:
            print(hosts[n[0]], e, file=sys.stderr, flush=True)
    client.close()


def inward(client, n):
    s = socket.socket(socket.AF_UNIX)
    s.connect(path)
    s.sendall(bytes([n]))
    join(client, s)


def serve(listener, handler, *args):
    while True:
        client, _ = listener.accept()
        threading.Thread(target=handler, args=(client, *args), daemon=True).start()


if mode == "outside":
    s = socket.socket(socket.AF_UNIX)
    s.bind(path)
    s.listen(256)
    serve(s, outward)
else:
    listeners = [socket.create_server((f"127.0.1.{n + 1}", 443), backlog=256) for n in range(len(hosts))]
    print("127.0.0.1 localhost")
    for n, host in enumerate(hosts):
        print(f"127.0.1.{n + 1} {host}")
    sys.stdout.flush()
    os.close(1)
    for n, listener in enumerate(listeners):
        threading.Thread(target=serve, args=(listener, inward, n)).start()
