"""Offline test of ../../modules/core/model-supersede.py (argv[1])."""

import os
import subprocess
import sys
import tempfile

from ruamel.yaml import YAML

yaml = YAML(typ="safe", pure=True)
script = sys.argv[1]
root = tempfile.mkdtemp()


def conf(rel, model, extra=None):
    d = os.path.join(root, rel)
    os.makedirs(d, exist_ok=True)
    data = {"model": model, "agent": {"reasoning_effort": "medium"}}
    data.update(extra or {})
    with open(os.path.join(d, "config.yaml"), "w") as f:
        yaml.dump(data, f)
    os.chmod(os.path.join(d, "config.yaml"), 0o600)
    return os.path.join(d, "config.yaml")


def model_of(path):
    with open(path) as f:
        return yaml.load(f)["model"]


def run(*paths, new="claude-opus-5-6"):
    return subprocess.run([sys.executable, script, "anthropic", new, "claude-opus-5-5,claude-opus-5", *paths],
                          capture_output=True, text=True)


home = conf("home", {"provider": "anthropic", "default": "claude-opus-5-5"},
            {"delegation": {"model": "claude-opus-5-5", "provider": "anthropic"}})
own = conf("home/profiles/own", {"provider": "anthropic", "default": "claude-fable-5-2"})
other = conf("home/profiles/other", {"provider": "openrouter", "default": "claude-opus-5-5"})
older = conf("home/profiles/older", {"provider": "anthropic", "default": "claude-opus-5", "base_url": "https://x"})
missing = os.path.join(root, "home/profiles/empty/config.yaml")

r = run(home, own, other, older, missing)
assert r.returncode == 0, r
# the old seed moves, the rest of the file stays (delegation pins are the user's)
assert model_of(home) == {"provider": "anthropic", "default": "claude-opus-5-6"}, model_of(home)
with open(home) as f:
    data = yaml.load(f)
assert data["delegation"] == {"model": "claude-opus-5-5", "provider": "anthropic"}, data
assert data["agent"] == {"reasoning_effort": "medium"}, data
assert oct(os.stat(home).st_mode & 0o777) == "0o600"
assert model_of(older) == {"provider": "anthropic", "default": "claude-opus-5-6", "base_url": "https://x"}
# the user's own pick, and the same id on another provider, are not touched
assert model_of(own)["default"] == "claude-fable-5-2"
assert model_of(other) == {"provider": "openrouter", "default": "claude-opus-5-5"}
assert not os.path.exists(missing)
for p in (home, own, other, older):
    with open(os.path.join(os.path.dirname(p), ".model-superseded")) as f:
        assert f.read().split() == ["claude-opus-5-6"], p

# once per config and default: a switch back to the old id after the move stays
with open(home, "w") as f:
    yaml.dump({"model": {"provider": "anthropic", "default": "claude-opus-5-5"}}, f)
assert run(home).returncode == 0
assert model_of(home)["default"] == "claude-opus-5-5"
# a later new default moves it again, once
assert run(home, new="claude-opus-5-7").returncode == 0
assert model_of(home)["default"] == "claude-opus-5-7"
with open(os.path.join(os.path.dirname(home), ".model-superseded")) as f:
    assert f.read().split() == ["claude-opus-5-6", "claude-opus-5-7"]

# a broken file fails that file only, the others are still moved
bad = os.path.join(root, "bad/config.yaml")
os.makedirs(os.path.dirname(bad))
with open(bad, "w") as f:
    f.write("model: [unclosed\n")
late = conf("late", {"provider": "anthropic", "default": "claude-opus-5-5"})
r = run(bad, late)
assert r.returncode == 1 and "could not move" in r.stderr, r
assert model_of(late)["default"] == "claude-opus-5-6"
print("model-supersede: ok")
