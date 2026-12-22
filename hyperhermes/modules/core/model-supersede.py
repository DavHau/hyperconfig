"""Move an agent's seeded model to its new seed, in its home and profile configs.

usage: model-supersede.py PROVIDER NEW OLD,OLD... HOME_CONFIG [PROFILE_CONFIG...]

The model seed writes config.yaml's `model` only once (agent-config.nix,
modelSeedScript), so a new initialModel reaches only new agents. Run as the
agent before every gateway start (./agents.nix, preStart) when the agent's
initialModel lists `supersedes`: a config whose model.provider is PROVIDER
and whose model.default is one of the OLD ids gets model.default = NEW.
Every other model (the user's own pick, another provider) is never touched,
nor a bare-string `model:` (hermes' seed and the dashboards write the dict).
A profile created by copying a config before its marker existed moves once.

Once per config and NEW: a marker beside each config.yaml
(.model-superseded, one NEW per line) records the move, also when nothing
was moved, so a user who switches back to an old id after it keeps it.
A missing file (a profile hermes has not written a config for yet, the
unmatched glob) is left alone. Writes go through a temporary file and a
rename, like ./config-merge.py, with the same YAML settings. Exit 1 when
any file failed (the others are still handled).
"""

import io
import os
import sys
import tempfile

from ruamel.yaml import YAML

yaml = YAML(typ="safe", pure=True)
yaml.version = (1, 1)
yaml.default_flow_style = False
yaml.sort_base_mapping_type_on_output = False

MARKER = ".model-superseded"


def write_atomic(real, text, mode):
    fd, tmp = tempfile.mkstemp(prefix=".config.yaml.", dir=os.path.dirname(real))
    try:
        with os.fdopen(fd, "w") as f:
            os.fchmod(f.fileno(), mode)
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.rename(tmp, real)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def supersede_one(path, provider, new, old):
    real = os.path.realpath(path)
    if not os.path.isfile(real):
        return
    marker = os.path.join(os.path.dirname(real), MARKER)
    done = []
    if os.path.exists(marker):
        with open(marker) as f:
            done = f.read().split()
    if new in done:
        return
    with open(real) as f:
        data = yaml.load(f.read()) or {}
    model = data.get("model")
    if isinstance(model, dict) and model.get("provider") == provider and model.get("default") in old:
        print(f"hermes: {path}: model {model['default']} -> {new} (new seed)", file=sys.stderr)
        model["default"] = new
        buf = io.StringIO()
        yaml.dump(data, buf)
        write_atomic(real, buf.getvalue(), os.stat(real).st_mode & 0o7777)
    with open(marker, "a") as f:
        f.write(new + "\n")


def main():
    provider, new, old = sys.argv[1], sys.argv[2], set(filter(None, sys.argv[3].split(",")))
    failed = False
    for path in sys.argv[4:]:
        try:
            supersede_one(path, provider, new, old)
        except Exception as e:
            print(f"hermes: could not move the model seed in {path}: {e}", file=sys.stderr)
            failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
