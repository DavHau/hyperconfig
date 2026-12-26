# pebble-link-dev [release|debug]: the edit/test loop of the phone app, outside
# the Nix sandbox. Run it at the root of a hyperconfig checkout; it prints the
# APK's path, which goes into ../e2e/run.py --apk.
#
# One gradle tree per checkout is kept in $PEBBLE_LINK_DEV (default
# ~/.cache/pebble-link-dev), so only what changed is built again. The first run
# builds everything. `release` is what ships (R8 included) minus the lint pass,
# `debug` also skips R8. What reaches the phone always comes from
# `nix build .#pebble-link-apk`; the end-to-end test has to pass on that one.
here=$PWD/modules/nixos/pebble-link/android
[ -d "$here/link" ] || { echo "run this at the root of a hyperconfig checkout" >&2; exit 1; }
variant=${1:-release}
case $variant in release | debug) ;; *) echo "usage: pebble-link-dev [release|debug]" >&2; exit 1 ;; esac

root=${PEBBLE_LINK_DEV:-${XDG_CACHE_HOME:-$HOME/.cache}/pebble-link-dev}/$(printf %s "$PWD" | sha256sum | cut -c1-12)
mkdir -p "$root"
exec 9>"$root/lock"
flock -w 10 9 || { echo "another build runs in $root" >&2; exit 1; }

# Upstream or the patches changed: refresh the sources, keep the build output.
stamp="$UPSTREAM $(cat "$here"/patches/* | sha256sum)"
if [ "$(cat "$root/stamp" 2>/dev/null)" != "$stamp" ]; then
  rm -f "$root/stamp"
  rm -rf "$root/fresh"
  cp -r --no-preserve=mode "$UPSTREAM" "$root/fresh"
  for p in "$here"/patches/*; do patch -s -d "$root/fresh" -p1 <"$p"; done
  mkdir -p "$root/tree"
  rsync -rc --delete --exclude=/link --exclude=/.git --exclude=build/ --exclude=.gradle/ --exclude=.kotlin/ --exclude=.cxx/ \
    "$root/fresh/" "$root/tree/"
  rm -rf "$root/fresh"
  [ -d "$root/tree/.git" ] || {
    git -C "$root/tree" init -q
    git -C "$root/tree" -c user.email=b@b -c user.name=b commit -q --allow-empty -m build
  }
  echo "$stamp" >"$root/stamp"
fi
rsync -rc --delete --chmod=u+w --exclude=/build "$here/link/" "$root/tree/link/"

export GRADLE_USER_HOME=$root/gradle-home
cd "$root/tree"
# The daemon (several GB) stays for the next build and leaves after 15 idle minutes.
run=()
if systemctl --user show-environment >/dev/null 2>&1; then
  run=(systemd-run --user --scope --quiet -p MemoryMax=12G -p CPUWeight=50)
fi
"${run[@]}" nice -n 10 gradle --console=plain --max-workers=8 --configuration-cache --build-cache \
  -Dorg.gradle.daemon.idletimeout=900000 "${FLAGS[@]}" \
  -x lintVitalRelease ":androidApp:assemble${variant^}" >&2 9>&-
echo "$root/tree/androidApp/build/outputs/apk/$variant/androidApp-$variant$([ "$variant" = debug ] || echo -unsigned).apk"
