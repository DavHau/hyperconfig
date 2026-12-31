# shellcheck shell=bash
# What both deploy tools do the same way: ./auto-deploy.sh (./package.nix
# names this file in it) and deploy-parallel.sh (the
# fleet-change-delegation skill, which sources it from the main it
# deploys). Bash functions only. The caller sets: wt (worktree of main),
# clan (path), nixc (array: the nix command), keep_ssh (array: ssh and its
# options), r MACHINE [ARG...] (the bash script on stdin, on MACHINE) and
# same_boot MACHINE OUT. AUTO_DEPLOY_STATUS: the status file waits are told
# to, if any.
#
# The order is always: a place in the deploys' line (../nix-slots.sh), kept
# until all is evaluated and built (place_done); copy and check; only then
# the deploy lock. So a wait or a long build never keeps the lock from
# another deploy, a copy or a switch never keeps a place, and whoever has
# the lock never waits for a place (NIX_SLOT_LOCK).

deploy_tell() {
  echo "$1" >&2
  [ -z "${AUTO_DEPLOY_STATUS:-}" ] || echo "$1" >>"$AUTO_DEPLOY_STATUS"
}

placed=${DEPLOY_PLACED:-}
unset DEPLOY_PLACED
# in_place NAME SCRIPT ARG...: this script again, inside a deploy place.
# Returns when it is in one, or where there is no nix-slot (Agave's).
in_place() {
  local name=$1
  shift
  if [ "$placed" = 1 ] || ! command -v nix-slot >/dev/null; then return 0; fi
  export DEPLOY_PLACED=1
  NIX_SLOT_STATUS=${AUTO_DEPLOY_STATUS:-} exec nix-slot --deploy --name "$name" -- "$BASH" "$@"
}

# place_done: the builds are done, the place is for the next deploy. What
# nix still runs before the lock waits in the deploys' line by itself.
place_done() {
  # an older nix-slot doesn't know it and keeps the place, as before
  [ "$placed" != 1 ] || nix-slot --done >/dev/null 2>&1 || :
}

# lock_holder FILE: "pid 12: <command line>" of the process whose open FILE
# has the flock (fdinfo names it); of several (its children), the oldest.
lock_holder() {
  local f fd pid start best args
  f=$(readlink -f "$1")
  best=$(find /proc/[0-9]*/fd -maxdepth 1 -lname "$f" 2>/dev/null | while read -r fd; do
    grep -q '^lock:.*FLOCK' "${fd/\/fd\//\/fdinfo\/}" 2>/dev/null || continue
    pid=${fd#/proc/}
    pid=${pid%%/*}
    start=$(sed 's/.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f20)
    [ -z "$start" ] || echo "$start $pid"
  done | sort -n -k1,1 -k2,2 | head -n 1)
  [ -n "$best" ] || { echo "nobody any more"; return; }
  args=$(tr '\0\n' '  ' <"/proc/${best#* }/cmdline" 2>/dev/null | cut -c1-200)
  echo "pid ${best#* }: $args"
}

# take_lock FD FILE SECONDS: the deploy lock, FILE open as FD
take_lock() {
  wait_flock "the deploy lock" "$@" || return 1
  export NIX_SLOT_LOCK=$$
}
# run_enter LOCK: from here to its end this process and what it starts are a
# deploy run: a shared lock on fd 5, beside the deploy lock's file (a caller's
# is kept). On 2026-12-28 som's reboot killed another machine's deploy.
# Agave's runs have a file of their own: his reboot of som does not wait for
# the runs here, nor the other way round; new runs wait for both (som_stays).
run_enter() {
  local f=${1%.lock}.runs
  [ -d "${f%/*}" ] || return 0
  if [ "$(readlink -f /proc/self/fd/5)" = "$(readlink -f "$f")" ]; then return 0; fi
  if ! { : >>"$f"; } 2>/dev/null; then
    deploy_tell "$f can't be opened: a reboot of som would not wait for this deploy"
    return 0
  fi
  exec 5>>"$f"
  if ! flock -s -w 5 5; then
    deploy_tell "waiting: som is about to go down, for $(lock_holder "$f")"
    flock -s 5
  fi
  som_stays
}
# going_down: this container (or machine) is being stopped.
going_down() {
  local s i
  # (no systemd here, as in a test: nothing that could stop)
  command -v systemctl >/dev/null || return 1
  # no answer: asked again; none at all: its bus is gone, so it is stopping
  for i in 1 2 3; do
    s=$(timeout 10 systemctl is-system-running 2>/dev/null)
    case $s in '' | unknown | offline) ;; *) break ;; esac
    sleep 2
  done
  case $s in stopping | '' | unknown | offline) return 0 ;; esac
  return 1
}
# som_stays: waits while a reboot or switch of som is scheduled or under way
# (15 min at most), which would end this container and the run with it. The
# run that scheduled it has ended by then, and its lock with it.
som_stays() {
  # this container is on its way down: nothing begun now comes to an end
  # (2026-12-28 19:32: two runs began between som's reboot and their own
  # end, and one called its cut-off build a failed one)
  if going_down; then
    deploy_tell "INTERRUPTED $(date +%T): infra-space is being stopped (or its systemd does not answer); nothing was begun, run it again"
    exit 75
  fi
  local end=$((SECONDS + ${DEPLOY_SOM_WAIT:-900})) told='' rc
  while [ "$SECONDS" -lt "$end" ]; do
    T=20 r som <<<'# goes-down
for u in auto-deploy-reboot auto-deploy-switch; do for k in timer service; do
  case $(systemctl is-active "$u.$k") in active | activating | deactivating) exit 3 ;; esac
done; done
[ "$(systemctl is-system-running)" != stopping ] || exit 3' >/dev/null 2>&1
    rc=$?
    # no answer: som is down or away, no reason to wait, unless it was just
    # seen going down (its sshd may stop before this container)
    if [ "$rc" = 0 ] || { [ "$rc" != 3 ] && [ -z "$told" ]; }; then return 0; fi
    [ -n "$told" ] || deploy_tell "waiting $(date +%T): som reboots or switches right now"
    told=1
    sleep 1
  done
  deploy_tell "going on $(date +%T) although som may still go down: waited long enough"
}
# run_alone LOCK SECONDS: no other deploy run goes, and none starts until
# this one ends (after that: som_stays). For what takes this container down,
# before the deploy lock, which the others still need. While it waits it does
# not count as a run itself, so two of them don't block each other; runs that
# start meanwhile go first. 1: not in SECONDS.
run_alone() {
  [ -d "${1%/*}" ] || return 0
  [ "$(readlink -f /proc/self/fd/5)" = "$(readlink -f "${1%.lock}.runs")" ] || return 1
  wait_flock "other deploy runs to end before som goes down" 5 "${1%.lock}.runs" "$2" || return 1
  som_stays
}

# activation_over MACHINE SECONDS, under the deploy lock: waits until no switch
# or reboot goes on there any more. A detached switch outlives the run that
# scheduled it, and that run's lock; so does one whose run was killed. On
# 2026-12-29 the next deploy got the lock meanwhile, and its look failed on
# switch-to-configuration's own lock. Then up to DEPLOY_CONFIRM_WAIT seconds
# (300) for the confirm of what was switched: nothing is stacked onto an
# unconfirmed system (after that the full way confirms or refuses).
# 1: it still goes on after SECONDS; $activating says what.
# The lock is only looked up: taking it, even shared, would fail a switch.
# shellcheck disable=SC2016 # expands on the target
activating_q='# still-activating
for u in auto-deploy-switch auto-deploy-reboot auto-deploy-boot; do for k in service timer; do
  case $(systemctl is-active "$u.$k" 2>/dev/null) in active | activating | deactivating) echo "$u.$k"; exit 3 ;; "") exit 255 ;; esac
done; done
case $(systemctl is-system-running 2>/dev/null) in stopping) echo "it is going down"; exit 3 ;; "") exit 255 ;; esac
f=/run/nixos/switch-to-configuration.lock
if [ -e "$f" ]; then
  read -r major minor inode < <(stat -c "%Hd %Ld %i" "$f")
  ! grep -q "FLOCK .* $(printf "%02x:%02x:%s" "$major" "$minor" "$inode") " /proc/locks || { echo switch-to-configuration; exit 3; }
fi
command -v selfheal >/dev/null || exit 0
case $(selfheal status --json 2>/dev/null | tr -d " \\n") in "{\"pending\":{"*) echo "the confirm of its last switch"; exit 4 ;; esac
exit 0'
activation_over() {
  local start=$SECONDS told='' confirm='' rc
  activating=''
  while :; do
    # (deploy-parallel.sh: this run was stopped, so it keeps the lock from no one)
    ! declare -F stopped >/dev/null || ! stopped || return 1
    activating=$(T=20 r "$1" <<<"$activating_q" 2>/dev/null)
    rc=$?
    case $rc in
      3) confirm='' ;;
      4)
        : "${confirm:=$SECONDS}"
        [ $((SECONDS - confirm)) -lt "${DEPLOY_CONFIRM_WAIT:-300}" ] || return 0
        ;;
      0) return 0 ;;
      # no answer is not "nothing goes on": asked again, for a minute if
      # nothing was seen before
      *)
        activating="no answer from $1"
        [ -n "$told" ] || [ $((SECONDS - start)) -lt "${DEPLOY_LOOK_WAIT:-60}" ] || return 1
        [ $((SECONDS - start)) -lt "$2" ] || return 1
        sleep 1
        continue
        ;;
    esac
    [ $((SECONDS - start)) -lt "$2" ] || return 1
    [ -n "$told" ] || deploy_tell "waiting $(date +%T): another deploy of $1 is not over yet ($activating)"
    told=1
    sleep 1
  done
}

# What booting T would change, read on the target (T present there). The
# boot parts (kernel, initrd, kernel-modules, kernel-params) are judged by
# each tool's own look with restart-needed.sh, the fleet's one rule.
# shellcheck disable=SC2016 # expands on the target
compare='T=$1; B=$(readlink -f /run/booted-system); C=$(readlink -f /run/current-system)
echo "kernel-version: booted $(basename "$(dirname "$(readlink -f "$B/kernel")")") -> new $(basename "$(dirname "$(readlink -f "$T/kernel")")")"
for f in $(cd "$T/etc/systemd/system" && ls -d zfs-import* *.mount 2>/dev/null) $(cd "$C/etc/systemd/system" && ls -d zfs-import* *.mount 2>/dev/null); do
  # drop-in dirs (zfs-import.target.d) too: cmp fails on any directory
  a=$(readlink -f "$C/etc/systemd/system/$f"); b=$(readlink -f "$T/etc/systemd/system/$f")
  [ "$a" = "$b" ] || diff -rq "$a" "$b" >/dev/null 2>&1 || echo "CHANGE mount-unit $f"
done | sort -u
# fileSystems are no unit files: systemd makes their units from /etc/fstab.
# One line per mount point that comes, goes or changes (swap is no mount).
mounts() {
  [ ! -e "$1/etc/fstab" ] || while read -r dev at type opts _; do
    case $dev in "" | "#"*) continue ;; esac
    [ "$type" = swap ] || echo "$at $dev $type $opts"
  done <"$1/etc/fstab" | sort
}
comm -3 <(mounts "$C") <(mounts "$T") | while read -r at _; do echo "CHANGE mount-unit fstab:$at"; done | sort -u
cmp -s "$C/switch-inhibitors" "$T/switch-inhibitors" 2>/dev/null || echo "CHANGE switch-inhibitors (systemd/dbus: a live switch is refused)"
echo "--- dry-activate"
# with a /run/nixos of its own: a look takes the lock of a switch,
# and a switch that starts meanwhile would end with "Could not acquire lock"
mkdir -p /run/nixos; D=$(mktemp -d /run/deploy-look.XXXXXX) && cp -a /run/nixos/. "$D"
P=$(unshare -m bash -c "mount --bind \"\$1\" /run/nixos && exec \"\$2/bin/switch-to-configuration\" dry-activate" - "$D" "$T" 2>&1); rc=$?
[ -z "$D" ] || rm -rf "$D"
# in full: live_refused and restarts_us look for units in these lists
grep -E "^would (stop|restart|start|reload)|NOT" <<<"$P"
case $rc in
  0) echo "--- planned" ;;
  100) echo "CHANGE switch-inhibitors (another init interface: a live switch is refused)"; echo "--- planned" ;;
  *) tail -n 5 <<<"$P"; echo "dry-activate failed (rc=$rc)" ;;
esac'
# switch_plan MACHINE OUT: that comparison
switch_plan() { T=300 r "$1" "$2" <<<"$compare"; }
# planned CHANGES: both looks got their answer, the boot parts' too
planned() { ! grep -q '^CHANGE unknown' <<<"$1" && grep -qx -e '--- planned' <<<"$1"; }
# look_failed CHANGES: the machine answered that the look fails there: the
# next one does, too
look_failed() {
  grep -qE '^dry-activate failed|^CHANGE unknown .*rc=[0-9]+[)]' <<<"$1" && ! grep -qE '^Could not acquire lock|^CHANGE unknown .*rc=(255|124)[)]' <<<"$1"
}
# live_refused CHANGES: a live switch would change mounts, stop ssh, the
# network or the mesh, or is inhibited. Prints those lines; 1: none.
live_refused() {
  grep -E '^CHANGE (mount-unit|switch-inhibitors)|^would stop .*(sshd|NetworkManager|wpa_supplicant|zerotierone|yggdrasil|systemd-networkd)' <<<"$1"
}
# switch_look MACHINE OUT: may OUT be switched to live there? 0 yes, 1 no
# ($said: why), 2 no answer, 3 the look fails there. $changes: all it saw.
# (deploy-parallel.sh; auto-deploy.sh judges the boot parts with it)
switch_look() {
  said=''
  for _ in 1 2; do
    changes=$(switch_plan "$1" "$2" 2>&1)
    ! planned "$changes" || break
  done
  if ! planned "$changes"; then
    ! look_failed "$changes" || return 3
    return 2
  fi
  # (no pipe into this: deploy-parallel.sh has no pipefail)
  said=$(live_refused "$changes") || return 0
  # only what is the reason, not the whole list it stands in
  said=$(grep -oE 'mount-unit [^ ]+|switch-inhibitors|[^ ,]*(sshd|NetworkManager|wpa_supplicant|zerotierone|yggdrasil|systemd-networkd)[^ ,]*' <<<"$said" | sort -u | tr '\n' ' ')
  said=${said% }
  return 1
}

# ask MACHINE [ARG...]: r, asked again for DEPLOY_LOOK_WAIT seconds (60) while
# there is no answer (255 ssh, 124 timeout), which is never an answer of its own;
# at least twice, as one try that hangs can take longer than that
ask() {
  local in got rc again='' end=$((SECONDS + ${DEPLOY_LOOK_WAIT:-60}))
  in=$(cat)
  while :; do
    got=$(r "$@" <<<"$in")
    rc=$?
    case $rc in 255 | 124) ;; *) break ;; esac
    [ -z "$again" ] || [ "$SECONDS" -lt "$end" ] || break
    again=1
    sleep 1
  done
  printf '%s\n' "$got"
  return "$rc"
}

# claimed_runs MACHINE REV: MACHINE runs the system that was claimed for REV
# (its guard's high-water mark). A claim comes before the switch, so it alone
# does not prove one: 1 = it runs something else, or that is not known (no
# answer, or no record of its system: they end with a reboot). The next try
# takes the newest main, which settles it. Also 1 while its switch still goes
# on or is not confirmed.
claimed_runs() {
  local got
  [ -n "$2" ] || return 1
  # shellcheck disable=SC2016 # expands on the target
  got=$(T=30 r "$1" "$2" <<<'# runs-its-main
g=/run/current-system/sw/bin/fleet-deploy-guard; [ -x "$g" ] || exit 0
c=$(basename "$(readlink -f /run/current-system)")
"$g" status | while read -r k top rev _; do
  [ "$k" = intent ] && [ "$rev" = "$1" ] || continue
  if [ "$top" = "$c" ]; then echo runs; else echo other; fi
done' 2>/dev/null) || return 1
  case $got in *runs*) ;; *) return 1 ;; esac
  T=20 r "$1" <<<"$activating_q" >/dev/null 2>&1
}
# newer_runs MACHINE: the same for what its guard has claimed last (it refused
# this run's claim for that)
newer_runs() {
  local hw
  hw=$(T=30 ask "$1" <<<'# newest-there
/run/current-system/sw/bin/fleet-deploy-guard status' 2>/dev/null | sed -n 's/^high-water=//p')
  claimed_runs "$1" "$hw"
}

# wait_flock WHAT FD FILE SECONDS: flock on the open FD of FILE. Says who has
# it after DEPLOY_TELL seconds (180), then every 10 min. 1: not in SECONDS.
wait_flock() {
  local what=$1
  shift
  local start=$SECONDS next=${DEPLOY_TELL:-180} left step
  while :; do
    left=$(($3 - (SECONDS - start)))
    [ "$left" -gt 0 ] || return 1
    step=$((next - (SECONDS - start)))
    [ "$step" -gt 0 ] || step=1
    [ "$step" -le "$left" ] || step=$left
    if flock -w "$step" "$1"; then return 0; fi
    if [ $((SECONDS - start)) -ge "$next" ]; then
      next=$((SECONDS - start + 600))
      deploy_tell "still waiting for $what $(date +%T), $(((SECONDS - start) / 60)) min by now; held by $(lock_holder "$2")"
    fi
  done
}

# keep PATH...: no garbage collection removes these store paths (nor what
# they refer to) while this script lives. A collector takes every store
# path in a running process's environment for a root; the process here ends
# within about a second of this script, however that ends, and after a day
# in any case. Nothing is written to gcroots/. 1: one is gone already.
keep() {
  local pid
  DEPLOY_KEEPS="$*" timeout 86400 tail --pid=$$ -f /dev/null </dev/null >/dev/null 2>&1 5>&- 7>&- 8>&- 9>&- &
  pid=$!
  disown "$pid"
  # only its environment counts, which it has once it runs `timeout`
  while kill -0 "$pid" 2>/dev/null && ! grep -qa DEPLOY_KEEPS= "/proc/$pid/environ" 2>/dev/null; do sleep 0.05; done
  # A collection that began before that has read the environments already;
  # this hands it the paths as temporary roots (or waits for its answer and
  # finds one deleted). The next one sees the environment.
  "${nixc[0]%nix}nix-store" --realise "$@" >/dev/null 2>&1 </dev/null || return 1
}
# keep_on SSH-HOST PATH: the same on the machine that gets the system. It
# ends with this script (the pipe) or with the connection.
keep_on() {
  (timeout 86400 tail --pid=$$ -f /dev/null 5>&- 7>&- 8>&- 9>&- |
    "${keep_ssh[@]}" "$1" env DEPLOY_KEEPS="$2" timeout 86400 cat >/dev/null 2>&1 5>&- 7>&- 8>&- 9>&- &)
}

# kept_on MACHINE PATH: after the copy, the same handover to a collection
# that runs there. 1: PATH is not there.
kept_on() {
  # shellcheck disable=SC2016 # expands on the target
  T=600 r "$1" "$2" <<<'nix-store --realise "$1" >/dev/null 2>&1'
}

# keep_source: the store copy of $wt that clan evaluates, fetched and kept.
# On 2026-12-28 a collection removed it between two of a waiting deploy's
# nix calls ("opening file ...-source: No such file or directory").
keep_source() {
  local s
  for _ in 1 2 3; do
    s=$("${nixc[@]}" flake prefetch --json "$wt" 2>/dev/null </dev/null | sed -n 's/.*"storePath": *"\([^"]*\)".*/\1/p')
    if [ -n "$s" ] && keep "$s"; then return 0; fi
  done
  echo "deploy: the source of $wt could not be fetched ahead (not fatal)" >&2
}
# with_source LOG CMD...: CMD in $wt, its output added to LOG. When it
# failed because a fetched source is gone from the store, the source is
# fetched again and CMD runs once more.
with_source() {
  local log=$1 rc from
  shift
  from=$(($(cat "$log" 2>/dev/null | wc -c) + 1))
  (cd "$wt" && "$@") >>"$log" 2>&1
  rc=$?
  if [ "$rc" != 0 ] && tail -c "+$from" "$log" | grep -qE "/[^\"' ]*-source[^\"' ]*[\"']?(: No such file| is not valid| does not exist)"; then
    echo "deploy: the fetched source is gone from the store: fetching it again" >>"$log"
    keep_source 2>>"$log"
    (cd "$wt" && "$@") >>"$log" 2>&1
    rc=$?
  fi
  return "$rc"
}

# vars_same MACHINE [next]: MACHINE's secret vars are exactly what this run would
# upload (clan's own `vars upload --directory` output vs the target's
# secret location, by names and contents), and its system was activated
# since they came (else that activation still restarts their units,
# ../../clan-vars-restart-units.nix; with `next` that may be still to come:
# the next boot does it). 1: they differ, 2: can't tell (why:
# stderr). Read-only on the target. The
# caller's EXIT trap removes $vd (a run killed midway).
vars_same() {
  local m=$1 d loc mine theirs stop='' before
  loc=$("${nixc[@]}" eval --raw "$wt#nixosConfigurations.$m.config.clan.core.vars.age.secretLocation" 2>/dev/null) || { echo "evaluating $m's secret location failed" >&2; return 2; }
  case "$loc" in /etc/?*) ;; *) echo "unexpected secret location '$loc'" >&2; return 2 ;; esac
  d=$(mktemp -d /dev/shm/auto-deploy-vars.XXXXXX) || return 2
  vd=$d
  # a stop waits for clan: it would write the secrets again after the removal
  before=$(trap -p TERM)
  trap 'stop=1' TERM
  if with_source "$d.log" "$clan" vars upload "$m" --directory "$d/v" && [ -d "$d/v" ]; then
    mine=$(cd "$d/v" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0r sha256sum | sha256sum | cut -d' ' -f1)
  else
    tail -n 5 "$d.log" >&2
  fi
  rm -rf "$d" "$d.log"
  # shellcheck disable=SC2034 # the caller's trap reads it
  vd=''
  # back to the caller's own
  trap - TERM
  eval "$before"
  [ -z "$stop" ] || exit 143
  [ -n "${mine:-}" ] || return 2
  # shellcheck disable=SC2016 # expands on the target
  theirs=$(T=60 r "$m" "$loc" <<<'cd "$1" 2>/dev/null || { echo missing; exit 0; }
now=$(find . -type f -print0 | LC_ALL=C sort -z | xargs -0r sha256sum | sha256sum | cut -d" " -f1); echo "$now"
used=$(cat /run/clan-vars-restart-units/.activated 2>/dev/null)
[ -z "$used" ] || [ "$used" = "$now" ] || echo "not activated"
') || { echo "no answer from $m about its secrets" >&2; return 2; }
  [ "${2:-}" != next ] || theirs=${theirs%%$'\n'*}
  [ "$mine" = "$theirs" ]
}

# settled MACHINE: no deploy has it (a bare `hold` is a Tang peer's while the
# other one reboots, or som's own detached switch, which arms the self-heal
# guard before it changes the system) and the last one is confirmed: that
# guard is not armed, nothing was rolled back.
settled() {
  # shellcheck disable=SC2016 # expands on the target
  T=30 r "$1" <<<'if command -v fleet-deploy-guard >/dev/null; then fleet-deploy-guard status | grep -qxE "lease-active=none|lease=[^ ]+ [0-9]+ hold -" || exit 1; fi
command -v selfheal >/dev/null || exit 0
selfheal status --json | tr -d " \n" | grep -q "^{\"pending\":null,.*\"rolledBack\":null,"' >/dev/null 2>&1
}

# up_to_date MACHINE OUT REV FACTS [ACTION]: nothing to do: OUT is the
# running system and the next boot's (the system profile), no reboot is owed
# (it booted OUT too or, unless ACTION is `reboot`, equal boot parts:
# same_boot), it is settled (else its guard may still roll it back: the
# full way confirms or refuses), and it holds exactly the secrets this run
# would upload (a rotated var changes no system). Then $said is the message.
# FACTS: current=, booted= and profile= lines. AUTO_DEPLOY_FORCE=1 deploys
# anyway (a repair: re-run the activation of the same system).
up_to_date() {
  local m=$1 out=$2 f=$4
  said=''
  [ "${AUTO_DEPLOY_FORCE:-}" != 1 ] || return 1
  [ "$(sed -n 's/^current=//p' <<<"$f")" = "$out" ] || return 1
  [ "$(sed -n 's/^profile=//p' <<<"$f")" = "$out" ] || return 1
  if [ "$(sed -n 's/^booted=//p' <<<"$f")" != "$out" ]; then
    [ "${5:-}" != reboot ] || return 1
    same_boot "$m" "$out" || return 1
  fi
  settled "$m" || return 1
  vars_same "$m" || return 1
  said="UP-TO-DATE $m: it already runs main ${3:0:12} ($out) with the same secrets; nothing to deploy, nothing changed on $m"
}
