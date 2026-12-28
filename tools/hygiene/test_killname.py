"""What hygiene.py's `killname` flags, and what it leaves alone."""

import os
import subprocess
import sys
import tempfile
import unittest

import hygiene

BAD = [
    "pkill -9 -f bin/nix",
    "pkill -f 'create_connection' || true",
    "pkill -u carol -f create_connection",
    "pkill nix",
    "pkill -x web-ui",
    "pkill --signal KILL nix",
    "sudo pkill -KILL nix-daemon",
    "x; killall qemu",
    'pkill "$name"',
    "kill -9 $(pgrep -f nix)",
    "kill `pidof nix`",
    "pgrep -f nix | xargs kill -9",
    'subprocess.run(["pkill", "-f", pattern])',
    'subprocess.run(["killall", "nix"])',
    "pkill \\\n  -f nix",
    "for p in $(pgrep -f nix); do kill $p; done",
    "pid=$(pgrep -f nix)\nkill -9 $pid",
    "pgrep -f nix | while read -r p; do kill $p; done",
    "pgrep -f nix |\n  xargs kill",
    "ps aux | grep nix | awk '{print $2}' | xargs kill",
    "kill $(ps -C nix -o pid=)",
    'run([\n  "pkill",\n  "-f", "nix"])',
    "pkill -u $USER",
    'pkill -KILL -u "$(id -u)"',
    "pkill -u infra",
    "# what the others do\npkill -f nix",
    "for p in $(pgrep -f nix); do\n  kill $p\ndone",
    "pgrep -f nix | while read -r p; do\n  kill $p\ndone",
]
GOOD = [
    "pkill -P $h; wait $h",
    'pkill -KILL -u "$1" || true',
    "pkill -KILL -u $tenant || true",
    'in_space(g, f"for c in x; do pkill -HUP -s $c || true; done")',
    'server.succeed("pkill -KILL -u t-infra-tun")',
    "kill -9 $pid",
    "kill $(pgrep -P $pid)",
    "pid=$(pgrep -f nix); echo $pid; kill -0 $pid",
    "until ! pgrep -f 'bin/nix.*wait'; do sleep 1; done",
    "# never pkill -f nix",
    "x=1 # not pkill -f nix",
]


class KillName(unittest.TestCase):
    def test_bad(self):
        for c in BAD:
            self.assertTrue(list(hygiene.kills_by_name(c)), c)

    def test_good(self):
        for c in GOOD:
            self.assertEqual(list(hygiene.kills_by_name(c)), [], c)

    def test_the_check_fails(self):
        """In a module, a test, and a script without an extension."""
        for name, text in (("modules/nixos/x/test.nix", "''\n pkill -f y\n''\n"), ("bin/tool", "#!/bin/sh\nkillall y\n")):
            with tempfile.TemporaryDirectory() as d:
                p = os.path.join(d, name)
                os.makedirs(os.path.dirname(p))
                with open(p, "w") as f:
                    f.write(text)
                r = subprocess.run([sys.executable, hygiene.__file__, "--root", d], capture_output=True, text=True)
                self.assertEqual(r.returncode, 1, name)
                self.assertIn(f"killname {name}", r.stderr)


if __name__ == "__main__":
    unittest.main()
