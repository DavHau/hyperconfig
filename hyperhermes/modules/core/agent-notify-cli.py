"""hermes-notify: root hands another agent's chat session a message from an agent (./agent-notify.nix).

usage: hermes-notify <agent> [--profile P] (--new [--title T] | --session ID | --latest) [--from NAME]
                     [--wait-reply SECS] [MESSAGE | -]

MESSAGE (or stdin when absent or "-") goes to the agent's dashboard over its notify socket (started first
when it is on demand and not running). The target reads it framed as a message from agent NAME (default
"infra"), never as its owner's. Pick the target: --new --title T for an unrelated task (a fresh chat
session, listed in the owner's desktop apps and dashboard as "From NAME: T", T defaulting to the text's
first line; at most 10 per sender and hour), --session ID for a follow-up in the session it belongs to.
--latest (also the default when no target is given, kept for old callers) lands in whatever chat the owner
has open: never use it for a new task. A running turn gets the message as a steer; an idle session starts
a turn with it. Prints the session id and how it was delivered; --wait-reply SECS also waits for that turn
to end and prints its last assistant message. Root only; every call is logged to the journal
(`journalctl -t hermes-notify`) with target, sender and length, never the text.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import socket
import struct
import subprocess
import sys
import syslog
import time

NAME_CHARS = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
ID_CHARS = NAME_CHARS | {":"}
DELIVERIES = {"steered", "started", "queued"}
MAX_TITLE = 80
MAX_WAIT = 1800


def shown(value: object, cap: int = 300) -> str:
    """A field the agent-owned dashboard answered: printable characters only, capped (it reaches root's
    terminal and the calling agent's tool output)."""
    text = "".join(ch if ch.isprintable() else "?" for ch in str(value if value is not None else ""))
    return text[:cap]


def plain(value: object, chars: set, cap: int = 128) -> str:
    """An id or name from the answer, or "?" when it is anything else."""
    text = str(value if value is not None else "")
    return text if text and len(text) <= cap and not set(text) - chars else "?"


def die(msg: str, code: int = 1) -> None:
    print(f"hermes-notify: {msg}", file=sys.stderr)
    sys.exit(code)


def audit(**fields) -> None:
    syslog.openlog("hermes-notify", 0, syslog.LOG_AUTH)
    syslog.syslog(syslog.LOG_NOTICE, " ".join(f"{k}={json.dumps(v)}" for k, v in fields.items()))


def main_pid(unit: str) -> int:
    out = subprocess.run([os.environ["HERMES_NOTIFY_SYSTEMCTL"], "show", "-p", "MainPID", "--value", unit],
                         capture_output=True, text=True, check=False).stdout.strip()
    return int(out) if out.isdigit() else 0


# The refusals of a dashboard whose admission is closed (hermes' retirement fence): nothing delivered.
RETIRING = re.compile(r"the dashboard is shutting down|backend is retiring")


def connect(target_info: dict, fields: dict, deadline: float, wait: int = 0) -> tuple[socket.socket, int]:
    """A connection to the notify socket of the unit's running main process, and that process's pid."""
    while True:
        pid = main_pid(target_info["unit"])
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(300 + wait)
        try:
            if not pid:
                raise OSError(0, "the dashboard is not running")
            sock.connect(target_info["socket"])
            # Re-read: a dashboard that just replaced its predecessor is no stray listener.
            return sock, main_pid(target_info["unit"])
        except OSError as exc:
            sock.close()
            if time.monotonic() >= deadline:
                why = exc.strerror or str(exc)
                audit(**fields, result=f"connect failed: {why}")
                die(f"cannot reach {target_info['socket']} of {target_info['unit']}: {why}", 3)
            time.sleep(0.25)


def main() -> int:
    if os.geteuid() != 0:
        die("root only", 77)
    ap = argparse.ArgumentParser(prog="hermes-notify", description=(__doc__ or "").split("\n\n")[1])
    ap.add_argument("agent")
    ap.add_argument("--profile", help="a named profile of the agent (default: its main home)")
    target = ap.add_mutually_exclusive_group()
    target.add_argument("--new", action="store_true",
                        help="start a fresh chat session with the message (the choice for an unrelated task)")
    target.add_argument("--session", help="a stored session id (a follow-up in the session it belongs to)")
    target.add_argument("--latest", action="store_true",
                        help="the profile's most recently active chat session (the default; never for a new task)")
    ap.add_argument("--title", help=f"with --new: the session's title after \"From NAME: \" (up to {MAX_TITLE} "
                    "characters; default: the message's first line)")
    ap.add_argument("--from", dest="sender", default="infra", help="the sending agent's name (default: infra)")
    ap.add_argument("--wait-reply", type=int, metavar="SECS",
                    help=f"wait up to SECS (1..{MAX_WAIT}) for the turn to end and print its last assistant message")
    ap.add_argument("message", nargs="?", help="the message; stdin when absent or -")
    args = ap.parse_args()
    if args.title is not None and not args.new:
        die("--title needs --new", 2)
    if args.title is not None and (not args.title.strip() or len(args.title) > MAX_TITLE
                                   or any(not ch.isprintable() for ch in args.title)):
        die(f"--title must be 1..{MAX_TITLE} printable characters on one line", 2)
    if args.wait_reply is not None and not 0 < args.wait_reply <= MAX_WAIT:
        die(f"--wait-reply must be 1..{MAX_WAIT} seconds", 2)
    if not (args.new or args.session or args.latest):
        print("hermes-notify: no target given, using the latest chat session (whatever the owner has open); "
              "for an unrelated task use --new --title T, for a follow-up --session ID", file=sys.stderr)

    agents = json.load(open(os.environ["HERMES_NOTIFY_AGENTS"]))
    if args.agent not in agents:
        die(f"unknown agent {args.agent!r} (known: {', '.join(sorted(agents))})", 2)
    for label, value in (("--from", args.sender), ("--profile", args.profile)):
        if value is not None and (not value or len(value) > 64 or set(value) - NAME_CHARS):
            die(f"{label} must be a plain name ([A-Za-z0-9._-], up to 64)", 2)
    if args.sender.lower() in {"user", "owner", "you", "me", "system", "hermes", "root", "admin", "dave"}:
        die(f"--from {args.sender!r} reads as the user; name the sending agent", 2)
    if args.message in (None, "-") and sys.stdin.isatty():
        die("no message: pass it on stdin (or as an argument when run locally)", 2)
    text = sys.stdin.read() if args.message in (None, "-") else args.message
    if not text.strip():
        die("empty message", 2)
    if len(text) > 16000:
        die(f"message too long ({len(text)} characters, at most 16000)", 2)
    target_info = agents[args.agent]
    fields = {"agent": args.agent, "profile": args.profile or "default", "sender": args.sender,
              "requested_session": "new" if args.new else (args.session or "latest"), "chars": len(text)}

    # An on-demand dashboard (options.nix, dashboardIdleExit) may not run: start it (a no-op while it
    # runs) and wait for its socket. One that is retiring (its idle exit closed admission, the process
    # has not exited yet) refuses without taking the message: wait for it to go, start it again, retry.
    systemctl = os.environ["HERMES_NOTIFY_SYSTEMCTL"]
    deadline = time.monotonic() + 120
    request = {"sender": args.sender, "text": text, "profile": args.profile, "session_id": args.session}
    if args.new:
        request.update(new=True, title=args.title)
    if args.wait_reply:
        request["wait_reply"] = args.wait_reply
    while True:
        started = subprocess.run([systemctl, "start", target_info["unit"]], capture_output=True, text=True,
                                 check=False, timeout=300)
        if started.returncode != 0:
            why = shown(started.stderr.strip() or f"systemctl start exited {started.returncode}")
            audit(**fields, result=f"start failed: {why}")
            die(f"cannot start {target_info['unit']}: {why}", 3)
        sock, pid = connect(target_info, fields, deadline, args.wait_reply or 0)
        peer_pid = struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")))[0]
        if peer_pid != pid:
            audit(**fields, result=f"socket served by pid {peer_pid}, not the dashboard's {pid}")
            die(f"the socket is not served by {target_info['unit']} (pid {peer_pid}, MainPID {pid}); nothing sent", 4)
        data = b""
        try:
            sock.sendall(json.dumps(request, ensure_ascii=False).encode() + b"\n")
            while not data.endswith(b"\n") and len(data) < 64 * 1024:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                data += chunk
        except OSError as exc:
            # The dashboard may have taken the message before it went away: say so, and audit it.
            audit(**fields, result=f"transport error: {exc}")
            die(f"no answer from the dashboard ({exc}); the message may or may not have been delivered", 5)
        finally:
            sock.close()
        try:
            answer = json.loads(data or b"{}")
        except ValueError:
            answer = {"ok": False, "error": "unreadable answer"}
        if not isinstance(answer, dict):
            answer = {"ok": False, "error": "unreadable answer"}
        if answer.get("ok") is True or not RETIRING.search(str(answer.get("error") or "")):
            break
        if time.monotonic() >= deadline:
            break
        while main_pid(target_info["unit"]) == pid and time.monotonic() < deadline:
            time.sleep(0.25)
    session = plain(answer.get("session_id"), ID_CHARS)
    delivery = answer.get("delivery") if answer.get("delivery") in DELIVERIES else None
    if answer.get("ok") is not True or delivery is None:
        error = shown(answer.get("error") or "delivery failed")
        audit(**fields, session=session, result=error)
        die(error, 5)
    created = answer.get("created") is True
    audit(**fields, session=session, result=delivery, **({"created": True} if created else {}))
    note = f" ({shown(answer['note'])})" if answer.get("note") else ""
    print(f"session={session} profile={plain(answer.get('profile'), NAME_CHARS)} delivery={delivery}"
          f"{' created=yes' if created else ''}{note}")
    if args.wait_reply:
        if answer.get("reply_timeout") is True:
            print(f"hermes-notify: the turn did not end within {args.wait_reply} s", file=sys.stderr)
            return 6
        if delivery == "queued":
            print("hermes-notify: queued for the session's next turn; no reply to wait for", file=sys.stderr)
            return 6
        # The agent's own words: printable characters and newlines only (they reach root's terminal).
        reply = "".join(ch if ch.isprintable() or ch == "\n" else "?" for ch in str(answer.get("reply") or ""))
        print("--- reply ---")
        print(reply[:16000])
    return 0


if __name__ == "__main__":
    sys.exit(main())
