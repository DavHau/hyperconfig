"""hermes-vault-preapprove: root records an agent owner's explicit go for ONE card fill (./vault-broker.nix).

usage: hermes-vault-preapprove <agent> [--profile P] --site <https://host | domain> --ttl <n>s|m|h
                                --reason TEXT (--max-total N --currency EUR|USD|GBP|CHF|THB | --any-total)
                                [--card <vault id or exact label>] [--frame <https origin>]...
                                [--allow-agent-fields] [--by NAME]
       hermes-vault-preapprove list [<agent>]
       hermes-vault-preapprove revoke <agent> <id>
       hermes-vault-preapprove notify            (the notifier unit: owner notices, expiry sweep)

The agent's next card fill that the pre-approval covers (site, card, total, frames, not expired; see
agent/vault_preapproval.py in the patched hermes) goes ahead without the owner's in-app confirmation, once.
Only on the owner's explicit go for that purchase; the narrowest site; a total limit; a ttl no longer than
the task. Every create, revoke, use and expiry is a journal line (`journalctl -t hermes-vault-preapprove`,
and the broker's `journalctl -u hermes-vault-<agent>`); a use is told to the agent's owner through a new
chat session of the agent (hermes-notify --new).

The total is what the PAGE shows, and the agent's own browser tools can change page text: the limit
narrows an honest fill, it does not bound a hostile agent. The real bounds are the site (prefer the exact
https origin of the checkout; a domain covers every host under it), the card, single use and the ttl.
A site that is a public suffix (Public Suffix List, incl. hosting platforms such as myshopify.com or
github.io where anyone gets a subdomain) is refused.

Root only. Records live in the broker's state (/var/lib/private/hermes-vault/<agent>/preapproval, root's
0700 parent): the agent's uid can neither read nor write them. That directory belongs to the broker's
dynamic user, so root works in it through directory fds only (no link is ever followed).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import secrets
import stat
import subprocess
import sys
import syslog
import time
from pathlib import Path
from typing import NoReturn

from agent import vault_preapproval as vp

ROOT = Path(os.environ.get("HERMES_VAULT_STATE_ROOT", "/var/lib/private/hermes-vault"))
NOTIFY = os.environ.get("HERMES_PREAPPROVE_NOTIFY", "hermes-notify")
PSL = os.environ.get("HERMES_PREAPPROVE_PSL", "")
STAGED_GRACE = 60  # a staged notice older than this whose record is used/: the broker died in between
AGENT_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")
PROFILE_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")
DIRS = ("pending", "used", "expired", "revoked", "outbox", "outbox-retry")
NOFOLLOW_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def audit(msg: str) -> None:
    syslog.openlog("hermes-vault-preapprove", 0, syslog.LOG_AUTH)
    syslog.syslog(syslog.LOG_NOTICE, msg)
    print(msg, file=sys.stderr)


def fail(msg: str, code: int = 1) -> NoReturn:
    print(f"hermes-vault-preapprove: {msg}", file=sys.stderr)
    sys.exit(code)


class NoDirs(Exception):
    """An agent's pre-approval directories are missing or not plain directories."""


class Dirs:
    """The agent's pre-approval directories as fds (opened without following links), chowned to the
    broker's dynamic user. Every file operation below goes through these fds."""

    def __init__(self, agent: str, *, create: bool = True):
        if not AGENT_RE.match(agent):
            raise NoDirs("bad agent name")
        try:
            state = os.open(ROOT / agent, NOFOLLOW_DIR)  # ROOT is root's; the last component: no link
        except OSError:
            raise NoDirs(f"no vault broker state for {agent!r} on this host") from None
        st = os.fstat(state)
        self.uid, gid = st.st_uid, st.st_gid
        self.fd: dict[str, int] = {}
        try:
            base = self._sub(state, "preapproval", gid, create)
            for name in DIRS:
                self.fd[name] = self._sub(base, name, gid, create)
        finally:
            os.close(state)
        os.close(base)

    def _sub(self, parent: int, name: str, gid: int, create: bool) -> int:
        if create:
            try:
                os.mkdir(name, 0o700, dir_fd=parent)
            except FileExistsError:
                pass
        try:
            fd = os.open(name, NOFOLLOW_DIR, dir_fd=parent)
        except OSError:
            raise NoDirs(f"{name}: not a directory (or missing)") from None
        if create:
            os.fchown(fd, self.uid, gid)
        return fd

    def names(self, box: str, pattern: str = r"^pa_[0-9a-f]{12}\.json$") -> list[str]:
        return sorted(n for n in os.listdir(self.fd[box]) if re.match(pattern, n))

    def read(self, box: str, name: str) -> dict | None:
        try:  # O_NONBLOCK: a FIFO planted under the name must not block root
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=self.fd[box])
        except OSError:
            return None
        with os.fdopen(fd, "rb") as f:
            if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                return None
            data = f.read(64 * 1024)
        try:
            rec = json.loads(data.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return None
        return rec if isinstance(rec, dict) else None

    def move(self, src: str, name: str, dst: str, new: str | None = None) -> bool:
        try:
            os.rename(name, new or name, src_dir_fd=self.fd[src], dst_dir_fd=self.fd[dst])
            return True
        except FileNotFoundError:
            return False

    def unlink(self, box: str, name: str) -> None:
        try:
            os.unlink(name, dir_fd=self.fd[box])
        except FileNotFoundError:
            pass

    def sweep(self, via: str) -> None:
        """Expired pending records to expired/ (as the broker's own sweep does), one audit line each."""
        now = time.time()
        for name in self.names("pending"):
            rec = self.read("pending", name)
            if rec is not None and vp._num(rec.get("expires")) > now:
                continue
            if self.move("pending", name, "expired"):
                audit(f"preapproval-expire {name[:-5]} agent={vp._safe((rec or {}).get('agent'))} via={via}")


def card_id(agent: str, store_key: str, wanted: str) -> str:
    """The vault id of the card ``wanted`` names (id, or exact label), exactly one card must match.

    The store belongs to the broker's dynamic user, which could swap a directory or the lock file for a
    link between a check and root's open. So root only opens the vault directory (no link followed at
    any step) and a child process enters it by fd and drops to the broker's uid before hermes' VaultStore
    touches a file: whatever is planted there, it is opened with the broker's own rights. Metadata only
    comes back (ids, labels)."""
    try:
        fd = os.open(ROOT / agent, NOFOLLOW_DIR)
        st = os.fstat(fd)
        for part in (*store_key.split("/"), "vault"):
            nxt = os.open(part, NOFOLLOW_DIR, dir_fd=fd)
            os.close(fd)
            fd = nxt
    except OSError:
        fail(f"no vault items in {store_key} of {agent}")
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:  # the child: the broker's uid, in the vault directory
        code = 1
        try:
            os.close(r)
            os.fchdir(fd)
            os.setgroups([])
            os.setgid(st.st_gid)
            os.setuid(st.st_uid)
            import tempfile
            for name in [n for n in os.environ if n.startswith("HERMES_")]:
                del os.environ[name]  # root's HERMES_UID & co. would make hermes chown the store
            os.environ["HERMES_HOME"] = tempfile.mkdtemp(prefix="hermes-vault-")
            from agent.vault_store import VaultStore

            cards = []
            if all(os.path.isfile(n) for n in ("vault.json.enc", "vault.key", ".vault.lock")):
                store = VaultStore(base_dir=Path("."), direct=True)
                with store._locked():
                    cards = [VaultStore._meta(r).to_dict() for r in store._read_all() if r.get("kind") == "payment"]
            os.write(w, json.dumps([{"id": c["id"], "label": c["label"]} for c in cards]).encode())
            code = 0
        finally:
            os._exit(code)
    os.close(w)
    os.close(fd)
    with os.fdopen(r, "rb") as f:
        data = f.read(4 * 1024 * 1024)
    _, status = os.waitpid(pid, 0)
    if os.waitstatus_to_exitcode(status) != 0:
        fail(f"could not read the cards of {store_key} of {agent}")
    cards = json.loads(data.decode())
    hits = [c for c in cards if c["id"] == wanted] or [c for c in cards if c["label"] == wanted]
    if len(hits) != 1:
        fail(f"--card {vp._safe(wanted)!r} matches {len(hits)} cards in {store_key} of {agent} "
             f"(cards: {', '.join(vp._safe(c['id']) + '=' + vp._safe(c['label']) for c in cards) or 'none'})")
    return str(hits[0]["id"])


def agents() -> list[str]:
    """Agents whose broker state has a pre-approval directory (made by a first create)."""
    try:
        root = os.open(ROOT, NOFOLLOW_DIR)
    except OSError:
        return []
    out = []
    try:
        for name in sorted(os.listdir(root)):
            if not AGENT_RE.match(name):
                continue
            try:
                st = os.stat(f"{name}/preapproval", dir_fd=root, follow_symlinks=False)
            except OSError:
                continue
            if stat.S_ISDIR(st.st_mode):
                out.append(name)
    finally:
        os.close(root)
    return out


def create(argv: list[str]) -> None:
    ap = argparse.ArgumentParser(prog="hermes-vault-preapprove")
    ap.add_argument("agent")
    ap.add_argument("--profile")
    ap.add_argument("--site", "--origin", dest="site", required=True)
    ap.add_argument("--ttl", required=True)
    ap.add_argument("--reason", required=True)
    ap.add_argument("--max-total")
    ap.add_argument("--currency")
    ap.add_argument("--any-total", action="store_true", help="no total limit (say so on purpose)")
    ap.add_argument("--card")
    ap.add_argument("--frame", action="append", default=[])
    ap.add_argument("--allow-agent-fields", action="store_true")
    ap.add_argument("--by", default=os.environ.get("SUDO_USER") or "root")
    a = ap.parse_args(argv)
    try:
        psl = vp.load_psl(PSL)
    except OSError:
        fail("the Public Suffix List is missing (HERMES_PREAPPROVE_PSL); refusing to check a site without it")
    try:
        site = vp.normalize_site(a.site, psl)
        ttl = vp.parse_ttl(a.ttl)
        frames = []
        for f in a.frame:
            n = vp.normalize_site(f, psl)
            if n["kind"] != "origin":
                raise vp.BadPreapproval("--frame takes an exact https origin")
            frames.append(n["value"])
    except vp.BadPreapproval as e:
        fail(str(e), 64)
    if a.profile is not None and not PROFILE_RE.match(a.profile):
        fail("bad profile name", 64)
    reason = vp.note({"id": "x", "reason": a.reason, "by": "x"}).split(": ", 1)[1][:-1].strip()
    if len(reason) < 4:
        fail("--reason: say what the owner approved (the order, in a few words)", 64)
    by = re.sub(r"[^A-Za-z0-9._@+-]", "", a.by)[:40] or "root"
    if (a.max_total is None) != (a.currency is None):
        fail("--max-total and --currency go together", 64)
    if (a.max_total is None) != a.any_total:
        fail("give --max-total N --currency C, or --any-total on purpose", 64)
    max_total = None
    if a.max_total is not None:
        if a.currency not in vp.CURRENCIES:
            fail(f"--currency is one of {', '.join(vp.CURRENCIES)}", 64)
        if not re.fullmatch(r"[0-9]{1,9}(\.[0-9]{1,2})?", a.max_total) or float(a.max_total) <= 0:
            fail("--max-total is a positive number like 1234.50", 64)
        max_total = a.max_total
    card = a.card
    if card is not None and (not card.strip() or len(card) > 200):
        fail("bad --card", 64)
    dirs = Dirs(a.agent)
    store_key = "home" if a.profile is None else f"profiles/{a.profile}"
    if card is not None:
        card = card_id(a.agent, store_key, card)
    now = time.time()
    rid = "pa_" + secrets.token_hex(6)
    rec = {"v": 1, "id": rid, "agent": a.agent, "store": store_key,
           "site": site, "frames": frames, "card": card, "max_total": max_total,
           "currency": a.currency if max_total else None, "allow_agent_fields": a.allow_agent_fields,
           "created": now, "expires": now + ttl, "reason": reason, "by": by}
    fd = os.open(f".{rid}.json.new", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600,
                 dir_fd=dirs.fd["pending"])
    os.fchown(fd, dirs.uid, -1)
    with os.fdopen(fd, "w") as f:
        json.dump(rec, f)
    os.rename(f".{rid}.json.new", f"{rid}.json", src_dir_fd=dirs.fd["pending"], dst_dir_fd=dirs.fd["pending"])
    audit(f"preapproval-create {rid} agent={a.agent} store={rec['store']} site={site['kind']}:{site['value']} "
          f"card={vp._safe(card or '*')} max={max_total or '-'}{(' ' + a.currency) if max_total else ''} "
          f"frames={','.join(frames) or '-'} agent_fields={a.allow_agent_fields} ttl={ttl}s by={by} "
          f"reason={vp._safe(reason)}")
    if site["kind"] == "domain":
        print(f"note: {site['value']} covers every host under it; an exact https:// origin is narrower",
              file=sys.stderr)
    print("note: " + ("no total limit: any total on that site is covered" if max_total is None else
                      "the total limit is page text the agent can change; site, card, single use and ttl bound it"),
          file=sys.stderr)
    print(rid)


def show(rec: dict, state: str) -> str:
    left = int(vp._num(rec.get("expires")) - time.time())
    total = f"<= {rec['max_total']} {rec['currency']}" if rec.get("max_total") else "any total"
    return "\t".join(str(x) for x in (
        rec.get("id"), rec.get("agent"), rec.get("store"), state,
        f"{(rec.get('site') or {}).get('kind')}:{(rec.get('site') or {}).get('value')}",
        f"card={vp._safe(rec.get('card') or '*')}", total,
        f"{left // 60}m left" if state == "pending" else time.strftime("%F %T", time.localtime(
            vp._num(rec.get("used_at") or rec.get("expires")))),
        vp.note(rec).split(": ", 1)[1][:-1][:80]))


def list_cmd(argv: list[str]) -> None:
    for agent in argv[:1] or agents():
        dirs = Dirs(agent, create=False)
        dirs.sweep("list")
        for state in ("pending", "used", "expired", "revoked"):
            for name in dirs.names(state):
                rec = dirs.read(state, name)
                if rec:
                    print(show(rec, state))


def revoke(argv: list[str]) -> None:
    if len(argv) != 2 or not vp.ID_RE.match(argv[1]):
        fail("usage: hermes-vault-preapprove revoke <agent> <id>", 64)
    dirs = Dirs(argv[0], create=False)
    if dirs.move("pending", f"{argv[1]}.json", "revoked"):
        audit(f"preapproval-revoke {argv[1]} agent={argv[0]} by={vp._safe(os.environ.get('SUDO_USER') or 'root')}")
    else:
        fail(f"no pending pre-approval {argv[1]} for {argv[0]} (used, expired or unknown: see list)")


def notify(_argv: list[str]) -> None:
    """Tell each used pre-approval to the agent's owner (a new chat session of the agent), then drop it
    from the outbox; sweep expired ones. A notice that fails waits in outbox-retry/ for the hourly run
    (so the path unit on outbox/ does not spin). A notice the broker staged but never published (it
    stopped between using the record and queueing the notice) is published once its record is used/."""
    failed = 0
    for agent in agents():
        try:
            failed += notify_agent(agent)
        except (NoDirs, OSError) as e:  # one agent's broken directory never holds back another's notices
            audit(f"preapproval-notice-skip agent={agent}: {vp._safe(e)}")
            failed += 1
    sys.exit(1 if failed else 0)


def notify_agent(agent: str) -> int:
    """One agent's notices (see notify); the number that failed."""
    dirs = Dirs(agent, create=False)
    failed = 0
    dirs.sweep("sweep")
    for tmp in dirs.names("outbox", r"^\..*\.tmp$"):  # a broker write cut short
        try:
            if time.time() - os.stat(tmp, dir_fd=dirs.fd["outbox"], follow_symlinks=False).st_mtime > STAGED_GRACE:
                dirs.unlink("outbox", tmp)
        except OSError:
            pass
    for staged in dirs.names("outbox", r"^\.pa_[0-9a-f]{12}\.json\.[0-9a-f]{8}\.staged$"):
        name = staged[1:].split(".json.", 1)[0] + ".json"
        try:
            age = time.time() - os.stat(staged, dir_fd=dirs.fd["outbox"], follow_symlinks=False).st_mtime
        except OSError:
            continue
        if age > STAGED_GRACE:
            if dirs.read("used", name) is not None and dirs.read("outbox", name) is None \
                    and dirs.read("outbox-retry", name) is None:
                dirs.move("outbox", staged, "outbox", name)
            else:
                dirs.unlink("outbox", staged)
    for box in ("outbox", "outbox-retry"):
        for name in dirs.names(box):
            rec = dirs.read(box, name)
            if not rec or rec.get("agent") != agent or f"{rec.get('id')}.json" != name:
                dirs.unlink(box, name)
                continue
            ok = tell_owner(agent, rec)
            audit(f"preapproval-notice {rec['id']} agent={agent} delivered={ok}")
            if ok:
                dirs.unlink(box, name)
            else:
                failed += 1
                if box == "outbox":
                    dirs.move("outbox", name, "outbox-retry")
    return failed


def tell_owner(agent: str, rec: dict) -> bool:
    store = str(rec.get("store") or "home")
    profile = store.split("/", 1)[1] if store.startswith("profiles/") else None
    total = vp._safe(rec.get("used_amount") or "none shown")
    text = (f"For your owner, no action needed: a saved card was just filled on "
            f"{vp._safe(rec.get('used_origin'))} (total shown by the page, unverified: {total}) without asking "
            f"them in the app, "
            f"under the owner pre-approval {rec['id']} that {vp._safe(rec.get('by'))} set on their "
            f"go: {vp.note(rec).split(': ', 1)[1][:-1]}. It is used up now. Tell your owner this in one "
            f"short line; if they did not expect it, they should tell infra at once.")
    # The title is root's (the session list shows it as is); the message itself stays in the session's
    # history whatever the agent's model answers.
    title = f"Card pre-approval used: {vp._safe(rec.get('used_origin')).removeprefix('https://')}"[:80]
    cmd = [NOTIFY, agent, *(["--profile", profile] if profile else []), "--new", "--title",
           title, "--from", "vault", "-"]
    try:
        return subprocess.run(cmd, input=text, capture_output=True, text=True, timeout=300,
                              check=False).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def main(argv: list[str]) -> None:
    if os.geteuid() != 0:
        fail("root only", 77)
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        sys.exit(0 if argv else 64)
    cmd = {"list": list_cmd, "revoke": revoke, "notify": notify}.get(argv[0], None)
    try:
        if cmd is not None:
            cmd(argv[1:])
        else:
            create(argv)
    except NoDirs as e:
        fail(str(e))


if __name__ == "__main__":
    main(sys.argv[1:])
