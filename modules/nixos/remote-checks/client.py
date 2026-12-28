"""Evaluate and check a hyperconfig commit on another machine, or here.

  remote-check LOG COMMIT ITEM...
    eval:<machine>   that machine's toplevel, prints the drv path
    <check>          checks.x86_64-linux.<check>
    hh:<check>       the same from the hyperhermes flake (dir=hyperhermes)
  remote-check $TMPDIR/x.log $(git rev-parse HEAD) eval:som nix-slots

It runs on @host@ by default (modules/nixos/remote-checks), where it does
not wait in this machine's nix line and goes on through restarts here and
there. When @host@ is unreachable, refuses, or has had no room for
REMOTE_WAIT seconds (1200, a repair 60), it runs here instead, in the line
like any other nix run. The commit only has to be in the checkout's git; call it again with
the same arguments to pick the result up (within 15 min if it still waits:
what nobody asks for goes).

Log: the output, a line `<item> rc=<n> <time>` each, last line `exit=<0|1>`,
the same wherever it ran; the first line says where. exit=gave-up: the machine
went down each time this ran there; it is not tried here then. exit=replaced:
you started a run for a newer version of this commit (same change id), which
ends the older one's (who tests an older version on purpose sets another
NIX_SLOT_OWNER). There, the oldest run always goes first.
  RETRY=1     run a finished one again
  REPAIR=1    only for work on the nix line, the build or the deploy path:
              waits for nobody, only up to 60 s for room on @host@'s disk
  LOCAL=1     run it here
"""
import hashlib
import os
import re
import secrets
import subprocess
import sys
import time

E = os.environ.get
HOST = E("REMOTE_CHECK_HOST", "@host@")
REPO = E("REMOTE_CHECK_REPO", "/home/infra/hyperconfig")
SSH = E("REMOTE_CHECK_SSH", "ssh").split()
WAIT, GONE = int(E("REMOTE_WAIT", "1200")), int(E("REMOTE_GONE", "900"))
OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=10", "-o", "ControlPath=none"]


def main():
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    path, rev, items = sys.argv[1], sys.argv[2], sys.argv[3:]
    if not re.fullmatch(r"[0-9a-f]{40}", rev):
        sys.exit("remote-check: need the full commit id")
    for i in items:
        if not re.fullmatch(r"(eval:|hh:)?[A-Za-z0-9][A-Za-z0-9._-]*", i):
            sys.exit(f"remote-check: bad item: {i}")
    repair, retry = E("REPAIR") == "1", E("RETRY") == "1"
    with open(path, "w", buffering=1) as log:
        end = None
        if HOST and E("LOCAL") != "1":
            end = remote(log, rev, items, repair, retry)
        if end is None:
            end = local(log, rev, items, repair)
        if end is not None:
            log.write(f"exit={end}\n")
        return 0 if end == "0" else 1


def remember(text, rev):
    """Each machine's .drv, by the commit's tree: a landing of the same tree need
    not evaluate it again (tools/land-build). TEXT: this run's own output, not the
    log file, which another run may write to as well. Best effort."""
    found = re.findall(r"^(/nix/store/[0-9a-z]{32}-\S+\.drv)\neval:(\S+) rc=0 ", text, re.M)
    if not found:
        return
    try:
        tree = subprocess.run(["git", "-C", REPO, "rev-parse", "--verify", f"{rev}^{{tree}}"],
                              capture_output=True, text=True, check=True).stdout.strip()
        d = E("LAND_BUILD_CACHE") or os.path.expanduser("~/.cache/land-build")
        os.makedirs(d, exist_ok=True)
        for drv, machine in found:
            name = f"{d}/{tree}-nixosConfigurations.{machine}.config.system.build.toplevel"
            with open(f"{name}.{os.getpid()}", "w") as f:
                f.write(drv + "\n")
            os.replace(f.name, name)
    except (OSError, subprocess.SubprocessError):
        pass


def owner():
    """Whose run it is, as in ../infra-space/nix-slots.sh: agent, else unit."""
    who = E("NIX_SLOT_OWNER") or E("HERMES_SESSION_ID") or ""
    if not who:
        try:
            with open("/proc/self/cgroup") as f:
                unit = f.readline().strip().rsplit("/", 1)[-1]
        except OSError:
            unit = ""
        if re.search(r"\.(service|scope)$", unit) and not re.match(r"(run-|session-|user@|hermes-)", unit):
            who = re.split(r"[-.@]", unit)[0]
    return re.sub(r"[^A-Za-z0-9_-]", "_", who)[:80] or "-"


def ssh(*words, timeout=60):
    """(exit code, output); 255: not reached."""
    try:
        p = subprocess.run([*SSH, *OPTS, f"remote-checks@{HOST}", " ".join(words)],
                           stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=timeout)
        return p.returncode, p.stdout if p.returncode == 0 else p.stdout + p.stderr
    except subprocess.TimeoutExpired:
        return 255, "timeout"


def remote(log, rev, items, repair, retry):
    """"0", "1", "gave-up", or None: run it here."""
    def here(why):
        log.write(f"not on {HOST}: {' '.join(why.split())[:300]}\n")

    code, out = ssh("ping", timeout=15)
    if code:
        return here(out or f"rc {code}")
    env = {**os.environ, "GIT_SSH_COMMAND": " ".join([*SSH, *OPTS])}
    try:
        p = subprocess.run(["git", "-C", REPO, "push", "-q", f"remote-checks@{HOST}:repo.git", f"{rev}:refs/agent/{rev}"],
                           env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=280)
    except subprocess.TimeoutExpired:
        return here("git push took over 280 s")
    if p.returncode:
        return here("git push: " + p.stderr)
    me = secrets.token_hex(6)
    jid = hashlib.sha256(" ".join([rev, *items]).encode()).hexdigest()[:12]

    def gone(why):
        """Taken back there, so here; False: it runs or has ended there."""
        # (the service may be busy for 20 s, ending a run)
        code, out = ssh("cancel", jid, me, timeout=45)
        # with RETRY and no answer to the start, an end may be the old run's
        if code == 0 and (out.startswith("running") or (started or not retry) and re.match("exit=(?!cancelled)", out)):
            return False
        here(why)
        return True

    started = False
    code, out = ssh("start", rev, str(int(repair)), str(int(retry)), owner(), *items)
    if code and gone(out):
        return None
    started = not code
    log.write(f"on {HOST}, job {jid}\n")
    queued = seen = time.time()
    told = 0.0
    while True:
        code, out = ssh("status", jid, me)
        now = time.time()
        if code == 255:
            # it may only be restarting: the job goes on there by itself
            if now - seen > GONE:
                if gone(f"no answer for {GONE} s"):
                    return None
                seen = now
        elif code:
            if gone(out):
                return None
        else:
            seen = now
            state = out.strip()
            if state.startswith("exit="):
                break
            if not state.startswith("waiting"):
                queued = now
            elif now - queued > (min(WAIT, 60) if repair else WAIT):
                if gone(f"no room there for {now - queued:.0f} s ({state})"):
                    return None
                queued = now
            if now - told > 300:
                told = now
                log.write(f"{time.strftime('%T')} {state}\n")
        time.sleep(float(E("REMOTE_POLL", "5")))
    if state in ("exit=cancelled", "exit=no-result", "exit=no-room"):
        return here({"exit=cancelled": "the job was taken back", "exit=no-room": "no room on its disk"}.get(state, "no result there, most likely out of memory"))
    for _ in range(30):
        code, out = ssh("log", jid, timeout=200)
        if code == 0:
            break
        time.sleep(1)
    else:
        return here("its log could not be read")
    log.write(re.sub(r"exit=[^\n]*\n$", "", out))
    remember(out, rev)
    return state[5:]


def local(log, rev, items, repair):
    log.write("here, in this machine's nix line\n")
    env = dict(os.environ)
    if repair:
        env["NIX_SLOT_REPAIR"] = "remote-check with REPAIR=1"
    bad = 0
    for i in items:
        src = f"git+file://{REPO}?rev={rev}"
        build = ["nix", "build", "-L", "--max-jobs", "2", "--cores", "8", "--no-link"]
        if i.startswith("eval:"):
            cmd = ["nix", "eval", "--raw", f"{src}#nixosConfigurations.{i[5:]}.config.system.build.toplevel.drvPath"]
        elif i.startswith("hh:"):
            cmd = build + [f"git+file://{REPO}?dir=hyperhermes&rev={rev}#checks.x86_64-linux.{i[3:]}"]
        else:
            cmd = build + [f"{src}#checks.x86_64-linux.{i}"]
        try:
            if i.startswith("eval:"):
                p = subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=log, text=True)
                rc = p.returncode
                log.write(p.stdout)
                remember(f"{p.stdout}\n{i} rc={rc} ", rev)
            else:
                rc = subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log).returncode
        except OSError as e:
            log.write(f"{e}\n")
            rc = 127
        rc = rc if rc >= 0 else 128 - rc
        bad |= rc != 0
        log.write(f"\n{i} rc={rc} {time.strftime('%T')}\n")
    return str(int(bad))


if __name__ == "__main__":
    sys.exit(main())
