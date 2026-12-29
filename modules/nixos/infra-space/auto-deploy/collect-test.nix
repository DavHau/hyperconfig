# auto-deploy.sh's detached som deploy, with ssh stubbed: `apply som
# switch|reboot --detach` leaves a pending record (pending_record);
# `collect` waits while the scheduled switch (timer) or reboot (same boot
# id) is pending, then writes the verdict line with the checks' real values
# (a FAILED selfheal confirm shows as such) and, for a switch, "done" to
# the record's status file (deploy-parallel's) exactly once: a second
# `collect --pending` (the container's start after the restart) finds
# nothing; a new failed unit gives exit 6 and says so; a record another
# collect holds is left to it (3); a record found long past its window, or
# a malformed one, is retired without a verdict.
# The detached start itself (start_detached_switch/-reboot, no hold-off):
# the record exists before the switch or reboot is scheduled, both start
# after 1 s (no 180 s, no wait for agent jobs); a caller killed right
# after scheduling (the container restart) still gets its verdict from a
# later collect; a collect started before the switch took over waits for
# it; a failed scheduling retires the record unless the target is unsure.
{ pkgs }:
pkgs.runCommand "auto-deploy-collect-test"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.gnused
      pkgs.gnugrep
      pkgs.coreutils
      pkgs.util-linux
    ];
    script = ./auto-deploy.sh;
    common = ./common.sh;
  }
  ''
    set -uo pipefail
    export script common
    work=$PWD
    cat > h.sh <<'EOF'
    steps=$WORK/steps; machines=" som vit "; rev=abc; facts=FACTS
    die() { echo "auto-deploy: $*" >&2; exit 2; }
    sleep() { echo x >> "$WORK/ticks"; }
    eval "$(sed -n '/^ask() {/,/^}/p' "$common")"
    eval "$(sed -n '/^after_switch() {/,/^}/p' "$script")"
    eval "$(sed -n '/^confirm_it() {/,/^}/p' "$script")"
    eval "$(sed -n '/^verify_after() {/,/^}/p' "$script")"
    eval "$(sed -n '/^pending_record() {/,/^}/p' "$script")"
    eval "$(sed -n '/^collect_one() {/,/^}/p' "$script")"
    eval "$(sed -n '/^retire_unscheduled() {/,/^}/p' "$script")"
    # its heredoc holds a line-leading } of its own: up to the heredoc's end
    eval "$(sed -n '/^schedule_reboot() {/,/^EOF$/p' "$script"; echo '}')"
    eval "$(sed -n '/^start_detached_switch() {/,/^}/p' "$script")"
    eval "$(sed -n '/^start_detached_reboot() {/,/^}/p' "$script")"
    holder=hermes claimed=som keep_held=
    ticks() { wc -l < "$WORK/ticks" 2>/dev/null || echo 0; }
    # som: the switch timer (or the reboot waiter) is pending for 3 polls,
    # then current=/new (a new boot id after a reboot); FAILED_AFTER adds a
    # failed unit, CONFIRM the selfheal verdict
    r() {
      local in n; in=$(cat)
      # MISS n: no answer to the first n looks after the switch; MISS_FACTS
      # and MISS_CONFIRM: to the first one of those
      case $in in
        *"# after-switch"*)
          n=$(cat "$WORK/missed" 2>/dev/null || echo 0); echo $((n + 1)) > "$WORK/missed"
          [ "$n" -ge "''${MISS:-0}" ] || return 255
          # (the real question)
          ( systemctl() { [ "$n" -lt "''${STILL:-0}" ]; }; eval "$in" )
          return ;;
        FACTS) if [ -n "''${MISS_FACTS:-}" ] && [ ! -e "$WORK/facts-missed" ]; then touch "$WORK/facts-missed"; return 255; fi ;;
        *"selfheal confirm"*)
          if [ -n "''${MISS_CONFIRM:-}" ] && [ ! -e "$WORK/confirm-missed" ]; then touch "$WORK/confirm-missed"; return 255; fi
          PATH=$WORK/there:$PATH bash -c "$in" - "$2"
          return ;;
      esac
      case $in in
        *"systemd-run --on-active="* | *"systemctl stop auto-deploy-reboot.timer"*)
          # scheduling: what exists at this moment, and how it is asked for
          ls "$steps/pending" 2>/dev/null | grep -v lock > "$WORK/at-schedule" || true
          echo "args=$*" >> "$WORK/at-schedule"
          printf '%s\n' "$in" > "$WORK/schedule-script"
          [ -z "''${SCHED_FAIL:-}" ] || return 255
          # the switch restarts the container: the caller dies right here
          [ -z "''${KILL_CALLER:-}" ] || kill -9 $$
          return 0 ;;
        *'for u in "$@"'*)
          # retire_unscheduled's look at the target
          case ''${TARGET:-idle} in
            down) return 255 ;;
            started) echo scheduled; return 0 ;;
            # a switch that ran and failed at once: no active unit, but
            # its journal since the record (the remote check prints this)
            ran) case $in in *journalctl*"--since"*) echo scheduled; return 0 ;; esac; echo b1; echo /nix/store/old; return 0 ;;
            idle) echo b1; echo /nix/store/old; return 0 ;;
          esac ;;
        *auto-deploy-switch.timer*)
          if [ -n "''${NOTYET:-}" ] && [ "$(ticks)" -lt 3 ]; then echo /nix/store/old; return 0; fi
          if [ "$(ticks)" -lt 3 ]; then echo waiting; fi
          echo /nix/store/new; return 0 ;;
        *auto-deploy-reboot.service*)
          # run the real query, so its exit status counts as over ssh:
          # is-active fails (4) once the waiter is gone (2026-12-26: read
          # as unreachable, the verdict came only at the window's end)
          n=$(ticks)
          [ "$n" -lt 100 ] || { echo "polls on after the reboot" >&2; kill -9 $$; }
          (
            cat() { if [ "$n" -lt 3 ]; then echo b1; else echo b2; fi; }
            systemctl() { [ "$n" -lt 3 ] || return 4; }
            eval "$in"
          )
          return ;;
        *is-system-running*) return 0 ;;
        *selfheal*) echo "confirm=''${CONFIRM:-ok}"; return 0 ;;
        *hermes-runtime-check*) echo hermes-runtime=ok; return 0 ;;
        *"fleet-deploy-guard"*) return 0 ;;
      esac
      case $in in
        FACTS)
          echo "current=''${RUNS:-/nix/store/new}"; echo booted=/nix/store/new; echo boot_id=b2
          echo "failed=''${FAILED_AFTER:-}"; return 0 ;;
        *readlink*) echo /nix/store/new; return 0 ;;
      esac
      return 0
    }
    case $1 in
      record) AUTO_DEPLOY_STATUS=$WORK/status pending_record som /nix/store/new "''${2:-switch}" "$(printf 'current=/nix/store/old\nboot_id=b1\nfailed=')" ;;
      start-switch) AUTO_DEPLOY_STATUS=$WORK/status start_detached_switch som /nix/store/new "$(printf 'current=/nix/store/old\nboot_id=b1\nfailed=')"; echo "rc=$?" ;;
      start-reboot) AUTO_DEPLOY_STATUS=$WORK/status start_detached_reboot som /nix/store/new "$(printf 'current=/nix/store/old\nboot_id=b1\nfailed=')" "fe80::1%br0"; echo "rc=$?" ;;
      collect) shift; for f in "$steps"/pending/*.[0-9]*; do case $f in *.lock|*.tmp) continue;; esac; [ -f "$f" ] || continue; collect_one "$f"; echo "rc=$?"; done ;;
    esac
    EOF
    export WORK=$work
    # what the machine itself has, for its confirm
    mkdir there
    printf '%s\n' '#!${pkgs.runtimeShell}' 'case $2 in */profiles/system) echo "''${PROFILE:-/nix/store/new}" ;; *) echo "''${RUNS:-/nix/store/new}" ;; esac' > there/readlink
    printf '%s\n' '#!${pkgs.runtimeShell}' 'case "$*" in confirm) [ -z "''${CONFIRM:-}" ] ;; "status --blocked") [ -z "''${BLOCKED:-}" ] || exit 3 ;; esac' > there/selfheal
    chmod +x there/*
    fail() { echo "FAIL: $*"; exit 1; }
    : > status
    bash h.sh record | tee rec.out
    grep -q '^pending=' rec.out || fail "no record"
    [ "$(ls steps/pending | grep -vc lock)" = 1 ] || fail "not one record"
    bash h.sh collect > c1.out 2>&1; cat c1.out
    grep -q '^rc=0' c1.out || fail "collect rc"
    [ "$(wc -l < ticks)" -ge 3 ] || fail "did not wait for the pending switch"
    cat status
    grep -q '^som exit=0 .*confirm=ok hermes-runtime=ok new-failed=none .*collected after the detached switch' status || fail "no verdict line"
    grep -q '^done .*(collected)' status || fail "no done line"
    # the container's start after the restart: nothing left, nothing written
    bash h.sh collect > c2.out 2>&1
    [ ! -s c2.out ] || { cat c2.out; fail "collected twice"; }
    [ "$(grep -c '^done' status)" = 1 ] || fail "done twice"
    ls steps/pending-done | grep -q '^som\.' || fail "record not in pending-done"
    # a unit failed by the switch: exit 6 in the status line
    rm -f ticks; : > status
    bash h.sh record >/dev/null
    FAILED_AFTER=foo.service bash h.sh collect > c3.out 2>&1; cat c3.out
    grep -q '^rc=6' c3.out || fail "want rc=6"
    grep -q '^som exit=6 .*new-failed=foo.service' status || fail "no exit=6 line naming the unit"
    # selfheal's confirm failed: the verdict says so (never a hardcoded ok)
    rm -f ticks; : > status
    bash h.sh record >/dev/null
    DEPLOY_CONFIRM_TIME=1 CONFIRM=FAILED bash h.sh collect > c5.out 2>&1
    grep -q '^som exit=0 .*confirm=FAILED' status || { cat status; fail "confirm=FAILED not reported"; }
    # it does not answer at first (its mesh restarts, nas 2026-12-29), nor to
    # one of the checks after that; or its switch still goes on: waited for
    for a in switch reboot; do
      # (0: a try that hangs uses up the time to ask again)
      for x in "MISS=4" "STILL=4" "MISS_FACTS=1" "MISS_FACTS=1 DEPLOY_LOOK_WAIT=0" "MISS_CONFIRM=1"; do
        rm -f ticks missed *-missed; : > status
        bash h.sh record $a >/dev/null
        env $x bash h.sh collect > c9.out 2>&1
        grep -q '^som exit=0 .*confirm=ok' status || { cat c9.out status; fail "$a, $x: a missed look counts"; }
      done
      # it never does: said so, after the limit
      rm -f ticks missed; : > status
      bash h.sh record $a >/dev/null
      t=$SECONDS
      DEPLOY_AFTER_WAIT=2 MISS=999999 bash h.sh collect > c10.out 2>&1
      grep -q '^rc=4' c10.out && grep -q '^som UNREACHABLE-AFTER-SWITCH exit=4' status || { cat c10.out status; fail "$a: a machine that is gone"; }
      [ $((SECONDS - t)) -lt 20 ] || fail "$a: no limit"
      # it comes back on the old system: no success
      rm -f ticks missed; : > status
      bash h.sh record $a >/dev/null
      MISS=4 RUNS=/nix/store/old bash h.sh collect > c11.out 2>&1
      grep -q '^som exit=5 .*current=.*confirm=n/a' status || { cat c11.out status; fail "$a: rolled back meanwhile"; }
    done
    # rolled back while it is confirmed (first the profile, then the flag)
    for x in PROFILE=/nix/store/old BLOCKED=1; do
      rm -f ticks missed; : > status
      bash h.sh record >/dev/null
      env $x bash h.sh collect > c12.out 2>&1
      grep -q '^som exit=0 .*confirm=FAILED' status || { cat c12.out status; fail "$x: confirmed"; }
    done
    rm -f missed *-missed
    # a detached reboot: waits for the new boot, verdict line, no "done"
    # (deploy-parallel wrote its own after REBOOT-SCHEDULED)
    rm -f ticks; : > status
    bash h.sh record reboot >/dev/null
    bash h.sh collect > c6.out 2>&1; cat c6.out
    grep -q '^rc=0' c6.out || fail "reboot collect rc"
    [ "$(wc -l < ticks)" -ge 3 ] || fail "did not wait for the reboot"
    grep -q '^som exit=0 .*collected after the detached reboot' status || fail "no reboot verdict"
    ! grep -q '^done' status || fail "a reboot's collect wrote done"
    # a record found long after its window: retired, no verdict
    rm -f ticks; : > status
    bash h.sh record >/dev/null
    f=$(ls steps/pending/som.* | grep -v lock | head -1)
    sed -i "s/^scheduled=.*/scheduled=$(( $(date +%s) - 20000 ))/" "$f"
    bash h.sh collect > c7.out 2>&1; cat c7.out
    grep -q 'expired unobserved' c7.out || fail "stale record judged"
    [ ! -s status ] || fail "stale record wrote a verdict"
    # a malformed record: retired, the loop goes on, nothing written
    rm -f ticks; : > status
    mkdir -p steps/pending; printf 'machine=nope\n' > steps/pending/som.1
    bash h.sh record >/dev/null
    bash h.sh collect > c8.out 2>&1; cat c8.out
    grep -q 'not a valid pending record' c8.out || fail "malformed record not retired"
    grep -q '^som exit=0 ' status || fail "the valid record after it was not collected"
    [ ! -e steps/pending/som.1 ] || fail "malformed record left in pending"
    # another collect holds the record: left alone (3)
    rm -f ticks; : > status
    bash h.sh record >/dev/null
    f=$(ls steps/pending/som.* | grep -v lock | head -1)
    exec 8>>"$f.lock"; flock -n 8
    bash h.sh collect > c4.out 2>&1; cat c4.out
    grep -q '^rc=3' c4.out || fail "want rc=3 while locked"
    [ ! -s status ] || fail "wrote while another collect holds it"
    exec 8>&-
    rm -rf steps ticks
    # --- the detached start: no hold-off, the record first
    : > status
    bash h.sh start-switch > s1.out 2>&1; cat s1.out
    grep -q '^rc=0' s1.out || fail "start-switch rc"
    grep -q '^som\.[0-9]' at-schedule || fail "no pending record when the switch was scheduled"
    grep -q -- '--on-active=1 ' schedule-script || fail "the switch does not start at once"
    ! grep -q -- '--on-active=180' schedule-script || fail "180 s hold-off still there"
    grep -q '^som switch-scheduled ' status || fail "the status file does not say the switch is scheduled"
    bash h.sh collect > s2.out 2>&1
    grep -q '^som exit=0 ' status || fail "no verdict after the immediate switch"
    # caller killed right after scheduling (the container restart):
    # the record is there, the next collect (the container's start) judges
    rm -rf steps ticks at-schedule; : > status
    KILL_CALLER=1 bash h.sh start-switch > s3.out 2>&1 && fail "caller survived the kill"
    grep -q '^som\.[0-9]' at-schedule || fail "no record before the killing switch"
    [ "$(ls steps/pending | grep -vc lock)" = 1 ] || fail "record lost with the caller"
    bash h.sh collect > s4.out 2>&1; cat s4.out
    grep -q '^rc=0' s4.out || fail "collect after a killed caller"
    grep -q '^som exit=0 .*collected after the detached switch' status || fail "no verdict after a killed caller"
    grep -q '^done .*(collected)' status || fail "no done after a killed caller"
    # a collect started right after the record, before the switch took
    # over (old system, no unit yet): it waits for the switch, never
    # judges the old system
    rm -rf steps ticks; : > status
    bash h.sh record >/dev/null
    NOTYET=1 bash h.sh collect > s5.out 2>&1; cat s5.out
    [ "$(wc -l < ticks)" -ge 3 ] || fail "judged before the switch started"
    grep -q '^som exit=0 ' status || fail "early collect: no exit=0 verdict"
    # scheduling failed, the target answers and shows nothing: retired, no verdict
    rm -rf steps ticks; : > status
    SCHED_FAIL=1 bash h.sh start-switch > s6.out 2>&1; cat s6.out
    grep -q '^rc=1' s6.out || fail "failed scheduling not reported"
    [ -z "$(ls steps/pending | grep -v lock)" ] || fail "record left after a failed scheduling"
    grep -q '^retired=not scheduled' steps/pending-done/som.* || fail "record not retired"
    [ ! -s status ] || fail "verdict or switch-scheduled written for an unscheduled switch"
    # scheduling failed but the target is unsure (unreachable, or it did
    # start): the record stays for collect
    for t in down started ran; do
      rm -rf steps; SCHED_FAIL=1 TARGET=$t bash h.sh start-switch > s7.out 2>&1
      [ "$(ls steps/pending | grep -vc lock)" = 1 ] || fail "record retired though the target is $t"
    done
    # the detached reboot: record first, 1 s, waits for nothing but Tang
    rm -rf steps ticks at-schedule; : > status
    bash h.sh start-reboot > s8.out 2>&1; cat s8.out
    grep -q '^rc=0' s8.out || fail "start-reboot rc"
    grep -q '^som\.[0-9]' at-schedule || fail "no pending record when the reboot was scheduled"
    grep -q '^args=som 1 fe80::1%br0$' at-schedule || fail "reboot not at once: $(cat at-schedule)"
    ! grep -qi 'infra-space show\|agent job' schedule-script || fail "the reboot still waits for agent jobs"
    ! grep -q 'borgbackup-job-\|pgrep -u borg\|waits for backups' schedule-script || fail "the reboot still waits for backups"
    ! grep -q '10800' schedule-script || fail "a 3 h wait is left in the waiter"
    grep -q '^action=reboot' steps/pending/som.* || fail "reboot record"
    touch $out
  ''
