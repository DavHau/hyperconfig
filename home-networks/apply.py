"""site-routers-apply [--dry-run] [--revert-after SECONDS] [ROUTER ...]

Converges the site routers of ./sites.nix (default: all) to their part of
the zt-eu bridge, over ssh + uci. Idempotent: what already matches is left
alone, so a second run reports no changes and reloads nothing.

Per router, in this order:
  1. The admin keys (Dave's, then infra-space's:
     ../modules/flake-parts/apps.site-routers-apply.nix) in dropbear's
     authorized_keys; keys already there stay, others are added.
  2. zt-eu joined, persistently (the zerotier uci section's `join` list,
     the old network kept) and live (`zerotier-cli join`, no restart);
     then waits until zt-eu is OK with the router's pinned IPv4 (edi must
     already authorize it: deploy edi first).
  3. Firewall: zone `zteu` on the zt-eu device itself (no netifd
     interface: netifd flushes the addresses of a device it claims, and
     ZeroTier does not put them back), input/output ACCEPT, forwardings
     zteu<->lan, masquerading LAN traffic into zt-eu where the site's LAN
     is not routed (masqueradeFromLan) and zt-eu traffic into the LAN
     where the router is not the LAN's gateway (masqueradeToLan: one nat
     section `zteu_masq_<n>` per source prefix, fw4 takes one src_ip).
     Before committing, /etc/config is snapshotted and a detached revert is
     armed on the router: after --revert-after seconds (default 300) it
     restores the snapshot and reloads the firewall, unless a fresh
     ssh connection made after the reload has disarmed it. Finally checks
     that the zt-eu addresses are on the device.
  4. The post-quantum ssh listener (`pqSsh` routers, below).
  5. `dnsGuard` routers: ./dns-guard.sh as /usr/sbin/dns-guard, run every
     minute from root's crontab (one line added, nothing else touched),
     kept over firmware upgrades; it makes procd respawn the encrypted DNS
     forwarder (dnsproxy) forever (from its next start; never restarted
     here) and restarts it when it stops answering.
  6. `hwNat` routers (GL.iNet MediaTek, sites.nix): the HW NAT offload
     (`uci mtkhnat.global.enable`) set as declared, and the PPE hook
     (/sys/kernel/debug/hnat/hook_toggle) switched live; no reload, no
     link drop (offloaded flows fall back to the CPU path).
  7. `ipv6Forwards` routers (GL nat6 mode, fw3): /etc/firewall.ipv6-forwards,
     an fw3 include run on every firewall reload, DNATs the listed TCP
     ports of the router's own global v6 addresses (any prefix) to a LAN
     host's ULA; kept over upgrades; fails unless the rules are in place.
  8. uhttpd's own /ubus endpoint off, on every router (ensure_no_ubus).
  9. ICMPv4 errors that belong to no connection dropped, on every router
     (ensure_icmp_guard).
 10. `sshPasswords = false` routers: the stock dropbear takes keys only
     (ensure_ssh_keys_only).

A revert still pending from an interrupted run fails the router before
anything else (it would undo this run's result, and arming again would
overwrite its snapshot); the error says how to keep or restore.

ssh is root@<address> (the old zerotier net) with your keys; a router
without them is reached with its password from `clan vars get amy
<passwordVar>` (run from the repo root) through sshpass, once: step 1 then
installs the keys. A router without a passwordVar is keys only. Host keys
are pinned in $XDG_STATE_HOME/site-routers/known_hosts. A failing router
does not stop the others; the exit status is 1 if any failed.
"""

import argparse
import hashlib
import ipaddress
import json
import os
import shlex
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ARMED = "/tmp/site-routers-apply.armed"
BACKUP = "/tmp/site-routers-apply.backup"
REVERT = "/tmp/site-routers-apply.revert"
PIDFILE = "/tmp/site-routers-apply.pid"
JOIN_TIMEOUT = 180


class Failed(Exception):
    pass


def known_hosts():
    base = os.environ.get("XDG_STATE_HOME") or os.path.join(os.path.expanduser("~"), ".local", "state")
    path = Path(base) / "site-routers" / "known_hosts"
    path.parent.mkdir(parents=True, exist_ok=True)
    return path


class Router:
    def __init__(self, state, log):
        self.state = state
        self.name = state["name"]
        self.log = log
        self.password = None

    def _argv(self):
        # Every command is its own connection (no multiplexing), so each
        # one is a fresh login.
        opts = [
            "-o", "ConnectTimeout=20",
            "-o", "ServerAliveInterval=10",
            "-o", "ServerAliveCountMax=3",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", f"UserKnownHostsFile={known_hosts()}",
            "-o", "ControlPath=none",
        ]
        if self.password is None:
            opts += ["-o", "BatchMode=yes"]
        else:
            opts += ["-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive"]
        argv = ["ssh", *opts, f"root@{self.state['address']}"]
        return ["sshpass", "-e", *argv] if self.password is not None else argv

    def run(self, command, check=True, timeout=120, input=None):
        """`input`: bytes for the command's stdin (default: empty)."""
        self.log(f"{self.name}$ {command}")
        env = dict(os.environ, SSHPASS=self.password) if self.password is not None else None
        try:
            r = subprocess.run(
                [*self._argv(), command], capture_output=True, timeout=timeout, env=env,
                input=input if input is not None else b"",
            )
            r = subprocess.CompletedProcess(
                r.args, r.returncode, r.stdout.decode(errors="replace"), r.stderr.decode(errors="replace")
            )
        except subprocess.TimeoutExpired:
            raise Failed(f"ssh {self.name}: timed out: {command}") from None
        if check and r.returncode != 0:
            raise Failed(f"ssh {self.name}: exit {r.returncode}: {command}: {r.stderr.strip()}")
        return r

    def connect(self):
        r = self.run("true", check=False, timeout=60)
        if r.returncode == 0:
            return
        if "Permission denied" not in r.stderr:
            raise Failed(f"ssh {self.name}: {r.stderr.strip()}")
        var = self.state.get("passwordVar")
        if var is None:
            raise Failed(f"{self.name}: key login refused (no passwordVar): {r.stderr.strip()}")
        got = subprocess.run(["clan", "vars", "get", "amy", var], capture_output=True, text=True)
        if got.returncode != 0 or not got.stdout.strip():
            raise Failed(f"{self.name}: key login refused and no password: clan vars get amy {var}: {got.stderr.strip()}")
        self.password = got.stdout.rstrip("\n")
        print(f"{self.name}: no key login, using the password from {var}", file=sys.stderr)
        self.run("true", timeout=60)


# --- uci ---------------------------------------------------------------


def uci_show(router, config):
    """{section: {".type": type, option: [values]}} of one uci config."""
    out = router.run(f"uci -q show {config}", check=False).stdout
    sections = {}
    for line in out.splitlines():
        key, _, raw = line.partition("=")
        parts = key.split(".")
        values = shlex.split(raw)
        if len(parts) == 2:
            sections.setdefault(parts[1], {})[".type"] = values[0] if values else ""
        elif len(parts) == 3:
            sections.setdefault(parts[1], {})[parts[2]] = values
    return sections


def section_commands(config, name, want, have):
    """uci commands turning section `name` from `have` into `want` (None = absent)."""
    q = shlex.quote
    if want is None:
        return [f"uci delete {config}.{name}"] if have is not None else []
    stype, options = want
    if have is not None and have.get(".type") != stype:
        cmds, have = [f"uci delete {config}.{name}"], None
    else:
        cmds = []
    if have is None:
        cmds.append(f"uci set {config}.{name}={stype}")
        have = {}
    for opt in sorted(set(have) - set(options) - {".type"}):
        cmds.append(f"uci delete {config}.{name}.{opt}")
    for opt, value in options.items():
        values = value if isinstance(value, list) else [value]
        if have.get(opt) == values:
            continue
        if isinstance(value, list):
            if opt in have:
                cmds.append(f"uci delete {config}.{name}.{opt}")
            cmds += [f"uci add_list {config}.{name}.{opt}={q(v)}" for v in values]
        else:
            cmds.append(f"uci set {config}.{name}.{opt}={q(value)}")
    return cmds


MASQ_PREFIX = "zteu_masq_"


def desired_firewall(state, device, have):
    """{section: want} for every firewall section this tool owns."""
    want = {
        "zteu": (
            "zone",
            {
                "name": "zteu",
                "device": [device],
                "input": "ACCEPT",
                "output": "ACCEPT",
                "forward": "REJECT",
                "masq": "1" if state["masqueradeFromLan"] else "0",
                "mtu_fix": "1",
            },
        ),
        "zteu_lan": ("forwarding", {"src": "zteu", "dest": "lan"}),
        "lan_zteu": ("forwarding", {"src": "lan", "dest": "zteu"}),
    }
    # Ours by name; any not wanted (fewer prefixes than before) goes.
    want.update({name: None for name in have if name.startswith(MASQ_PREFIX)})
    for i, prefix in enumerate(state["masqueradeToLan"], 1):
        # fw4: a nat rule's `src` is the zone the traffic leaves through.
        want[f"{MASQ_PREFIX}{i}"] = (
            "nat",
            {
                "name": f"zteu-to-lan-masq-{i}",
                "src": "lan",
                "family": "any",
                "proto": "all",
                "src_ip": prefix,
                "target": "MASQUERADE",
            },
        )
    return want


# --- steps -------------------------------------------------------------


def key_id(line):
    parts = line.split()
    for i, p in enumerate(parts):
        if p.startswith(("ssh-", "ecdsa-", "sk-")) and i + 1 < len(parts):
            return (p, parts[i + 1])
    return None


def ensure_keys(router, dry_run):
    path = "/etc/dropbear/authorized_keys"
    have = router.run(f"cat {path} 2>/dev/null", check=False).stdout
    present = {key_id(l) for l in have.splitlines()}
    missing = [k for k in router.state["adminKeys"] if key_id(k) not in present]
    if not missing:
        return []
    if not dry_run:
        lines = "".join(f"{k}\n" for k in missing)
        router.run(
            f"mkdir -p /etc/dropbear && touch {path} && chmod 600 {path} && "
            f"{{ [ -z \"$(tail -c1 {path})\" ] || echo; printf %s {shlex.quote(lines)}; }} >> {path}"
        )
    return [f"authorized_keys: +{len(missing)} admin key(s)"]


# --- the post-quantum ssh listener (sites.nix `pqSsh`) -------------------

PQ_DIR = "/etc/dropbear-pq"
PQ_BIN = f"{PQ_DIR}/dropbearmulti"
PQ_HOSTKEY = f"{PQ_DIR}/dropbear_ed25519_host_key"
PQ_INIT = "/etc/init.d/dropbear-pq"
PQ_RC = "/etc/rc.d/S99dropbear-pq"
# Read by /sbin/sysupgrade when it saves the config (keep settings): every
# file it lists (itself included, so the next upgrade keeps it as well)
# survives a firmware upgrade, the rc.d link too, so the listener starts
# again on the new firmware.
PQ_KEEP = "/lib/upgrade/keep.d/dropbear-pq"
PQ_KEXES = ["mlkem768x25519-sha256", "sntrup761x25519-sha512@openssh.com"]


def pq_init_script(port):
    # The stock dropbear (/etc/init.d/dropbear, port 22) is not touched.
    # Keys only, no forwarding, root allowed; the binary has no classical
    # kex at all (pkgs/dropbear-pq), so nothing here can downgrade it.
    return f"""#!/bin/sh /etc/rc.common
# Managed by hyperconfig's site-routers-apply (home-networks/apply.py).
START=99
USE_PROCD=1
D={PQ_DIR}

start_service() {{
\t[ -s $D/dropbear_ed25519_host_key ] || \\
\t\t$D/dropbearmulti dropbearkey -t ed25519 -f $D/dropbear_ed25519_host_key >/dev/null 2>&1 || return 1
\tprocd_open_instance
\tprocd_set_param command $D/dropbearmulti dropbear -F -s -j -k -p {port} \\
\t\t-r $D/dropbear_ed25519_host_key -D $D -P /var/run/dropbear-pq.pid
\tprocd_set_param respawn
\tprocd_close_instance
}}
"""


def pq_keep_list():
    return "".join(f"{p}\n" for p in (PQ_DIR, PQ_INIT, PQ_RC, PQ_KEEP))


def remote_file(router, path):
    r = router.run(f"cat {path} 2>/dev/null", check=False)
    return r.stdout if r.returncode == 0 else None


def put_file(router, path, data, mode):
    """Atomically: a temp file beside it, checked, then renamed."""
    raw = data.encode() if isinstance(data, str) else data
    digest = hashlib.sha256(raw).hexdigest()
    tmp = f"{path}.new"
    router.run(
        f"mkdir -p $(dirname {path}) && cat > {tmp} && chmod {mode} {tmp} && "
        f"[ \"$(sha256sum {tmp} | cut -d' ' -f1)\" = {digest} ] && mv -f {tmp} {path}",
        input=raw,
        timeout=300,
    )


def pq_host_key(router):
    r = router.run(f"{PQ_BIN} dropbearkey -y -f {PQ_HOSTKEY} 2>/dev/null", check=False)
    for line in r.stdout.splitlines():
        if line.startswith("ssh-ed25519 "):
            return " ".join(line.split()[:2])
    return None


def pq_port_owner(router, port):
    """Whatever listens on the port now: '' if nothing."""
    r = router.run(f"netstat -ltnp 2>/dev/null | grep -E ':{port} ' | head -1", check=False)
    return r.stdout.strip()


def ensure_pq_ssh(router, dry_run):
    pq = router.state.get("pqSsh")
    if not pq:
        return []
    port = pq["port"]
    arch = router.run("uname -m").stdout.strip()
    binary = pq["binaries"].get(arch)
    if binary is None:
        raise Failed(f"{router.name}: pqSsh: no dropbear-pq build for {arch} (have {sorted(pq['binaries'])})")
    # The listener binds every interface: the WAN must drop it.
    for sec in uci_show(router, "firewall").values():
        if sec.get(".type") == "zone" and sec.get("name") == ["wan"] and sec.get("input") not in (["DROP"], ["REJECT"]):
            raise Failed(f"{router.name}: pqSsh: the wan zone's input is {sec.get('input')}, not DROP/REJECT")
    changes, restart = [], False

    data = Path(binary).read_bytes()
    have = router.run(f"sha256sum {PQ_BIN} 2>/dev/null | cut -d' ' -f1", check=False).stdout.strip()
    if have != hashlib.sha256(data).hexdigest():
        changes.append(f"{PQ_BIN}: {'install' if not have else 'update'} ({arch})")
        restart = True
        if not dry_run:
            router.run(f"mkdir -p {PQ_DIR} && chmod 700 {PQ_DIR}")
            put_file(router, PQ_BIN, data, "700")

    want_keys = "".join(f"{k}\n" for k in pq["authorizedKeys"])
    if remote_file(router, f"{PQ_DIR}/authorized_keys") != want_keys:
        # Exactly the declared keys: this file is ours alone.
        changes.append(f"{PQ_DIR}/authorized_keys: {len(pq['authorizedKeys'])} key(s)")
        if not dry_run:
            put_file(router, f"{PQ_DIR}/authorized_keys", want_keys, "600")

    for path, data, mode, restarts in (
        (PQ_INIT, pq_init_script(port), "755", True),
        (PQ_KEEP, pq_keep_list(), "644", False),
    ):
        if remote_file(router, path) != data:
            changes.append(f"{path}: set")
            restart = restart or restarts
            if not dry_run:
                put_file(router, path, data, mode)

    if router.run(f"[ -x {PQ_INIT} ] && {PQ_INIT} enabled", check=False).returncode != 0:
        changes.append(f"{PQ_INIT}: enable")
        if not dry_run:
            router.run(f"{PQ_INIT} enable")

    owner = pq_port_owner(router, port)
    running = router.run("pidof dropbearmulti >/dev/null", check=False).returncode == 0
    if owner and "dropbearmulti" not in owner:
        raise Failed(f"{router.name}: pqSsh: port {port} is taken: {owner}")
    if restart or not running or not owner:
        changes.append(f"dropbear-pq: {'restart' if running else 'start'} on port {port}")
        if not dry_run:
            router.run(f"{PQ_INIT} restart")

    if dry_run:
        return changes
    deadline = time.monotonic() + 20
    while not pq_port_owner(router, port):
        if time.monotonic() > deadline:
            raise Failed(f"{router.name}: dropbear-pq does not listen on {port} (logread -e dropbear)")
        time.sleep(1)
    key = pq_host_key(router)
    if key is None:
        raise Failed(f"{router.name}: dropbear-pq has no host key at {PQ_HOSTKEY}")
    pinned = pq.get("hostKey")
    if pinned is None:
        print(f"{router.name}: dropbear-pq host key, pin it in home-networks/pq-host-keys.nix: {key}", file=sys.stderr)
    elif pinned != key:
        raise Failed(f"{router.name}: dropbear-pq host key {key} differs from the pinned {pinned}")
    verify_pq(router, port, key)
    return changes


def verify_pq(router, port, key):
    """A PQ kex must log in, a classical one must be refused (over the network)."""
    host = router.state["address"]
    with tempfile.NamedTemporaryFile("w", suffix=".known_hosts") as kh:
        kh.write(f"[{host}]:{port} {key}\n")
        kh.flush()
        base = [
            "ssh", "-p", str(port),
            "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", "-o", "ControlPath=none",
            "-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={kh.name}",
        ]
        pq = subprocess.run(
            [*base, "-o", f"KexAlgorithms={','.join(PQ_KEXES)}", f"root@{host}", "true"],
            capture_output=True, text=True, timeout=60,
        )
        if pq.returncode != 0:
            raise Failed(f"{router.name}: no login over PQ kex on port {port}: {pq.stderr.strip()}")
        classic = subprocess.run(
            [*base, "-o", "KexAlgorithms=curve25519-sha256,ecdh-sha2-nistp256,diffie-hellman-group14-sha256",
             f"root@{host}", "true"],
            capture_output=True, text=True, timeout=60,
        )
        if classic.returncode == 0 or "no matching key exchange" not in classic.stderr:
            raise Failed(f"{router.name}: port {port} did not refuse a classical kex: {classic.stderr.strip()}")


def networks(router):
    r = router.run("zerotier-cli -j listnetworks")
    try:
        return {n["nwid"]: n for n in json.loads(r.stdout)}
    except (ValueError, KeyError) as e:
        raise Failed(f"{router.name}: zerotier-cli -j listnetworks: {e}") from None


def ensure_join(router, dry_run):
    s = router.state
    nwid, sec = s["networkId"], s["zerotierSection"]
    changes = []
    zt = uci_show(router, "zerotier")
    if sec not in zt:
        raise Failed(f"{router.name}: no uci section zerotier.{sec}")
    if nwid not in zt[sec].get("join", []):
        changes.append(f"zerotier.{sec}.join: +{nwid}")
        if not dry_run:
            # add_list turns a plain `option join` into a list, keeping it.
            router.run(f"uci add_list zerotier.{sec}.join={nwid} && uci commit zerotier")
    if nwid not in networks(router):
        changes.append(f"zerotier-cli join {nwid}")
        if not dry_run:
            router.run(f"zerotier-cli join {nwid}")
    return changes


def wait_network(router):
    """The zt-eu network once OK with the router's pinned addresses."""
    s = router.state
    want = {ipaddress.ip_address(s["ztIpv4"]), ipaddress.ip_address(s["ztIpv6"])}
    deadline = time.monotonic() + JOIN_TIMEOUT
    while True:
        n = networks(router).get(s["networkId"])
        if n:
            got = {ipaddress.ip_interface(a).ip for a in n.get("assignedAddresses", [])}
            if n.get("status") == "OK" and want <= got and n.get("portDeviceName"):
                return n
        if time.monotonic() > deadline:
            state = f"{n.get('status')} {n.get('assignedAddresses')}" if n else "not joined"
            raise Failed(
                f"{router.name}: zt-eu not OK with {s['ztIpv4']} and {s['ztIpv6']} after {JOIN_TIMEOUT}s ({state}); "
                "is edi deployed with this router in allowedIds and its pin?"
            )
        time.sleep(5)


# --- the DNS forwarder guard (sites.nix `dnsGuard`) ----------------------

GUARD_BIN = "/usr/sbin/dns-guard"
GUARD_KEEP = "/lib/upgrade/keep.d/dns-guard"
GUARD_CRON = "* * * * * /usr/sbin/dns-guard"
CRONTAB = "/etc/crontabs/root"
DNSPROXY_INIT = "/etc/init.d/dnsproxy"


def ensure_dns_guard(router, dry_run):
    """Install dns-guard (./dns-guard.sh) + its cron line, keep both over upgrades.

    Add-only: the crontab gets one line, nothing else in it is touched. The
    init script's respawn is patched by dns-guard itself (every minute, so
    a firmware upgrade's fresh init script is patched again); the running
    dnsproxy takes it at its next start (not forced: see below).
    """
    guard = router.state.get("dnsGuard")
    if not guard:
        return []
    changes = []
    script = Path(guard["script"]).read_text()
    if remote_file(router, GUARD_BIN) != script:
        changes.append(f"{GUARD_BIN}: {'update' if remote_file(router, GUARD_BIN) else 'install'}")
        if not dry_run:
            put_file(router, GUARD_BIN, script, "755")
    keep = f"{GUARD_BIN}\n{GUARD_KEEP}\n"
    if remote_file(router, GUARD_KEEP) != keep:
        changes.append(f"{GUARD_KEEP}: set")
        if not dry_run:
            put_file(router, GUARD_KEEP, keep, "644")
    crontab = remote_file(router, CRONTAB) or ""
    if GUARD_CRON not in crontab.splitlines():
        changes.append(f"{CRONTAB}: + {GUARD_CRON!r}")
        if not dry_run:
            router.run(
                f"touch {CRONTAB} && {{ [ -z \"$(tail -c1 {CRONTAB})\" ] || echo; "
                f"echo {shlex.quote(GUARD_CRON)}; }} >> {CRONTAB} && /etc/init.d/cron restart"
            )
    if router.run(f"grep -q '^[[:space:]]*procd_set_param respawn[[:space:]]*$' {DNSPROXY_INIT}", check=False).returncode == 0:
        changes.append(f"{DNSPROXY_INIT}: respawn retries forever (3600 5 0)")
        if not dry_run:
            out = router.run(f"{GUARD_BIN} --patch").stdout.strip()
            if out not in ("patched", "ok"):
                raise Failed(f"{router.name}: dns-guard --patch: {out}")
    if dry_run:
        return changes
    # No forced restart: a restart blocks TCP 5453 for ~60 s (the incident's
    # cause). The running instance takes the unlimited respawn at its next
    # start (GL's DNS apply, boot); until then dns-guard covers it.
    gl = router.run("uci -q get gl-dns-v2.@dns[0].mode; uci -q get gl-dns-v2.@dns[0].proto", check=False).stdout.split()
    if gl[:1] != ["secure"] or "odoh" in gl[1:]:
        return changes  # GL runs no dnsproxy; dns-guard idles too
    deadline = time.monotonic() + 120
    while router.run("netstat -lnt 2>/dev/null | grep -q ':5453 '", check=False).returncode != 0:
        if time.monotonic() > deadline:
            raise Failed(f"{router.name}: dnsproxy not listening on 5453 (logread -e dnsproxy -e dns-guard)")
        time.sleep(1)
    return changes


# --- MediaTek HW NAT offload (sites.nix `hwNat`) ----------------------------

HNAT_HOOK = "/sys/kernel/debug/hnat/hook_toggle"


def ensure_hw_nat(router, dry_run):
    """Set GL's HW NAT offload (mtkhnat) on or off, persistently and live.

    Persistent: `mtkhnat.global.enable`, which GL's own scripts read
    (/etc/init.d/mtk-hwnat-post at boot, /etc/hotplug.d/iface/01-mtk-
    acceleration on every wan ifup, /etc/init.d/shortcut-fe), so a reboot
    or a wan flap keeps it. Live: the PPE hook only, written directly. No
    `/etc/init.d/mtkhnat restart`: with enable=0 it tries `rmmod mtkhnat`,
    which mt_wifi/mtk_warp hold, and rewrites the QDMA queues. Off, the
    bound PPE entries age out and their flows continue on the CPU path.
    uci is committed and synced first: a panic during the live write still
    boots with the new value. The hook's state is not readable (a read only
    logs "value=N, hook is enabled now!" to dmesg), so it is written again
    on every run where uci already matches (silent, idempotent), to heal a
    hook left behind.
    """
    want = router.state.get("hwNat")
    if want is None:
        return []
    value = "1" if want else "0"
    r = router.run(f"uci -q get mtkhnat.global.enable; [ -e {HNAT_HOOK} ] && echo hook", check=False)
    lines = r.stdout.split()
    if "hook" not in lines:
        raise Failed(f"{router.name}: hwNat: no {HNAT_HOOK} (not a GL.iNet MediaTek router?)")
    have = lines[0] if lines[0] != "hook" else None
    if not dry_run and have != value:
        router.run(
            f"uci set mtkhnat.global.enable={value} && uci commit mtkhnat && sync && echo {value} > {HNAT_HOOK}"
        )
    elif not dry_run:
        router.run(f"echo {value} > {HNAT_HOOK}")
    if have == value:
        return []
    return [f"mtkhnat.global.enable: {have or '(unset)'} -> {value} (HW NAT {'on' if want else 'off'}, live)"]


# --- IPv6 port forwards through NAT6 (sites.nix `ipv6Forwards`) ----------

FWD6_SCRIPT = "/etc/firewall.ipv6-forwards"
FWD6_KEEP = "/lib/upgrade/keep.d/ipv6-forwards"
FWD6_SECTION = "ipv6_forwards"


def fwd6_script(forwards, wan, lan):
    """fw3 include: DNAT of TCP ports on the router's own WAN v6 to LAN hosts.

    A GL router in nat6 mode gives the LAN only ULA; the internet reaches
    the router's WAN address alone. WAN side: any of the router's own
    addresses (addrtype LOCAL), so a new prefix needs nothing. LAN side,
    for LAN clients using the public name (hairpin, masqueraded so the
    reply comes back through the router): only the router's own *global*
    addresses, never its link-local or ULA ones (its admin pages). Only
    the listed ports.
    """
    for f in forwards:
        ipaddress.IPv6Address(f["to"])
        if not f["ports"] or not all(isinstance(p, int) and 0 < p < 65536 for p in f["ports"]):
            raise Failed(f"ipv6Forwards: bad ports {f['ports']!r}")
    lines = [
        "#!/bin/sh",
        "# Managed by hyperconfig's site-routers-apply (home-networks/apply.py).",
        "t=ip6tables",
        "$t -t nat -N ipv6_fwd 2>/dev/null; $t -t nat -F ipv6_fwd",
        "$t -t nat -N ipv6_fwd_post 2>/dev/null; $t -t nat -F ipv6_fwd_post",
        "$t -t nat -C PREROUTING -j ipv6_fwd 2>/dev/null || $t -t nat -I PREROUTING -j ipv6_fwd",
        "$t -t nat -C POSTROUTING -j ipv6_fwd_post 2>/dev/null || $t -t nat -I POSTROUTING -j ipv6_fwd_post",
        f"$t -t nat -A ipv6_fwd ! -d 2000::/3 -j RETURN",
    ]
    for f in forwards:
        to = f["to"]
        for port in f["ports"]:
            for iface in (wan, lan):
                lines.append(
                    f"$t -t nat -A ipv6_fwd -i {iface} -m addrtype --dst-type LOCAL -p tcp --dport {port} "
                    f"-j DNAT --to-destination [{to}]:{port}"
                )
        lines.append(f"$t -t nat -A ipv6_fwd_post -o {lan} -s fc00::/7 -d {to} -m conntrack --ctstate DNAT -j MASQUERADE")
    return "\n".join(lines) + "\n"


def ensure_ipv6_forwards(router, dry_run):
    forwards = router.state.get("ipv6Forwards") or []
    if not forwards:
        return []
    changes = []
    script = fwd6_script(forwards, "eth1", "br-lan")
    if remote_file(router, FWD6_SCRIPT) != script:
        changes.append(f"{FWD6_SCRIPT}: set")
        if not dry_run:
            put_file(router, FWD6_SCRIPT, script, "755")
    keep = f"{FWD6_SCRIPT}\n{FWD6_KEEP}\n"
    if remote_file(router, FWD6_KEEP) != keep:
        changes.append(f"{FWD6_KEEP}: set")
        if not dry_run:
            put_file(router, FWD6_KEEP, keep, "644")
    want = ("include", {"type": "script", "path": FWD6_SCRIPT, "reload": "1"})
    cmds = section_commands("firewall", FWD6_SECTION, want, uci_show(router, "firewall").get(FWD6_SECTION))
    if cmds:
        changes.append(f"firewall.{FWD6_SECTION}: set")
        if not dry_run:
            router.run(" && ".join(cmds + ["uci commit firewall"]))
    if not dry_run:
        # live now, without a firewall reload; fw3 runs it on every reload
        router.run(f"sh {FWD6_SCRIPT}")
        n = router.run("ip6tables -t nat -S ipv6_fwd | grep -c DNAT", check=False).stdout.strip()
        if n != str(sum(2 * len(f["ports"]) for f in forwards)):
            raise Failed(f"{router.name}: ipv6_fwd holds {n or 0} DNAT rules after {FWD6_SCRIPT}")
    return changes


# --- uhttpd's /ubus endpoint --------------------------------------------

UBUS_LIST = '{"jsonrpc":"2.0","id":1,"method":"list","params":[]}'


def ensure_no_ubus(router, dry_run):
    """Take uhttpd's /ubus endpoint (uhttpd-mod-ubus) away.

    GHSA-788h-w5m4-j5xv: its `list` method corrupts the heap without a
    login, root for anyone on the LAN. Fixed in OpenWrt 25.12.7; the
    routers run 21.02 (GL.iNet) and 23.05. LuCI keeps working: its luci.js
    falls back to its own /cgi-bin/luci/admin/ubus when /ubus is not a 200.
    The running uhttpd is asked every time, not only uci. A firmware
    upgrade brings ubus_prefix back (uci-defaults): run this again after one.
    """
    port = "$(uci get uhttpd.main.listen_http | cut -d' ' -f1 | sed 's/.*://')"
    post = f"curl -s -m 10 -o /dev/null -w '%{{http_code}}' -H 'Content-Type: application/json' -d {shlex.quote(UBUS_LIST)}"

    def answers():
        return router.run(
            f"p={port}; {post} http://127.0.0.1:$p/ubus; echo; {post} http://127.0.0.1:$p/cgi-bin/luci/admin/ubus",
            check=False,
        ).stdout.split()

    want = ["404", "200"]
    configured = uci_show(router, "uhttpd").get("main", {}).get("ubus_prefix")
    if not configured and answers() == want:
        return []
    if not dry_run:
        if configured:
            router.run("uci delete uhttpd.main.ubus_prefix && uci commit uhttpd")
        router.run("/etc/init.d/uhttpd restart")
        for _ in range(20):
            got = answers()
            if got == want:
                break
            time.sleep(1)
        else:
            raise Failed(f"{router.name}: uhttpd after the restart: /ubus and LuCI's admin/ubus answer {got}, want {want}")
    return ["uhttpd: /ubus off"]


ICMP_GUARD_KEEP = "/lib/upgrade/keep.d/icmp-guard"
ICMP_GUARD_FW3 = "/etc/firewall.icmp-guard"
ICMP_GUARD_FW4 = "/etc/nftables.d/20-icmp-guard.nft"

ICMP_GUARD_FW3_SCRIPT = """#!/bin/sh
# Managed by hyperconfig's site-routers-apply (home-networks/apply.py).
set -- INPUT ! -i lo -p icmp --icmp-type destination-unreachable -m conntrack --ctstate INVALID -j DROP
iptables -w -C "$@" 2>/dev/null || iptables -w -I "$@"
"""

# A chain of its own before fw4's input chain; fw4 includes the file inside
# `table inet fw4`.
ICMP_GUARD_FW4_CHAIN = """# Managed by hyperconfig's site-routers-apply (home-networks/apply.py).
chain icmp_guard {
\ttype filter hook input priority -1; policy accept;
\tiifname != "lo" icmp type destination-unreachable ct state invalid counter drop
}
"""


def ensure_icmp_guard(router, dry_run):
    """Drop ICMPv4 "unreachable" errors that quote no connection of ours.

    ConfusedTCP, CVE-2026-157840: such an error quoting 127.0.0.6 puts an
    IPv4 route into an IPv6 TCP socket and corrupts kernel memory; a crash
    PoC is public. The routers' 5.4 and 5.15 kernels have no fix. The WAN
    zones drop these packets anyway; this closes the LAN and zerotier side.
    Conntrack finds no connection for the quoted packet, so it is INVALID; a
    genuine error (path MTU) is RELATED and passes. Drop this once the
    routers run a fixed kernel.
    """
    fw4 = router.run("[ -x /sbin/fw4 ]", check=False).returncode == 0
    path, data, mode = (
        (ICMP_GUARD_FW4, ICMP_GUARD_FW4_CHAIN, "644") if fw4 else (ICMP_GUARD_FW3, ICMP_GUARD_FW3_SCRIPT, "755")
    )
    if fw4:
        live = "nft list chain inet fw4 icmp_guard 2>/dev/null | grep -q destination-unreachable"
    else:
        live = "iptables -w -S INPUT | grep -q 'icmp-type 3 .*INVALID.*-j DROP'"
    changes = []
    if fw4 and not dry_run and remote_file(router, path) != data:
        # checked before it is installed: a bad file would break fw4's next load
        router.run("cat > /tmp/icmp-guard.nft && nft -c -f /tmp/icmp-guard.nft; r=$?; rm -f /tmp/icmp-guard.nft; exit $r",
                   input=f"table inet fw4 {{\n{data}}}\n".encode())
    for p, want, m in ((path, data, mode), (ICMP_GUARD_KEEP, f"{path}\n{ICMP_GUARD_KEEP}\n", "644")):
        if remote_file(router, p) != want:
            changes.append(f"{p}: set")
            if not dry_run:
                put_file(router, p, want, m)
    if not fw4:
        want = ("include", {"type": "script", "path": path, "reload": "1"})
        cmds = section_commands("firewall", "icmp_guard", want, uci_show(router, "firewall").get("icmp_guard"))
        if cmds:
            changes.append("firewall.icmp_guard: set")
            if not dry_run:
                router.run(" && ".join(cmds + ["uci commit firewall"]))
    if router.run(live, check=False).returncode != 0:
        changes.append("icmp_guard: rule live")
        if not dry_run:
            # without a firewall reload; every later reload brings it back
            if fw4:
                router.run(f"{{ echo 'table inet fw4 {{'; cat {path}; echo '}}'; }} > /tmp/icmp-guard.nft && "
                           "nft -c -f /tmp/icmp-guard.nft && nft -f /tmp/icmp-guard.nft; r=$?; rm -f /tmp/icmp-guard.nft; exit $r")
            else:
                router.run(f"sh {path}")
            if router.run(live, check=False).returncode != 0:
                raise Failed(f"{router.name}: icmp_guard: no such rule after {path}")
    return changes


SSH_ARMED = "/tmp/dropbear-keys-only.armed"
SSH_BEFORE = "/tmp/dropbear-keys-only.before"
SSH_REVERT_AFTER = 60


def ensure_ssh_keys_only(router, dry_run):
    """Password logins off in the stock dropbear (`sshPasswords = false`).

    Only from a run that is itself logged in by key. A detached script on the
    router puts the old config back after SSH_REVERT_AFTER seconds, unless a
    fresh key login has removed SSH_ARMED: whoever removes that file decides,
    so a login that comes too late fails the run. (The script runs in
    dropbear's procd cgroup: check that a restart still spares it before an
    OpenWrt upgrade.)
    """
    if router.state.get("sshPasswords") is not False:
        return []
    if router.password is not None:
        raise Failed(f"{router.name}: sshPasswords: this run logged in by password; key login first")
    if router.run(f"[ -e {SSH_ARMED} ]", check=False).returncode == 0:
        raise Failed(f"{router.name}: sshPasswords: an interrupted run's revert is pending ({SSH_ARMED}); "
                     f"rerun in {SSH_REVERT_AFTER} s")
    have = {n: s for n, s in uci_show(router, "dropbear").items() if s.get(".type") == "dropbear"}
    if not have:
        raise Failed(f"{router.name}: sshPasswords: no dropbear section")
    # Every running stock listener, not only the config: -s is "no passwords".
    live = "n=0; for p in $(pidof dropbear); do c=$(tr '\\0' ' ' < /proc/$p/cmdline); " \
           "[ -n \"$c\" ] || continue; case \"$c\" in *' -2 '*) ;; *' -s '*) n=1;; *) exit 1;; esac; done; [ $n = 1 ]"
    todo = [f"dropbear.{n}.{o}" for n, s in have.items() for o in ("PasswordAuth", "RootPasswordAuth") if s.get(o) != ["off"]]
    if not todo and router.run(live, check=False).returncode == 0:
        return []
    if not dry_run:
        sets = "".join(f"uci set {shlex.quote(t + '=off')} && " for t in todo)
        script = (
            f"sleep {SSH_REVERT_AFTER}; rm {SSH_ARMED} 2>/dev/null || exit 0; uci -q revert dropbear; "
            f"cp -p {SSH_BEFORE} /etc/config/dropbear; /etc/init.d/dropbear restart; "
            "logger -t site-routers-apply 'no fresh key login: old dropbear config restored'"
        )
        router.run(
            f"( set -C; : > {SSH_ARMED} ) 2>/dev/null && cp -p /etc/config/dropbear {SSH_BEFORE} && "
            f"{{ start-stop-daemon -S -b -m -p /tmp/dropbear-keys-only.pid -x /bin/sh -- -c {shlex.quote(script)} || "
            f"{{ rm -f {SSH_ARMED}; false; }}; }} && "
            f"{sets}uci commit dropbear && /etc/init.d/dropbear restart"
        )
        for _ in range(10):
            time.sleep(1)
            if router.run(f"{live} && rm {SSH_ARMED}", check=False, timeout=30).returncode == 0:
                break
        else:
            raise Failed(f"{router.name}: sshPasswords: no key login on a keys-only dropbear in time; "
                         "the router restores the old config")
    return ["dropbear: passwords off"]


def check_pending(router):
    """Fail if an interrupted run left a revert armed.

    Its timer would restore that run's snapshot whatever this run finds
    converged, and arming again would overwrite the snapshot. Run right
    after connect(), before anything is changed or snapshotted.
    """
    r = router.run(
        f"if [ -e {ARMED} ]; then "
        f"if kill -0 $(cat {PIDFILE} 2>/dev/null) 2>/dev/null; then echo live; else echo stale; fi; "
        f"else echo clear; fi",
        timeout=60,
    )
    status = r.stdout.strip()
    if status == "clear":
        return
    ssh = f"ssh root@{router.state['address']}"
    keep = f"{ssh} 'rm -f {ARMED}; kill $(cat {PIDFILE}) 2>/dev/null; rm -f {PIDFILE}'"
    restore = f"{ssh} 'cp -a {BACKUP}/. /etc/config/ && /etc/init.d/firewall reload'"
    if status == "live":
        what = (f"a revert from an interrupted run is pending: when its timer fires it "
                f"restores /etc/config from {BACKUP} and reloads the firewall")
    else:
        what = (f"{ARMED} is set but no revert process runs (pid file {PIDFILE}): "
                f"an interrupted run's state is unknown")
    raise Failed(
        f"{router.name}: {what}. Nothing done. Check the router's config, then either keep it: "
        f"{keep}; or restore the snapshot: {keep} && {restore}; and rerun."
    )


def arm(router, seconds):
    script = f"""#!/bin/sh
sleep {seconds}
[ -f {ARMED} ] || exit 0
rm -f {ARMED}
cp -a {BACKUP}/. /etc/config/
/etc/init.d/firewall reload
logger -t site-routers-apply "no fresh ssh after the change: restored /etc/config from {BACKUP}"
"""
    # Never overwrite the snapshot of a revert still pending (check_pending
    # has already refused one; this guards the race).
    router.run(
        f"if [ -e {ARMED} ]; then echo 'a revert is already pending' >&2; exit 1; fi && "
        f"rm -rf {BACKUP} && mkdir -p {BACKUP} && cp -a /etc/config/. {BACKUP}/ && "
        f"printf %s {shlex.quote(script)} > {REVERT} && chmod 700 {REVERT} && touch {ARMED} && "
        f"start-stop-daemon -S -b -m -p {PIDFILE} -x /bin/sh -- {REVERT}"
    )


def disarm(router):
    """Over a fresh connection: proves the router is still reachable."""
    r = router.run(
        f"rm {ARMED} && {{ kill $(cat {PIDFILE}) 2>/dev/null; rm -f {PIDFILE}; true; }}",
        check=False,
        timeout=60,
    )
    return r.returncode == 0


def ensure_firewall(router, device, dry_run, revert_after):
    have = uci_show(router, "firewall")
    cmds, changes = [], []
    for name, section in desired_firewall(router.state, device, have).items():
        c = section_commands("firewall", name, section, have.get(name))
        if c:
            changes.append(f"firewall.{name}: " + ("delete" if section is None else "set"))
            cmds += c
    if not cmds or dry_run:
        return changes
    arm(router, revert_after)
    print(f"{router.name}: revert armed ({revert_after}s), applying {len(cmds)} uci command(s)", file=sys.stderr)
    try:
        router.run(" && ".join(cmds + ["uci commit firewall"]))
    except Failed:
        router.run("uci revert firewall", check=False)
        router.run(f"rm -f {ARMED}; kill $(cat {PIDFILE}) 2>/dev/null", check=False)
        raise
    # A dropped session here is not fatal by itself: the fresh connection
    # below decides.
    r = router.run("/etc/init.d/firewall reload >/dev/null 2>&1", check=False, timeout=180)
    if r.returncode != 0:
        print(f"{router.name}: firewall reload exited {r.returncode}: {r.stderr.strip()}", file=sys.stderr)
    time.sleep(5)
    for _ in range(6):
        if disarm(router):
            print(f"{router.name}: fresh ssh ok, revert disarmed", file=sys.stderr)
            return changes
        time.sleep(10)
    raise Failed(
        f"{router.name}: no fresh ssh after the change; the router restores /etc/config "
        f"from {BACKUP} {revert_after}s after arming"
    )


def check_addresses(router, device):
    s = router.state
    out = router.run(f"ip -o addr show dev {device}").stdout
    have = {ipaddress.ip_interface(w[i + 1]).ip for w in map(str.split, out.splitlines())
            for i, x in enumerate(w) if x in ("inet", "inet6")}
    missing = {ipaddress.ip_address(s["ztIpv4"]), ipaddress.ip_address(s["ztIpv6"])} - have
    if missing:
        raise Failed(f"{router.name}: {device} lacks {sorted(map(str, missing))} although zerotier assigned them")


def apply(state, dry_run, revert_after, log):
    router = Router(state, log)
    router.connect()
    check_pending(router)
    changes = ensure_keys(router, dry_run)
    changes += ensure_join(router, dry_run)
    if dry_run and state["networkId"] not in networks(router):
        device = "<zt-eu device>"
    else:
        device = wait_network(router)["portDeviceName"]
    changes += ensure_firewall(router, device, dry_run, revert_after)
    if not dry_run:
        check_addresses(router, device)
    # Last, so a failure here leaves the rest converged.
    changes += ensure_pq_ssh(router, dry_run)
    changes += ensure_dns_guard(router, dry_run)
    changes += ensure_hw_nat(router, dry_run)
    changes += ensure_ipv6_forwards(router, dry_run)
    changes += ensure_no_ubus(router, dry_run)
    changes += ensure_icmp_guard(router, dry_run)
    changes += ensure_ssh_keys_only(router, dry_run)
    return changes


def main():
    parser = argparse.ArgumentParser(prog="site-routers-apply", description=__doc__.split("\n\n")[1])
    parser.add_argument("--state", required=True, help=argparse.SUPPRESS)
    parser.add_argument("--dry-run", action="store_true", help="report what would change, change nothing")
    parser.add_argument("--revert-after", type=int, default=300, metavar="SECONDS",
                        help="arm the automatic config revert for this long (default 300)")
    parser.add_argument("-v", "--verbose", action="store_true", help="log every ssh command")
    parser.add_argument("routers", nargs="*", metavar="ROUTER", help="router or site name (default: all)")
    args = parser.parse_args()

    with open(args.state) as f:
        states = json.load(f)
    by_name = {}
    for site, s in states.items():
        by_name[site] = by_name[s["name"]] = site
    unknown = [r for r in args.routers if r not in by_name]
    if unknown:
        parser.error(f"unknown router(s) {unknown}; known: {sorted(by_name)}")
    sites = [by_name[r] for r in args.routers] or list(states)
    log = (lambda m: print(m, file=sys.stderr)) if args.verbose else (lambda m: None)

    failed = False
    for site in dict.fromkeys(sites):
        s = states[site]
        try:
            changes = apply(s, args.dry_run, args.revert_after, log)
        except Failed as e:
            print(f"{s['name']}: FAILED: {e}", file=sys.stderr)
            failed = True
            continue
        verb = "would change" if args.dry_run else "changed"
        if changes:
            print(f"{s['name']}: {verb}:")
            for c in changes:
                print(f"  {c}")
        else:
            print(f"{s['name']}: no changes")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
