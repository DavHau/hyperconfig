#!/usr/bin/env bash
# Post-deploy check of the vault's WebDAV (docs/nuvio-tv.md, WebDAV), on som
# as root: `ssh som.d bash -s < modules/nixos/nuvio-addon/webdav-probe.sh`.
# Makes a WebDAV password for the probe account `webdav-probe` through the
# setup page's socket (what nginx does after pocket-id), then, through the
# PUBLIC URL: no login 401, wrong login 401, plain http 400, PROPFIND lists
# the vault, the biggest file of a film read with a Range at the start and
# in the middle (206), writes 403, rclone lists; at the end (also on
# failure) switches the probe's WebDAV off and revokes its add-on address.
# Prints statuses, counts and sizes only: the password lives in a 0700
# temporary directory that is deleted at the end.
set -euo pipefail
umask 077
sock=/run/nuvio-addon/page.sock
acct=webdav-probe
url=https://tv.davhau.com/webdav/
tmp=$(mktemp -d)
page() { curl -s --unix-socket "$sock" -H "X-Nuvio-Account: $1" http://x/setup/; }
csrf() { page "$1" | grep -o 'name=csrf value="[0-9a-f]*"' | head -1 | grep -o '[0-9a-f]\{64\}'; }
post() { curl -s -o "${4:-/dev/null}" -w '%{http_code}' --unix-socket "$sock" -H "X-Nuvio-Account: $1" \
  -H 'Content-Type: application/x-www-form-urlencoded' --data "csrf=$(csrf "$1")&$3" "http://x$2"; }
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
cleanup() {
  set +e
  echo "probe WebDAV off: HTTP $(post "$acct" /setup/dav "action=off")"
  [ -s "$tmp/netrc" ] && echo "afterwards: $(code --netrc-file "$tmp/netrc" -X PROPFIND "$url") (want 401)"
  echo "probe address revoked: HTTP $(post dave /setup/admin "account=$acct&action=revoke")"
  rm -rf "$tmp"
}
trap cleanup EXIT

# a probe revoked by an earlier run is restored first (no-op otherwise)
post dave /setup/admin "account=$acct&action=restore" >/dev/null
page "$acct" >/dev/null
st=$(post "$acct" /setup/dav "action=new" "$tmp/page")
grep -o '<code id=davpw>[a-z0-9]*</code>' "$tmp/page" | sed 's/<[^>]*>//g' | tr -d '\n' > "$tmp/pw"
rm -f "$tmp/page"
echo "new password: HTTP $st, length $(wc -c < "$tmp/pw")"
[ "$(wc -c < "$tmp/pw")" = 20 ] || { echo "FAIL: no password"; exit 1; }
printf 'machine tv.davhau.com login %s password %s\n' "$acct" "$(cat "$tmp/pw")" > "$tmp/netrc"
auth=(--netrc-file "$tmp/netrc")

echo "no login:    $(code -X PROPFIND "$url")  (want 401)"
echo "wrong login: $(code -X PROPFIND -u "$acct:wrongwrongwrongwrong" "$url")  (want 401)"
echo "plain http:  $(code -X PROPFIND "${url/https/http}")  (want 400)"
curl -s "${auth[@]}" -X PROPFIND -H 'Depth: 1' -o "$tmp/root" -w 'PROPFIND /webdav/: %{http_code}\n' "$url"
mapfile -t dirs < <(grep -o -E '<(\w+:)?href[^>]*>[^<]*<' "$tmp/root" | sed -E 's/<[^>]*>//; s/<$//' | tail -n +2)
echo "films (folders): ${#dirs[@]}"
[ "${#dirs[@]}" -gt 0 ] || { echo "FAIL: empty vault listing"; exit 1; }
# the biggest file of the first folder that has one
best=""
for d in "${dirs[@]}"; do
  curl -s "${auth[@]}" -X PROPFIND -H 'Depth: 1' -o "$tmp/dir" "https://tv.davhau.com$d"
  best=$(python3 - "$tmp/dir" <<'EOF'
import re, sys
x = open(sys.argv[1]).read()
r = []
for m in re.finditer(r"<(?:\w+:)?response\b[^>]*>(.*?)</(?:\w+:)?response>", x, re.S):
    h = re.search(r"<(?:\w+:)?href\b[^>]*>([^<]*)<", m.group(1)).group(1)
    n = re.search(r"<(?:\w+:)?getcontentlength\b[^>]*>(\d+)<", m.group(1))
    if n:
        r.append((int(n.group(1)), h))
if r:
    print("%d %s" % max(r))
EOF
)
  [ -n "$best" ] && break
done
[ -n "$best" ] || { echo "FAIL: no file in any folder"; exit 1; }
size=${best%% *}; href=${best#* }
echo "file: $((size / 1048576)) MiB"
mid=$((size / 2))
curl -s "${auth[@]}" -r 0-1048575 -o /dev/null -w 'Range start: %{http_code} %{size_download} B in %{time_total}s\n' --max-time 120 "https://tv.davhau.com$href"
curl -s "${auth[@]}" -r "$mid-$((mid + 1048575))" -o /dev/null -w 'Range middle: %{http_code} %{size_download} B in %{time_total}s\n' --max-time 120 "https://tv.davhau.com$href"
echo "PUT:         $(code "${auth[@]}" -X PUT --data x "${url}x.txt")  (want 403)"
echo "DELETE:      $(code "${auth[@]}" -X DELETE "https://tv.davhau.com$href")  (want 403)"
if command -v nix >/dev/null; then
  rclone=$(nix build --no-link --print-out-paths nixpkgs#rclone.out)/bin/rclone
  # the password through the environment, never on a command line
  RCLONE_WEBDAV_PASS=$("$rclone" obscure - < "$tmp/pw")
  export RCLONE_WEBDAV_PASS RCLONE_WEBDAV_URL=$url RCLONE_WEBDAV_USER=$acct
  echo "rclone lsf: $("$rclone" --config /dev/null lsf :webdav: | wc -l) entries"
fi
