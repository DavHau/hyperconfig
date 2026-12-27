"""Generic secrets of an agent (API keys, tokens, passwords for a CLI), held by its vault broker.

Shared by the broker (./vault-broker.py) and root's `hermes-vault` CLI (./vault-cli.py). Not hermes'
VaultStore: its kinds (login, payment, address) are what browser_vault fills into web pages, and a
token must never be "filled" anywhere. A secret is used only by the agent's own gateway process,
for an HTTPS request to one of the hosts stored with it, or (when stored with exec) in the
environment of one command (../vault-request/plugin/secret_tools.py).

One Fernet file per home, beside that home's vault in the broker's state:
`<state>/<home key>/secrets/{secrets.json.enc, secrets.key, .lock}`. Records:

  {name, value, description, hosts: [host[:port]], exec: bool, created, via, updated, last_used, uses,
   put_id (create only)}

Only `value` is secret; everything else is metadata the agent and its owner may see (put_id stays
here). `via` says where the value came from: chat, link (the owner typed it and saw hosts and exec
first), import (root), generated, captured (the agent's gateway made it or took it from a service's
answer: the agent chose hosts and exec, nobody else has a copy), agent (another process of the agent).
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
PUT_ID_RE = re.compile(r"^[0-9a-f]{32}$")
MAX_VALUE = 8 * 1024
MAX_DESCRIPTION = 300
MAX_HOSTS = 8
MAX_SECRETS = 200
MIN_CAPTURED = 8
# Made by the agent's gateway: the vault holds the only copy, so the owner and root may read them
# and nothing replaces them. A secret the owner gave is never shown.
REVEALABLE = ("generated", "captured")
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


def check_exec(value: object) -> bool:
    """Only a real boolean: the text "false" must not allow commands."""
    if value is not None and not isinstance(value, bool):
        raise SecretError("exec: true or false (a boolean, not text)")
    return value is True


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
        return self._put(name, value, description, hosts, exec_ok, via, None)

    def create(self, name: str, value: str, description: str, hosts: list[str], exec_ok: bool, via: str,
               put_id: str) -> dict:
        """Add only: refuses a name that exists, checked under the lock. Sent again with the same
        put_id and value (the reply was lost) it answers with the record it made."""
        if not isinstance(put_id, str) or not PUT_ID_RE.match(put_id):
            raise SecretError("put_id: 32 hex digits")
        return self._put(name, value, description, hosts, exec_ok, via, put_id)

    def _put(self, name, value, description, hosts, exec_ok, via, put_id: str | None) -> dict:
        name, value, hosts, exec_ok = check_name(name), check_value(value), check_hosts(hosts), check_exec(exec_ok)
        if not hosts and not exec_ok:
            raise SecretError("a secret needs at least one host it may be sent to, or exec allowed")
        now = int(time.time())
        with self.locked():
            recs = self.read()
            old = next((r for r in recs if r["name"] == name), None)
            if put_id is not None:
                mine = next((r for r in recs if r.get("put_id") == put_id), None)
                if mine is not None and mine["value"] == value:
                    return meta_of(mine)
                self._must_be_free(recs, name)
                if via == "captured":
                    self._no_known_value(recs, value)
            elif old is not None and old.get("via") in REVEALABLE:
                raise SecretError(f"{name!r} was made by the agent and this vault holds its only copy; use another "
                                  "name, or delete it on the vault page first")
            if old is None and len(recs) >= MAX_SECRETS:
                raise SecretError(f"this home holds {MAX_SECRETS} secrets; remove some first")
            rec = {"name": name, "value": value, "description": one_line(description, MAX_DESCRIPTION),
                   "hosts": hosts, "exec": exec_ok, "created": old["created"] if old else now,
                   "via": one_line(via, 40), "updated": now, "uses": 0}
            if put_id is not None:
                rec["put_id"] = put_id
            recs = [r for r in recs if r["name"] != name] + [rec]
            self.write(recs)
        return meta_of(rec)

    @staticmethod
    def _must_be_free(recs: list[dict], name: str) -> None:
        if any(r["name"] == name for r in recs):
            raise SecretError(f"a secret named {name!r} exists already")

    @staticmethod
    def _no_known_value(recs: list[dict], value: str) -> None:
        """A captured answer that carries a stored secret (an API echoing its key) would give that
        secret a second name with uses its owner never saw. Only a whole stored value counts: a
        refusal for a part of one would let the agent guess it piece by piece."""
        if len(value) < MIN_CAPTURED:
            raise SecretError(f"value: a captured secret has at least {MIN_CAPTURED} characters")
        known = next((r["name"] for r in recs if len(r["value"]) >= MIN_CAPTURED and r["value"] in value), None)
        if known is not None:
            raise SecretError(f"the value contains the stored secret {known!r}")

    def check_new(self, name: str, hosts: list[str], exec_ok: bool) -> bool:
        """Whether create() would take this name and these uses now (asked before a service issues a key)."""
        name, hosts, exec_ok = check_name(name), check_hosts(hosts), check_exec(exec_ok)
        if not hosts and not exec_ok:
            raise SecretError("a secret needs at least one host it may be sent to, or exec allowed")
        with self.locked():
            recs = self.read()
            self._must_be_free(recs, name)
            if len(recs) >= MAX_SECRETS:
                raise SecretError(f"this home holds {MAX_SECRETS} secrets; remove some first")
        return True

    def reveal(self, name: str) -> tuple[str, dict]:
        """The value for the owner or root, only of a secret the agent's gateway made."""
        name = check_name(name)
        with self.locked():
            rec = next((r for r in self.read() if r["name"] == name), None)
        if rec is None:
            raise SecretError(f"no secret named {name!r}")
        if rec.get("via") not in REVEALABLE:
            raise SecretError("only a secret the agent generated or captured can be shown")
        return str(rec["value"]), meta_of(rec)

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
                                      " (set when it was stored)")
            elif use == "exec":
                if not rec.get("exec"):
                    raise SecretError(f"{name} may not be put into a command's environment; only sent to "
                                      f"{', '.join(rec.get('hosts') or [])} with secret_http")
            else:
                raise SecretError("use: http or exec")
            rec["last_used"], rec["uses"] = int(time.time()), int(rec.get("uses") or 0) + 1
            self.write(recs)
            return str(rec["value"]), meta_of(rec)
