# Writes tea's config for a user: the logins of $1 (JSON, tea's
# config.yml schema plus a `credential` per login, no tokens) with each
# token read from the credential file $2/<credential>, to $3, owned by the
# user $4 and its login group, 0600. Runs as that user (a space's
# <name>-forge-cli, a hermes agent's hermes-agent-forges-<agent>), in a
# directory systemd made for it; as root it would chown. The temp file is
# a fresh mktemp (never a name planted in advance), chown -h never follows
# a symlink, and mv -T replaces $3 itself, never a directory at that name.
# tea reads the config through its wrapper (./forge-cli.nix).
set -euo pipefail
template=$1 secrets=$2 out=$3 user=$4
config=$(jq 'del(.logins[].credential)' "$template")
n=$(jq '.logins | length' "$template")
for ((i = 0; i < n; i++)); do
  cred=$(jq -r ".logins[$i].credential" "$template")
  if [ ! -s "$secrets/$cred" ]; then
    echo "forge credential $cred missing or empty; its login gets no token" >&2
    continue
  fi
  # the token as --rawfile: never on a command line
  config=$(printf '%s' "$config" | jq --rawfile t "$secrets/$cred" --argjson i "$i" \
    '.logins[$i].token = ($t | rtrimstr("\n"))')
done
umask 077
tmp=$(mktemp "$out.XXXXXX")
trap 'rm -f "$tmp"' EXIT
printf '%s\n' "$config" >"$tmp"
if [ "$(id -un)" != "$user" ]; then
  chown -h "$user:" "$tmp"
fi
mv -fT "$tmp" "$out"
trap - EXIT
