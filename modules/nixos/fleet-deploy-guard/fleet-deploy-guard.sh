#!/usr/bin/env bash
# fleet-deploy-guard: no deploy rolls back a newer one, whoever deploys
# (./default.nix says where it runs; docs/agave.md, "Two deployers").
#
#   fleet-deploy-guard claim TOPLEVEL REV HOLDER [TTL]
#       before a deploy writes anything to this machine (vars, profile,
#       boot entry): REV must be on GitHub's main and descend from the last
#       revision claimed here (after a force-push of main: only main's tip),
#       and no other holder may hold the lease. Then the lease is HOLDER's
#       for TTL seconds (default 14400, a deploy's longest run; release
#       ends it), the high-water mark is REV and
#       TOPLEVEL is the one system the next switch may activate.
#       The lease keeps a second deploy's vars upload and switch from
#       interleaving with the first's; the check below is what makes an
#       older revision impossible to activate even if a lease expired.
#       Exit 0 claimed, 3 older than what this machine has (skip it: a
#       newer deploy got here first), 4 not on main / unreadable, 75 another
#       deploy holds the lease (try again later), 2 usage.
#   fleet-deploy-guard release HOLDER
#   fleet-deploy-guard hold HOLDER [TTL]
#       the lease alone (exit 75 when another holder has it): taken on the
#       Tang peers (vit <-> som) while a deployer reboots a machine, so
#       the other deployer cannot reboot the peer at the same time.
#   fleet-deploy-guard check TOPLEVEL ACTION
#       the pre-switch check (system.preSwitchChecks): TOPLEVEL must be the
#       running system, or the one the latest claim named.
#   fleet-deploy-guard allow TOPLEVEL REASON
#       a person's deliberate deploy of TOPLEVEL that no claim covers (a
#       rollback): valid for one hour.
#   fleet-deploy-guard on-main [REV]
#       prints REV if it is on GitHub's main (exit 4: it is not), without REV
#       main's tip. Claims nothing (../pebble-link/release.nix uses it).
#   fleet-deploy-guard status
#
# Not a boundary against a deployer that means harm: both are root on
# every machine (they could `allow`, set NIXOS_NO_CHECK or edit the state),
# and claim trusts its caller that TOPLEVEL was built from REV. It keeps
# two well-behaved deployers from undoing each other.
#
# State: /var/lib/fleet-deploy-guard/high-water (survives reboots),
# /run/fleet-deploy-guard/{lease,intent} (a reboot clears them), the
# treeless mirror of main in /var/lib/fleet-deploy-guard/main.git.
set -u
state=${FLEET_DEPLOY_GUARD_STATE:-/var/lib/fleet-deploy-guard}
run=${FLEET_DEPLOY_GUARD_RUN:-/run/fleet-deploy-guard}
remote=${FLEET_DEPLOY_GUARD_REMOTE:-@remote@}
branch=${FLEET_DEPLOY_GUARD_BRANCH:-main}
current=${FLEET_DEPLOY_GUARD_CURRENT:-/run/current-system}
mirror=$state/main.git
hw=$state/high-water
now=$(date +%s)

die() { echo "fleet-deploy-guard: $1" >&2; exit "${2:-2}"; }
is_rev() { [[ $1 =~ ^[0-9a-f]{40}$ ]]; }
is_top() { [[ $1 =~ ^/nix/store/[0-9a-z]{32}-[^/]+$ ]]; }
g() { git -C "$mirror" "$@"; }

# main's tip, fetched now (commits only: the treeless filter keeps it small)
fetch_main() {
  if [ ! -d "$mirror" ]; then
    git init -q --bare "$mirror" || return 1
  fi
  timeout 120 git -C "$mirror" -c protocol.version=2 fetch -q --filter=tree:0 --no-tags \
    "$remote" "+refs/heads/$branch:refs/heads/$branch" || return 1
  g rev-parse --verify -q "refs/heads/$branch^{commit}"
}

lease_holder() {
  local h exp
  [ -f "$run/lease" ] || return 1
  read -r h exp _ <"$run/lease" || return 1
  [ "${exp:-0}" -gt "$now" ] || return 1
  echo "$h"
}

cmd=${1:-}
shift || true
case $cmd in
  claim)
    [ $# -ge 3 ] && [ $# -le 4 ] || die "usage: claim TOPLEVEL REV HOLDER [TTL]"
    top=$1 rev=$2 holder=$3 ttl=${4:-14400}
    is_top "$top" || die "not a store path: $top"
    is_rev "$rev" || die "not a full commit id: $rev"
    [[ $holder =~ ^[A-Za-z0-9._:@/-]{1,100}$ ]] || die "bad holder: $holder"
    [[ $ttl =~ ^[0-9]{1,6}$ ]] || die "bad ttl: $ttl"
    install -d -m 0700 "$state" "$run" "$run/intent"
    exec 9>"$run/lock"
    flock -w 60 9 || die "the guard's own lock is busy" 75
    if other=$(lease_holder) && [ "$other" != "$holder" ]; then
      die "another deploy holds this machine: $(cat "$run/lease")" 75
    fi
    tip=$(fetch_main) || die "reading $remote $branch failed (offline?): not claimed" 4
    if ! g merge-base --is-ancestor "$rev" "$tip" 2>/dev/null; then
      die "$rev is not on $branch of $remote (tip $tip): deploy only what is pushed to main" 4
    fi
    last=$(cat "$hw" 2>/dev/null || true)
    if is_rev "$last" && [ "$last" != "$rev" ]; then
      if g merge-base --is-ancestor "$last" "$tip" 2>/dev/null; then
        if ! g merge-base --is-ancestor "$last" "$rev" 2>/dev/null; then
          die "$rev is older than $last, which this machine already got: skipped (a newer deploy came first)" 3
        fi
      elif [ "$rev" != "$tip" ]; then
        # $last left main (a force-push): only main's tip from now on
        die "the last revision deployed here ($last) is no longer on $branch (force-pushed?); only $branch's tip $tip may be deployed" 3
      fi
    fi
    # intent and lease first, the high-water mark last (check reads them
    # under the same lock, shared)
    printf '%s %s\n' "$rev" "$holder" >"$run/intent/${top#/nix/store/}"
    printf '%s %s %s %s\n' "$holder" "$((now + ttl))" "$rev" "$top" >"$run/lease.tmp" && mv "$run/lease.tmp" "$run/lease"
    printf '%s\n' "$rev" >"$hw.tmp" && mv "$hw.tmp" "$hw"
    echo "claimed $rev for $top by $holder"
    ;;
  release)
    [ $# = 1 ] || die "usage: release HOLDER"
    { exec 9>"$run/lock"; } 2>/dev/null || exit 0
    flock -w 60 9 || exit 0
    if h=$(lease_holder) && [ "$h" = "$1" ]; then rm -f "$run/lease"; fi
    ;;
  hold)
    # the lease alone, no revision: a deployer rebooting this machine's
    # Tang peer keeps the other deployer from rebooting this one meanwhile
    [ $# -ge 1 ] && [ $# -le 2 ] || die "usage: hold HOLDER [TTL]"
    holder=$1 ttl=${2:-3600}
    [[ $holder =~ ^[A-Za-z0-9._:@/-]{1,100}$ ]] || die "bad holder: $holder"
    [[ $ttl =~ ^[0-9]{1,6}$ ]] || die "bad ttl: $ttl"
    install -d -m 0700 "$run"
    exec 9>"$run/lock"
    flock -w 60 9 || die "the guard's own lock is busy" 75
    if other=$(lease_holder) && [ "$other" != "$holder" ]; then
      die "another deploy holds this machine: $(cat "$run/lease")" 75
    fi
    printf '%s %s hold -\n' "$holder" "$((now + ttl))" >"$run/lease.tmp" && mv "$run/lease.tmp" "$run/lease"
    echo "held by $holder"
    ;;
  on-main)
    [ $# -le 1 ] || die "usage: on-main [REV]"
    [ $# = 0 ] || is_rev "$1" || die "not a full commit id: $1"
    install -d -m 0700 "$state" "$run"
    exec 9>"$run/lock"
    flock -w 60 9 || die "the guard's own lock is busy" 75
    tip=$(fetch_main) || die "reading $remote $branch failed (offline?)" 4
    rev=${1:-$tip}
    g merge-base --is-ancestor "$rev" "$tip" 2>/dev/null ||
      die "$rev is not on $branch of $remote (tip $tip)" 4
    echo "$rev"
    ;;
  check)
    top=$(readlink -f "${1:-}") action=${2:-}
    # only what activates or installs a system; dry-activate and check
    # only look (auto-deploy's plan reads dry-activate of unclaimed systems)
    case $action in switch | boot | test) ;; *) exit 0 ;; esac
    cur=$(readlink -f "$current" 2>/dev/null || true)
    # the running system again (a re-run, a restore): nothing goes back
    [ -n "$top" ] && [ "$top" = "$cur" ] && exit 0
    # the first deploy of this guard: the running system has no claim
    # step yet, and nothing was ever claimed here. Once a claim exists, a
    # running system without the guard (a failed first switch, a rollback,
    # an old generation booted) changes nothing: claims rule.
    if [ ! -x "$cur/sw/bin/fleet-deploy-guard" ] && [ ! -s "$hw" ]; then
      echo "fleet-deploy-guard: the running system predates the guard and nothing was claimed here yet; allowing this first deploy" >&2
      exit 0
    fi
    if [ -d "$run" ]; then
      { exec 9>>"$run/lock"; } 2>/dev/null && flock -s -w 60 9
    fi
    f=$run/intent/${top#/nix/store/}
    if [ -f "$run/allow/${top#/nix/store/}" ]; then
      read -r until _ <"$run/allow/${top#/nix/store/}"
      [ "${until:-0}" -gt "$now" ] && { echo "fleet-deploy-guard: allowed by hand: $(cut -d' ' -f2- "$run/allow/${top#/nix/store/}")" >&2; exit 0; }
    fi
    if [ ! -f "$f" ]; then
      {
        echo "fleet-deploy-guard: refusing to $action $top: no deploy claimed it."
        echo "  Deploy main through auto-deploy / deploy-parallel.sh (Hermes) or agave's clan (Agave); they claim first."
        echo "  A deliberate deploy of something else (a rollback): fleet-deploy-guard allow $top '<why>'"
      } >&2
      exit 1
    fi
    read -r rev _ <"$f"
    last=$(cat "$hw" 2>/dev/null || true)
    if [ "$rev" != "$last" ]; then
      echo "fleet-deploy-guard: refusing to $action $top: it is revision $rev, but this machine was since claimed for $last (newer)" >&2
      exit 1
    fi
    ;;
  allow)
    [ $# = 2 ] || die "usage: allow TOPLEVEL REASON"
    top=$(readlink -f "$1"); is_top "$top" || die "not a store path: $1"
    install -d -m 0700 "$run" "$run/allow"
    printf '%s %s\n' "$((now + 3600))" "$2" >"$run/allow/${top#/nix/store/}"
    echo "allowed $top for one hour"
    ;;
  status)
    echo "high-water=$(cat "$hw" 2>/dev/null || echo none)"
    echo "lease=$(cat "$run/lease" 2>/dev/null || echo none)"
    if h=$(lease_holder); then echo "lease-active=$h"; else echo "lease-active=none"; fi
    for f in "$run"/intent/*; do [ -e "$f" ] && echo "intent ${f##*/} $(cat "$f")"; done
    ;;
  *) die "usage: claim|release|check|allow|status (see the header)" ;;
esac
