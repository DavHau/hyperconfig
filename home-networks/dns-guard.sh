#!/bin/sh
# /usr/sbin/dns-guard on a GL.iNet router: keeps its encrypted DNS forwarder
# (dnsproxy, 127.0.0.1:5453, dnsmasq's only upstream) alive. Installed and
# run every minute from cron by hyperconfig's site-routers-apply
# (home-networks/apply.py, sites.nix `dnsGuard`); the file is kept over
# firmware upgrades (/lib/upgrade/keep.d/dns-guard).
#
# Why: a restarted dnsproxy cannot bind TCP 5453 for up to ~60 s after its
# previous instance was killed (GL's DNS apply does stop + start at every
# boot), and procd's default respawn (5 tries, 5 s apart) gives up inside
# that window: LAN DNS stayed dead for 4 h (2026-12-05).
#
# Each run:
#   1. Patches the stock init script's bare `procd_set_param respawn` to
#      retry forever (3600 5 0); takes effect at the next start. The init
#      script is a package file (a firmware upgrade restores it), so the
#      patch is reapplied here, not kept.
#   2. While GL's settings run dnsproxy (mode secure, not odoh: the same test
#      as its init script), asks it for a name. Any answer counts (SERVFAIL
#      too: an unreachable upstream is not fixed by a restart); no answer in
#      15 s (dnsproxy's upstream timeout is 10 s) or no TCP listener is a
#      failure. Two failed runs in a row restart dnsproxy. Logged with tag
#      dns-guard (logread -e dns-guard).
# `dns-guard --patch` does step 1 only and prints `patched` or `ok`.
set -u
PORT=${DNS_GUARD_PORT:-5453}
INIT=${DNS_GUARD_INIT:-/etc/init.d/dnsproxy}
FAILS=${DNS_GUARD_STATE:-/tmp/dns-guard.fails}
LOCK=${DNS_GUARD_LOCK:-/var/lock/dns-guard.lock}
UNLIMITED='procd_set_param respawn 3600 5 0'

patch_respawn() {
	grep -q "^[[:space:]]*procd_set_param respawn[[:space:]]*$" "$INIT" || { echo ok; return 0; }
	sed -i "s/^\([[:space:]]*\)procd_set_param respawn[[:space:]]*$/\1$UNLIMITED # dns-guard: retry forever/" "$INIT" || return 1
	grep -q "$UNLIMITED" "$INIT" || return 1
	logger -t dns-guard "patched $INIT: respawn retries forever"
	echo patched
}

if [ "${1:-}" = --patch ]; then
	patch_respawn
	exit $?
fi

exec 9>"$LOCK"
flock -n 9 || exit 0

[ -f "$INIT" ] && patch_respawn >/dev/null

mode=$(uci -q get gl-dns-v2.@dns[0].mode)
proto=$(uci -q get gl-dns-v2.@dns[0].proto)
if [ "$mode" != secure ] || [ "$proto" = odoh ]; then
	rm -f "$FAILS"
	exit 0
fi

if netstat -lnt 2>/dev/null | grep -q ":$PORT " &&
	dig +time=15 +tries=1 -p "$PORT" @127.0.0.1 dns-guard.invalid A >/dev/null 2>&1; then
	[ -s "$FAILS" ] && logger -t dns-guard "dnsproxy answers on :$PORT again"
	rm -f "$FAILS"
	exit 0
fi

n=$(($(cat "$FAILS" 2>/dev/null || echo 0) + 1))
if [ "$n" -lt 2 ]; then
	echo "$n" >"$FAILS"
	logger -t dns-guard "dnsproxy does not answer on :$PORT (check $n)"
	exit 0
fi
# Counting starts over: the next restart comes two failed runs later.
rm -f "$FAILS"
logger -t dns-guard "dnsproxy does not answer on :$PORT (check $n): restarting it"
"$INIT" restart
