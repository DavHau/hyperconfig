"""Requirements of the integrations in use against the packages (home-assistant-test.nix)."""

import json
import re
import sys
from importlib.metadata import distributions
from pathlib import Path


def normal(name):
    return re.sub(r"[-_.]+", "-", name).lower()


with open(sys.argv[1]) as f:
    given = json.load(f)
components = Path(given["components"])
own = re.findall(r"'(/nix/store/[^']+/site-packages)'", Path(given["program"]).read_text())
assert own, "HA's start script lists no packages: another wrapper?"
present = {normal(d.name) for d in distributions(path=own + given["path"])}

wanted_by = {domain: "in use" for domain in given["domains"]}
todo = list(wanted_by)
missing = {}
while todo:
    domain = todo.pop()
    manifest = json.loads((components / domain / "manifest.json").read_text())
    for dependency in manifest.get("dependencies", []):
        if dependency not in wanted_by:
            wanted_by[dependency] = f"dependency of {domain}"
            todo.append(dependency)
    for requirement in manifest.get("requirements", []):
        name = normal(re.match(r"[A-Za-z0-9._-]+", requirement)[0])
        if name not in present:
            missing.setdefault(domain, []).append(name)

faults = []
for domain, names in sorted(missing.items()):
    left = [n for n in names if n not in given["without"].get(domain, [])]
    if left:
        faults.append(f"{domain} ({wanted_by[domain]}): no {', '.join(left)}")
for domain, names in given["without"].items():
    for name in names:
        if name not in missing.get(domain, []):
            faults.append(f"{domain}: {name} is not missing (any more), delete the exception")

print(f"{len(wanted_by)} integrations, {len(present)} packages")
if faults:
    print("\n".join(faults))
    sys.exit("add the integration to extraComponents in machines/cm-pi/home-assistant.nix")
