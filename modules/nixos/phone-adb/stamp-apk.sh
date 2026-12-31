#!/usr/bin/env bash
# stamp-apk IN OUT <config.json: puts the server's address and certificate into an unsigned APK
# (as ../pebble-link/stamp-apk.sh does for its app). Everything else stays byte for byte what gradle
# built, so the tested code is the shipped code.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/assets"
cat >"$tmp/assets/phone-adb.json"
touch -d @315532800 "$tmp/assets/phone-adb.json"
cp "$1" "$tmp/app.apk"
chmod u+w "$tmp/app.apk"
(cd "$tmp" && zip -q -X -D app.apk assets/phone-adb.json)
zipalign -f -P 16 4 "$tmp/app.apk" "$2"
