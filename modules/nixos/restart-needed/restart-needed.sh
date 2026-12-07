# restart-needed: is a reboot owed? The standard NixOS test: the booted
# system's kernel, initrd or kernel modules differ from the current
# system's (a switch to a new kernel without a reboot).
#
#   restart-needed          prints "Restart Needed" when owed, nothing else
#   restart-needed --check  no output; exit 0 when owed, 1 when not
#
# RESTART_NEEDED_BOOTED / RESTART_NEEDED_CURRENT override the two system
# links (./test.nix).
booted=${RESTART_NEEDED_BOOTED:-/run/booted-system}
current=${RESTART_NEEDED_CURRENT:-/run/current-system}

owed() {
  [ -e "$booted" ] && [ -e "$current" ] || return 1
  local f
  for f in kernel initrd kernel-modules; do
    [ "$(readlink -f "$booted/$f")" = "$(readlink -f "$current/$f")" ] || return 0
  done
  return 1
}

case "${1:-}" in
  --check) owed ;;
  "") if owed; then echo "Restart Needed"; fi ;;
  *)
    echo "usage: restart-needed [--check]" >&2
    exit 2
    ;;
esac
