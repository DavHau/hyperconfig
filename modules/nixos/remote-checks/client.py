"""Evaluate and check a hyperconfig commit on another machine, or here.

  remote-check LOG COMMIT ITEM...
    eval:<machine>   that machine's toplevel, prints the drv path
    <check>          checks.x86_64-linux.<check>
    hh:<check>       the same from the hyperhermes flake (dir=hyperhermes)
    <check>.only.<section>
                     a VM test's setup and that subtest alone, to repeat one that
                     fails (hyperhermes/lib/vm-test). It is not the check: one that
                     passes says rc=partial, the run exit=partial and ends with 3
  remote-check $TMPDIR/x.log $(git rev-parse HEAD) eval:som nix-slots

It runs on @host@ by default (modules/nixos/remote-checks), where it does
not wait in this machine's nix line and goes on through restarts here and
there. When @host@ is unreachable, refuses, its service has not worked for
15 min (nothing runs there then, nor will), or it has had no room for
REMOTE_WAIT seconds (1200, a repair 60), it runs here instead, in the line
like any other nix run. Once it was started there it never does so for want
of an answer: the log says since when there is none, and the result is
fetched when @host@ answers again. The commit only has to be in the checkout's git; call it again with
the same arguments to pick the result up (within 15 min if it still waits:
what nobody asks for goes).

Log: the output, a line `<item> rc=<n> <time>` each, last line `exit=<0|1>`,
the same wherever it ran; the first line says where. exit=gave-up: the machine
went down each time this ran there; it is not tried here then. exit=no-answer:
started there, and not reached for REMOTE_GONE seconds (1800, a repair 120): it
may run or have ended there; the same call again picks it up, LOCAL=1 runs it
here all the same. exit=replaced:
you started a run for a newer version of this commit (same change id), which
ends the older one's (who tests an older version on purpose sets another
NIX_SLOT_OWNER). There, the oldest run always goes first.
  RETRY=1     run a finished one again; after a RETRY that was ended or got no
              answer, the first one within a day fetches that run
  REPAIR="<why>"
              only for an urgent security fix, or work on the nix line, the
              build or the deploy path: goes past the line and waits for
              nobody, only up to 60 s for room on @host@'s disk. The log and
              `nix-slot --list` show why
  LOCAL=1     run it here
"""
import contextlib
import fcntl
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
WAIT, GONE = int(E("REMOTE_WAIT", "1200")), int(E("REMOTE_GONE", "1800"))
ANSWER = int(E("REMOTE_ANSWER", "60"))  # one that takes longer is lost
FAILS = 120  # so long may a command break off there
# ends that say nothing about the commit: a new start runs it again
UNKEPT = ("exit=cancelled", "exit=no-result", "exit=no-room", "exit=no-service", "exit=replaced")
# starts whose end was not seen yet, one file each
STARTED = E("REMOTE_CHECK_STARTED") or os.path.expanduser("~/.cache/remote-check")
OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3",
        "-o", "ControlPath=none"]


def main():
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    path, rev, items = sys.argv[1], sys.argv[2], sys.argv[3:]
    if not re.fullmatch(r"[0-9a-f]{40}", rev):
        sys.exit("remote-check: need the full commit id")
    for i in items:
        if not re.fullmatch(r"(eval:|hh:)?[A-Za-z0-9][A-Za-z0-9._-]*", i):
            sys.exit(f"remote-check: bad item: {i}")
    repair, retry = E("REPAIR", "").strip() not in ("", "0", "no"), E("RETRY") == "1"
    with open(path, "w", buffering=1) as log:
        end = None
        if HOST and E("LOCAL") != "1":
            end = remote(log, rev, items, repair, retry)
        if end is None:
            end = local(log, rev, items, repair)
        if end == "0" and any(map(partial, items)):
            end = "partial"
        if end is not None:
            log.write(f"exit={end}\n")
        return {"0": 0, "partial": 3}.get(end, 1)


def partial(item):
    """Only some sections of a check: never as good as the check."""
    return ".only." in item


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


def ssh(*words, timeout=ANSWER):
    """(exit code, output); 255: not reached."""
    try:
        p = subprocess.run([*SSH, *OPTS, f"remote-checks@{HOST}", " ".join(words)],
                           stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=timeout)
        return p.returncode, p.stdout if p.returncode == 0 else p.stdout + p.stderr
    except subprocess.TimeoutExpired:
        return 255, "timeout"


class Here(Exception):
    """It is certain that nothing of ours runs or ended there: run it here."""


class NoAnswer(Exception):
    """It may run or have ended there, and nobody says."""


class Remote:
    """One job there. Each question is an ssh of its own, so a dead connection
    costs one answer. What was sent and not answered may have been done: it is
    asked again, and only a clear answer leads to a run here. A start carries a
    token, so that one sent twice is one; the token is kept in STARTED until
    the end was seen, for the same call after this one was ended. Each living
    client holds a lock on its own note, so none takes another's."""

    def __init__(self, log, rev, items, repair, retry):
        self.log, self.rev, self.items, self.repair, self.retry = log, rev, items, repair, retry
        self.me = secrets.token_hex(6)
        self.jid = hashlib.sha256(" ".join([rev, *items]).encode()).hexdigest()[:12]
        self.patience = min(GONE, 120) if repair else GONE
        self.seen = time.time()
        self.lock = None  # our note, open and locked
        self.maybe = False  # somebody here started it there and saw no end
        self.lost = False  # a start got no answer: it may still be carried out
        self.token = self.noted()
        self.reused = bool(self.token)  # so what it finds may be an old end
        if not self.reused:
            self.new_token()

    def say(self, text):
        self.log.write(f"{time.strftime('%T')} {text}\n")

    # --- the notes: STARTED/<job>-<token>
    def new_token(self):
        self.token, self.reused = "sr"[self.retry] + secrets.token_hex(6), False

    def noted(self):
        """The token of a call like this one that was ended within a day."""
        best = (0.0, None, None)
        with contextlib.suppress(OSError):
            for name in os.listdir(STARTED):
                # (files come and go meanwhile)
                with contextlib.suppress(OSError):
                    best = max(best, self.look(name), key=lambda x: x[0])
        for f in self.others:
            if f is not best[2]:
                f.close()
        self.lock = best[2]
        return best[1]

    others = ()

    def look(self, name):
        path = f"{STARTED}/{name}"
        made = os.path.getmtime(path)
        old = time.time() - made > 86400
        ours = re.fullmatch(self.jid + "-([rs])([0-9a-f]{12})", name)
        if ours and not old:
            self.maybe = True
        if not old and not (ours and ours[1] == "sr"[self.retry]):
            return 0.0, None, None
        f = open(path)
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if old:
                os.remove(path)
            elif os.path.samestat(os.stat(path), os.fstat(f.fileno())):
                self.others = (*self.others, f)
                return made, ours[1] + ours[2], f
        except OSError:
            f.close()  # its client lives, or has just removed it
            raise
        f.close()
        return 0.0, None, None

    def note(self):
        if self.lock:
            return
        path = f"{STARTED}/{self.jid}-{self.token}"
        try:
            os.makedirs(STARTED, exist_ok=True)
            # locked before anybody can see it
            self.lock = open(f"{path}.new", "w")
            fcntl.flock(self.lock, fcntl.LOCK_EX)
            os.rename(f"{path}.new", path)
        except OSError as e:
            self.say(f"not noted, so a call after this one may run it twice: {e}")

    def forget(self):
        with contextlib.suppress(OSError):
            os.remove(f"{STARTED}/{self.jid}-{self.token}")
        if self.lock:
            self.lock.close()
            self.lock = None

    # --- asking
    def pause(self):
        time.sleep(float(E("REMOTE_POLL", "5")))

    def undecided(self, why):
        return NoAnswer(f"{why}: job {self.jid} may run or have ended there. The same call again picks it up; LOCAL=1 runs it here")

    def ask(self, *words, timeout=ANSWER, broken=False):
        """(0 or 2, output), asked until there is an answer; BROKEN: also the
        code of a command that broke off there (a full disk), else it is asked again."""
        failing = None
        told = 0.0
        while True:
            code, out = ssh(*words, timeout=timeout)
            now = time.time()
            self.lost |= words[0] == "start" and code == 255
            if code in (0, 2) or broken and code != 255:
                if told:
                    self.say(f"{HOST} answers again, after {now - self.seen:.0f} s")
                self.seen = now
                return code, out
            if code == 255:
                failing = None
                since, limit, why = self.seen, self.patience, f"no answer from {HOST}"
            else:
                failing = failing or now
                since, limit = failing, min(self.patience, FAILS)
                why = f"{HOST} answers, but '{words[0]}' fails there ({(out.strip().splitlines() or ['rc %d' % code])[-1][:200]})"
            if now - since > limit:
                raise self.undecided(f"{why} for {now - since:.0f} s")
            if now - told > 300:
                told = now
                self.say(f"{why} since {time.strftime('%T', time.localtime(since))}; the job may go on there, asking again")
            self.pause()

    def push(self):
        """Why it failed, or None."""
        env = {**os.environ, "GIT_SSH_COMMAND": " ".join([*SSH, *OPTS])}
        try:
            p = subprocess.run(["git", "-C", REPO, "push", "-q", f"remote-checks@{HOST}:repo.git", f"{self.rev}:refs/agent/{self.rev}"],
                               env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=280)
        except subprocess.TimeoutExpired:
            return "git push took over 280 s"
        return "git push: " + p.stderr if p.returncode else None

    def usable(self, code, out):
        """What is there already is what this call wants."""
        return code == 0 and (not out.startswith("exit=") or not self.retry and out.strip() not in UNKEPT)

    def bring(self):
        """Pushes the commit; True if the job is there already."""
        since, told = time.time(), 0.0
        while True:
            code, out = ssh("ping", timeout=15)
            why = (out or f"rc {code}") if code else None
            if not code:
                self.seen = time.time()
                why = self.push()
                if why and re.search("cannot lock ref|already exists", why):
                    # another call pushed the same commit at this moment
                    why = self.push()
                if not why:
                    self.seen = time.time()
                    return False
            state = ssh("status", self.jid, self.me) if self.maybe or not code else (255, "")
            if self.usable(*state):
                return True
            if not self.maybe or state[0] in (0, 2) and not self.lost:
                raise Here(why)
            now = time.time()
            text = f"no start on {HOST} ({(why.strip().splitlines() or [''])[-1][:200]})"
            if now - since > self.patience:
                raise self.undecided(f"{text} for {now - since:.0f} s")
            if now - told > 300:
                told = now
                self.say(f"{text} since {time.strftime('%T', time.localtime(since))}; the job may go on there, asking again")
            self.pause()

    def start(self):
        """Returns once the job is there."""
        if self.maybe:
            self.log.write(f"an earlier call started it on {HOST}, job {self.jid}\n")
        push, how, broke = not self.reused, self.token, None
        while True:
            if push and self.bring():
                self.note()
                return
            push = False
            self.note()
            self.maybe = True
            code, out = self.ask("start", self.rev, str(int(self.repair)), how, owner(), *self.items, broken=True)
            if code == 0:
                return
            if code == 2 and "push it first" in out and not broke:
                # gone there since, or its repo is broken
                push, broke = True, time.time()
                continue
            if code == 2 and "bad start" in out and len(how) > 1:
                # a server from before the tokens
                how = str(int(self.retry and not self.reused))
                continue
            if code == 2 and not self.lost:
                raise Here(out)
            # broke off there, perhaps with the job in line
            state = self.ask("status", self.jid, self.me)
            if self.usable(*state):
                return
            if state[0] == 2 and not self.lost:
                raise Here(out)
            broke = broke or time.time()
            if time.time() - broke > min(self.patience, FAILS):
                raise self.undecided(f"'start' fails on {HOST} ({(out.strip().splitlines() or [''])[-1][:200]})")
            self.pause()

    def follow(self):
        """(its end there, its output)"""
        queued = time.time()
        told = 0.0
        odd = stuck = None
        while True:
            code, out = self.ask("status", self.jid, self.me)
            if code:
                raise Here(out)
            now = time.time()
            state = out.strip()
            if state in UNKEPT and state != "exit=replaced":
                return state, ""
            if state.startswith("exit="):
                code, out = self.ask("log", self.jid, timeout=200)
                # a run that another caller's RETRY began meanwhile empties it; without
                # its last line (a full disk) it counts when nothing has changed since
                if code == 0 and (out.endswith(f"{state}\n") or odd == (state, out)):
                    return state, out
                odd = (state, out)
                self.pause()
                continue
            odd = None
            self.reused = False  # from here on its end is this call's own
            if not state.startswith("waiting"):
                queued, stuck = now, None
            elif now - queued > (min(WAIT, 60) if self.repair else WAIT):
                code, out = ssh("cancel", self.jid, self.me)
                if code == 2 or code == 0 and re.match("exit=cancelled|waiting", out):
                    # (waiting: another caller wants it)
                    raise Here(f"no room there for {now - queued:.0f} s ({state})")
                if code == 0:
                    queued, stuck = now, None
                else:
                    # it may have been taken back, or begin all the same: status tells
                    if not stuck:
                        self.say(f"no room there, but '{HOST}' does not take it back; asking again")
                    stuck = stuck or now
                    if time.time() - stuck > (self.patience if code == 255 else min(self.patience, FAILS)):
                        raise self.undecided(f"{HOST} has no room and does not take it back")
            if now - told > 300:
                told = now
                self.say(state)
            self.pause()

    def run(self):
        """Its end there."""
        while True:
            self.start()
            self.log.write(f"on {HOST}, job {self.jid}\n")
            if self.repair:
                self.log.write(f"past the line: {E('REPAIR')}\n")
            state, out = self.follow()
            if state not in UNKEPT or state == "exit=replaced" and not self.reused:
                break
            if not self.reused:
                raise Here({"exit=cancelled": "the job was taken back", "exit=no-room": "no room on its disk", "exit=no-service": "the service there has stopped working"}.get(state, "no result there, most likely out of memory"))
            # the earlier call's came to nothing: this one's own
            self.forget()
            self.new_token()
            self.maybe = self.lost = False
        self.forget()
        out = re.sub(r"exit=[^\n]*\n$", "", out)
        self.log.write(re.sub(r"^(\S+\.only\.\S+ rc=)0 ", r"\1partial ", out, flags=re.M))
        remember(out, self.rev)
        return state[5:]


def remote(log, rev, items, repair, retry):
    """"0", "1", "gave-up", "replaced", "no-answer", or None: run it here."""
    job = Remote(log, rev, items, repair, retry)
    try:
        return job.run()
    except Here as e:
        job.forget()
        log.write(f"not on {HOST}: {' '.join(str(e).split())[:300]}\n")
        return None
    except NoAnswer as e:
        log.write(f"{e}\n")
        return "no-answer"


def local(log, rev, items, repair):
    log.write("here, in this machine's nix line\n")
    env = dict(os.environ)
    if repair:
        env["NIX_SLOT_REPAIR"] = f"remote-check, repair: {E('REPAIR')}"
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
        log.write(f"\n{i} rc={'partial' if partial(i) and not rc else rc} {time.strftime('%T')}\n")
    return str(int(bad))


if __name__ == "__main__":
    sys.exit(main())
