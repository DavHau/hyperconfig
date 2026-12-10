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
#   restart-needed --prom          Prometheus text: restart_needed 0|1
#
# B and C default to /run/booted-system and /run/current-system (or
# RESTART_NEEDED_BOOTED / RESTART_NEEDED_CURRENT, ./test.nix); a deploy
# passes the toplevel it is about to activate as C.
mode=${1:-}
booted=${RESTART_NEEDED_BOOTED:-/run/booted-system}
current=${RESTART_NEEDED_CURRENT:-/run/current-system}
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
    ;;
  "") if [ -n "$why" ]; then echo "Restart Needed"; fi ;;
  *)
    echo "usage: restart-needed [--check | --why [BOOTED CURRENT] | --prom]" >&2
    exit 2
    ;;
esac
