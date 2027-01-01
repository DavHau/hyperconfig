#!/usr/bin/env bash
# Kodi on the living-room TV: the vault in its library and a short home menu
# (./setup.py; docs/nuvio-tv.md, "Kodi"). Silent: only files are read and
# written over adb, and nothing at all while Kodi runs.
#
#   tools/tv-kodi/deploy.sh setup [account]     (default: dave)
#   tools/tv-kodi/deploy.sh stick               (the same without the vault)
#   tools/tv-kodi/deploy.sh backups
#   tools/tv-kodi/deploy.sh restore <backup>    (the way back)
#
# Runs on som as root, where dave-hermes has the only key the TV accepts.
# Every setup and restore first keeps the TV's state in
# som:/var/lib/tv-kodi-backup. The add-on code goes from the running service
# into setup.py's stdin, never into arguments or output.
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd)

if [ "${1:-}" != --on-som ]; then
  case ${1:-} in
  setup | stick | backups | restore) ;;
  *) sed -n '2,/^set /p' "$0" | grep '^#' && exit 2 ;;
  esac
  args=$*
  [[ $args =~ ^[A-Za-z0-9._\ -]+$ ]] || exit 2
  # shellcheck disable=SC2029 # $args is meant to expand here
  tar -C "$here" -cf - deploy.sh setup.py service.vault.refresh |
    ssh "${SOM:-som.d}" "bash -c 'd=\$(mktemp -d) && tar -C \$d -xf - && bash \$d/deploy.sh --on-som $args; r=\$?; rm -rf \$d; exit \$r'"
  exit
fi
shift

TV=${TV:-192.168.8.204:5555}
BASE=${BASE:-https://tv.davhau.com/kodi}
KODI=/sdcard/Kodi/.kodi
KEEP=/var/lib/tv-kodi-backup
install -d -m 0700 "$KEEP"
if [ "$1" = backups ]; then
  ls "$KEEP"
  exit
fi

P=$(nix build --no-link --print-out-paths nixpkgs#android-tools)/bin
A() { runuser -u dave-hermes -- env HOME=/home/dave-hermes PATH="$P:$PATH" adb -P 5041 "$@" </dev/null; }
T() { A -s "$TV" shell "$1"; }
W=$(mktemp -d)
# what is left on the TV's shared storage would hold the code
trap 'T "rm -rf /sdcard/Kodi/kv-new /sdcard/Kodi/kv-backup.tar" >/dev/null 2>&1 || true; A disconnect "$TV" >/dev/null 2>&1 || true; A kill-server >/dev/null 2>&1 || true; rm -rf "$W"' EXIT
chmod 0711 "$W"
A connect "$TV" >/dev/null
closed() {
  [ "$(T 'pidof org.xbmc.kodi || echo none')" = none ] || {
    echo "Kodi is running on the TV: leave it first (power symbol, Exit). Nothing was changed."
    exit 3
  }
}
closed

# what the TV has now (thumbnails and the log left out)
install -d -m 0700 -o dave-hermes "$W/pull"
T "cd $KODI && tar -cf /sdcard/Kodi/kv-backup.tar --exclude=userdata/Thumbnails --exclude=temp ." >/dev/null
A -s "$TV" pull /sdcard/Kodi/kv-backup.tar "$W/pull/now.tar" >/dev/null
T 'rm -f /sdcard/Kodi/kv-backup.tar'
mkdir "$W/old" "$W/new"
tar -C "$W/old" --no-same-owner -xf "$W/pull/now.tar"
[ -s "$W/old/userdata/guisettings.xml" ] || {
  echo "the TV's Kodi settings could not be read"
  exit 1
}
name=$(date +%Y%m%d-%H%M%S)-before-$1.tar
install -m 0600 "$W/pull/now.tar" "$KEEP/$name"
echo "backup: som:$KEEP/$name"

case $1 in
setup)
  cp -r "$W/old/." "$W/new"
  unit=$(systemctl show nuvio-addon -P ExecStart | grep -o 'argv\[\]=[^;]*' | cut -d= -f2-)
  # shellcheck disable=SC2086
  $unit --credentials /run/credentials/nuvio-addon.service --code "${2:-dave}" |
    python3 "$here/setup.py" "$W/new" "$BASE"
  ;;
stick)
  cp -r "$W/old/." "$W/new"
  python3 "$here/setup.py" "$W/new"
  ;;
restore)
  tar -C "$W/new" --no-same-owner -xf "$KEEP/$(basename "$2")"
  ;;
esac

# only what differs goes to the TV, in one step that Kodi's start ends
(cd "$W/new" && find . -type f) | while read -r f; do
  cmp -s "$W/new/$f" "$W/old/$f" || echo "$f"
done >"$W/changed"
(cd "$W/old" && find . -type f) | while read -r f; do
  [ -e "$W/new/$f" ] || echo "$f"
done >"$W/gone"
echo "files to write: $(wc -l <"$W/changed"), to remove: $(wc -l <"$W/gone")"
install -d -m 0700 -o dave-hermes "$W/push"
tar -C "$W/new" --owner=0 --group=0 -cf "$W/push/new.tar" -T "$W/changed"
cp "$W/gone" "$W/push/gone"
chown dave-hermes "$W/push/"*
T 'rm -rf /sdcard/Kodi/kv-new && mkdir /sdcard/Kodi/kv-new'
A -s "$TV" push "$W/push/new.tar" "$W/push/gone" /sdcard/Kodi/kv-new/ >/dev/null
closed
T "set -e; cd $KODI; tar -xf ../kv-new/new.tar; while read -r f; do rm -f \"\$f\"; done < ../kv-new/gone; rm -rf ../kv-new; find addons/service.vault.refresh -depth -type d -empty -delete 2>/dev/null || true"

# read back
T "cd $KODI && tar -cf /sdcard/Kodi/kv-backup.tar --exclude=userdata/Thumbnails --exclude=temp ." >/dev/null
A -s "$TV" pull /sdcard/Kodi/kv-backup.tar "$W/pull/after.tar" >/dev/null
T 'rm -f /sdcard/Kodi/kv-backup.tar'
mkdir "$W/after"
tar -C "$W/after" --no-same-owner -xf "$W/pull/after.tar"
sums() { (cd "$1" && find . -type f -exec sha256sum {} + | sort -k2); }
[ "$(sums "$W/new")" = "$(sums "$W/after")" ] || {
  echo "the TV's files differ from what was sent: run restore $name"
  exit 1
}
echo "done, read back equal. Way back: tools/tv-kodi/deploy.sh restore $name"
