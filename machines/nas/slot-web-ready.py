#!/usr/bin/env python3
"""Whether Roman's slot answers https by itself for each of its names.

  slot-web-ready.py [-4|-6] [--at NAME] [--login NAME]... NAME...

Run it from outside casa (any machine with python3, no access to the slot).
Exit 0: every name shows a certificate that is valid for it for at least
MIN_DAYS more days, and every --login name (a NAME too) gives nothing away
without a login. Before the switch of ./slot-web.nix it answers "is it safe
to pass TLS through?": `-6 --at roman.bruch-bu.de` asks the slot directly
for every name, whatever the name's own DNS says. Afterwards, without --at
and with -4 and -6 in turn, it checks what visitors get.

--login: 401 on every path tried, or File Browser's own login page with
that login really required (its --noauth mode shows a page too, and hands
out a token to anybody). On port 80 every path must redirect to https or ask
for the login. Bodies are never printed.
"""
import argparse
import http.client
import socket
import ssl
import sys
import time

MIN_DAYS = 3
# File Browser's page says how it lets people in: by password, no sign-up
OWN_LOGIN = ['"AuthMethod":"json"', '"NoAuth":false', '"Signup":false']
PATHS = ["/", "/files/", "/api/resources/", "/api/raw/", "/static/"]


def connect(address, port, family):
    info = socket.getaddrinfo(address, port, family, socket.SOCK_STREAM)[0]
    sock = socket.socket(info[0], socket.SOCK_STREAM)
    sock.settimeout(15)
    sock.connect(info[4])
    return sock


def request(sock, name, path, method="GET", body=None):
    conn = http.client.HTTPConnection(name)
    conn.sock = sock
    conn.request(method, path, body=body, headers={"Connection": "close"})
    answer = conn.getresponse()
    text = answer.read(1 << 20).decode("utf-8", "replace")
    conn.close()
    return answer.status, answer.getheader("Location") or "", text


def check(name, address, family, login):
    """The problems of one name, as a list of lines."""
    context = ssl.create_default_context()

    def ask(path, method="GET", body=None):
        with context.wrap_socket(connect(address, 443, family), server_hostname=name) as tls:
            return request(tls, name, path, method, body)

    with context.wrap_socket(connect(address, 443, family), server_hostname=name) as tls:
        left = (ssl.cert_time_to_seconds(tls.getpeercert()["notAfter"]) - time.time()) / 86400
    if left < MIN_DAYS:
        return [f"its certificate ends in {left:.1f} days"]
    if not login:
        status = ask("/")[0]
        return [f"https answers {status}"] if status >= 500 else []

    problems = []
    # File Browser without a login of its own (--noauth) does this for anybody
    if ask("/api/login", "POST", "{}")[0] == 200:
        problems.append("hands out a token without a password")
    status, _, text = ask("/")
    if status == 200 and all(x in text for x in OWN_LOGIN):
        if ask("/api/resources/")[0] != 401:
            problems.append("lists files without a login")
    else:
        for path in PATHS:
            status = ask(path)[0]
            if status != 401:
                problems.append(f"no login: {path} answers {status}, not 401")
    for path in PATHS:
        status, location, _ = request(connect(address, 80, family), name, path)
        if status != 401 and not (300 <= status < 400 and location.startswith(f"https://{name}/")):
            problems.append(f"port 80: {path} answers {status}, neither a redirect to https nor a login")
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("-4", dest="family", action="store_const", const=socket.AF_INET)
    parser.add_argument("-6", dest="family", action="store_const", const=socket.AF_INET6)
    parser.add_argument("--at", help="ask at this name's or address's IP for every NAME")
    parser.add_argument("--login", action="append", default=[], metavar="NAME")
    parser.add_argument("names", nargs="+", metavar="NAME")
    args = parser.parse_args()
    unknown = set(args.login) - set(args.names)
    if unknown:
        parser.error(f"--login {', '.join(sorted(unknown))}: not among the names to check")
    bad = 0
    for name in args.names:
        try:
            problems = check(name, args.at or name, args.family or socket.AF_INET6, name in args.login)
        except (OSError, http.client.HTTPException, ValueError) as error:
            problems = [f"{type(error).__name__}: {error}"]
        bad += bool(problems)
        print(f"{'NOT READY' if problems else 'ok'}  {name}" + "".join(f"\n    {p}" for p in problems))
    print("READY" if not bad else f"NOT READY: {bad} of {len(args.names)} names")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
