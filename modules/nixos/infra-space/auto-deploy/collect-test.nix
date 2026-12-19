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
  }
  ''
    set -uo pipefail
    export script
    work=$PWD
    cat > h.sh <<'EOF'
    steps=$WORK/steps; machines=" som vit "; rev=abc; facts=FACTS
    die() { echo "auto-deploy: $*" >&2; exit 2; }
    sleep() { echo x >> "$WORK/ticks"; }
    eval "$(sed -n '/^verify_after() {/,/^}/p' "$script")"
    eval "$(sed -n '/^pending_record() {/,/^}/p' "$script")"
    eval "$(sed -n '/^collect_one() {/,/^}/p' "$script")"
    ticks() { wc -l < "$WORK/ticks" 2>/dev/null || echo 0; }
    # som: the switch timer (or the reboot waiter) is pending for 3 polls,
    # then current=/new (a new boot id after a reboot); FAILED_AFTER adds a
    # failed unit, CONFIRM the selfheal verdict
    r() {
      local in; in=$(cat)
      case $in in
        *auto-deploy-switch.timer*)
          if [ "$(ticks)" -lt 3 ]; then echo waiting; fi
          echo /nix/store/new; return 0 ;;
        *auto-deploy-reboot.service*)
          if [ "$(ticks)" -lt 3 ]; then echo b1; echo waiting; else echo b2; fi; return 0 ;;
        *is-system-running*) return 0 ;;
        *selfheal*) echo "confirm=''${CONFIRM:-ok}"; return 0 ;;
        *hermes-runtime-check*) echo hermes-runtime=ok; return 0 ;;
      esac
      case $in in
        FACTS)
          echo current=/nix/store/new; echo booted=/nix/store/new; echo boot_id=b2
          echo "failed=''${FAILED_AFTER:-}"; return 0 ;;
        *readlink*) echo /nix/store/new; return 0 ;;
      esac
      return 0
    }
    case $1 in
      record) AUTO_DEPLOY_STATUS=$WORK/status pending_record som /nix/store/new "''${2:-switch}" "$(printf 'current=/nix/store/old\nboot_id=b1\nfailed=')" ;;
      collect) shift; for f in "$steps"/pending/*.[0-9]*; do case $f in *.lock|*.tmp) continue;; esac; [ -f "$f" ] || continue; collect_one "$f"; echo "rc=$?"; done ;;
    esac
    EOF
    export WORK=$work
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
    CONFIRM=FAILED bash h.sh collect > c5.out 2>&1
    grep -q '^som exit=0 .*confirm=FAILED' status || { cat status; fail "confirm=FAILED not reported"; }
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
    touch $out
  ''
