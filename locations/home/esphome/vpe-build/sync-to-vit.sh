#!/usr/bin/env bash
# Put the Voice PE build tools (this directory) on vit as /root/vpe-build,
# plus device.json: the Voice PE's DHCP reservation (home-networks/sites.nix
# `voice-pe`, the entry som's listener allowlist comes from), so no tool
# carries an address of its own. Run from the repo root (infra-space):
#   locations/home/esphome/vpe-build/sync-to-vit.sh
# The firmware inputs (yaml, secrets.yaml, sounds/, hey_diggi/) go to
# /root/vpe-build/esphome separately (skill voice-pipeline-bench, re-flash).
# Old copies (py.txt, bootlog_run.py) are removed.
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
host=${VPE_BUILD_HOST:-vit.d}
dev=$(nix eval --json --impure --expr \
  "let lib = (builtins.getFlake \"nixpkgs\").lib; in (import $here/../../../../home-networks { inherit lib; }).homeDevice \"voice-pe\"")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here"/{env.sh,build.sh,py.sh,vpe.py,bootlog.py,vpe_vol.py} "$tmp"/
printf '%s\n' "$dev" > "$tmp/device.json"
chmod 755 "$tmp"/{build.sh,py.sh}
tar -C "$tmp" -cf - . | ssh "$host" 'mkdir -p /root/vpe-build && tar -C /root/vpe-build --no-same-owner -xf - && rm -f /root/vpe-build/py.txt /root/vpe-build/bootlog_run.py'
echo "synced to $host:/root/vpe-build: $dev"
