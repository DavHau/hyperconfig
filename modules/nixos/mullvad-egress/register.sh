#!/usr/bin/env bash
# Usage (repo root, logged-in Mullvad app on this machine):
#   nix shell nixpkgs#curl nixpkgs#jq nixpkgs#wireguard-tools \
#     -c bash modules/nixos/mullvad-egress/register.sh MACHINE [GENERATOR]
#
# Registers a new WireGuard device for MACHINE with the account of the local
# Mullvad app and stores its key and addresses as the clan vars
# GENERATOR/privateKey (secret) and GENERATOR/device (public). GENERATOR
# defaults to mullvad-egress (the default tunnel); another tunnel's device
# (./egress.nix `tunnels`) is mullvad-egress-<tunnel>, declared like
# mullvad-egress in ./default.nix. The
# account number, access token and private key only ever travel on stdin or
# through a pipe: never argv, never output. An account holds at most five
# devices; revoke one (`mullvad account revoke-device`) if registration says
# the account is full.
set -euo pipefail

machine=${1:?usage: register.sh MACHINE [GENERATOR]}
gen=${2:-mullvad-egress}
api=https://api.mullvad.net
if [ -e "vars/per-machine/$machine/$gen/device/value" ]; then
  echo "$machine already has a Mullvad device; revoke it and remove its vars first" >&2
  exit 1
fi

curl_api() { curl -sS --fail-with-body --max-time 20 -H 'content-type: application/json' "$@"; }

account=$(mullvad account get 2>/dev/null | sed -n 's/^Mullvad account:[[:space:]]*//p') || true
[[ $account =~ ^[0-9]+$ ]] || { echo "the local Mullvad app is not logged in" >&2; exit 1; }
# printf is a builtin: the number reaches curl on stdin, never in an argv.
token=$(printf '{"account_number":"%s"}' "$account" |
  curl_api -d @- "$api/auth/v1/token" | jq -er .access_token)
unset account
auth() { printf 'authorization: Bearer %s\n' "$token"; }

key=$(wg genkey)
device=$(jq -n --arg k "$(wg pubkey <<<"$key")" '{pubkey: $k, hijack_dns: false}' |
  curl_api -H @<(auth) -d @- "$api/accounts/v1/devices") ||
  { echo "registration failed (all five device slots used?): $device" >&2; exit 1; }
device_id=$(jq -er .id <<<"$device")
# From here on any exit before the end (a failure, set -u, a signal,
# a closed terminal) gives the slot back and drops the device var a
# partial run wrote, rather than leave an unknown device (and a var that
# makes the next run refuse).
done=false key_set=false
cleanup() {
  $done && return 0
  # no errexit here: a failing echo (terminal gone) must not skip the revoke
  set +e
  curl_api -X DELETE -H @<(auth) "$api/accounts/v1/devices/$device_id" >/dev/null
  rm -f "vars/per-machine/$machine/$gen/device/value"
  rmdir "vars/per-machine/$machine/$gen/device" "vars/per-machine/$machine/$gen" 2>/dev/null
  echo "registration incomplete: revoked the new device" >&2
  if $key_set; then
    echo "the secrets store may hold an uncommitted $gen/privateKey for $machine from this run: discard it there (git status / git checkout in the clan secrets store)" >&2
  fi
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
jq -e '.ipv4_address and .ipv6_address' <<<"$device" >/dev/null

export CLAN_NO_COMMIT=1
# The public value first: it lands in this repo, not in the secrets store.
# A clan wrapper that syncs the store before each run (infra-space's)
# refuses to run on a store left dirty by an uncommitted earlier set.
jq -c '{id, name, pubkey, ipv4_address, ipv6_address}' <<<"$device" |
  clan vars set "$machine" "$gen/device"
key_set=true
printf '%s' "$key" | clan vars set "$machine" "$gen/privateKey"
done=true
echo "registered Mullvad device '$(jq -r .name <<<"$device")' for $machine ($gen)"
echo "commit (and push) the secrets store's new $gen/privateKey, and this repo's vars/per-machine/$machine/$gen" >&2
