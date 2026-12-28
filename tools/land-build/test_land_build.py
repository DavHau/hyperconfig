"""land-build.py with a stub nix: what it builds, and when it refuses."""

import fcntl
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest

TOOL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "land-build.py")
spec = importlib.util.spec_from_file_location("land_build", TOOL)
land_build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(land_build)

H = "a" * 32


def drv(n):
    return f"{H}-{n}.drv"


def d(attrs, *needs):
    return {"structuredAttrs": attrs, "env": {}, "inputs": {"drvs": {drv(x): {} for x in needs}, "srcs": []}}


SHOW = {
    "derivations": {
        drv("auto-deploy"): d({"buildCommand": "shellcheck", "preferLocalBuild": False}, "bash"),
        drv("unit"): d({"buildCommand": "ln"}, "auto-deploy"),
        drv("qemu"): d({"src": "/nix/store/x", "buildPhase": "make"}),
        drv("vm-image"): d({"buildCommand": "qemu-img"}, "qemu"),
        drv("system"): d({"buildCommand": "ln"}, "unit", "vm-image"),
        drv("agent-skill"): d({"buildCommand": "check the name", "src": "/nix/store/y-skill"}),
        drv("tarball"): d({"buildCommand": "curl", "outputHash": "sha256-x"}),
    }
}

NIX = r"""#!/bin/sh
echo "$*" >> "$W/calls"
case "$*" in
  "eval "*) [ ! -e "$W/no-eval" ] || { echo "error: attribute missing" >&2; exit 1; }; echo -n "$SYSTEM" ;;
  "copy "*) [ -e "$W/on-vit" ] ;;
  *--dry-run*) sed 's/^/  /' "$W/todo" >&2 ;;
  "derivation show "*) cat "$W/show" ;;
  "build "*) if [ -e "$W/broken" ]; then echo "auto-deploy> SC2015 (info): Note that A && B || C is not if-then-else" >&2
    printf '%s\n' "error: Cannot build '/nix/store/$H-auto-deploy.drv'." "       Reason: builder failed with exit code 1." >&2
    printf '%s\n' "error: Cannot build '/nix/store/$H-unit.drv'." "       Reason: 1 dependency failed." >&2; exit 1; fi ;;
esac
"""


class Cheap(unittest.TestCase):
    def test_what_is_cheap(self):
        """A script, a skill and what is made of them; no compiling, no download, nothing that needs those."""
        self.assertEqual(land_build.cheap(SHOW), [drv("agent-skill"), drv("auto-deploy"), drv("unit")])

    def test_older_nix(self):
        old = {f"/nix/store/{drv('s')}": {"env": {"buildCommand": "x"}, "inputDrvs": {f"/nix/store/{drv('b')}": ["out"]}}}
        self.assertEqual(land_build.cheap(old), [drv("s")])
        old[f"/nix/store/{drv('b')}"] = {"env": {"src": "y"}, "inputDrvs": {}}
        self.assertEqual(land_build.cheap(old), [])

    def test_what_is_watched(self):
        self.assertEqual(land_build.attributes(["machines/amy/configuration.nix", "README.md"]), [])
        self.assertEqual(len(land_build.attributes(["modules/nixos/infra-space/auto-deploy/auto-deploy.sh"])), 1)
        for p in ("modules/nixos/spaces/immutable-helper.py", "hyperhermes/lib/agent-skill.nix", "machines/som/storage.nix"):
            self.assertEqual(len(land_build.attributes([p])), 1, p)
        self.assertEqual(len(land_build.attributes(["modules/nixos/remote-checks/server.py"])), 2)


class Run(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.w = t.name
        os.mkdir(f"{self.w}/bin")
        with open(f"{self.w}/bin/nix", "w") as f:
            f.write(NIX)
        with open(f"{self.w}/bin/nix-store", "w") as f:
            f.write('#!/bin/sh\n[ "$1" != --check-validity ] || { [ ! -e "$W/collected" ]; exit; }\ncat "$W/base-needs" 2>/dev/null; exit 0\n')
        for x in ("nix", "nix-store"):
            os.chmod(f"{self.w}/bin/{x}", 0o755)
        with open(f"{self.w}/todo", "w") as f:
            f.writelines(f"/nix/store/{k}\n" for k in SHOW["derivations"])
        with open(f"{self.w}/show", "w") as f:
            json.dump(SHOW, f)
        self.repo = f"{self.w}/repo"
        self.git("init", "-q", self.repo, at=self.w)
        self.base = self.commit("README.md")

    def git(self, *a, at=None):
        r = ["git", "-C", at or self.repo, "-c", "user.name=t", "-c", "user.email=t@t", *a]
        return subprocess.run(r, check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, path):
        p = f"{self.repo}/{path}"
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "a") as f:
            f.write("x\n")
        self.git("add", "-A")
        self.git("commit", "-qm", path)
        return self.git("rev-parse", "HEAD")

    def land(self, path):
        return self.check(self.commit(path))

    def check(self, commit, timeout=60):
        env = {**os.environ, "LAND_BUILD_CACHE": f"{self.w}/cache", "W": self.w, "H": H, "SYSTEM": f"/nix/store/{drv('system')}", "PATH": f"{self.w}/bin:{os.environ['PATH']}"}
        r = subprocess.run([sys.executable, TOOL, "--repo", self.repo, self.base, commit], env=env, capture_output=True, text=True, timeout=timeout)
        try:
            with open(f"{self.w}/calls") as f:
                return r, f.read()
        except FileNotFoundError:
            return r, ""

    def test_builds_the_small_ones(self):
        r, calls = self.land("modules/nixos/infra-space/x.sh")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        built = calls.splitlines()[-1]
        self.assertIn("auto-deploy", built)
        self.assertNotIn("qemu", built)

    def test_one_that_does_not_build(self):
        open(f"{self.w}/broken", "w").close()
        r, _ = self.land("modules/nixos/infra-space/x.sh")
        self.assertEqual(r.returncode, 1)
        self.assertIn("SC2015", r.stdout)
        self.assertEqual(r.stdout.splitlines()[-1], "land-build: does not build: auto-deploy")

    def test_broken_on_main_already(self):
        """No landing would get through, not even a repair."""
        open(f"{self.w}/broken", "w").close()
        with open(f"{self.w}/base-needs", "w") as f:
            f.write(f"/nix/store/{drv('auto-deploy')}\n")
        r, _ = self.land("modules/nixos/infra-space/x.sh")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("broken on main already: auto-deploy", r.stdout)

    def test_no_evaluation(self):
        open(f"{self.w}/no-eval", "w").close()
        r, _ = self.land("modules/nixos/infra-space/x.sh")
        self.assertEqual(r.returncode, 1)
        self.assertIn("does not evaluate", r.stdout)

    def evals(self, calls):
        return sum(c.startswith("eval ") for c in calls.splitlines())

    def test_a_checked_commit_is_not_evaluated_again(self):
        self.assertEqual(self.evals(self.land("modules/nixos/infra-space/x.sh")[1]), 1)
        r, calls = self.check(self.git("rev-parse", "HEAD"))
        self.assertEqual((r.returncode, self.evals(calls)), (0, 1), r.stdout)
        # the same tree in another commit
        self.git("commit", "-q", "--amend", "-m", "other words")
        r, calls = self.check(self.git("rev-parse", "HEAD"))
        self.assertEqual((r.returncode, self.evals(calls)), (0, 1), r.stdout)
        # it still has to build
        open(f"{self.w}/broken", "w").close()
        self.assertEqual(self.check(self.git("rev-parse", "HEAD"))[0].returncode, 1)

    def test_evaluated_again(self):
        """Another tree; a .drv that was collected; a damaged record."""
        self.assertEqual(self.evals(self.land("modules/nixos/infra-space/x.sh")[1]), 1)
        self.assertEqual(self.evals(self.land("modules/nixos/infra-space/x.sh")[1]), 2)
        open(f"{self.w}/collected", "w").close()
        self.assertEqual(self.evals(self.check(self.git("rev-parse", "HEAD"))[1]), 3)
        # another machine still has it
        open(f"{self.w}/on-vit", "w").close()
        self.assertEqual(self.evals(self.check(self.git("rev-parse", "HEAD"))[1]), 3)
        os.remove(f"{self.w}/on-vit")
        os.remove(f"{self.w}/collected")
        for f in os.scandir(f"{self.w}/cache"):
            with open(f.path, "w") as g:
                g.write("--option x\n")
        self.assertEqual(self.evals(self.check(self.git("rev-parse", "HEAD"))[1]), 4)

    def test_only_an_evaluation_waits_its_turn(self):
        os.environ["LAND_BUILD_TURNS"] = f"{self.w}/turns"
        self.addCleanup(os.environ.pop, "LAND_BUILD_TURNS")
        self.land("modules/nixos/infra-space/x.sh")
        head = self.git("rev-parse", "HEAD")
        with open(f"{self.w}/turns", "a") as other:
            fcntl.flock(other, fcntl.LOCK_EX)
            # evaluated before: at once, though another one evaluates
            self.assertEqual(self.check(head, timeout=20)[0].returncode, 0)
            with self.assertRaises(subprocess.TimeoutExpired):
                self.check(self.commit("modules/nixos/infra-space/y.sh"), timeout=3)

    def test_a_turn_that_never_comes(self):
        os.environ["LAND_BUILD_TURNS"] = f"{self.w}/turns"
        self.addCleanup(os.environ.pop, "LAND_BUILD_TURNS")
        self.addCleanup(setattr, land_build, "TURN_SECONDS", land_build.TURN_SECONDS)
        land_build.TURN_SECONDS = 1
        with open(f"{self.w}/turns", "a") as other:
            fcntl.flock(other, fcntl.LOCK_EX)
            with land_build.turn() as mine:
                self.assertFalse(mine)
        with land_build.turn() as mine:
            self.assertTrue(mine)

    def test_a_failed_evaluation_is_not_remembered(self):
        open(f"{self.w}/no-eval", "w").close()
        self.land("modules/nixos/infra-space/x.sh")
        os.remove(f"{self.w}/no-eval")
        r, calls = self.check(self.git("rev-parse", "HEAD"))
        self.assertEqual((r.returncode, self.evals(calls)), (0, 2))

    def test_other_changes_cost_nothing(self):
        r, calls = self.land("machines/amy/x.nix")
        self.assertEqual((r.returncode, calls), (0, ""))


if __name__ == "__main__":
    unittest.main()
