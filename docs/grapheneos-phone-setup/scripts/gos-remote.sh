#!/usr/bin/env bash
# Operator side (infra-space): ship the setup scripts to the member's laptop
# and run one command there as root, through agave-member-run.sh.
# usage: gos-remote.sh [--instance N] [--machine M] install|enroll <phase> [args]
#   e.g. gos-remote.sh install status
#        gos-remote.sh install start prepare ; gos-remote.sh install wait prepare 300
#        gos-remote.sh enroll preflight
# The scripts land in /root/grapheneos/bin (overwritten on every call, so the
# laptop always runs this checkout's version).
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
INSTANCE=${GOS_INSTANCE:-18} MACHINE=${GOS_MACHINE:-computer-a}
# enrollment settings (APK url + hashes, server, device number): kept out of
# the repo, default in the operator's scratch dir; template enroll.env.example
ENV_FILE=${GOS_ENROLL_ENV:-${TMPDIR:-/tmp}/gos-enroll.env}
RUNNER=${GOS_RUNNER:-/var/lib/hermes/infra/home/skills/infra-space/fleet-change-delegation/scripts/agave-member-run.sh}
while [ $# -gt 0 ]; do
  case "$1" in
    --instance) INSTANCE=$2; shift 2 ;;
    --machine) MACHINE=$2; shift 2 ;;
    *) break ;;
  esac
done
[ $# -ge 1 ] || { sed -n '2,9p' "$0"; exit 2; }
tool=$1; shift
case "$tool" in install|enroll) ;; *) echo "unknown tool $tool" >&2; exit 2 ;; esac

{
  echo 'set -e; mkdir -p /root/grapheneos/bin'
  for f in gos-common.sh gos-install.sh gos-enroll.sh; do
    # new inode + rename: a detached phase still running the old file keeps it
    printf "base64 -d > /root/grapheneos/bin/.%s.new <<'B64'\n" "$f"
    base64 -w76 "$here/$f"
    echo B64
    printf 'chmod 0755 /root/grapheneos/bin/.%s.new; mv -f /root/grapheneos/bin/.%s.new /root/grapheneos/bin/%s\n' "$f" "$f" "$f"
  done
  if [ -f "$ENV_FILE" ]; then
    printf "base64 -d > /root/grapheneos/bin/.enroll.env.new <<'B64'\n"; base64 -w76 "$ENV_FILE"; echo B64
    echo 'mv -f /root/grapheneos/bin/.enroll.env.new /root/grapheneos/bin/enroll.env'
  fi
  echo 'set +e'
  printf '/run/current-system/sw/bin/bash /root/grapheneos/bin/gos-%s.sh' "$tool"
  printf ' %q' "$@"
  echo
  echo 'echo "remote-exit=$?"'
} | bash "$RUNNER" "$INSTANCE" "$MACHINE" | tee "${TMPDIR:-/tmp}/gos-remote.last"
# the agave hops do not carry the exit status: take it from the marker line
rc=$(sed -n 's/^remote-exit=//p' "${TMPDIR:-/tmp}/gos-remote.last" | tail -n1)
exit "${rc:-1}"
