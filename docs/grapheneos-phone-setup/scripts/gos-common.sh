# shellcheck shell=bash
# Shared helpers for the GrapheneOS phone setup scripts (sourced, never run).
# Runs as root on the laptop the phone is plugged into. Nothing here changes
# the laptop's NixOS config: tools come from the laptop's own nixpkgs at
# runtime (`nix build --no-link`, no GC root), the adb server lives in a
# transient systemd unit so it survives the ssh hops that start the scripts.

set -euo pipefail

GOS_DIR=${GOS_DIR:-/root/grapheneos}
GOS_LOG=$GOS_DIR/log
GOS_DEVICE=${GOS_DEVICE:-stallion}          # Pixel 10a
GOS_ADB_UNIT=gos-adb-server
# fastboot >= 35.0.1 per https://grapheneos.org/install/cli
GOS_MIN_PT=35.0.1
BASH_BIN=/run/current-system/sw/bin/bash
mkdir -p "$GOS_DIR" "$GOS_LOG"
: "${HOME:=/root}"; export HOME
# transient units start with a bare PATH
export PATH=/run/wrappers/bin:/run/current-system/sw/bin:${PATH:-/usr/bin:/bin}

say()  { printf '\n==> %s\n' "$*"; }
ok()   { printf '    OK: %s\n' "$*"; }
warn() { printf '    WARN: %s\n' "$*" >&2; }
die()  { printf '\n!!! FAILED: %s\n' "$*" >&2; exit 1; }

# nix build one attribute of the laptop's own nixpkgs, print its store path
nixpkg() {
  NIXPKGS_ALLOW_UNFREE=1 NIXPKGS_ACCEPT_ANDROID_SDK_LICENSE=1 \
    nix build --impure --no-link --print-out-paths "nixpkgs#$1" 2>"$GOS_LOG/nix-build.err" | tail -n1 \
    || { cat "$GOS_LOG/nix-build.err" >&2; die "nix build nixpkgs#$1"; }
}

# version_ge A B: A >= B (dotted numbers)
version_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }

PT="" ADB="" FASTBOOT=""
ensure_platform_tools() {
  [ -n "$PT" ] && return 0
  PT=$(nixpkg androidenv.androidPkgs.platform-tools)
  ADB=$PT/bin/adb FASTBOOT=$PT/bin/fastboot
  [ -x "$ADB" ] && [ -x "$FASTBOOT" ] || die "no adb/fastboot in $PT"
  local v
  v=$("$FASTBOOT" --version | sed -n 's/^fastboot version \([0-9.]*\).*/\1/p')
  version_ge "$v" "$GOS_MIN_PT" || die "fastboot $v < $GOS_MIN_PT"
  export PATH="$PT/bin:$PATH"
}

BSDTAR="" SSH_KEYGEN="" APKSIGNER=""
ensure_bsdtar()    { [ -n "$BSDTAR" ] || BSDTAR=$(nixpkg libarchive)/bin/bsdtar; }
ensure_apksigner() { [ -n "$APKSIGNER" ] || APKSIGNER=$(nixpkg apksigner)/bin/apksigner; }
ensure_ssh_keygen() {
  SSH_KEYGEN=$(command -v ssh-keygen || true)
  [ -n "$SSH_KEYGEN" ] || SSH_KEYGEN=$(nixpkg openssh)/bin/ssh-keygen
}

# adb server in its own transient unit: an adb started from the ssh session
# would fork a server into that session's cgroup and die with it.
adb_server_up() {
  ensure_platform_tools
  if ! systemctl is-active --quiet "$GOS_ADB_UNIT"; then
    systemctl reset-failed "$GOS_ADB_UNIT" 2>/dev/null || true
    # a server forked by an earlier client would hold the port
    if adb_port_open; then "$ADB" kill-server >/dev/null 2>&1 || true; fi
    timeout 10 bash -c 'while (: </dev/tcp/127.0.0.1/5037) 2>/dev/null; do sleep 1; done' \
      || die "port 5037 still taken by another adb server"
    systemd-run --unit="$GOS_ADB_UNIT" --collect -q -E HOME=/root \
      "$ADB" nodaemon server
    # probe the port, not `adb devices`: a client finding no server forks
    # its own one into this ssh session, racing the unit
    timeout 20 bash -c 'until (: </dev/tcp/127.0.0.1/5037) 2>/dev/null; do sleep 1; done' \
      || die "adb server did not come up (journalctl -u $GOS_ADB_UNIT)"
  fi
}
adb_port_open() { (: </dev/tcp/127.0.0.1/5037) 2>/dev/null; }
adb_server_down() {
  if [ -n "$ADB" ]; then "$ADB" kill-server >/dev/null 2>&1 || true; fi
  systemctl stop "$GOS_ADB_UNIT" 2>/dev/null || true
}

# fwupd claims fastboot devices (install/cli: "Working around fwupd bugs")
stop_fwupd() {
  if systemctl is-active --quiet fwupd.service; then
    systemctl stop fwupd.service && touch "$GOS_DIR/.fwupd-stopped"
    ok "stopped fwupd.service (it would claim the fastboot device)"
  fi
}

# --- fastboot helpers ---
fb_count() { "$FASTBOOT" devices | grep -c . || true; }
# timeout: fastboot waits forever ("< waiting for any device >") when the phone is gone
fb_var()   { { timeout 15 "$FASTBOOT" getvar "$1" 2>&1 || true; } | sed -n "s/^$1: *//p" | head -n1; }
need_one_fastboot() {
  ensure_platform_tools; stop_fwupd
  local n; n=$(fb_count)
  [ "$n" = 1 ] || die "expected exactly 1 phone in fastboot mode, found $n (phone must show 'Fastboot Mode' with the red triangle; cable?)"
  local p; p=$(fb_var product)
  [ "$p" = "$GOS_DEVICE" ] || die "fastboot product is '$p', expected '$GOS_DEVICE'"
}

# --- adb helpers ---
adb_state() { "$ADB" get-state 2>&1 | tr -d '\r' || true; }
adb_sh()    { "$ADB" shell "$@" </dev/null | tr -d '\r'; }
hint() { if [ $(($1 % 30)) = 0 ]; then warn "$2"; fi; }
# wait until exactly one authorized adb device; prints hints while waiting
wait_adb_authorized() {
  local secs=${1:-300} t=0 st
  adb_server_up
  while :; do
    st=$("$ADB" devices | tail -n +2 | grep -v '^$' || true)
    if [ "$(printf '%s\n' "$st" | grep -c . || true)" -gt 1 ]; then die "more than one adb device: $st"; fi
    case "$st" in
      *$'\tdevice') ok "adb device authorized: ${st%%$'\t'*}"; return 0 ;;
      *unauthorized) hint "$t" "phone shows 'Allow USB debugging?': tap 'Always allow' + 'Allow'" ;;
      "") hint "$t" "no adb device yet (USB debugging on? cable? screen unlocked?)" ;;
      *) hint "$t" "adb state: $st" ;;
    esac
    [ "$t" -ge "$secs" ] && die "no authorized adb device within ${secs}s"
    sleep 1; t=$((t + 1))
  done
}

# --- detached runs: long phases survive the ssh hop and the caller's timeout ---
# start <script> <phase> [args]: run "<script> <phase> args" in unit gos-<phase>
gos_start() {
  local script=$1 phase=$2; shift 2
  local unit=gos-$phase
  systemctl is-active --quiet "$unit" && die "$unit is already running (use: wait $phase)"
  systemctl reset-failed "$unit" 2>/dev/null || true
  rm -f "$GOS_LOG/$phase.rc"; : >"$GOS_LOG/$phase.log"
  # shellcheck disable=SC2016 # expanded by the inner bash
  systemd-run --unit="$unit" --collect -q -E HOME=/root -E GOS_DIR="$GOS_DIR" -E PATH="$PATH" \
    -p StandardOutput="append:$GOS_LOG/$phase.log" -p StandardError="append:$GOS_LOG/$phase.log" \
    "$BASH_BIN" -c 'rc=$1; shift; "$@" </dev/null; echo $? >"$rc"' \
    _ "$GOS_LOG/$phase.rc" "$BASH_BIN" "$script" "$phase" "$@"
  echo "started $unit; log $GOS_LOG/$phase.log"
}
# wait <phase> [secs]: stream the log until the phase ends or secs pass
gos_wait() {
  local phase=$1 secs=${2:-300} t=0 shown=0 n
  local log=$GOS_LOG/$phase.log rc=$GOS_LOG/$phase.rc
  [ -e "$log" ] || die "no log for phase $phase"
  while :; do
    n=$(wc -l <"$log")
    if [ "$n" -gt "$shown" ]; then sed -n "$((shown + 1)),${n}p" "$log"; shown=$n; fi
    if [ -e "$rc" ]; then
      local r; r=$(cat "$rc"); echo "phase=$phase exit=$r"; return "$r"
    fi
    if ! systemctl is-active --quiet "gos-$phase"; then
      # the unit ended without writing rc (killed, or never started)
      sleep 1; [ -e "$rc" ] && continue
      echo "phase=$phase unit gone, no rc"; return 1
    fi
    if [ "$t" -ge "$secs" ]; then echo "phase=$phase still running after ${secs}s (wait again)"; return 75; fi
    sleep 1; t=$((t + 1))
  done
}
