#!/usr/bin/env bash
# Operator side (infra-space): ship the setup scripts to the member's laptop
# and run one command there as root, through agave-member-run.sh.
# usage: gos-remote.sh [--instance N] [--machine M] install|enroll <phase> [args]
#   e.g. gos-remote.sh install status
#        gos-remote.sh install start prepare ; gos-remote.sh install wait prepare 300
#        gos-remote.sh enroll preflight
# The scripts land in /root/grapheneos/bin (overwritten on every call, so the
# laptop always runs this checkout's version), shipped as one tar.gz blob.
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

# One gzip'd tar of the scripts (+ enroll.env) as a single base64 blob: the
# runner wraps the whole payload in several more base64 layers into ONE argv
# string, which must stay under the kernel's 128 KiB MAX_ARG_STRLEN (plain
# per-file base64 was ~123 KB; the tarball is a fraction of that).
stage=$(mktemp -d "${TMPDIR:-/tmp}/gos-ship.XXXXXX")
trap 'rm -rf "$stage"' EXIT
cp "$here/gos-common.sh" "$here/gos-install.sh" "$here/gos-enroll.sh" "$stage/"
chmod 0755 "$stage"/gos-*.sh
if [ -f "$ENV_FILE" ]; then cp "$ENV_FILE" "$stage/enroll.env"; chmod 0600 "$stage/enroll.env"; fi
blob=$(tar -C "$stage" --owner=0 --group=0 --numeric-owner -cf - . | gzip -9n | base64 -w76)
# the runner grows it ~3.2x (measured) into one argv capped at 131072 bytes
[ "${#blob}" -lt 36000 ] || { echo "payload ${#blob} bytes base64: too big for the runner's argv" >&2; exit 2; }
# shellcheck disable=SC2016 # the remote shell expands these
{
  echo 'set -e; umask 077; mkdir -p /root/grapheneos/bin'
  echo 't=$(mktemp -d /root/grapheneos/bin/.ship.XXXXXX)'
  echo 'trap '\''rm -rf "$t"'\'' EXIT'
  echo "base64 -d <<'B64' | tar -xzf - -C \"\$t\""
  printf '%s\n' "$blob"
  echo B64
  # new inode + rename: a detached phase still running the old file keeps it
  echo 'for f in "$t"/gos-*.sh "$t"/enroll.env; do if [ -e "$f" ]; then mv -f "$f" /root/grapheneos/bin/; fi; done; rm -rf "$t"'
  echo 'set +e; umask 022'
  printf '/run/current-system/sw/bin/bash /root/grapheneos/bin/gos-%s.sh' "$tool"
  printf ' %q' "$@"
  echo
  echo 'echo "remote-exit=$?"'
} | bash "$RUNNER" "$INSTANCE" "$MACHINE" | tee "${TMPDIR:-/tmp}/gos-remote.last"
# the agave hops do not carry the exit status: take it from the marker line
rc=$(sed -n 's/^remote-exit=//p' "${TMPDIR:-/tmp}/gos-remote.last" | tail -n1)
exit "${rc:-1}"
