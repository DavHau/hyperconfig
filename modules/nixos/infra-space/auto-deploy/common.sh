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
# for the whole deploy; build, copy and check; only then the deploy lock.
# So a wait or a long build never keeps the lock from another deploy, and
# whoever has the lock never waits for a place.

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

# take_lock FD FILE SECONDS: flock on the open FD of FILE. Says who has it
# after DEPLOY_TELL seconds (180), then every 10 min. 1: not in SECONDS.
take_lock() {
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
      deploy_tell "still waiting for the deploy lock $(date +%T), $(((SECONDS - start) / 60)) min by now; held by $(lock_holder "$2")"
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
  DEPLOY_KEEPS="$*" timeout 86400 tail --pid=$$ -f /dev/null </dev/null >/dev/null 2>&1 7>&- 8>&- 9>&- &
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
  (timeout 86400 tail --pid=$$ -f /dev/null 7>&- 8>&- 9>&- |
    "${keep_ssh[@]}" "$1" env DEPLOY_KEEPS="$2" timeout 86400 cat >/dev/null 2>&1 7>&- 8>&- 9>&- &)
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

# vars_same MACHINE: MACHINE's secret vars are exactly what this run would
# upload (clan's own `vars upload --directory` output vs the target's
# secret location, by names and contents). Read-only on the target. The
# caller's EXIT trap removes $vd (a run killed midway).
vars_same() {
  local m=$1 d loc mine theirs stop='' before
  loc=$("${nixc[@]}" eval --raw "$wt#nixosConfigurations.$m.config.clan.core.vars.age.secretLocation" 2>/dev/null) || return 1
  case "$loc" in /etc/?*) ;; *) return 1 ;; esac
  d=$(mktemp -d /dev/shm/auto-deploy-vars.XXXXXX) || return 1
  vd=$d
  # a stop waits for clan: it would write the secrets again after the removal
  before=$(trap -p TERM)
  trap 'stop=1' TERM
  if with_source "$d.log" "$clan" vars upload "$m" --directory "$d/v" && [ -d "$d/v" ]; then
    mine=$(cd "$d/v" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0r sha256sum | sha256sum | cut -d' ' -f1)
  fi
  rm -rf "$d" "$d.log"
  # shellcheck disable=SC2034 # the caller's trap reads it
  vd=''
  # back to the caller's own
  trap - TERM
  eval "$before"
  [ -z "$stop" ] || exit 143
  [ -n "${mine:-}" ] || return 1
  # shellcheck disable=SC2016 # expands on the target
  theirs=$(T=60 r "$m" "$loc" <<<'cd "$1" 2>/dev/null || exit 1; find . -type f -print0 | LC_ALL=C sort -z | xargs -0r sha256sum | sha256sum | cut -d" " -f1') || return 1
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
