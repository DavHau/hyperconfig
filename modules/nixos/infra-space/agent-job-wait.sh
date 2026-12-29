# <job>-wait <deadline-epoch> <units> <locks>: what an agent job
# (./agent-job.nix) waits for before it starts: other jobs' units (`after`)
# and their locks (`waitFor`), each a space-separated list, all together
# until ONE deadline. Prints what is still busy then (the run starts anyway,
# its prompt says BUSY=), nothing when all are done. Holds no lock.
#
# The units are waited for here, not with systemd's After=: a oneshot
# ordered after a running one stays queued without starting its script, so
# no timeout of ours ever ran (2026-12-28: auto-deploy, due 04:39, sat behind
# cve-watch, which sat behind the bump; cve-watch alone may take 12 h).
set -uo pipefail

[ $# = 3 ] || { echo "usage: @name@-wait <deadline> <units> <locks>" >&2; exit 2; }
deadline=$1
read -ra units <<<"$2"
read -ra locks <<<"$3"
busy=()

left() { local l=$((deadline - $(date +%s))); echo $((l > 0 ? l : 0)); }
# running, or its start still queued (behind the gateway's, at boot), or its
# <job>-resume is just deciding whether to start it (./agent-job.nix). That
# one counts only after the boot: until then it waits for the boot's end,
# and so for a job that is queued already, maybe this one.
running() {
  case "$(systemctl show -p ActiveState --value "${1%.service}-resume.service" 2>/dev/null)" in
    active | activating)
      case "$(systemctl is-system-running 2>/dev/null)" in
        initializing | starting) ;;
        *) return 0 ;;
      esac
      ;;
  esac
  [ "$(systemctl show -p ActiveState --value "$1" 2>/dev/null)" = activating ] ||
    [ "$(systemctl show -p Job --value "$1" 2>/dev/null || echo 0)" -gt 0 ] 2>/dev/null
}

for u in "${units[@]}"; do
  # Its timer is due within 20 min (missed nights: the Persistent= timers
  # fire at boot, each with its random delay): let it start first.
  while [ "$(left)" -gt 0 ] && ! running "$u"; do
    next=$(systemctl show -p NextElapseUSecRealtime --value "${u%.service}.timer" 2>/dev/null)
    case "$next" in "" | n/a) break ;; esac
    due=$(date -d "$next" +%s 2>/dev/null) || break
    [ "$due" -le $(($(date +%s) + 1200)) ] || break
    sleep 1
  done
  while running "$u" && [ "$(left)" -gt 0 ]; do sleep 1; done
  if running "$u"; then
    echo "@name@: $u still runs at the deadline, starting anyway (BUSY)" >&2
    busy+=("$u")
  fi
done
for l in "${locks[@]}"; do
  [ -e "$l" ] || continue
  if ! flock -w "$(left)" "$l" true; then
    echo "@name@: $l still held at the deadline, starting anyway (BUSY)" >&2
    busy+=("$l")
  fi
done
echo "${busy[*]}"
