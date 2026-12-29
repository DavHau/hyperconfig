"""A Headwind server for the end-to-end tests: the scripts of the real units (./../server.nix), without root.

Their absolute paths and ports are rewritten into a directory of the test, so several servers can run
next to each other. UNITS is a directory with `unit-<name>/<name>.service` for each unit of som.
What is not covered: nginx (./../web.nix) and the units' sandbox, both in ../test.nix.
"""

import hashlib
import json
import os
import re
import secrets
import shlex
import subprocess
import time
from pathlib import Path

DOMAIN = "https://mdm.davhau.com"


class Server:
    def __init__(self, units, directory, port, url, hash_secret=None):
        """url: how the phone reaches it. hash_secret: that of the server the phone was enrolled at."""
        self.units, self.dir, self.port, self.url = Path(units), Path(directory), port, url
        self.state, self.run, self.creds = self.dir / "state", self.dir / "run", self.dir / "creds"
        self.running = []
        for d in (self.state, self.creds, *(self.run / n for n in ("headwind-mdm", "headwind-mdm-pg"))):
            d.mkdir(parents=True, exist_ok=True)
        self.secret = hash_secret or secrets.token_hex(20)
        values = {
            "hash-secret": self.secret, "db-password": secrets.token_hex(24), "jwt-secret": secrets.token_hex(32),
            "admin-password-hash": secrets.token_hex(20).upper(), "device-password": secrets.token_hex(6),
        }
        for name, value in values.items():
            if not (self.creds / name).exists():
                (self.creds / name).write_text(value)
        self.psql = None

    def rewrite(self, path):
        """The file with this server's paths, and the same for the store files it names."""
        path = Path(path)
        target = self.dir / "store" / path.relative_to("/nix/store")
        if target.exists():
            return target
        text = path.read_text()
        target.parent.mkdir(parents=True, exist_ok=True)
        target.touch()
        for ref in set(re.findall(r"/nix/store/[a-z0-9]{32}-(?:headwind-mdm[^\s\"'/;)]*\.(?:sql|xml|json)|unit-script-headwind[^\s\"';)]*)", text)):
            text = text.replace(ref, str(self.rewrite(ref)))
        new = {
            "/var/lib/headwind-mdm": self.state, "/run/headwind-mdm-pg": self.run / "headwind-mdm-pg",
            "/run/headwind-mdm": self.run / "headwind-mdm", DOMAIN: self.url,
            "127.0.0.1:3343": f"127.0.0.1:{self.port + 1}", "port=3343": f"port={self.port + 1}", "-p 3343": f"-p {self.port + 1}",
            'port="3342"': f'port="{self.port}"', "--auth-local=peer": "--auth-local=trust",
        }
        # In one pass, the longest first: the new paths contain old ones.
        text = re.sub("|".join(map(re.escape, sorted(new, key=len, reverse=True))), lambda m: str(new[m[0]]), text)
        # In the settings of ../signed_apps.py the options are list elements.
        text = text.replace('"3343"', f'"{self.port + 1}"').replace("-v ON_ERROR_STOP=1", "-U headwind-mdm -v ON_ERROR_STOP=1")
        text = text.replace('"-v","ON_ERROR_STOP=1"', '"-U","headwind-mdm","-v","ON_ERROR_STOP=1"')
        target.write_text(text)
        target.chmod(0o755)
        return target

    def unit(self, name):
        text = (self.units / f"unit-{name}" / f"{name}.service").read_text()
        env = {"CREDENTIALS_DIRECTORY": str(self.creds), "HOME": str(self.dir)}
        for key, value in re.findall(r'^Environment="([A-Z_]+)=(.*)"$', text, re.M):
            env[key] = value.replace("/run/headwind-mdm", str(self.run / "headwind-mdm"))
        return {k: shlex.split(v) for k, v in re.findall(r"^(Exec\w+)=(.*)$", text, re.M)}, env

    def step(self, name, which, replace=None):
        commands, env = self.unit(name)
        argv = [replace.get(a, a) if replace else a for a in commands[which]]
        argv = [str(self.rewrite(a)) if re.match(r"/nix/store/[a-z0-9]{32}-(unit-script-headwind|headwind-mdm)", a) else a for a in argv]
        return argv, env

    def once(self, name, which, **kw):
        argv, env = self.step(name, which, **kw)
        r = subprocess.run(argv, env=env, capture_output=True, text=True, timeout=600)
        with open(self.dir / f"{name}.log", "a") as f:
            f.write(r.stdout + r.stderr)
        if r.returncode:
            raise RuntimeError(f"{name} {which}: exit {r.returncode}: {(r.stdout + r.stderr)[-800:]}")

    def daemon(self, name):
        self.once(name, "ExecStartPre")
        argv, env = self.step(name, "ExecStart")
        with open(self.dir / f"{name}.log", "ab") as log:
            p = subprocess.Popen(argv, env=env, stdout=log, stderr=log)
        self.running.append(p)
        self.once(name, "ExecStartPost")

    def start(self):
        self.daemon("headwind-mdm-postgres")
        self.daemon("headwind-mdm")
        self.once("headwind-mdm-setup", "ExecStart")
        post = self.rewrite(self.unit("headwind-mdm-postgres")[0]["ExecStartPost"][0]).read_text()
        self.psql = re.search(r"^\s*(/nix/store/\S+/bin/psql .*?) -d postgres", post, re.M)[1]

    def stop(self):
        for p in reversed(self.running):
            p.terminate()
            try:
                p.wait(60)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
        self.running = []

    def signed_apps(self, directory, signer, host):
        """The real step with the test's directory, key and server name in its settings."""
        settings = next(a for a in self.unit("headwind-mdm-signed-apps")[0]["ExecStart"] if a.endswith("signed-apps.json"))
        ours = self.rewrite(settings)
        data = json.loads(ours.read_text())
        for app in data["apps"].values():
            app.update(directory=str(directory), certSha256=signer)
            for asset in app["assets"].values():
                asset["host"] = host
        ours.write_text(json.dumps(data))
        self.once("headwind-mdm-signed-apps", "ExecStart")

    def mdmctl(self, *args):
        env = {**os.environ, "MDMCTL_PSQL": f"{self.psql} -d hmdm"}
        r = subprocess.run(["python3", Path(__file__).parent.parent / "mdmctl.py", *args], env=env, capture_output=True, text=True, timeout=60)
        if r.returncode:
            raise RuntimeError(f"mdmctl {args}: {r.stderr.strip()}")
        return json.loads(r.stdout)

    def sql(self, text):
        r = subprocess.run([*shlex.split(self.psql), "-d", "hmdm", "-tA", "-c", text], capture_output=True, text=True, timeout=60)
        if r.returncode:
            raise RuntimeError(r.stderr)
        return r.stdout.strip()

    def signature(self, text):
        return hashlib.sha1((self.secret + text).encode()).hexdigest().upper()

    def seen(self, number):
        """Seconds since the phone's last report."""
        return time.time() - int(self.sql(f"SELECT lastUpdate FROM devices WHERE number = '{number}'")) / 1000
