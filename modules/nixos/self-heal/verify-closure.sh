#!/usr/bin/env bash
# verify-closure: before a machine boots or switches into a new system,
# check that the store paths the new system brings (its closure minus the
# running and booted systems' closures) are intact on disk, repair the ones
# that are not, and refuse when that fails (docs/self-heal.md, part 7).
#
# Why: Nix registers a path as valid in its database before the file
# contents are durable on disk (unless fsync-store-paths is on). A crash or
# power cut shortly after a copy leaves "valid" paths with empty or
# truncated files; Nix never looks again, and the next boot runs them
# (vit 2026-12-16: an empty /etc/dbus-1/system.conf, no D-Bus, no network).
#
#   verify-closure.sh NEW_TOPLEVEL [SUBSTITUTER...]
#
# Runs as root on the target, with the nix on PATH (the deploy tools pipe
# it over ssh and run it with the RUNNING system's nix; the pre-switch
# check runs it from the new system). SUBSTITUTERS: where to fetch intact
# copies from (the fleet's harmonia caches, http://<m>.d:5000); none = the
# machine's configured substituters. Signatures stay required.
# Exit: 0 intact (or repaired), 9 corrupt and not repairable (prints
# REBOOT-REFUSED-CORRUPT), 2 the check itself failed (callers decide).
set -u
new=${1:?usage: verify-closure.sh NEW_TOPLEVEL [SUBSTITUTER...]}
shift
subs="$*"
tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT
# Verified once per boot (a deploy tool runs this before the switch, the
# pre-switch check again): /run is empty after any crash or reboot, the
# only events that corrupt a path behind Nix's back.
stamp=/run/selfheal/verified/$(basename "$new")
if [ -e "$stamp" ] && [ -z "${VERIFY_CLOSURE_FORCE:-}" ]; then
  echo "verify-closure: $(basename "$new") already verified in this boot"
  exit 0
fi
ok() { mkdir -p /run/selfheal/verified 2>/dev/null && : >"$stamp" 2>/dev/null; exit 0; }

base=()
for b in ${VERIFY_CLOSURE_BASE:-/run/current-system /run/booted-system}; do
  [ -e "$b" ] && base+=("$b")
done
nix-store -qR "$new" | sort -u >"$tmp/new" || { echo "verify-closure: cannot list the closure of $new" >&2; exit 2; }
if [ "${#base[@]}" -gt 0 ]; then
  nix-store -qR "${base[@]}" | sort -u >"$tmp/base" || { echo "verify-closure: cannot list the running closure" >&2; exit 2; }
else
  : >"$tmp/base"
fi
comm -23 "$tmp/new" "$tmp/base" >"$tmp/check"
n=$(wc -l <"$tmp/check")
[ "$n" -gt 0 ] || { echo "verify-closure: no new paths in $new"; ok; }

# hash every file against the database's NAR hash (--no-trust: skip the
# signature check, local builds are unsigned; the only
# check that sees a path Nix calls valid but whose contents are gone).
verify() { # LIST BADFILE -> rc 0 all intact, 1 some bad (listed), 2 verify failed without naming one
  local out rc
  out=$(nix --extra-experimental-features nix-command store verify --no-trust --stdin <"$1" 2>&1)
  rc=$?
  {
    echo "$out" | sed -n "s/^path '\(\/nix\/store\/[^']*\)' was modified!.*/\1/p; s/^path '\(\/nix\/store\/[^']*\)' disappeared.*/\1/p"
    # a file or path missing: an error line naming it (the store may sit
    # under a chroot prefix: match the hash-name part)
    [ "$rc" = 0 ] || echo "$out" | grep -E "^error|cannot|No such file" | grep -oE "/nix/store/[a-z0-9]{32}-[^/' \"]+" | sort -u | grep -Fxf "$1"
  } | sort -u >"$2"
  [ "$rc" = 0 ] && return 0
  [ -s "$2" ] && return 1
  echo "$out" | tail -n 3 >&2
  return 2
}
verify "$tmp/check" "$tmp/bad"
case $? in
  0) echo "verify-closure: $n new paths of $(basename "$new") intact"; ok ;;
  2) echo "verify-closure: nix store verify failed on $n paths without naming one" >&2; exit 2 ;;
esac
nbad=$(wc -l <"$tmp/bad")
echo "verify-closure: $nbad of $n new paths CORRUPT on disk:"
head -n 20 "$tmp/bad" | sed 's/^/  /'
# nix-store --repair-path re-fetches a path that is already valid (a
# `nix copy --repair` to the machine does NOT: copyPaths skips valid paths)
opts=()
[ -z "$subs" ] || opts=(--option substituters "$subs")
xargs -r nix-store "${opts[@]}" --repair-path <"$tmp/bad" >"$tmp/repair.log" 2>&1 ||
  { echo "verify-closure: repair failed:"; tail -n 5 "$tmp/repair.log" | sed 's/^/  /'; }
if ! verify "$tmp/bad" "$tmp/still"; then
  [ -s "$tmp/still" ] || cp "$tmp/bad" "$tmp/still"
  echo "REBOOT-REFUSED-CORRUPT $(wc -l <"$tmp/still") store paths of $(basename "$new") are corrupt and could not be repaired: $(head -n 5 "$tmp/still" | tr '\n' ' ')"
  exit 9
fi
echo "verify-closure: repaired $nbad paths; all $n new paths intact"
ok
