"""Merge the Nix-managed agent dashboards into the hermes desktop connection files.

The hermes-desktop launcher (./default.nix) runs this before it execs the
app. Two files under $XDG_CONFIG_HOME/Hermes decide what the app connects
to:

- connections.json (v2), the Connections registry the user edits in
  Settings. Entries with a `nix-` id are managed: each is a `remote`
  connection to the agent's hosted dashboard (`url`) with `authMode`
  oauth. They snap back to the spec on every launch, and one the spec no
  longer names is dropped. Every other entry survives, as does the user's
  primary while it still names an entry; otherwise the spec's primary
  becomes it. OAuth sessions live in the app's cookie partitions, not
  here, so rewriting the entries keeps the user signed in.
- connection.json (v1), the window backend: `remote` mode on the primary
  agent's url with oauth. Written when absent, when it still carries the
  bytes this script last wrote (the sidecar records the sha256), or on
  first adoption (no sidecar of this version: the file then pointed at the
  retired ssh connection). A gateway the user saved in Settings stays.

- gateway-connections.json under the app's Hermes home ($HERMES_HOME, else
  ~/.hermes; a profile home names its root), the store hermes 1.0's app
  actually reads. The app imports connections.json into it only ONCE (its
  `importedFrom` marker), so once that store exists the managed entries are
  merged into it too, by the same rules, under the app's own `<store>.lock`
  directory lock; its revision is bumped so the running app re-reads it.
  Absent store: nothing to do, the app's first-launch import brings them.

Every write is a regular 0600 file, tmp + rename in the same directory.
"""

import hashlib
import json
import os
import secrets
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path

LOCAL_ENTRY = {"id": "local", "kind": "local", "label": "This device"}
REGISTRY_VERSION = 2
SIDECAR_VERSION = 3


def load_json(path: Path) -> object:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def render(value: object) -> bytes:
    return (json.dumps(value, indent=2) + "\n").encode("utf-8")


def write_private(path: Path, data: bytes) -> None:
    if path.is_file() and not path.is_symlink() and path.read_bytes() == data:
        return
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        if path.is_symlink():
            path.unlink()
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def merge_entries(registry: dict, managed: list, spec_primary: str) -> dict:
    """The managed entries (local + nix-*) first, every other entry after; the user's primary and
    last used stay while they name an entry, else the spec's primary."""
    managed_ids = {e["id"] for e in managed}
    old = registry.get("connections")
    survivors = [
        e
        for e in (old if isinstance(old, list) else [])
        if isinstance(e, dict) and e.get("kind") != "local" and not str(e.get("id", "")).startswith("nix-")
    ]
    valid = managed_ids | {e.get("id") for e in survivors}
    out = dict(registry)
    out.update({"version": REGISTRY_VERSION, "connections": managed + survivors})
    for key in ("primary", "lastUsed"):
        if key in out or key == "primary":
            if out.get(key) not in valid:
                out[key] = f"nix-{spec_primary}"
    return out


def app_store_path() -> Path:
    """hermes 1.0's gateway-connections.json: the root of the app's Hermes home (a profile home
    <root>/profiles/<name> names <root>), as hermes_cli.ui_preferences.store_path resolves it."""
    home = Path(os.path.abspath(os.environ.get("HERMES_HOME") or Path.home() / ".hermes"))
    root = home.parent.parent if home.parent.name.lower() == "profiles" else home
    return root.resolve() / "gateway-connections.json"


@contextmanager
def store_lock(path: Path, wait_s: float = 3.0, stale_s: float = 10.0):
    """The app's cross-process lock: the `<store>.lock` directory with an `owner` file."""
    lock_dir = path.with_name(path.name + ".lock")
    token = f"{os.getpid()}-{secrets.token_hex(8)}"
    deadline = time.monotonic() + wait_s
    while True:
        try:
            os.mkdir(lock_dir)
            break
        except FileExistsError:
            try:
                if time.time() - lock_dir.stat().st_mtime > stale_s:
                    (lock_dir / "owner").unlink(missing_ok=True)
                    os.rmdir(lock_dir)
                    continue
            except OSError:
                pass
            if time.monotonic() > deadline:
                raise TimeoutError(f"{lock_dir} is busy")
            time.sleep(0.02)
    try:
        (lock_dir / "owner").write_text(token, encoding="utf-8")
        yield
    finally:
        try:
            if (lock_dir / "owner").read_text(encoding="utf-8") == token:
                (lock_dir / "owner").unlink()
                os.rmdir(lock_dir)
        except OSError:
            pass


def merge_app_store(managed: list, spec_primary: str) -> None:
    path = app_store_path()
    if not path.is_file():
        return
    try:
        with store_lock(path):
            doc = load_json(path)
            if not isinstance(doc, dict):
                return  # unparseable: the app keeps it aside itself; never overwrite user data
            merged = merge_entries(doc, managed, spec_primary)
            if {k: v for k, v in merged.items() if k != "revision"} == {k: v for k, v in doc.items() if k != "revision"}:
                return
            rev = doc.get("revision")
            merged["revision"] = (rev if isinstance(rev, int) and not isinstance(rev, bool) else 0) + 1
            write_private(path, render(merged))
    except TimeoutError as exc:
        print(f"connections.py: {exc}; the app's connection store is left as it is", file=sys.stderr)


def main() -> int:
    spec = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    config_home = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    hermes_dir = config_home / "Hermes"
    registry_path = hermes_dir / "connections.json"
    connection_path = hermes_dir / "connection.json"
    sidecar_path = hermes_dir / "nix-managed-connections.json"

    managed = [dict(LOCAL_ENTRY)] + [
        {"id": f"nix-{name}", "kind": "remote", "label": r["label"], "url": r["url"], "authMode": "oauth"}
        for name, r in sorted(spec["remotes"].items())
    ]
    managed_ids = {e["id"] for e in managed}

    registry = load_json(registry_path)
    if not isinstance(registry, dict) or registry.get("version") != REGISTRY_VERSION:
        registry = {}
    old = registry.get("connections")
    survivors = [
        e
        for e in (old if isinstance(old, list) else [])
        if isinstance(e, dict) and e.get("kind") != "local" and not str(e.get("id", "")).startswith("nix-")
    ]
    valid = managed_ids | {e.get("id") for e in survivors}
    primary = registry.get("primary")
    if primary not in valid:
        primary = f"nix-{spec['primary']}"
    registry.update({"version": REGISTRY_VERSION, "primary": primary, "connections": managed + survivors})
    write_private(registry_path, render(registry))

    target = spec["remotes"][spec["primary"]]
    rendered = render(
        {
            "mode": "remote",
            "remote": {"url": target["url"], "authMode": "oauth"},
            "profiles": {},
        }
    )
    sidecar = load_json(sidecar_path)
    adopted = isinstance(sidecar, dict) and sidecar.get("version") == SIDECAR_VERSION
    connection_sha = sidecar.get("connectionSha256") if adopted else None
    try:
        existing = connection_path.read_bytes()
    except OSError:
        existing = None
    if existing is None or not adopted or hashlib.sha256(existing).hexdigest() == connection_sha:
        write_private(connection_path, rendered)
        connection_sha = hashlib.sha256(rendered).hexdigest()
    write_private(
        sidecar_path,
        render({"version": SIDECAR_VERSION, "connectionSha256": connection_sha}),
    )
    merge_app_store(managed, spec["primary"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
