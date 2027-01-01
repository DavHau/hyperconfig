# `nix` and `nix-slot` of infra-space (../nix-slots.nix sets $cmd to the
# name): a som-wide limit on heavy nix runs (`nix eval`, `nix build`, `nix
# flake check|show`). Every other nix command (copy, path-info, store,
# flake update/lock/prefetch, ...) runs at once, and so do --help, an `eval
# --expr` that loads no file, flake or URL, and the legacy
# nix-build/nix-instantiate (nix's own links to the real nix).
#
#   nix-slot [--max 90m] [--name TEXT] -- CMD...
#       CMD with ONE place for all the heavy runs in it: it waits in line
#       once, like everybody else, then its heavy runs go one at a time.
#       After --max (default and most: @maxAgent@ s) the place goes to the next
#       in line; CMD goes on, and each further heavy run waits in line for
#       itself (only the run in progress is finished first).
#   nix-slot --deploy ...   the same in the deploys' line (deploy tools only)
#   nix-slot --list         who runs and who waits
#   nix-slot --repair "WHY" -- CMD...    or NIX_SLOT_REPAIR="WHY" for one run
#       every heavy run in CMD starts at once: no line, no place, no look at
#       the memory; a deploy in it takes no place either (the deploy lock
#       stays). ONLY for work that repairs the nix line, the build path or
#       the deploy path (Dave, 2026-12-28: a fix for the line that waits in
#       the line is a deadlock), and for its checks. Anything else that is
#       urgent waits like the rest. WHY is needed (8 characters or more): it
#       is in --list and in the journal (journalctl -t nix-slot-repair).
#       It holds for everything CMD starts, also what goes on after it. Two
#       locks can still make a repair wait: the deploy lock, and in `clan`
#       the secrets store's. So who has that one never waits for a place:
#   NIX_SLOT_LOCK=<pid of who has it> (the `clan` wrapper, ../guest.nix, and
#       the deploy tools under the deploy lock, only)
#       a line for each holder, in @slotDir@/locks, 3 runs at once and no look
#       at the memory: its runs wait only for each other (clan starts a build
#       per machine), not for those a killed holder left behind.
#
# There is no slot file to take and no lock. A place is a ticket in
# @slotDir@/agents or @slotDir@/deploys, a file named by its time and its
# owner's pid and start time: w.<id> while it waits, r.<id> while it runs.
# The first in line renames its ticket to r. when few enough others run. A
# ticket counts while its owner lives, whatever anybody else does to the
# file with a flock; a dead one is removed by the next who looks. (So all
# who share the directory must see each other's processes: one container.)
# p.<id>/ beside a nix-slot's ticket is the line of the runs inside it.
#
# Turns: on 2026-12-28 one agent queued ten evals at once, and a single one
# of another agent waited behind them all. So in the agents' line a new
# ticket is dated @turn@ s ahead for each one its owner has there already,
# and behind those of them that wait: others get in between, an owner's own
# order stays, and nobody waits for ever, because the date is fixed. Without
# others in the line it costs nothing.
# Owner: $NIX_SLOT_OWNER, else the Hermes session, else the unit's name up to
# the first "-" (r3-qe-t1.service: r3); unknown: no such date. It is for
# fairness among honest agents: another name is another owner.
#
# Deploys (nix-slot --deploy, or NIX_SLOT_DEPLOY=1 for a single run;
# auto-deploy, deploy-parallel.sh) have their own line and never look at
# the agents': they wait only while @maxDeploys@ other deploys have a place. The agents get what is
# left of @slots@ places, at least one, always one less than all. A single
# deploy run gets one place more: its caller may hold the deploy lock those
# with a place wait for. So there can be more than @slots@ runs while deploys
# are busy: at most the @maxDeploys@ + 1 of the deploys beside the agents' one, or
# beside the agents' @slots@ - 1 until those that were there first end. The 3 of
# a clan with the secrets store's lock and the repairs come on top.
#
# Memory: places count runs, but one `nix build` of five systems took 17 GB
# on 2026-12-28 and the container hit its limit. So an agent's heavy run
# also waits until what the agents' jobs can't give back (anonymous, shared and
# kernel memory) plus @runGiB@ GiB for itself, and as much again for each run
# that started under 2 min ago and has not grown yet, fits its limit of
# @limitGiB@ GiB (0: no limit known, no check). Deploys never look at it. Not
# for ever: after @tightMax@ s a run starts all the same once no other agent's
# heavy run goes (emulators and VMs may keep the memory; a nix-slot that runs
# no nix right now holds nobody up). It is an estimate: a run
# that grows beyond it can still end in the OOM killer, which says so.
#
# The host's memory, too: on 2026-12-28 the container used 18 of its 34 GiB
# at most while som had under 6 GiB available. So a run beside another heavy
# one starts only with @hostGiB@ GiB (an eval of som peaks at 8.1, one of three
# systems at 11.8) for itself and for each one that has just started.
# Counted is what the kernel calls available plus the evictable part of the
# ZFS cache, which that leaves out; not free swap. Alone a run never waits
# for this. The next in line waits @tightMax@ s for it at most, a nix-slot's
# runs together; so on a full host the line goes on at one start per @tightMax@ s,
# or whenever nothing else runs.
#
# Repairs leave a ticket in @slotDir@/repairs, for --list and so that the
# agents' next run counts a fresh one's memory. They are the last of the
# heavy runs the OOM killer takes (@oomAdj@ less 200).
#
# What this does not hold against (all agents are the same user): a script
# that sets NIX_SLOT_HELD, calls the real nix by its store path or claims
# to be a deploy or a repair gets past the limit; one that means harm can delete
# tickets or kill. Only claiming to be a deploy or to have the secrets
# store's lock can make a deploy wait.
#
# Nested calls never wait: a heavy run exports NIX_SLOT_HELD, and any nix
# started below it passes through (builders never see it: nix clears their
# environment). NIX_PLACE names the place of the nix-slot around a run.
# NIX_SLOT_STATUS=<file> gets a line when a run starts to wait, one with
# the holders when it still waits after NIX_SLOT_TELL seconds (180, then
# every 10 min), and one when it goes on.
real=@nix@/bin/nix
dir=@slotDir@
limit_gib=@limitGiB@
host_gib=@hostGiB@

# started PID: sets $since to its start time and $state (T: stopped); 1: no
# such process (any more)
started() {
  local stat f
  since=
  { read -r stat <"/proc/$1/stat"; } 2>/dev/null || return 1
  # after "pid (name) ": state is the 1st, starttime the 20th field
  read -r -a f <<<"${stat##*) }"
  state=${f[0]}
  case $state in Z | X) return 1 ;; esac
  since=${f[19]}
}
# owned TICKET: it is there and its owner lives
owned() {
  local pid start since
  [ -e "$1" ] || return 1
  IFS=. read -r _ _ pid start _ <<<"${1##*/}"
  [ -n "$start" ] && started "$pid" && [ "$since" = "$start" ]
}
# place_line TICKET: the line of the runs inside that nix-slot
place_line() { echo "${1%/*}/p.${1##*/?.}"; }
# alive TICKET: it counts (a dead one is removed). A killed nix-slot's place
# is still taken while a heavy run of it goes on.
alive() {
  local t inner pid start since
  # looked for once, before its owner: a ticket is renamed while it lives,
  # and one that is only missing for a moment must not pass for a dead one
  [ -e "$1" ] || return 1
  IFS=. read -r _ _ pid start _ <<<"${1##*/}"
  if [ -n "$start" ] && started "$pid" && [ "$since" = "$start" ]; then return 0; fi
  inner=$(place_line "$1")
  for t in "$inner"/r.*; do
    ! owned "$t" || return 0
  done
  rm -rf "$1" "$inner" 2>/dev/null
  return 1
}
# running LINE: how many places of LINE are taken, this run's own aside
running() {
  local t n=0
  for t in "$dir/$1"/r.*; do
    [ "$1" != locks ] || [ "${t##*.}" = "$NIX_SLOT_LOCK" ] || continue
    if [ "$t" != "$ticket" ] && alive "$t"; then n=$((n + 1)); fi
  done
  echo "$n"
}
# fresh: how many heavy runs started under 2 min ago
fresh() {
  local t now born n=0
  printf -v now '%(%s)T' -1
  for t in "$dir"/{agents,deploys,repairs,locks}/r.* "$dir"/{agents,deploys}/p.*/r.*; do
    # a nix-slot is no run itself: those inside it count
    if [ "$t" = "$ticket" ] || [ -d "$(place_line "$t")" ] || ! owned "$t"; then continue; fi
    # renamed when it started
    born=$(stat -c %Z "$t" 2>/dev/null) || continue
    [ $((now - born)) -ge 120 ] || n=$((n + 1))
  done
  echo "$n"
}
# room: the agents' jobs have memory for one more heavy run (header). Else 1,
# and $tight says why.
room() {
  local key value used=0 others
  tight=
  [ "$limit_gib" -gt 0 ] || return 0
  while read -r key value; do
    case $key in anon | shmem | kernel) used=$((used + value)) ;; esac
  done 2>/dev/null <@memStat@
  [ "$used" -gt 0 ] || return 0
  others=$(fresh)
  [ $((used / 1048576 + (others + 1) * @runGiB@ * 1024)) -gt $((limit_gib * 1024)) ] || return 0
  tight="$((used / 1073741824)) of $limit_gib GiB memory in use, a run needs @runGiB@ free ($others others just started)"
  return 1
}
# host_room: the host has memory for one more beside those that run. Else 1,
# and $tight says why.
host_room() {
  local key value rest free=0 cache=0 size=0 min=0 others
  if [ "$host_gib" -le 0 ] || ! goes agents deploys repairs locks; then return 0; fi
  while read -r key value rest; do
    [ "$key" != MemAvailable: ] || free=$((value / 1024))
  done 2>/dev/null <@memInfo@
  [ "$free" -gt 0 ] || return 0
  while read -r key value rest; do
    case $key in
      mru_evictable_data | mru_evictable_metadata | mfu_evictable_data | mfu_evictable_metadata) cache=$((cache + rest)) ;;
      size) size=$rest ;;
      c_min) min=$rest ;;
    esac
  done 2>/dev/null <@arcStats@
  # ZFS never shrinks below c_min
  [ "$cache" -le $((size - min)) ] || cache=$((size - min))
  [ "$cache" -le 0 ] || free=$((free + cache / 1048576))
  others=$(fresh)
  [ "$free" -lt $(((others + 1) * host_gib * 1024)) ] || return 0
  tight="the host has $((free / 1024)) GiB available, a run beside others needs $host_gib ($others just started)"
  return 1
}
# goes LINE...: another heavy nix of these lines goes, in a nix-slot or not
goes() {
  local l t
  for l in "$@"; do
    for t in "$dir/$l"/r.* "$dir/$l"/p.*/r.*; do
      if [ "$t" != "$ticket" ] && [ ! -d "$(place_line "$t")" ] && owned "$t"; then return 0; fi
    done
  done
  return 1
}
# roomy LINE: room, or waited for it long enough: @tightMax@ s as the next in
# line; for the host the runs of one nix-slot that long together, not each
roomy() {
  local spent
  case $1 in
    deploys*) return 0 ;;
    */p.*) spent=$dir/$1/patience ;;
    *) spent= ;;
  esac
  if room && { [ -e "$spent" ] || host_room; }; then return 0; fi
  [ -n "$tight_since" ] || tight_since=$SECONDS
  [ $((SECONDS - tight_since)) -ge @tightMax@ ] || return 1
  # after that time a full host holds nobody up; the jobs' limit does
  # while another agent's run goes: beyond it something is killed
  if room; then
    [ -z "$spent" ] || { : >"$spent"; } 2>/dev/null
    return 0
  fi
  ! goes agents
}
fits() { # LINE
  local d
  tight=
  case $1 in
    */p.*) [ "$(running "$1")" = 0 ] && roomy "$1" ;;
    locks) [ "$(running locks)" -lt 3 ] ;;
    deploys) [ "$(running deploys)" -lt $((@maxDeploys@ + single)) ] ;;
    *)
      d=$(running deploys)
      [ "$d" -ge 1 ] || d=1
      d=$((@slots@ - d))
      [ "$d" -ge 1 ] || d=1
      # a nix-slot takes its place now, its runs look for memory themselves
      [ "$(running agents)" -lt "$d" ] && { [ "$cmd" = nix-slot ] || roomy agents; }
      ;;
  esac
}
first() { # LINE: nobody before us waits (a stopped process doesn't count)
  local t state
  # a single deploy run passes the deploys that wait without the lock
  [ "$1$single" != deploys1 ] || return 0
  for t in "$dir/$1"/w.*; do
    [ "$1" != locks ] || [ "${t##*.}" = "$NIX_SLOT_LOCK" ] || continue
    [ "$t" != "$ticket" ] || return 0
    if alive "$t" && [ "$state" != T ]; then return 1; fi
  done
  return 0
}
holders() { # LINE: "pid 12 since 07:01: nix eval ...; ..."
  local t text all=''
  for t in "$dir/$1"/r.*; do
    if [ "$t" != "$ticket" ] && alive "$t" && read -r text <"$t"; then all="$all${all:+; }$text"; fi
  done 2>/dev/null
  echo "${all:-nobody any more}"
}
tell() {
  echo "$1" >&2
  [ -z "${NIX_SLOT_STATUS:-}" ] || { echo "$1" >>"$NIX_SLOT_STATUS"; } 2>/dev/null || :
}
# over LINE: LINE is a nix-slot's, and that has given its place back
over() { case $1 in */p.*) [ -e "$dir/$1/over" ] || [ ! -d "$dir/$1" ] ;; *) return 1 ;; esac; }
# sets $owner (header)
whose() {
  local unit
  owner=${NIX_SLOT_OWNER:-${HERMES_SESSION_ID:-}}
  if [ -z "$owner" ]; then
    { read -r unit </proc/self/cgroup; } 2>/dev/null || return 0
    unit=${unit##*/}
    case $unit in
      # names no agent chose
      run-* | session-* | user@* | hermes-*) ;;
      *.service | *.scope) owner=${unit%%[-.@]*} ;;
    esac
  fi
  owner=${owner//[!A-Za-z0-9_-]/_}
  owner=${owner:0:80}
}
# sets $at, the date of a new ticket in the agents' line, and removes the
# dead ones there: a waiter looks only as far as the first living one
date_ticket() {
  local t date last=0 own=0
  for t in "$dir"/agents/[rw].*; do
    alive "$t" || continue
    [ -n "$owner" ] && [ "${t##*.}" = "$owner" ] || continue
    own=$((own + 1))
    date=${t##*/?.}
    date=${date%%.*}
    # its own order: behind those that still wait. Only a number: anybody
    # can write a name here, and $(( )) would run a command in it.
    [[ $t == */w.* && $date =~ ^[1-8][0-9]{18}$ ]] || continue
    [ "$date" -le "$last" ] || last=$date
  done
  at=$(($(date +%s%N) + own * @turn@ * 1000000000))
  [ "$at" -gt "$last" ] || at=$((last + 1))
}
# take LINE WHAT: waits for a place; then $ticket is it. 1: no such line
# here, or it is over.
take() {
  local line=$1 id since at owner='' order told=0 start=$SECONDS next=${NIX_SLOT_TELL:-180}
  started $$
  if [ "$line" = agents ]; then
    whose
    # One after the other, for those that start together. A script that keeps
    # this lock costs each new ticket 2 s, and those that start together
    # their turns; never a place.
    { exec {order}<"$dir/agents"; } 2>/dev/null && flock -w 2 "$order"
    date_ticket
  else
    at=$(date +%s%N)
    [ "$line" != locks ] || owner=$NIX_SLOT_LOCK
  fi
  id=$at.$$.$since${owner:+.$owner}
  ticket=$dir/$line/w.$id
  { printf 'pid %s since %(%H:%M)T: %s\n' "$$" -1 "$(plain "$2" 160)" >"$ticket"; } 2>/dev/null || ticket=''
  [ -z "${order:-}" ] || exec {order}<&-
  [ -n "$ticket" ] || return 1
  # shellcheck disable=SC2064 # this line's values
  trap "tell 'stopped (SIGTERM) while waiting for an eval slot'; rm -f '$dir/$line/'[wr].'$id'; exit 143" TERM
  while ! over "$line"; do
    if first "$line" && fits "$line"; then
      # Taken, then counted again: of two that got here at once, at least
      # one sees the other and steps back.
      mv "$ticket" "$dir/$line/r.$id" 2>/dev/null
      ticket=$dir/$line/r.$id
      if over "$line"; then break; fi
      if fits "$line"; then
        trap - TERM
        [ "$told" = 0 ] || tell "got an eval slot $(date +%T)"
        return 0
      fi
      mv "$ticket" "$dir/$line/w.$id" 2>/dev/null
      ticket=$dir/$line/w.$id
      # not again at the same moment as the other one
      sleep "0.$((RANDOM % 9))"
    fi
    case $told$line in
      # behind the other runs of its own sequence: only a long wait counts
      0*/p.*) told=1 ;;
      0*)
        told=1
        tell "waiting for an eval slot $(date +%T) (nix-slot --list shows the line)"
        ;;
      *)
        if [ $((SECONDS - start)) -ge "$next" ]; then
          next=$((SECONDS - start + 600))
          tell "still waiting for an eval slot $(date +%T), $(((SECONDS - start) / 60)) min by now; ${tight:+$tight; }held by: $(holders "$line")"
        fi
        ;;
    esac
    sleep 0.2
  done
  trap - TERM
  rm -f "$ticket"
  ticket=
  return 1
}
# plain TEXT MAX: on one line, without control characters
plain() { printf %s "$1" | tr '[:cntrl:]' ' ' | cut -c1-"$2"; }
# repair_ok: NIX_SLOT_REPAIR says why, else exit 2 (a repair that silently
# waited in line would be the worst answer; so an empty one is refused too)
repair_ok() {
  local why
  NIX_SLOT_REPAIR=$(plain "$NIX_SLOT_REPAIR" 100)
  why=${NIX_SLOT_REPAIR//[[:space:]]/}
  [ "${#why}" -lt 8 ] || return 0
  echo "$cmd: a repair needs its reason (8 characters or more), e.g. --repair \"slot line stuck: places never freed\"; only for repairs of the nix line, the build path or the deploy path" >&2
  exit 2
}
# at_once WHAT WHY: a repair's ticket, which waits for nothing. No
# directory, no ticket: it runs all the same.
at_once() {
  local t since
  for t in "$dir"/repairs/r.*; do alive "$t" || :; done
  started $$
  ticket=$dir/repairs/r.$(date +%s%N).$$.$since
  { printf 'pid %s since %(%H:%M)T: %s (%s)\n' "$$" -1 "$(plain "$1" 160)" "$2" >"$ticket"; } 2>/dev/null || ticket=''
  adj_max=$((@oomAdj@ - 200))
}
# This shell waits for nix, and the place is its own: whatever nix leaves
# behind (ssh ControlMaster, daemonized helpers) keeps nothing. A SIGTERM to
# this wrapper ends nix; if this is killed, nix ends too (parent-death
# signal). nix killed by the OOM killer is said here: a unit in which that
# happens is stopped as a whole, and its log would just end.
heavy_run() {
  local child='' rc got start=$SECONDS stopped=0 dead=0
  # before the start, so that none of these leaves nix running uncounted
  trap 'stopped=1; [ -z "$child" ] || if started "$child"; then kill -TERM "$child" 2>/dev/null; else dead=1; fi' TERM INT HUP
  (
    # nix alone is first in line for the OOM killer (machines/som/
    # memory-priorities.nix, T3), not the wrappers that wait or watch: they
    # hold no memory to win back. Raising needs no privilege; never lowers
    # a higher one.
    # Not in a deploy or landing of agent-run: those end last.
    if [ -z "${AGENT_RUN_LAST:-}" ] && read -r adj </proc/self/oom_score_adj 2>/dev/null && [ "$adj" -lt "$adj_max" ]; then
      echo "$adj_max" >/proc/self/oom_score_adj 2>/dev/null || :
    fi
    trap - TERM INT HUP
    # a background job ignores Ctrl-C; nix doesn't
    NIX_SLOT_HELD=${ticket:-1} exec env --default-signal=INT,QUIT setpriv --pdeathsig TERM "$real" "$@"
  ) <&0 &
  child=$!
  [ "$stopped" = 0 ] || kill -TERM "$child" 2>/dev/null
  while :; do
    # (bash's own "Killed" line would show this source)
    wait "$child" 2>/dev/null
    rc=$?
    kill -0 "$child" 2>/dev/null || break
  done
  if [ "$stopped" = 1 ]; then
    # that wait may have ended with our signal, not with nix
    wait "$child" 2>/dev/null
    got=$?
    [ "$got" = 127 ] || rc=$got
    # nix was dead before our signal, and bash lost its status (it can when
    # both come at once, as they do when the OOM killer ends a unit)
    [ "$got$dead" != 1271 ] || rc=137
  fi
  if [ "$rc" = 137 ]; then
    tell "nix: KILLED (signal 9) $(date +%T) after $((SECONDS - start)) s, or its status was lost while this was stopped; most likely out of memory (journalctl -k on the host): nix $(printf %s "$*" | tr '\n' ' ' | cut -c1-160)"
  fi
  [ -z "$ticket" ] || rm -f "$ticket"
  exit "$rc"
}

ticket=
state=
adj_max=@oomAdj@
# why there is no room, and since when we are next without it
tight=
tight_since=
single=0

# part of a file name
NIX_SLOT_LOCK=${NIX_SLOT_LOCK//[!0-9]/}

if [ "$cmd" = nix-slot ]; then
  line=agents max=@maxAgent@ name='' want=''
  usage() {
    echo "usage: nix-slot [--deploy | --repair WHY] [--max <n>[s|m|h]] [--name TEXT] -- CMD... | nix-slot --done | nix-slot --list" >&2
    exit 2
  }
  while [ $# -gt 0 ]; do
    case $1 in
      --deploy) line=deploys max=@maxDeploy@ ;;
      --max) want=${2:-x}; shift ;;
      --name) name=${2:-}; shift ;;
      --repair) export NIX_SLOT_REPAIR=${2:-}; repair_ok; shift ;;
      --done)
        # the place around this goes back, as at its time limit: within a
        # second, or when the run in progress has ended
        ! owned "${NIX_PLACE:-}" || : >"$(place_line "$NIX_PLACE")/over"
        exit 0
        ;;
      --list)
        for l in repairs locks deploys agents; do
          for t in "$dir/$l"/[rw].*; do
            alive "$t" || continue
            { read -r text <"$t"; } 2>/dev/null || continue
            case ${t##*/} in r.*) s=runs ;; *) s=waits ;; esac
            echo "$l $s $text"
          done
        done
        exit 0
        ;;
      --) shift; break ;;
      -*) usage ;;
      *) break ;;
    esac
    shift || usage
  done
  [ $# -gt 0 ] || usage
  if [ -n "$want" ]; then
    [[ $want =~ ^([0-9]{1,6})([smh]?)$ ]] || usage
    s=$((10#${BASH_REMATCH[1]}))
    case ${BASH_REMATCH[2]} in m) s=$((s * 60)) ;; h) s=$((s * 3600)) ;; esac
    if [ "$s" -gt "$max" ]; then echo "nix-slot: --max is at most $max s here" >&2; else max=$s; fi
  fi
  # a repair takes no place: each heavy run in it starts by itself
  if [ -n "${NIX_SLOT_REPAIR+x}" ]; then
    repair_ok
    unset NIX_SLOT_HELD NIX_PLACE
    exec "$@"
  fi
  # nor does who has a lock that others wait for
  [ -z "${NIX_SLOT_LOCK:-}" ] || exec "$@"
  # in a place already: that one. A deploy never settles for an agent's.
  if [ "$line" = agents ] && [ -n "${NIX_SLOT_HELD:-}" ]; then exec "$@"; fi
  case ${NIX_PLACE:-} in
    "$dir/$line"/r.* | "$dir"/deploys/r.*) if owned "$NIX_PLACE"; then exec "$@"; fi ;;
  esac
  unset NIX_SLOT_HELD NIX_PLACE
  [ "$line" = agents ] || export NIX_SLOT_DEPLOY=1
  if ! take "$line" "${name:-$*} (at most $((max / 60)) min)"; then
    echo "nix-slot: no lines in $dir, running without a place" >&2
    exec "$@"
  fi
  inner=$(place_line "$ticket")
  mkdir -p "$inner"
  # The time limit: runs that still wait inside go to the big line at once,
  # the place goes back when the one in progress has ended.
  (
    end=$((SECONDS + max))
    while owned "$ticket"; do
      # over: the limit, or nix-slot --done
      if [ "$SECONDS" -ge "$end" ] || [ -e "$inner/over" ]; then
        if [ ! -e "$inner/over" ]; then
          : >"$inner/over"
          echo "nix-slot: its $max s are over: the place goes to the next; further nix runs wait in line one by one" >&2
        fi
        busy=0
        for t in "$inner"/r.*; do ! owned "$t" || busy=1; done
        [ "$busy" = 1 ] || { rm -rf "$ticket" "$inner"; exit; }
      fi
      sleep 1 2>/dev/null
    done
  ) </dev/null >/dev/null &
  limit=$!
  NIX_PLACE=$ticket setpriv --pdeathsig TERM "$@"
  rc=$?
  [[ $(jobs -pr) != *"$limit"* ]] || kill "$limit" 2>/dev/null
  # a run it left behind in the background still counts (alive)
  owner=$ticket
  for t in "$inner"/r.*; do
    if owned "$t"; then owner=; fi
  done
  [ -z "$owner" ] || rm -rf "$ticket" "$inner"
  exit "$rc"
fi

heavy=0
if [ -z "${NIX_SLOT_HELD:-}" ]; then
  # The subcommand: the first argument that names one (an option's value
  # rarely does, and nix's option list is long), then flake's own.
  sub=
  next=
  for arg in "$@"; do
    if [ -z "$sub" ]; then
      case "$arg" in
        build | bundle | config | copy | daemon | derivation | develop | edit | env | eval | flake | fmt | formatter | hash | help | help-stores | key | log | nar | path-info | print-dev-env | profile | registry | repl | run | search | shell | store | upgrade-nix | why-depends) sub=$arg ;;
      esac
      [ -z "$sub" ] || [ "$sub" = flake ] || break
    else
      case "$arg" in
        archive | check | clone | info | init | lock | metadata | new | prefetch | show | update) next=$arg; break ;;
      esac
    fi
  done
  case "$sub $next" in
    "eval "* | "build "* | "flake check" | "flake show") heavy=1 ;;
  esac
  # An expression is light when nothing in the call can name a file, a flake
  # or a URL, and it uses no builtins. That sorts honest calls; it does not
  # bound what an expression can take.
  expr=0
  for arg in "$@"; do
    case $arg in
      --help | --version) heavy=0 ;;
      --expr) [ "$expr" != 0 ] || expr=1 ;;
      --*) ;;
      # -f, also joined to others (-Lf)
      -*f*) expr=no ;;
    esac
  done
  case $expr in
    1)
      all="$*"
      case ${all,,} in
        *[/\<]* | *import* | *flake* | *fetch* | *builtins* | *__* | *derivation* | *file*) ;;
        *) [ "$sub" != eval ] || heavy=0 ;;
      esac
      ;;
  esac
fi
[ "$heavy" = 1 ] || exec "$real" "$@"

if [ -n "${NIX_SLOT_REPAIR+x}" ]; then
  repair_ok
  at_once "nix $*" "repair: $NIX_SLOT_REPAIR"
  # beside it, for 2 s at most: a journal that hangs holds no repair up
  (timeout -k 1 2 @logger@ -t nix-slot-repair -- "pid $$: $NIX_SLOT_REPAIR: $(plain "nix $*" 300)" &) </dev/null >/dev/null 2>&1
  heavy_run "$@"
fi
if [ -n "${NIX_SLOT_LOCK:-}" ]; then
  take locks "nix $*" || :
  heavy_run "$@"
fi

# Inside a nix-slot: in its place, one heavy run at a time. What claims to
# be a deploy inside an agent's goes to the deploys' line: never behind that agent's build.
case ${NIX_SLOT_DEPLOY:+deploy}:${NIX_PLACE:-} in
  *: | "deploy:$dir/agents"/*) ;;
  *)
    if owned "$NIX_PLACE"; then
      inner=$(place_line "$NIX_PLACE")
      ! take "${inner#"$dir/"}" "nix $*" || heavy_run "$@"
    fi
    ;;
esac
line=agents
if [ -n "${NIX_SLOT_DEPLOY:-}" ]; then line=deploys single=1; fi
take "$line" "nix $*" || echo "nix: no eval slots in $dir, running without one" >&2
heavy_run "$@"
