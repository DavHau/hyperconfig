# restart-needed: is a reboot owed? The fleet's one rule, used by the
# taskbar badge, the textfile metric behind the "server left on an old
# kernel" alert, and both deploy paths (../infra-space/auto-deploy and the
# skill's deploy-parallel.sh run this very file on the target): the booted
# system's kernel, initrd, kernel modules (out-of-tree drivers such as
# NVIDIA included: a new driver build changes kernel-modules) or
# kernel-params differ from the other system's.
#
#   restart-needed                 prints "Restart Needed" when owed, nothing else
#   restart-needed --check         no output; exit 0 when owed, 1 when not
#   restart-needed --why [B C]     the differing parts, one per line (kernel,
#                                  initrd, kernel-modules, kernel-params);
#                                  exit 0 when owed, 1 when not
#   restart-needed --prom          Prometheus text: restart_needed 0|1, and
#                                  boot_entry_pending 0|1 (the boot default,
#                                  /nix/var/nix/profiles/system or
#                                  RESTART_NEEDED_DEFAULT, has other boot parts
#                                  than the booted system: a deploy wrote a
#                                  boot entry that was never booted, e.g. a
#                                  reboot waiter that stopped before rebooting),
#                                  and reboot_scheduled 0|1 (auto-deploy's
#                                  reboot waiter, auto-deploy-reboot.timer or
#                                  .service, is active; RESTART_NEEDED_SCHEDULED
#                                  = 1/0 overrides it for the tests)
#
# B and C default to /run/booted-system and /run/current-system (or
# RESTART_NEEDED_BOOTED / RESTART_NEEDED_CURRENT, ./test.nix); a deploy
# passes the toplevel it is about to activate as C.
mode=${1:-}
booted=${RESTART_NEEDED_BOOTED:-/run/booted-system}
current=${RESTART_NEEDED_CURRENT:-/run/current-system}
default=${RESTART_NEEDED_DEFAULT:-/nix/var/nix/profiles/system}
if [ "$mode" = --why ] && [ $# -ge 3 ]; then
  booted=$2
  current=$3
  # the deploy tools' form: a missing system is an error, never "not owed"
  for s in "$booted" "$current"; do
    [ -e "$s" ] || { echo "restart-needed: $s does not exist" >&2; exit 2; }
  done
fi

parts() {
  [ -e "$booted" ] && [ -e "$current" ] || return 0
  local f
  for f in kernel initrd kernel-modules; do
    [ "$(readlink -f "$booted/$f")" = "$(readlink -f "$current/$f")" ] || echo "$f"
  done
  # a plain file in each toplevel: compare the contents
  [ "$(cat "$booted/kernel-params" 2>/dev/null)" = "$(cat "$current/kernel-params" 2>/dev/null)" ] || echo kernel-params
}

# auto-deploy's reboot waiter (../infra-space/auto-deploy: a timer, then the
# waiting service) is active
scheduled() {
  if [ -n "${RESTART_NEEDED_SCHEDULED:-}" ]; then
    [ "$RESTART_NEEDED_SCHEDULED" = 1 ]
    return
  fi
  systemctl is-active --quiet auto-deploy-reboot.timer || systemctl is-active --quiet auto-deploy-reboot.service
}

why=$(parts)
case "$mode" in
  --check) [ -n "$why" ] ;;
  --why)
    [ -z "$why" ] || echo "$why"
    [ -n "$why" ]
    ;;
  --prom)
    echo "# TYPE restart_needed gauge"
    if [ -n "$why" ]; then echo "restart_needed 1"; else echo "restart_needed 0"; fi
    # the same rule against the boot default: an entry written by
    # `switch-to-configuration boot` (a reboot deploy) but never booted
    pending=$(current=$default parts)
    echo "# TYPE boot_entry_pending gauge"
    if [ -n "$pending" ]; then echo "boot_entry_pending 1"; else echo "boot_entry_pending 0"; fi
    echo "# TYPE reboot_scheduled gauge"
    if scheduled; then echo "reboot_scheduled 1"; else echo "reboot_scheduled 0"; fi
    ;;
  "") if [ -n "$why" ]; then echo "Restart Needed"; fi ;;
  *)
    echo "usage: restart-needed [--check | --why [BOOTED CURRENT] | --prom]" >&2
    exit 2
    ;;
esac
