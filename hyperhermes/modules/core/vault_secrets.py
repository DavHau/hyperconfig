"""Generic secrets of an agent (API keys, tokens, passwords for a CLI), held by its vault broker.

Shared by the broker (./vault-broker.py) and root's `hermes-vault` CLI (./vault-cli.py). Not hermes'
VaultStore: its kinds (login, payment, address) are what browser_vault fills into web pages, and a
token must never be "filled" anywhere. A secret is used only by the agent's own gateway process,
for an HTTPS request to one of the hosts its owner saw when entering it, or (when the owner allowed
it) in the environment of one command (../vault-request/plugin/secrets.py).

One Fernet file per home, beside that home's vault in the broker's state:
`<state>/<home key>/secrets/{secrets.json.enc, secrets.key, .lock}`. Records:

  {name, value, description, hosts: [host[:port]], exec: bool, created, via, updated, last_used, uses}

Only `value` is secret; everything else is metadata the agent and its owner may see.
"""
from __future__ import annotations

import contextlib
import fcntl
import json
import os
import re
import time
from pathlib import Path

NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{1,62}$")
HOST_RE = re.compile(r"^(?=.{1,253}(?::\d{1,5})?$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+(?::\d{1,5})?$")
MAX_VALUE = 8 * 1024
MAX_DESCRIPTION = 300
MAX_HOSTS = 8
MAX_SECRETS = 200
META = ("name", "description", "hosts", "exec", "created", "via", "updated", "last_used", "uses")


class SecretError(Exception):
    """A refusal the caller may see (never a value)."""


def check_name(name: object) -> str:
    name = str(name or "").strip()
    if not NAME_RE.match(name):
        raise SecretError("name: 2-63 characters of a-z, 0-9 and '-', e.g. wise-api-token")
    return name


def check_hosts(hosts: object) -> list[str]:
    """Exact host names (an optional :port), lowercase ASCII (xn-- for an IDN); no wildcard, no IP."""
    if hosts is None:
        return []
    if isinstance(hosts, str):
        hosts = [h for h in re.split(r"[\s,]+", hosts) if h]
    if not isinstance(hosts, list) or len(hosts) > MAX_HOSTS:
        raise SecretError(f"hosts: a list of at most {MAX_HOSTS} host names")
    out: list[str] = []
    for h in hosts:
        h = str(h).strip().lower().rstrip(".")
        if h.startswith("https://"):
            h = h[len("https://"):].split("/", 1)[0]
        if h.endswith(":443"):  # the default port: the plugin sends the bare host for it
            h = h[:-4]
        if not HOST_RE.match(h) or re.fullmatch(r"[\d.:]+", h):
            raise SecretError(f"hosts: {h[:80]!r} is not a host name (e.g. api.wise.com)")
        if h not in out:
            out.append(h)
    return out


def check_value(value: object) -> str:
    if not isinstance(value, str):
        raise SecretError("value: text")
    value = value.strip("\r\n")
    if not value.strip():
        raise SecretError("value: empty")
    if len(value.encode("utf-8")) > MAX_VALUE or "\0" in value:
        raise SecretError(f"value: at most {MAX_VALUE} bytes, no NUL")
    return value


def one_line(value: object, cap: int) -> str:
    text = "".join(c for c in str(value or "") if c.isprintable() or c == " ")
    return " ".join(text.split())[:cap]


def meta_of(rec: dict) -> dict:
    return {k: rec.get(k) for k in META if k in rec}


class SecretStore:
    """The secrets of one home. Every read-modify-write under an exclusive lock."""

    def __init__(self, base: Path):
        self.base = Path(base)

    def _ensure(self) -> None:
        self.base.mkdir(mode=0o700, parents=True, exist_ok=True)

    @contextlib.contextmanager
    def locked(self):
        self._ensure()
        fd = os.open(self.base / ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            os.close(fd)

    def _fernet(self, create: bool):
        from cryptography.fernet import Fernet

        key_path = self.base / "secrets.key"
        if not key_path.exists():
            if not create:
                raise SecretError("the secrets store has lost its key")
            if (self.base / "secrets.json.enc").exists():
                raise SecretError("the secrets store has lost its key")
            fd = os.open(key_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(Fernet.generate_key())
                f.flush()
                os.fsync(f.fileno())
        return Fernet(key_path.read_bytes().strip())

    def read(self) -> list[dict]:
        """Call under locked()."""
        path = self.base / "secrets.json.enc"
        if not path.exists():
            return []
        f = self._fernet(create=False)
        data = json.loads(f.decrypt(path.read_bytes()).decode("utf-8"))
        recs = data.get("secrets") if isinstance(data, dict) else None
        return [r for r in recs if isinstance(r, dict) and NAME_RE.match(str(r.get("name", "")))] if isinstance(recs, list) else []

    def write(self, recs: list[dict]) -> None:
        """Call under locked()."""
        blob = self._fernet(create=True).encrypt(json.dumps({"version": 1, "secrets": recs}).encode("utf-8"))
        path = self.base / "secrets.json.enc"
        tmp = self.base / f".secrets.{os.getpid()}.tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(blob)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)

    # -- operations ---------------------------------------------------------------------------

    def put(self, name: str, value: str, description: str, hosts: list[str], exec_ok: bool, via: str) -> dict:
        """Add, or replace a secret of that name (value and how it may be used, together)."""
        name, value, hosts = check_name(name), check_value(value), check_hosts(hosts)
        if not hosts and not exec_ok:
            raise SecretError("a secret needs at least one host it may be sent to, or exec allowed")
        now = int(time.time())
        with self.locked():
            recs = self.read()
            old = next((r for r in recs if r["name"] == name), None)
            if old is None and len(recs) >= MAX_SECRETS:
                raise SecretError(f"this home holds {MAX_SECRETS} secrets; remove some first")
            rec = {"name": name, "value": value, "description": one_line(description, MAX_DESCRIPTION),
                   "hosts": hosts, "exec": bool(exec_ok), "created": old["created"] if old else now,
                   "via": one_line(via, 40), "updated": now, "uses": 0}
            recs = [r for r in recs if r["name"] != name] + [rec]
            self.write(recs)
        return meta_of(rec)

    def list(self) -> list[dict]:
        if not (self.base / "secrets.json.enc").exists():
            return []
        with self.locked():
            return [meta_of(r) for r in self.read()]

    def remove(self, name: str) -> bool:
        name = check_name(name)
        if not (self.base / "secrets.json.enc").exists():
            return False
        with self.locked():
            recs = self.read()
            kept = [r for r in recs if r["name"] != name]
            if len(kept) != len(recs):
                self.write(kept)
            return len(kept) != len(recs)

    def rename(self, name: str, new: str) -> dict:
        name, new = check_name(name), check_name(new)
        with self.locked():
            recs = self.read()
            rec = next((r for r in recs if r["name"] == name), None)
            if rec is None:
                raise SecretError(f"no secret named {name!r}")
            if name != new and any(r["name"] == new for r in recs):
                raise SecretError(f"a secret named {new!r} exists already")
            rec["name"], rec["updated"] = new, int(time.time())
            self.write(recs)
            return meta_of(rec)

    def resolve(self, name: str, use: str, host: str = "") -> tuple[str, dict]:
        """The value, for `use` http (to `host`, which must be one of the secret's) or exec."""
        name = check_name(name)
        with self.locked():
            recs = self.read()
            rec = next((r for r in recs if r["name"] == name), None)
            if rec is None:
                raise SecretError(f"no secret named {name!r}")
            if use == "http":
                host = str(host or "").lower()
                if host not in rec.get("hosts", []):
                    raise SecretError(f"{name} may only be sent to {', '.join(rec.get('hosts') or []) or 'no host'}"
                                      " (its owner set that when entering it)")
            elif use == "exec":
                if not rec.get("exec"):
                    raise SecretError(f"{name} may not be put into a command's environment; only sent to "
                                      f"{', '.join(rec.get('hosts') or [])} with secret_http")
            else:
                raise SecretError("use: http or exec")
            rec["last_used"], rec["uses"] = int(time.time()), int(rec.get("uses") or 0) + 1
            self.write(recs)
            return str(rec["value"]), meta_of(rec)
