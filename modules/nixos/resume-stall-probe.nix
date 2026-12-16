# Name what blocks the machine right after a resume (amy).
#
# In 5 of 16 resumes on amy (Dec 2026) every process systemd started in the
# first ~20 ms after "PM: suspend exit" waited 3.8 or 10 s before it ran a
# single line (empty unit scripts included), while processes started a
# moment later ran normally; the screen stayed black and the lock screen
# deaf for that long. The journal alone cannot say who held them. One
# suspect, amd-pstate-resume-fix's driver re-init, now only runs when the
# CPU is really stuck (./amd-pstate-resume-fix.nix); the other is a ZFS
# write held across the suspend. This probe tells them apart on the next
# stalled resume.
#
# A resident bash loop (it never forks or execs, so it keeps working while
# process creation itself is stuck) wakes every 2 s. When the wall clock
# jumped by more than 10 s (a resume), it scans /proc every 0.2 s for 20 s
# for tasks in D state. A task counts once the same pid has been in D for
# 2 s; short waits (a vblank flip, drm_atomic_helper_wait_for_flip_done, is
# in D on most scans at idle) are left out. The first time one counts, the
# probe logs the long waiters (pid, name, wait channel) and asks the kernel
# for the stacks of all blocked tasks once (sysrq `w`, written to
# /proc/sysrq-trigger as root: works whatever kernel.sysrq allows the
# keyboard; `w` only dumps). Read it with
#   journalctl -u resume-stall-probe --since <resume>
#   journalctl -k --since <resume> | grep -A40 'blocked state'
# (`-u X -k` together would AND the two filters and show nothing.)
# Remove the unit once it has named the culprit.
{ pkgs, ... }:
let
  probe = pkgs.writeShellScript "resume-stall-probe" ''
    set -u
    fifo=$RUNTIME_DIRECTORY/tick
    [ -p "$fifo" ] || ${pkgs.coreutils}/bin/mkfifo "$fifo"
    exec {tick}<>"$fifo"

    # Sets `ms` (wall clock). No $(...): a subshell is a fork, and forks are
    # exactly what may hang during the stall.
    now() { local t=''${EPOCHREALTIME/./}; ms=$(( t / 1000 )); }

    # first_seen[pid] = ms when this pid was first seen in D in an unbroken
    # run of scans; `long` = "pid:comm:wchan:N ms ..." of those in D >= 2 s.
    declare -A first_seen
    scan() {
      local f line rest st pid comm wchan
      local -A cur=()
      long=""
      for f in /proc/[0-9]*/stat; do
        read -r line < "$f" 2>/dev/null || continue
        rest=''${line##*) }
        st=''${rest%% *}
        [ "$st" = D ] || continue
        pid=''${line%% *}
        cur[$pid]=1
        [ -n "''${first_seen[$pid]:-}" ] || first_seen[$pid]=$ms
        [ $(( ms - first_seen[$pid] )) -ge 2000 ] || continue
        comm=''${line#*(}; comm=''${comm%)*}
        # wchan has no trailing newline: read returns 1 but fills the var
        wchan=""; read -r wchan < "/proc/$pid/wchan" 2>/dev/null || true
        long+="$pid:$comm:''${wchan:-?}:$(( ms - first_seen[$pid] ))ms "
      done
      for pid in "''${!first_seen[@]}"; do
        [ -n "''${cur[$pid]:-}" ] || unset "first_seen[$pid]"
      done
    }

    now; last=$ms
    while :; do
      read -r -t 2 -u "$tick" _ || true
      now
      gap=$(( ms - last ))
      last=$ms
      [ "$gap" -gt 10000 ] || continue

      echo "resume detected (clock jumped $(( gap / 1000 )) s); watching blocked tasks for 20 s"
      first_seen=()
      start=$ms; dumped=0; t=0; reported=0
      while [ "$t" -lt 20000 ]; do
        now; t=$(( ms - start ))
        scan
        if [ -n "$long" ]; then
          if [ "$dumped" = 0 ]; then
            echo "+$t ms blocked for 2 s or more: $long"
            echo "+$t ms dumping blocked-task stacks to the kernel log (sysrq w)"
            echo w > /proc/sysrq-trigger
            dumped=1
          fi
          reported=1
        elif [ "$reported" = 1 ]; then
          echo "+$t ms no long-blocked tasks any more"
          reported=0
        fi
        read -r -t 0.2 -u "$tick" _ || true
      done
      [ "$dumped" = 1 ] || echo "resume watch done: no task blocked for 2 s"
      now; last=$ms
    done
  '';
in
{
  systemd.services.resume-stall-probe = {
    description = "Log what blocks the machine right after a resume";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = probe;
      RuntimeDirectory = "resume-stall-probe";
      Restart = "always";
      RestartSec = 5;
      Nice = -5;
    };
  };
}
