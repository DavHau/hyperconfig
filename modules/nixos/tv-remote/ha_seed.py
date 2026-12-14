"""Before Home Assistant starts (ExecStartPre, as hass): wire the TV package.

Usage: ha_seed.py <config dir> <entities.json>

1. configuration.yaml (hand-managed on cm-pi) gets
       homeassistant:
         packages: !include_dir_named packages
   appended when it has no top-level `homeassistant:` key; with one that
   lacks `packages:` it is left alone and a warning printed.
2. core.entity_registry: each entity of entities.json ({"entity_id",
   "platform", "unique_id", "name", "area_id", "aliases", "expose", and
   optionally "rename" (the user-set entity name) and "create": false (an
   integration's entity: never created here, only updated)}) gets
   its area, aliases, name and Assist exposure (options.conversation.should_expose).
   A missing entry is created from the field set of an existing one, so
   the scripts are exposed on HA's first start with them. HA is not
   running yet, so the offline edit cannot race its own writes.

Never fails HA's start: problems are printed and the files left alone.
"""

import datetime
import json
import os
import re
import sys
import tempfile
import uuid

KNOWN_VERSION = 1
KNOWN_MINOR_MAX = 24
INCLUDE = "\nhomeassistant:\n  packages: !include_dir_named packages\n"


def write_atomic(path, text, mode):
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".tv-remote.")
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def ensure_packages(config_dir):
    path = os.path.join(config_dir, "configuration.yaml")
    if not os.path.exists(path) or os.path.islink(path):
        print("tv-remote seed: configuration.yaml missing or a symlink; packages not included")
        return
    with open(path) as f:
        text = f.read()
    if re.search(r"^homeassistant:", text, re.M):
        # heuristic: any `packages:` line counts as configured
        if "packages:" not in text:
            print("tv-remote seed: configuration.yaml has `homeassistant:` without packages; add `packages: !include_dir_named packages`")
        return
    write_atomic(path, text.rstrip("\n") + "\n" + INCLUDE, os.stat(path).st_mode & 0o777)
    print("tv-remote seed: packages included in configuration.yaml")


def seed_registry(config_dir, specs):
    path = os.path.join(config_dir, ".storage", "core.entity_registry")
    if not os.path.exists(path):
        print("tv-remote seed: no entity registry yet; exposure seeded on the next start")
        return
    with open(path) as f:
        store = json.load(f)
    if store.get("version") != KNOWN_VERSION or store.get("minor_version", 0) > KNOWN_MINOR_MAX:
        print(
            "tv-remote seed: core.entity_registry is version "
            f"{store.get('version')}.{store.get('minor_version')}, known up to "
            f"{KNOWN_VERSION}.{KNOWN_MINOR_MAX}; registry unchanged"
        )
        return
    entities = store["data"]["entities"]
    by_id = {e["entity_id"]: e for e in entities}
    template = next((e for e in entities if e.get("config_entry_id") is None), None)
    now = datetime.datetime.now(datetime.timezone.utc).isoformat()
    changed = []
    for spec in specs:
        entry = by_id.get(spec["entity_id"])
        if entry is None and spec.get("create", True) is False:
            # An integration's entity (ESPHome): only HA creates it.
            print(f"tv-remote seed: {spec['entity_id']} not in the registry yet; left for the next start")
            continue
        if entry is None:
            if template is None:
                print(f"tv-remote seed: no template entry; {spec['entity_id']} not created")
                continue
            entry = {k: None for k in template}
            entry.update(
                aliases=[], aliases_v2=[None], categories={}, labels=[], options={},
                created_at=now, modified_at=now, id=uuid.uuid4().hex,
                entity_id=spec["entity_id"], platform=spec["platform"],
                unique_id=spec["unique_id"], original_name=spec["name"],
                object_id_base=spec["name"], has_entity_name=False,
                supported_features=0,
            )
            entry = {k: v for k, v in entry.items() if k in template or k in ("id",)}
            entities.append(entry)
            changed.append(f"{spec['entity_id']} created")
        aliases_v2 = [None, *spec["aliases"]]
        options = dict(entry.get("options") or {})
        conv = dict(options.get("conversation") or {})
        want = (spec["area_id"], spec["aliases"], aliases_v2, spec["expose"], spec.get("rename", entry.get("name")))
        have = (entry.get("area_id"), entry.get("aliases"), entry.get("aliases_v2"), conv.get("should_expose"), entry.get("name"))
        if want != have:
            conv["should_expose"] = spec["expose"]
            options["conversation"] = conv
            entry.update(area_id=spec["area_id"], aliases=spec["aliases"], aliases_v2=aliases_v2, options=options, modified_at=now)
            if "rename" in spec:
                entry["name"] = spec["rename"]  # the user-set name (Settings -> entity -> Name)
            changed.append(f"{spec['entity_id']} updated")
    if changed:
        write_atomic(path, json.dumps(store, indent=4), os.stat(path).st_mode & 0o777)
        print("tv-remote seed: " + ", ".join(changed))


def main(config_dir, specs_path):
    with open(specs_path) as f:
        specs = json.load(f)
    ensure_packages(config_dir)
    seed_registry(config_dir, specs)


if __name__ == "__main__":
    try:
        main(sys.argv[1], sys.argv[2])
    except Exception as e:  # never block HA's start
        print(f"tv-remote seed failed: {type(e).__name__}: {e}")
