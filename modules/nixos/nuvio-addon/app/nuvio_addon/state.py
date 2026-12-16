"""Who has an add-on address: /var/lib/nuvio-addon/state.json (0600, the
service's own), per account a random nonce (the code is derived from it
and the key, never stored), created / last-used times and a revoked flag.
Writes go to a temporary file and are renamed into place; last-used times
are kept in memory and flushed at most once a minute."""

from __future__ import annotations

import json
import os
import secrets
import threading
import time

from . import core

# fields of the removed WebDAV logins, dropped from state.json on load
OBSOLETE_FIELDS = ("dav", "dav_created", "dav_used")


class State:
    def __init__(self, path: str, code_key: bytes):
        self.path = path
        self.code_key = code_key
        self.lock = threading.Lock()
        self.accounts: dict[str, dict] = {}
        self.by_code: dict[str, str] = {}
        self.dirty = False
        self.load()

    # --- persistence
    def load(self) -> None:
        try:
            with open(self.path) as f:
                data = json.load(f)
        except FileNotFoundError:
            data = {}
        accts = data.get("accounts", {}) if isinstance(data, dict) else {}
        self.accounts = {
            a: v for a, v in accts.items() if core.ACCOUNT_RE.fullmatch(a) and isinstance(v, dict) and isinstance(v.get("nonce"), str)
        }
        # WebDAV logins were removed: drop their leftover fields (a password
        # hash and its times) and write the file back without them
        stale = False
        for v in self.accounts.values():
            for k in OBSOLETE_FIELDS:
                if k in v:
                    del v[k]
                    stale = True
        self._index()
        if stale:
            self.save()

    def _index(self) -> None:
        self.by_code = {core.make_code(self.code_key, a, v["nonce"]): a for a, v in self.accounts.items()}

    def save(self) -> None:
        tmp = self.path + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump({"version": 1, "accounts": self.accounts}, f, indent=1, sort_keys=True)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.path)
        self.dirty = False

    def flush(self) -> None:
        with self.lock:
            if self.dirty:
                self.save()

    # --- lookups
    def resolve(self, code: str) -> tuple[str, str] | None:
        """(account, nonce) of an active code, else None (unknown and
        revoked alike)."""
        if not core.CODE_RE.fullmatch(code):
            return None
        a = self.by_code.get(code)
        if a is None:
            return None
        v = self.accounts.get(a)
        if not v or v.get("revoked"):
            return None
        return a, v["nonce"]

    def active(self, account: str, nonce: str) -> bool:
        v = self.accounts.get(account)
        return bool(v) and not v.get("revoked") and v["nonce"] == nonce

    def touch(self, account: str) -> None:
        v = self.accounts.get(account)
        if v is not None:
            now = int(time.time())
            if now - v.get("last_used", 0) >= 60:
                v["last_used"] = now
                self.dirty = True

    # --- changes
    def code_for(self, account: str) -> str | None:
        """The account's code, minted on first ask; None while revoked."""
        with self.lock:
            v = self.accounts.get(account)
            if v is None:
                v = self.accounts[account] = {"nonce": secrets.token_hex(16), "created": int(time.time())}
                self._index()
                self.save()
            if v.get("revoked"):
                return None
            return core.make_code(self.code_key, account, v["nonce"])

    def reset(self, account: str) -> None:
        """A new code; the old one and every link made with it stop."""
        with self.lock:
            v = self.accounts.get(account)
            if v is None or v.get("revoked"):
                return
            v["nonce"] = secrets.token_hex(16)
            v["reset"] = int(time.time())
            self._index()
            self.save()

    def revoke(self, account: str) -> None:
        with self.lock:
            v = self.accounts.get(account)
            if v is None:
                return
            v["revoked"] = int(time.time())
            # a later restore gets a new code, never the leaked one
            v["nonce"] = secrets.token_hex(16)
            self._index()
            self.save()

    def restore(self, account: str) -> None:
        with self.lock:
            v = self.accounts.get(account)
            if v is None or not v.get("revoked"):
                return
            v.pop("revoked", None)
            v["nonce"] = secrets.token_hex(16)
            self._index()
            self.save()

    def listing(self) -> list[dict]:
        return [
            {"account": a, "created": v.get("created"), "last_used": v.get("last_used"), "revoked": v.get("revoked")}
            for a, v in sorted(self.accounts.items())
        ]
