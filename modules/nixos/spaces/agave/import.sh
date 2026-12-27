# agave-import [--replace]: an instance's state from a tar on stdin, as root
# in the guest (./state.nix). Everything is checked in a staging directory
# first; a refused import changes nothing.
#
# Top-level paths taken from the tar: var/lib/agave, var/lib/agave-priv,
# var/lib/agave-recipes (optional), home/t-infra. Owners in the tar are
# ignored (each path has its own here).
#
# Credentials do not come along: private keys in the home's .ssh and .config
# are dropped by name and by content (this instance's own are clan vars,
# ./guest.nix), one elsewhere in the home is reported, not touched. Dropped
# too are the server's sign-in sessions and signing keys in state.db, which
# belong to the address it had.
set -euo pipefail
umask 077

tenant="t-infra"
dir=/var/lib/agave-import
stage=$dir/staging
marker=$dir/imported
identity=/run/credentials/@system/tenant-age

replace=0
case "${1:-}" in
'') ;;
--replace) replace=1 ;;
*) echo "usage: agave-import [--replace] < state.tar" >&2; exit 2 ;;
esac
[ "$(id -u)" = 0 ] || { echo "agave-import: run it as root" >&2; exit 1; }
[ ! -t 0 ] || { echo "agave-import: the tar comes on stdin" >&2; exit 2; }

install -d -m 0711 "$dir"
exec 9>"$dir/lock"
flock -n 9 || { echo "agave-import: another import is running" >&2; exit 1; }

if [ "$replace" = 0 ] && { [ -e "$marker" ] || [ -e /var/lib/agave/state.db ]; }; then
  echo "agave-import: this instance has state already; --replace moves it to $dir/previous" >&2
  exit 1
fi

rm -rf "$stage"
trap 'rm -rf "$stage"' EXIT
install -d -m 0711 "$stage"
tar -x -C "$stage" --no-same-owner --no-same-permissions --delay-directory-restore \
  --wildcards --no-wildcards-match-slash \
  --exclude='var/lib/agave/acme' --exclude='home/t-infra/.cache' -f -
for p in var/lib/agave-priv var/lib/agave-recipes; do
  [ ! -L "$stage/$p" ] || { echo "agave-import: $p is a link in the tar" >&2; exit 1; }
done
for p in var var/lib var/lib/agave home home/$tenant; do
  [ -d "$stage/$p" ] && [ ! -L "$stage/$p" ] || { echo "agave-import: no directory $p in the tar" >&2; exit 1; }
done
[ -f "$stage/var/lib/agave/state.db" ] && [ ! -L "$stage/var/lib/agave/state.db" ] ||
  { echo "agave-import: no var/lib/agave/state.db in the tar" >&2; exit 1; }
# Before anything changes owner: no file shared between trees of different
# owners, nothing but files and directories in root's tree (sshd reads the
# tunnel keys there, the server's root part writes them), no devices.
if [ -n "$(find "$stage/var" ! -type d -links +1 -print -quit)" ]; then
  echo "agave-import: a hard link below var in the tar" >&2
  exit 1
fi
# a pipe in the home (a tool's) is nothing to keep
find "$stage/home/$tenant" -type p -delete
if [ -n "$(find "$stage/var/lib/agave-priv" ! -type d ! -type f -print -quit 2>/dev/null)" ] ||
  [ -n "$(find "$stage" ! -type d ! -type f ! -type l -print -quit)" ]; then
  echo "agave-import: a link in var/lib/agave-priv or a special file in the tar" >&2
  exit 1
fi
# The places keys are removed from and secrets are read from are real
# directories: a link would lead the clean-up elsewhere, into the live home.
for p in .ssh .ssh/config.d .ssh/previous .config .config/age .config/sops .config/sops/age .age fleet fleet/secrets; do
  [ ! -L "$stage/home/$tenant/$p" ] || { echo "agave-import: ~/$p is a link in the tar" >&2; exit 1; }
done
chmod 0711 "$stage/var" "$stage/var/lib" "$stage/home"
install -d "$stage/var/lib/agave-priv" "$stage/var/lib/agave-recipes"
chown -R agave:agave "$stage/var/lib/agave" "$stage/var/lib/agave-recipes"
chown -R root:root "$stage/var/lib/agave-priv"
chown -R $tenant:$tenant "$stage/home/$tenant"
chmod 0700 "$stage/var/lib/agave" "$stage/home/$tenant"
chmod -R u=rwX,go=rX "$stage/var/lib/agave-priv" "$stage/var/lib/agave-recipes"

# From here on whatever walks a tree runs as the tree's owner, so a link in
# it leads nowhere its owner could not go.
as() { # user, command...
  local u=$1
  shift
  setpriv --reuid="$u" --regid="$u" --clear-groups --no-new-privs -- "$@"
}

# The database: a server opens only the schemas it knows, never a newer one.
db=$stage/var/lib/agave/state.db
version=$(as agave sqlite3 "$db" 'PRAGMA user_version')
if [ "$version" -lt "$AGAVE_SCHEMA_MIN" ] || [ "$version" -gt "$AGAVE_SCHEMA_MAX" ]; then
  echo "agave-import: state.db is at schema $version, this server opens $AGAVE_SCHEMA_MIN to $AGAVE_SCHEMA_MAX: update the flake input agave first" >&2
  exit 1
fi
[ "$(as agave sqlite3 "$db" 'PRAGMA integrity_check')" = ok ] ||
  { echo "agave-import: state.db is damaged" >&2; exit 1; }
# upstream has none; one could put rows back below
[ "$(as agave sqlite3 "$db" "SELECT count(*) FROM sqlite_master WHERE type = 'trigger'")" = 0 ] ||
  { echo "agave-import: state.db has triggers" >&2; exit 1; }
# Sign-ins, one-time codes and signing keys: of the old address, and known to
# whoever has a copy of the old state. The server makes new keys; members
# sign in again.
tables=(sessions visitor_sessions app_sessions app_codes oidc_codes oidc_tokens oidc_key
  oauth_requests oauth_sessions oauth_key push_key push_subscriptions stick_key dongle_tokens)
for t in "${tables[@]}"; do
  if [ -n "$(as agave sqlite3 "$db" "SELECT 1 FROM sqlite_master WHERE lower(name) = '$t'")" ]; then
    as agave sqlite3 -cmd 'PRAGMA secure_delete = ON' "$db" "DELETE FROM $t" >/dev/null
  fi
done
# counted once nothing is deleted any more
for t in "${tables[@]}"; do
  n=$(as agave sqlite3 "$db" "SELECT count(*) FROM $t" 2>&1 || true)
  [ "$n" = 0 ] || [[ $n == *"no such table"* ]] ||
    { echo "agave-import: could not clear $t in state.db" >&2; exit 1; }
done
as agave sqlite3 "$db" 'VACUUM; PRAGMA wal_checkpoint(TRUNCATE)' >/dev/null

# The home's private keys: the instance's own places, then whatever else in
# .ssh and .config looks like one.
read -ra key_paths <<<"$AGAVE_KEY_PATHS"
# shellcheck disable=SC2016
as $tenant bash -euo pipefail -c '
  cd "$1"; shift
  for f in "$@" .config/age .config/sops .age .ssh/previous .ssh/config.d/previous-keys; do
    if [ -e "$f" ] || [ -L "$f" ]; then rm -rf -- "$f"; echo "left out: $f"; fi
    rm -f -- "$f.pub"
  done
  for d in .ssh .config; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    { grep -rlZE -e "-----BEGIN [A-Z ]*PRIVATE KEY-----|AGE-(SECRET-KEY|PLUGIN)-" -- "$d" || true; } |
      while IFS= read -r -d "" f; do
        rm -f -- "$f" "$f.pub"
        echo "left out: $f"
      done
  done
  { grep -rlIZE -e "^-----BEGIN [A-Z ]*PRIVATE KEY-----|^AGE-SECRET-KEY-(PQ-)?1" -- . || true; } |
    while IFS= read -r -d "" f; do echo "kept, but holds a private key: $f"; done
' import "$stage/home/$tenant" "${key_paths[@]}"

# The order of a key change: everything the old identity opened must be open
# to this instance's identity before the old one goes.
if ! as $tenant env HOME="$stage/home/$tenant" agave-rekey check "$stage/home/$tenant/fleet" <"$identity"; then
  echo "agave-import: re-encrypt these for this instance's age recipient first (docs/agave-roman.md, \"Keys\"), then export again" >&2
  exit 1
fi

# In place. While $dir/moving exists nothing of Agave starts (./state.nix),
# and previous holds the state from before: a run that was cut off is
# repeated with --replace and keeps that, not the half-moved trees (where
# there was no state before, they are what previous gets).
systemctl stop agave.service agave-setup.service agave-tenant-keys.service
systemctl stop 'agave-agent*' 2>/dev/null || true
if [ ! -e "$dir/moving" ]; then
  rm -rf "$dir/previous.old" "$dir/previous.new"
  install -d -m 0700 "$dir/previous.new"
  [ ! -e "$dir/previous" ] || mv "$dir/previous" "$dir/previous.old"
  mv "$dir/previous.new" "$dir/previous"
  touch "$dir/moving"
fi
rm -f "$marker"
# whatever else of the tenant's still runs (terminals, tools)
pkill -KILL -u $tenant || true
for p in var/lib/agave var/lib/agave-priv var/lib/agave-recipes home/$tenant; do
  if [ -e "$dir/previous/$p" ]; then
    # of the import that was cut off
    rm -rf "/${p:?}"
  elif [ -e "/$p" ]; then
    mkdir -p "$dir/previous/$(dirname "$p")"
    mv "/$p" "$dir/previous/$p"
  fi
  mv "$stage/$p" "/$p"
done
chmod 0755 /var/lib/agave-priv /var/lib/agave-recipes
date +%s >"$marker"
rm -f "$dir/moving"
rm -rf "$dir/previous.old"
systemctl start agave-tenant-keys.service agave-setup.service agave.service
echo "imported (schema $version), Agave started"
