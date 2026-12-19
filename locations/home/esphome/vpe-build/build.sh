#!/usr/bin/env bash
# usage: build.sh <yaml> [config|compile|run args...]; one at a time.
# Runs in /root/vpe-build/esphome (the yaml, secrets.yaml, sounds/,
# hey_diggi/ copied there). `run` without --device gets the Voice PE's
# address from ./vpe.py (its DHCP reservation, else by MAC).
# From infra-space: systemd-run -u vpe-flash --collect
#   -E PATH=/run/current-system/sw/bin -E HOME=/root
#   /run/current-system/sw/bin/bash /root/vpe-build/build.sh voice-pe-realtime.yaml run --no-logs
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
# shellcheck source=env.sh
. "$here/env.sh"
vpe_env
yaml=$1
shift
args=("$@")
if [[ ${args[0]:-} == run || ${args[0]:-} == logs ]] && [[ " ${args[*]} " != *" --device "* && " ${args[*]} " != *" --device="* ]]; then
  addr=$("$VPE_DIR/py-env/bin/python3" "$here/vpe.py" addr)
  args+=(--device "$addr")
fi
cd "$VPE_DIR/esphome"
export TZ=Asia/Bangkok
exec "$VPE_DIR/esphome-env/bin/esphome" "${args[@]}" "$yaml"
