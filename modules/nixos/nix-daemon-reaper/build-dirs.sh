# nix-build-dirs-clean (./default.nix, hourly): removes the build
# directories killed nix-daemon workers left in $builds.
#
# A process that builds names them nix-<its pid>-<number> and removes them
# itself, unless it is killed. With it gone, nothing in there is of use: the
# builder dies with it, and no output could be registered any more. A
# directory kept for its user (--keep-failed) was opened from 0700 to 0755
# by nix: it stays for $kept days after that (ctime: reading doesn't move it).
builds=${1:-/nix/var/nix/builds}
kept=${2:-7}
failed=0
for d in "$builds"/nix-*; do
  [[ ${d##*/} =~ ^nix-([0-9]+)-[0-9]+$ ]] || continue
  [ ! -e "/proc/${BASH_REMATCH[1]}" ] || continue
  if [ -L "$d" ] || [ ! -d "$d" ]; then continue; fi
  read -r mode changed < <(stat -c '%a %Z' "$d") || continue
  if ((8#$mode & 8#055)) && ((EPOCHSECONDS - changed < kept * 86400)); then continue; fi
  # only root writes $builds; what is below may be hostile: rm follows no
  # symlink and stays on this filesystem
  if rm -rf --one-file-system -- "$d"; then
    echo "removed $d: its nix-daemon worker is gone"
  else
    failed=1
  fi
done
exit "$failed"
