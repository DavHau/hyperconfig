# auto-deploy: the nightly deploy's mechanics (../auto-deploy.nix); the
# agent decides, this script does the steps the same way every time.
#
#   auto-deploy plan [MACHINE...]       per machine: what main@origin changes
#   auto-deploy apply MACHINE switch    live switch, health, selfheal confirm
#   auto-deploy apply MACHINE reboot    `boot` + clean reboot, wait, verify
#                                        (servers only: laptops are never
#                                        rebooted, see `laptops` below;
#                                        refused with exit 7 when the root
#                                        would not unlock on its own)
#   auto-deploy apply MACHINE boot      laptops only (servers have `reboot`):
#                                        everything up to the activation, then
#                                        only the boot entry. Nothing is
#                                        activated or rebooted: main runs from
#                                        Dave's next restart on. For what a
#                                        live switch refuses (exit 3). Set
#                                        already: exit 10, RESTART-PENDING
# Every apply first verifies the new closure's store paths on the target
# (../../self-heal/verify-closure.sh): corrupt and not repairable = exit 9,
# REBOOT-REFUSED-CORRUPT, nothing changed.
# `switch` of a server whose boot parts change (boot_changes: kernel,
# initrd, kernel-modules, kernel-params) is refused with exit 3: reboot.
#   auto-deploy apply MACHINE switch|reboot --detach
#                                        som only: everything up to the
#                                        activation, then the pending record,
#                                        then the activation starts on som
#                                        at once (its own unit, 1 s timer only
#                                        so the scheduling ssh returns; it
#                                        restarts this container, so the
#                                        caller may die any time after the
#                                        record is written: collect gives
#                                        the verdict). No hold-off: agent jobs
#                                        cut by the restart resume at the
#                                        container's start (../agent-job.nix)
#   auto-deploy collect RECORD|--pending  a detached som apply's verdict:
#                                        waits for its scheduled switch on
#                                        som, then the checks apply ends
#                                        with (current, new failed units,
#                                        selfheal confirm, hermes runtime).
#                                        Every --detach apply leaves a record
#                                        in @steps@/pending (AUTO_DEPLOY_STATUS:
#                                        a deploy-parallel status file the
#                                        verdict line is appended to); the
#                                        container's auto-deploy-collect
#                                        service runs `collect --pending` at
#                                        each start, so the verdict outlives
#                                        the restart of the container that
#                                        started the deploy. Collected once.
#   auto-deploy lock CMD...             CMD under the fleet deploy lock
#
# deploy-parallel.sh (the fleet-change-delegation skill) reboots servers
# through `apply MACHINE reboot` too, with AUTO_DEPLOY_REV (the main it
# deploys; must be on origin/main) and AUTO_DEPLOY_LOCK_FD (its open
# descriptor of the deploy lock, held or not).
#
# Every apply deploys the toplevel of origin/main at the time of the call
# (a throwaway worktree, like deploy-parallel.sh), built on som with the
# bump's limits, GC-rooted (infra-space-gcroot). Build, copy and checks
# come first; from then on it holds @lock@ (flock, shared with
# deploy-parallel.sh, which the interactive sessions and the security
# nights deploy through: one deploy at a time) and looks again whether the
# machine moved meanwhile: a newer main there, or this one, = exit 10.
# ./common.sh has what both tools share. Secrets: clan's own `vars upload --directory`
# output, streamed to the target's secret location over the `.d` name and
# swapped in, as clan's upload does (a bare upload dials the raw mesh IP,
# which fails host-key checks). Root's shell on targets is fish: every
# remote step is a bash script on stdin.
#
# Before the first write to a machine (vars), apply claims it with the
# machine's fleet-deploy-guard (../../fleet-deploy-guard): the rev must be
# on GitHub's main and not older than what the machine already got from
# any deployer (Hermes or Agave); another deployer's lease = exit 75 (try
# later), an older rev = exit 10 (skipped: a newer deploy came first).
# The same script is Agave's deploy (../../spaces/agave-fleet-deploy.nix),
# with @repo@ its fleet, @remote@ its git remote, @hostSuffix@ empty (its
# ssh reaches `<m>` through the tunnels) and @holder@ agave.

# An apply evaluates and builds in one place of the deploys' line (in_place); what
# else clan's nix (../nix-slots.sh) does here goes in that line too, never
# behind the agents' builds.
export NIX_SLOT_DEPLOY=1
repo=@repo@
gitremote=@remote@
hs=@hostSuffix@
holder=@holder@
lock=@lock@
nixc=(@nix@ --max-jobs 2 --cores 8)
clan=@clan@
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
machines=" @machines@ "

die() { echo "auto-deploy: $*" >&2; exit 2; }
r() { local m=$1; shift; timeout "${T:-60}" ssh "${ssh_opts[@]}" "$m$hs" bash -s -- "$@"; }
# Dave's laptops: switched, or given main as their next boot (`boot`), never
# rebooted (their disk asks for a passphrase at boot, so an unattended
# reboot leaves them at the prompt).
# A pending kernel shows as a red "Restart Needed" in their taskbar
# (../../restart-needed) and Dave reboots when it suits him.
laptops=" amy joy "
# shellcheck disable=SC2034 # ./common.sh: keep_on
keep_ssh=(ssh "${ssh_opts[@]}")
is_laptop() { case "$laptops" in *" $1 "*) ;; *) return 1 ;; esac; }
check_machine() { case "$machines" in *" $1 "*) ;; *) die "not a fleet machine: $1 (one of:$machines)" ;; esac; }

# shellcheck source=/dev/null
. "@common@"
said=''
# what activation_over (./common.sh) saw
activating=''
wt=''
rev=''
vd=''
claimed=''
# Tang peers whose lease this run holds (can_auto_unlock, a subshell)
heldf=$(mktemp "${TMPDIR:-/tmp}/auto-deploy-held.XXXXXX")
steps=@steps@
cleanup() {
  [ -z "$vd" ] || rm -rf "$vd" "$vd.log"
  # the lease only: the claim (high-water, intent) stays, so a scheduled
  # switch or reboot of this run still passes the machine's check
  [ -z "$claimed" ] || T=30 r "$claimed" "$holder" "${out:-/nonexistent}" <<<'g=/run/current-system/sw/bin/fleet-deploy-guard; [ -x "$g" ] || g=$2/sw/bin/fleet-deploy-guard; [ -x "$g" ] && "$g" release "$1"; true' >/dev/null 2>&1
  # held Tang peers: released once this machine is back; a detached (som)
  # reboot keeps them until their lease runs out (1 h: its Tang wait of at
  # most 10 min plus the boot)
  if [ -s "$heldf" ] && [ "${keep_held:-}" != 1 ]; then
    while read -r s; do
      T=30 r "$s" "$holder" <<<'g=/run/current-system/sw/bin/fleet-deploy-guard; [ -x "$g" ] && "$g" release "$1"; true' >/dev/null 2>&1
    done <"$heldf"
  fi
  rm -f "$heldf"
  [ -z "$wt" ] || { git -C "$repo" worktree remove --force "$wt" >/dev/null 2>&1; git -C "$repo" worktree prune; }
}
trap cleanup EXIT
# newer_waits MACHINE: a laptop whose newest claimed main is set as its next
# boot (`boot`): that deploy is done, an older main has nothing to do there.
# Laptops only: a server in that state waits for a reboot or fell back from
# one, which is not done. Then $waits is what to say of it.
waits=''
newer_waits() {
  local top
  is_laptop "$1" || return 1
  top=$(T=30 r "$1" <<<'# waits-for-boot
s=$(/run/current-system/sw/bin/fleet-deploy-guard status) || exit 1
p=$(readlink -f /nix/var/nix/profiles/system)
! grep -qF "intent ${p##*/} $(sed -n "s/^high-water=//p" <<<"$s") " <<<"$s" || echo "$p"' 2>/dev/null) || return 1
  [ -n "$top" ] && [ "$(next_boot "$1" | head -n 1)" = "next=$top" ] || return 1
  # shellcheck disable=SC2154 # ./common.sh
  T=20 r "$1" <<<"$activating_q" >/dev/null 2>&1 || return 1
  waits="; that one is set for its next boot and runs from Dave's next restart on"
}
# newer_there MACHINE: exit 10 (the caller's "nothing to do"), before the
# lock, a build or any write, when MACHINE's guard high-water mark is a
# revision on main that contains, and is newer than, the one this run
# would deploy: another deployer (or an earlier run) shipped more already,
# and the guard's claim would refuse this run anyway. A stale request (an
# old confirm card) ends here. Anything unsure (no guard, unreachable, a
# revision not on main) returns: the full apply decides. The same
# revision is judged after the build (UP-TO-DATE, below): secrets may have
# changed without a commit, so only the system plus its vars prove it.
newer_there() {
  local m=$1 want hw
  [ "${AUTO_DEPLOY_FORCE:-}" != 1 ] || return 0
  git -c maintenance.auto=false -C "$repo" fetch -q "$gitremote" "+refs/heads/main:refs/remotes/$gitremote/main" 2>/dev/null || return 0
  want=$(git -C "$repo" rev-parse -q --verify "refs/remotes/$gitremote/main^{commit}") || return 0
  if [ -n "${AUTO_DEPLOY_REV:-}" ]; then
    want=$(git -C "$repo" rev-parse -q --verify "$AUTO_DEPLOY_REV^{commit}") || return 0
  fi
  hw=$(T=30 r "$m" <<<'g=/run/current-system/sw/bin/fleet-deploy-guard; [ -x "$g" ] || exit 1; "$g" status' 2>/dev/null | sed -n 's/^high-water=//p')
  [[ $hw =~ ^[0-9a-f]{40}$ ]] && [ "$hw" != "$want" ] || return 0
  git -C "$repo" merge-base --is-ancestor "$hw" "refs/remotes/$gitremote/main" 2>/dev/null || return 0
  git -C "$repo" merge-base --is-ancestor "$want" "$hw" 2>/dev/null || return 0
  # (that deploy goes on or failed; the next try takes the newest main)
  claimed_runs "$m" "$hw" || newer_waits "$m" || { echo "auto-deploy: BUSY $m: the newer main ${hw:0:12} was claimed there, but it does not run it (yet); nothing changed on $m, try again later" >&2; exit 75; }
  echo "auto-deploy: SKIPPED-NEWER $m: a deploy of main ${hw:0:12} (which contains ${want:0:12}) was claimed there already; nothing to deploy, nothing changed on $m$waits" >&2
  exit 10
}
# (no background maintenance in a fetch: it would keep this run's locks)
worktree() { # origin/main in a throwaway worktree: sets wt and rev
  git -c maintenance.auto=false -C "$repo" fetch -q "$gitremote" "+refs/heads/main:refs/remotes/$gitremote/main" || die "git fetch failed"
  rev=$(git -C "$repo" rev-parse "refs/remotes/$gitremote/main") || die "no $gitremote/main"
  if [ -n "${AUTO_DEPLOY_REV:-}" ]; then
    # deploy-parallel.sh pins the main it decided on; only main's history
    git -C "$repo" merge-base --is-ancestor "$AUTO_DEPLOY_REV" "$rev" 2>/dev/null || die "AUTO_DEPLOY_REV $AUTO_DEPLOY_REV is not on $gitremote/main"
    rev=$(git -C "$repo" rev-parse "$AUTO_DEPLOY_REV^{commit}") || die "bad AUTO_DEPLOY_REV"
  fi
  wt=$(mktemp -d "${TMPDIR:-/tmp}/auto-deploy.XXXXXX")
  git -C "$repo" worktree add -q --detach "$wt" "$rev" || die "worktree failed"
  mkdir -p "$steps"
  echo "rev $rev"
}

# Read-only facts on the target. failed= also lists a login proxy that
# cannot start: it retries every 5 s forever (hyperhermes/lib/sso.nix
# retryIssuerUnit), so systemd never calls it failed. Counted when it is
# waiting for its next try or came back under 35 s ago (a try can hang in
# a 30 s dial timeout); $1 = seconds it gets to settle first (the verdict
# only: the other callers just look). A very first try that hangs is not
# seen here, only by the sso-unit-restart-loop alert.
# Only these units: others without a start limit (agave-tunnel) flap for
# minutes after a boot and would stop every rollout.
facts='looping() {
  systemctl list-units --all --plain --no-legend "oauth2-proxy*.service" 2>/dev/null | cut -d" " -f1 | while read -r u; do
    [ "$(systemctl show "$u" -p NRestarts --value)" != 0 ] || [ "$(systemctl show "$u" -p SubState --value)" = auto-restart ] || continue
    s=$(systemctl show "$u" -p ExecMainStartTimestampMonotonic --value); up=$(cut -d. -f1 /proc/uptime)
    case $(systemctl show "$u" -p SubState --value) in running) [ $((up - s / 1000000)) -lt 35 ] || continue ;; dead|failed) continue ;; esac
    echo "$u"
  done
}
loop=$(looping)
while [ -n "$loop" ] && [ "$SECONDS" -lt "${1:-0}" ]; do sleep 1; loop=$(looping); done
cur=$(readlink -f /run/current-system); boot=$(readlink -f /run/booted-system)
echo "current=$cur"; echo "booted=$boot"; echo "profile=$(readlink -f /nix/var/nix/profiles/system)"; echo "kernel=$(uname -r)"
echo "boot_id=$(cat /proc/sys/kernel/random/boot_id)"
echo "state=$(systemctl is-system-running 2>/dev/null)"
echo "failed=$({ systemctl list-units --failed --plain --no-legend 2>/dev/null | cut -d" " -f1; echo "$loop"; } | grep . | sort -u | tr "\n" " ")"
echo "localtime=$(date "+%F %H:%M %Z")"; echo "hour=$(date +%H)"
loginctl list-sessions --no-legend 2>/dev/null | while read -r s _; do
  t=$(loginctl show-session "$s" -p Type --value 2>/dev/null)
  case $t in wayland|x11) ;; *) continue ;; esac
  [ "$(loginctl show-session "$s" -p Active --value)" = yes ] || continue
  echo "desktop=$s user=$(loginctl show-session "$s" -p Name --value) locked=$(loginctl show-session "$s" -p LockedHint --value)"
done'

# plan_facts MACHINE: its facts, asked up to 3 times: one stalled ssh (som
# busy with a switch, 2026-12-29) is not an offline machine. A failed try
# prints nothing.
plan_facts() {
  local got i
  for i in 1 2 3; do
    [ "$i" = 1 ] || sleep 1
    if got=$(T=30 r "$1" <<<"$facts" 2>/dev/null); then echo "$got"; return 0; fi
  done
  return 1
}

# What booting T would change, read on the target (T present there). The
# boot parts (kernel, initrd, kernel-modules, kernel-params) are judged by
# boot_changes below, the fleet's one rule.
compare='T=$1; B=$(readlink -f /run/booted-system); C=$(readlink -f /run/current-system)
echo "kernel-version: booted $(basename "$(dirname "$(readlink -f "$B/kernel")")") -> new $(basename "$(dirname "$(readlink -f "$T/kernel")")")"
for f in $(cd "$T/etc/systemd/system" && ls -d zfs-import* *.mount 2>/dev/null) $(cd "$C/etc/systemd/system" && ls -d zfs-import* *.mount 2>/dev/null); do
  # drop-in dirs (zfs-import.target.d) too: cmp fails on any directory
  a=$(readlink -f "$C/etc/systemd/system/$f"); b=$(readlink -f "$T/etc/systemd/system/$f")
  [ "$a" = "$b" ] || diff -rq "$a" "$b" >/dev/null 2>&1 || echo "CHANGE mount-unit $f"
done | sort -u
cmp -s "$C/switch-inhibitors" "$T/switch-inhibitors" 2>/dev/null || echo "CHANGE switch-inhibitors (systemd/dbus: a live switch is refused)"
echo "--- dry-activate"
# with a /run/nixos of its own: a look takes the lock of a switch,
# and a switch that starts meanwhile would end with "Could not acquire lock"
mkdir -p /run/nixos; D=$(mktemp -d /run/deploy-look.XXXXXX) && cp -a /run/nixos/. "$D"
P=$(unshare -m bash -c "mount --bind \"\$1\" /run/nixos && exec \"\$2/bin/switch-to-configuration\" dry-activate" - "$D" "$T" 2>&1); rc=$?
[ -z "$D" ] || rm -rf "$D"
# in full: may_switch and restarts_us look for units in these lists
grep -E "^would (stop|restart|start|reload)|NOT" <<<"$P"
case $rc in
  0) echo "--- planned" ;;
  100) echo "CHANGE switch-inhibitors (another init interface: a live switch is refused)"; echo "--- planned" ;;
  *) tail -n 5 <<<"$P"; echo "dry-activate failed (rc=$rc)" ;;
esac'
# planned CHANGES: both looks got their answer, the boot parts' too
planned() { ! grep -q '^CHANGE unknown' <<<"$1" && grep -qx -e '--- planned' <<<"$1"; }
# restarts_us CHANGES: that switch of som restarts this container
restarts_us() { grep -qE '^would (stop|restart) .*container@infra-space[.]service' <<<"$1"; }

# The fleet's one "reboot needed" rule (../../restart-needed/restart-needed.sh,
# the taskbar badge's and the alert's): MACHINE TOPLEVEL -> one
# "CHANGE <part>" line per differing boot part of the booted system vs
# TOPLEVEL (present on MACHINE), then "REBOOT-NEEDED". Nothing when no
# reboot is owed. No answer: asked again for DEPLOY_LOOK_WAIT s (60), then
# "CHANGE unknown" alone and exit 2: never a reason to reboot, nor to switch.
rn_script=@restartNeeded@
boot_changes() {
  local why rc end=$((SECONDS + ${DEPLOY_LOOK_WAIT:-60}))
  while :; do
    why=$(T=60 r "$1" --why /run/booted-system "$2" <"$rn_script")
    rc=$?
    case $rc in 255 | 124) ;; *) break ;; esac
    [ "$SECONDS" -lt "$end" ] || break
    sleep 1
  done
  case $rc in
    0) while read -r p; do echo "CHANGE $p"; done <<<"$why"; echo "REBOOT-NEEDED" ;;
    1) ;;
    *) echo "CHANGE unknown (restart-needed check failed on $1, rc=$rc): not known whether a reboot is owed"; return 2 ;;
  esac
}
# Will MACHINE's root unlock on its own after a reboot (Tang peers from
# main's config: vit <-> som)? Prints ONE verdict line; exit 1 = no.
unlock_script=@canAutoUnlock@
# Part 7: NEW_TOPLEVEL -> verify (and repair) its new store paths on the
# target; exit 9 + a REBOOT-REFUSED-CORRUPT line when corrupt.
verify_script=@verifyClosure@
# Exit 3 + the unit name when a reboot is pending on this machine.
pending_q='for u in auto-deploy-reboot.timer auto-deploy-reboot.service; do systemctl is-active --quiet "$u" && { echo "$u"; exit 3; }; done; exit 0'
# eval_raw ARG...: tried twice, its errors shown (a reboot or a collection can
# cut one off)
eval_raw() { "${nixc[@]}" eval --raw "$@" || "${nixc[@]}" eval --raw "$@"; }
can_auto_unlock() {
  local peers v
  peers=$(eval_raw "$wt#nixosConfigurations.$1.config.hyper.selfHeal.bootHealth.tangPeers" \
    --apply 'ps: builtins.concatStringsSep " " (map (p: p.address + "%" + p.dev) ps)') ||
    { echo "no: evaluating $1's Tang peers failed"; return 1; }
  # shellcheck disable=SC2086 # one word per peer
  v=$(T=60 r "$1" $peers <"$unlock_script") || { echo "${v:-no: the unlock check on $1 failed}"; return 1; }
  # Tang servers (machine names: vit <-> som) must stay up while MACHINE
  # boots: none may have a reboot scheduled (a reboot waiter may still wait
  # up to 10 min for a Tang peer; its waiting unit counts as pending).
  # MACHINE's own pending
  # reboot is not checked: it is the one going down anyway, and apply
  # replaces it with its own (`systemctl stop` before scheduling).
  # Unreachable: retried for ~1 min (a mesh path re-converging after a
  # switch or reboot), then fail closed.
  local servers s out rc i
  servers=$(eval_raw "$wt#nixosConfigurations.$1.config" \
    --apply 'c: toString (c.hyper.tangClient.servers or [ ])') ||
    { echo "no: evaluating $1's Tang servers failed"; return 1; }
  for s in $servers; do
    [ "$s" != "$1" ] || continue
    for i in 1 2 3 4 5 6; do
      out=$(T=30 r "$s" <<<"$pending_q" 2>&1)
      rc=$?
      [ "$rc" = 0 ] || [ "$rc" = 3 ] && break
      echo "auto-deploy: Tang server $s unreachable (attempt $i/6, rc=$rc): $(echo "$out" | tail -n 1)" >&2
      [ "$i" = 6 ] || sleep 1
    done
    case $rc in
      0) ;;
      3) echo "no: Tang server $s has a reboot pending ($out), and the pair is never down together (own unlock: ${v#yes: })"; return 1 ;;
      *) echo "no: Tang server $s unreachable over ssh (6 tries, rc=$rc: $(echo "$out" | tail -n 1)), so a pending reboot there cannot be ruled out (own unlock: ${v#yes: })"; return 1 ;;
    esac
    # The other deployer (Hermes or Agave) must not start a reboot of the
    # peer while this one reboots: hold the peer's deploy lease for 1 h
    # (the reboot's Tang wait plus its boot); a peer someone else
    # holds is being deployed right now, so no.
    out=$(T=60 r "$s" "$holder" <<<'g=/run/current-system/sw/bin/fleet-deploy-guard; [ -x "$g" ] || exit 0; "$g" hold "$1" 3600' 2>&1)
    rc=$?
    case $rc in
      0) echo "$s" >>"${heldf:-/dev/null}" ;;
      *) echo "no: Tang server $s is being deployed by another deployer right now ($(echo "$out" | tail -n 1)), and the pair is never down together (own unlock: ${v#yes: })"; return 1 ;;
    esac
  done
  echo "$v"
}

# the boot parts of MACHINE's booted system are OUT's: no reboot owed
same_boot() { is_laptop "$1" || [ -z "$(boot_changes "$1" "$2")" ]; }

copy_to() { # MACHINE OUT
  NIX_SSHOPTS="${ssh_opts[*]}" timeout 14400 "${nixc[@]}" copy --substitute-on-destination --no-check-sigs \
    --to "ssh-ng://root@$1$hs?compress=true" "$2" >"$steps/copy-$1.log" 2>&1 && return 0
  tail -n 20 "$steps/copy-$1.log" >&2
  die "copying the closure to $1 failed: nothing changed on $1"
}
# Part 7: the new store paths must be intact on the target before any
# boot entry or live switch (a crash after an earlier copy leaves
# "valid" paths with empty files; vit 2026-12-16). Run with the
# target's RUNNING nix; damaged paths are re-fetched (substituters:
# som's cache through the target's ncro), else refused (exit 9).
verify_copy() { # MACHINE OUT
  local verify_out vrc
  verify_out=$(T=2400 r "$1" "$2" <"$verify_script" 2>&1)
  vrc=$?
  echo "$verify_out" | tail -n 25
  case $vrc in
    0) ;;
    9) echo "auto-deploy: REBOOT-REFUSED-CORRUPT $1: $(echo "$verify_out" | grep -m1 '^REBOOT-REFUSED-CORRUPT' | cut -c24-400); nothing changed on $1" >&2; exit 9 ;;
    *) echo "auto-deploy: verifying the new closure on $1 did not finish (rc=$vrc); the pre-switch check verifies again" >&2 ;;
  esac
}
# som_secrets_new: this run brings som a secret it doesn't use yet. Ends the
# run when that can't be told: its own upload would fail the same way.
som_secrets_new() {
  vars_same som
  case $? in
    0) return 1 ;;
    1) return 0 ;;
    *) die "som's secrets could not be compared (see above); nothing changed on som" ;;
  esac
}
may_switch() { # MACHINE CHANGES: exit 3 when a live switch is not allowed
  if grep -qE '^CHANGE (mount-unit|switch-inhibitors)|^would stop .*(sshd|NetworkManager|wpa_supplicant|zerotierone|yggdrasil|systemd-networkd)' <<<"$2"; then
    local use=reboot
    ! is_laptop "$1" || use="\`apply $1 boot\` (main from Dave's next restart on)"
    echo "auto-deploy: a live switch of $1 would stop network/ssh/mounts or is inhibited: use $use" >&2
    exit 3
  fi
  # boot-part changes (kernel, initrd, kernel-modules e.g. NVIDIA,
  # kernel-params) mean boot + reboot on servers, never a live switch: a
  # new module set under the old kernel breaks drivers (vit, NVIDIA
  # 2026-12). A laptop switches live and its taskbar shows Restart Needed.
  if grep -qx 'REBOOT-NEEDED' <<<"$2"; then
    is_laptop "$1" || { echo "auto-deploy: $1 needs a reboot ($(echo "$2" | sed -n 's/^CHANGE //p' | tr '\n' ' ')): use reboot" >&2; exit 3; }
    echo "$1: restart-pending (laptop): switching live; Dave's taskbar shows Restart Needed"
  fi
}

build() { # MACHINE -> toplevel path (built or substituted on som, rooted)
  local m=$1 out
  out=$("${nixc[@]}" build --no-link --print-out-paths "$wt#nixosConfigurations.$m.config.system.build.toplevel" 2>"$steps/build-$m.log") ||
    { echo "auto-deploy: build of $m failed, last lines:" >&2; tail -n 30 "$steps/build-$m.log" >&2; return 1; }
  if command -v infra-space-gcroot >/dev/null; then
    infra-space-gcroot "$m" "$out" >/dev/null 2>&1 || echo "auto-deploy: gcroot for $m failed (not fatal)" >&2
  fi
  echo "$out"
}

upload_vars() { # MACHINE: clan's own vars output, swapped in on the target
  local m=$1 d loc rc
  loc=$("${nixc[@]}" eval --raw "$wt#nixosConfigurations.$m.config.clan.core.vars.age.secretLocation" 2>/dev/null) ||
    { echo "auto-deploy: evaluating $m's secret location failed" >&2; return 1; }
  case "$loc" in /etc/?*) ;; *) echo "auto-deploy: unexpected secret location '$loc'" >&2; return 1 ;; esac
  d=$(mktemp -d /dev/shm/auto-deploy-vars.XXXXXX) || return 1
  vd=$d # removed by the EXIT trap if this run is killed midway
  local stop=''
  # a stop waits for clan: it would write the secrets again after the removal
  trap 'stop=1' TERM
  # a wait for an eval slot shows in the status file (../nix-slots.sh)
  NIX_SLOT_STATUS=${AUTO_DEPLOY_STATUS:-} with_source "$d.log" "$clan" vars upload "$m" --directory "$d/v"
  rc=$?
  if [ $rc = 0 ]; then
    tar -C "$d/v" --owner=0 --group=0 -czf - . |
      timeout 300 ssh "${ssh_opts[@]}" "$m$hs" "bash -c 'L=$loc; N=\$L.new; rm -rf \$N && install -d -m 700 \$N && tar -C \$N -xzf - && chmod -R u=rX,go= \$N && chmod 700 \$N && { rm -rf \$L.old; [ ! -e \$L ] || mv \$L \$L.old; } && mv \$N \$L && rm -rf \$L.old'"
    rc=$?
  else
    cat "$d.log" >&2
  fi
  rm -rf "$d" "$d.log"
  vd=''
  trap - TERM
  [ -z "$stop" ] || exit 143
  return $rc
}

# after_switch MACHINE: waits until it answers and its switch is over (one that
# lost our ssh goes on without us), for DEPLOY_AFTER_WAIT s (300, well below
# its deploy guard's 15 min): a switch that restarts the mesh cuts it off for
# up to a minute (nas, 2026-12-29). A look is cut off after 20 s: a connection
# begun meanwhile can hang although a new one gets through. 1: neither.
after_switch() {
  local end=$((SECONDS + ${DEPLOY_AFTER_WAIT:-300}))
  until T=20 r "$1" <<<'# after-switch
! systemctl is-active --quiet auto-deploy-switch.service' >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 1
  done
}

# confirm_it MACHINE OUT: its deploy guard's confirm (~5 s), tried for
# DEPLOY_CONFIRM_TIME s (150), one ssh per try, so that one that hangs costs
# 40 s. ok only while it runs OUT and is not being rolled back (the guard sets
# the profile first, its flag last): then there is nothing to confirm, and
# selfheal says ok to that. Prints confirm=..., nothing without selfheal.
confirm_it() {
  local got rc end=$((SECONDS + ${DEPLOY_CONFIRM_TIME:-150}))
  while :; do
    got=$(T=40 r "$1" "$2" <<<'# confirm-it
command -v selfheal >/dev/null || exit 0
timeout 25 selfheal confirm >/dev/null 2>&1 || exit 1
for x in /run/current-system /nix/var/nix/profiles/system; do
  [ "$(readlink -f "$x")" = "$1" ] || exit 5
done
timeout 10 selfheal status --blocked >/dev/null 2>&1
case $? in 0) echo confirm=ok ;; 3) exit 5 ;; *) exit 1 ;; esac')
    rc=$?
    case $rc in 0 | 5) break ;; esac
    [ "$SECONDS" -lt "$end" ] || break
    sleep 1
  done
  case $rc in
    0) echo "$got" ;;
    255 | 124) echo "confirm=UNKNOWN(no answer)" ;;
    *) echo confirm=FAILED ;;
  esac
}

# The verdict after a switch or reboot of MACHINE to OUT (BEFORE: the facts
# from before it): the checks apply ends with, shared with collect. Exit
# codes as apply's (0 ok, 4 unreachable, 5 another system, 6 new failed
# units, 8 stale hermes processes).
verify_after() {
  local m=$1 out=$2 action=$3 before=$4 after cur new_failed stale
  { after_switch "$m" && after=$(T=90 ask "$m" 60 <<<"$facts"); } || { echo "auto-deploy: $m unreachable (or still being switched) after the $action (its deploy guard rolls back within ~15 min)" >&2; return 4; }
  echo "$after" | grep -E '^(current|booted|kernel|state|failed)='
  cur=$(echo "$after" | sed -n 's/^current=//p')
  [ "$cur" = "$out" ] || { echo "auto-deploy: $m runs $cur, not $out" >&2; return 5; }
  if [ "$action" = reboot ]; then
    [ "$(echo "$after" | sed -n 's/^booted=//p')" = "$out" ] || { echo "auto-deploy: $m booted another generation (self-heal fallback?)" >&2; return 5; }
  fi
  new_failed=$(comm -13 <(echo "$before" | sed -n 's/^failed=//p' | tr ' ' '\n' | sort -u) <(echo "$after" | sed -n 's/^failed=//p' | tr ' ' '\n' | sort -u) | grep . | tr '\n' ' ')
  echo "new-failed=${new_failed:-none}"
  confirm_it "$m" "$out"
  # Every hermes agent process on the new package (hyperhermes'
  # runtime-check.nix); a unit mid-restart is skipped, so a miss is real.
  stale=$(T=60 ask "$m" <<<'command -v hermes-runtime-check >/dev/null || { echo hermes-runtime=n/a; exit 0; }; hermes-runtime-check 2>&1 && echo hermes-runtime=ok; exit 0') || stale="hermes-runtime=unknown (hermes-runtime-check on $m did not answer)"
  echo "$stale" | sed 's/^hermes-runtime-check: ok.*//; /^$/d'
  [ -z "$new_failed" ] || return 6
  case $stale in *hermes-runtime=*) ;; *) echo "auto-deploy: $m runs hermes processes of another package (above): systemctl restart them" >&2; return 8 ;; esac
  return 0
}

# next_boot MACHINE: what its boot loader starts next (systemd-boot, which
# the laptops have): next=<toplevel> (or the entry's name, when it is no
# NixOS), or bad=<toplevel> when loader.conf's entry has no tries left
# (../../self-heal/boot-counting.nix: an older one boots then). A second line
# by=<variable> when an EFI variable decides, not loader.conf. As systemd
# 262 picks (src/boot/boot.c, config_select_default_entry): the variables
# LoaderEntryOneShot (tries left or not) and LoaderEntryPreferred, then
# loader.conf's `preferred`; each is a pattern, and one that matches no entry
# counts for nothing. LoaderEntryDefault (self-heal's) and `default` come only
# after these, so without a `preferred` that matches it is next=unknown; so it
# is when several systems match, or systemd-boot's variables are not there.
# (bootctl's "Default Entry" leaves out loader.conf's `preferred`.)
# Nonzero: no answer.
next_boot() {
  T=30 ask "$1" <<<'# next-boot
E=$(bootctl --print-esp-path 2>/dev/null) || E=/boot
V=/sys/firmware/efi/efivars G=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
[ -e "$V/LoaderInfo-$G" ] || { echo next=unknown; exit 0; }
# its strings, one per line: UTF-16LE after 4 bytes of attributes
var() { [ ! -e "$V/$1-$G" ] || tail -c +5 "$V/$1-$G" | LC_ALL=C sed "s/\(.\)\x00/\1/g" | tr "\0" "\n"; }
# the entries: name without the boot counter, tries left, what it starts
ids=() left=() what=()
for f in "$E"/loader/entries/*.conf "$E"/EFI/Linux/*.efi; do
  [ -f "$f" ] || continue
  n=${f##*/} l=-
  if [[ $n =~ ^(.+)[+]([0-9]+)(-[0-9]+)?([.][a-z]+)$ ]]; then n=${BASH_REMATCH[1]}${BASH_REMATCH[4]} l=$((10#${BASH_REMATCH[2]})); fi
  o=$n
  case $n in *.conf) for w in $(sed -n "s/^options //p" "$f"); do
    case $w in init=*/init) o=${w#init=} o=${o%/init} ;; esac
  done ;; esac
  ids+=("$n") left+=("$l") what+=("$o")
done
# (Windows and the like have no file here)
while read -r n; do case $n in auto-*) ids+=("$n") left+=(-) what+=("$n") ;; esac; done < <(var LoaderEntries)
shopt -s nocasematch
# pick PATTERN [any]: $got is what it starts; 1: nothing (with tries left)
pick() {
  got=""
  for i in "${!ids[@]}"; do
    [[ ${ids[i]} == $1 ]] || continue
    [ "${2:-}" = any ] || [ "${left[i]}" != 0 ] || continue
    [ -z "$got" ] || [ "$got" = "${what[i]}" ] || { got=unknown; return 0; }
    got=${what[i]}
  done
  [ -n "$got" ]
}
once=$(var LoaderEntryOneShot | head -n 1)
pref=$(var LoaderEntryPreferred | head -n 1)
[ "$pref" != @saved ] || pref=$(var LoaderEntryLastBooted | head -n 1)
conf=$(sed -n "s/^preferred  *//p" "$E/loader/loader.conf" | tail -n 1)
if pick "$once" any; then echo "next=$got"; echo by=LoaderEntryOneShot
elif pick "$pref"; then echo "next=$got"; echo by=LoaderEntryPreferred
elif pick "$conf"; then echo "next=$got"
elif pick "$conf" any; then echo "bad=$got"
else echo next=unknown; fi'
}

# next_boot_set MACHINE OUT REV FACTS: `boot` has nothing to do: OUT is the
# next boot's already, with the secrets this run would upload. Then $said is
# the message. (up_to_date, ./common.sh, is for a machine that runs OUT.)
next_boot_set() {
  [ "${AUTO_DEPLOY_FORCE:-}" != 1 ] || return 1
  [ "$(sed -n 's/^profile=//p' <<<"$4")" = "$2" ] || return 1
  [ "$(next_boot "$1" | head -n 1)" = "next=$2" ] || return 1
  settled "$1" || return 1
  vars_same "$1" next || return 1
  said="RESTART-PENDING $1: main ${3:0:12} ($2) is set for its next boot already, with the same secrets; until Dave restarts it, it runs $(sed -n 's/^current=//p' <<<"$4"); nothing changed on $1"
}

# write_next_boot MACHINE OUT BEFORE: the last step of `boot` (the profile is
# OUT by now): its boot entry, then the look that nothing else changed. A
# failure sets the profile back to what it was, which is what boots next: the
# running system, or an earlier `boot`'s. But an install that failed after it
# wrote loader.conf (its last steps) has main as the next boot: then the
# profile stays main, too, and that counts (0, the error is told). Returns
# apply's exit codes: 0, 4 no answer, 5 it would boot (or runs) another
# system; a failed install dies (2).
write_next_boot() {
  local m=$1 out=$2 old cur rc now next by lost=''
  old=$(sed -n 's/^profile=//p' <<<"$3")
  cur=$(sed -n 's/^current=//p' <<<"$3")
  # 2400: as for the reboot below
  T=2400 r "$m" "$out" <<<'systemd-run --wait --collect --quiet --unit=auto-deploy-boot -E LOCALE_ARCHIVE "$1/bin/switch-to-configuration" boot'
  rc=$?
  # a lost connection says nothing: the unit goes on without us
  case $rc in 255 | 124) lost=1 rc=0 ;; esac
  if { [ -n "$lost" ] && ! activation_over "$m" "${DEPLOY_ACTIVATION_WAIT:-1200}"; } ||
    ! now=$(T=30 ask "$m" <<<"$facts") || ! next=$(next_boot "$m"); then
    # it may still be at it: the lease stays until it runs out
    claimed=''
    echo "auto-deploy: $m gave no answer after its boot entry: not known whether its next restart brings main; nothing was activated there, run it again" >&2
    return 4
  fi
  by=$(sed -n 's/^by=//p' <<<"$next")
  next=${next%%$'\n'*}
  if [ -n "$lost" ] && [ "${next#*=}" != "$out" ]; then rc=1; fi
  if [ "$rc" != 0 ] && [ "$next" != "next=$out" ]; then
    now="profile set back to $old"
    T=60 ask "$m" "$old" <<<'nix-env -p /nix/var/nix/profiles/system --set "$1"' >/dev/null 2>&1 || now="setting the profile back to $old FAILED, too"
    die "switch-to-configuration boot failed on $m ($now; nothing activated; boot loader: $next; why: journalctl -u auto-deploy-boot there)"
  fi
  echo "$now" | grep -E '^(current|booted|profile)='
  echo "next-boot: $next${by:+ (by the EFI variable $by)}"
  [ "$rc" = 0 ] || echo "auto-deploy: switch-to-configuration boot failed on $m (rc=$rc), but the boot loader has main as the next boot all the same, which stands (profile kept); why: journalctl -u auto-deploy-boot there" >&2
  if [ "$next" = "bad=$out" ]; then
    echo "auto-deploy: $m failed to come up with this very main before: its boot entry has no tries left, so an older one boots; look at that boot (a newer main gets an entry of its own)" >&2
    return 5
  fi
  if [ "$next" != "next=$out" ] || [ "$(sed -n 's/^profile=//p' <<<"$now")" != "$out" ]; then
    echo "auto-deploy: $m would not boot $out next${by:+: its EFI variable $by overrides loader.conf and picks ${next#*=}}" >&2
    return 5
  fi
  now=$(sed -n 's/^current=//p' <<<"$now")
  if [ "$now" != "$cur" ]; then
    [ "$now" = "$out" ] || { echo "auto-deploy: $m runs $now, neither what it ran before ($cur) nor $out" >&2; return 5; }
    echo "$m: restarted meanwhile, it runs main ${rev:0:12} now"
    return 0
  fi
  echo "$m: main ${rev:0:12} is set for its next boot and takes effect at Dave's next restart; nothing activated, not restarted, it still runs $cur"
}

# A detached (som) apply's record, for `collect` after the switch or reboot
# that may restart this container: @steps@/pending/<machine>.<time>, one
# key=value per line (the facts base64: they span lines).
pending_record() {
  local m=$1 out=$2 action=$3 before=$4 f
  mkdir -p "$steps/pending"
  f="$steps/pending/$m.$(date +%s)"
  {
    echo "machine=$m"
    echo "out=$out"
    echo "action=$action"
    echo "rev=$rev"
    echo "status=${AUTO_DEPLOY_STATUS:-}"
    echo "before=$(printf %s "$before" | base64 -w0)"
    echo "boot_id=$(echo "$before" | sed -n 's/^boot_id=//p')"
    echo "scheduled=$(date +%s)"
  } >"$f.tmp" && mv "$f.tmp" "$f"
  echo "pending=$f"
}

# retire_unscheduled RECORD MACHINE UNITS: scheduling the activation the
# record names failed. The record goes to pending-done/ without a verdict
# only when MACHINE answers and shows nothing of it (none of UNITS active,
# neither running the record's system nor booted anew, and none of UNITS
# logged anything since the record: a switch that started and failed at
# once leaves no active unit); unsure (unreachable, or the activation did
# start: an ssh that failed after systemd-run) it stays, and collect
# judges it as usual.
retire_unscheduled() {
  local f=$1 m=$2 units=$3 out old_boot sched now
  out=$(sed -n 's/^out=//p' "$f")
  old_boot=$(sed -n 's/^boot_id=//p' "$f")
  sched=$(sed -n 's/^scheduled=//p' "$f")
  case $sched in '' | *[!0-9]*) return 0 ;; esac
  # shellcheck disable=SC2086 # one word per unit
  now=$(T=20 r "$m" "$sched" $units <<<'s=$1; shift; for u in "$@"; do systemctl is-active --quiet "$u" && { echo scheduled; exit 0; }; [ -z "$(journalctl -q -o cat -n 1 -u "$u" --since "@$s" 2>/dev/null)" ] || { echo scheduled; exit 0; }; done; cat /proc/sys/kernel/random/boot_id; readlink -f /run/current-system' 2>/dev/null) ||
    { echo "auto-deploy: $m did not answer: the record $f stays for collect" >&2; return 0; }
  case $now in
    *scheduled* | *"$out"*) echo "auto-deploy: the activation on $m started after all: the record $f stays for collect" >&2; return 0 ;;
  esac
  [ "${now%%$'\n'*}" = "$old_boot" ] || { echo "auto-deploy: $m booted anew: the record $f stays for collect" >&2; return 0; }
  exec 8>>"$f.lock"
  flock -n 8 || return 0
  mkdir -p "$steps/pending-done"
  echo "retired=not scheduled ($(date +%T))" >>"$f"
  mv "$f" "$steps/pending-done/" && rm -f "$f.lock"
  echo "auto-deploy: nothing was scheduled on $m: record retired without a verdict" >&2
}

# schedule_reboot MACHINE DELAY TANG: MACHINE's reboot waiter
# (auto-deploy-reboot), DELAY s from now. It waits for nothing but a Tang
# peer (TANG: comma-separated peers, one must answer within 10 min before
# it reboots): running borg backups, outgoing or incoming, resume after
# the reboot by themselves (../../borgbackup-resume; the 3 h backup
# wait this had until 2026-12-20 is gone). An earlier run's still-pending
# timer (or waiting reboot) is replaced, not doubled. The list is
# comma-separated (ssh joins the arguments into one command line, so a
# space would split it; an empty one is sent as "," because ssh drops
# empty arguments).
schedule_reboot() {
  T=30 r "$1" "$2" "${3:-,}" <<'EOF'
systemctl stop auto-deploy-reboot.timer auto-deploy-reboot.service 2>/dev/null
systemctl reset-failed auto-deploy-reboot.timer auto-deploy-reboot.service 2>/dev/null
waiter='end=$(date +%s)
# a verdict on every exit: stopped (by hand, a deploy, another agent) before
# rebooting leaves the boot entry unbooted, and the journal said only
# "Deactivated successfully" (2026-12-16); the boot-entry-stranded alert
# (../../monitoring-alerts.nix) then fires after 30 min
# Dave hears it right before it happens: one Telegram line through the
# brief channel (edi fleet-brief with the key infra-space holds, the call
# promise.py page makes; as infra inside the container: a plain
# `nixos-container run` shell timed out towards edi, systemd-run -M got
# through), bounded and never holding the reboot up
announce() {
  timeout 40 systemd-run -M infra-space --wait --pipe --quiet --uid=infra -p RuntimeMaxSec=30 /run/current-system/sw/bin/ssh -F /dev/null -i /run/infra-space/secrets/brief-ssh -o IdentitiesOnly=yes -l fleet-brief -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/dev/null -o GlobalKnownHostsFile=/etc/ssh/ssh_known_hosts -- edi.d send-nostamp <<<"$(hostname) reboots now (deploy: new kernel or boot parts); its hermes agents are away until it is back" >/dev/null 2>&1 || echo "reboot notice to Dave not sent"
}
trap "echo \"stopped (SIGTERM) before it rebooted: unless this host is shutting down right now, the boot entry stays unbooted until the next reboot deploy\"; exit 143" TERM
tang=$(echo "$1" | tr , " ")
[ -n "${tang// /}" ] || { announce; exec systemctl reboot; }
while :; do
  for p in $tang; do
    timeout 5 bash -c "exec 3<>/dev/tcp/\$1/7654" _ "$p" 2>/dev/null && { announce; exec systemctl reboot; }
  done
  [ "$(date +%s)" -lt "$((end + 600))" ] || { echo "no Tang peer ($tang) answers: not rebooting; the boot entry waits for the next deploy"; exit 1; }
  sleep 1
done'
# --expand-environment=no: systemd-run would otherwise expand the
# script's ${...} itself (2026-12-16: "${tang// /}" became empty, so the
# Tang re-check was skipped, and "${u%.service}" dropped borg unit names)
systemd-run --expand-environment=no --on-active="$1" --collect --unit=auto-deploy-reboot -E PATH bash -c "$waiter" auto-deploy-reboot "$2"
EOF
}

# start_detached_switch MACHINE OUT BEFORE (som, --detach): the pending
# record first, then the switch, at once. The switch may restart this
# container (and kill this caller) any moment after it starts; the
# verdict (auto-deploy-collect at the container's start, or the caller's
# own collect) needs only the record. The 1 s timer only lets the
# scheduling ssh return before the switch runs. This run's lease stays
# until the switch ends (its ExecStopPost gives it back): the other
# deployer can't upload its vars under this switch meanwhile (a `hold`
# lease: `status` shows no rev for it; the intent and high-water mark keep
# both). Scheduling failed: the record is retired (retire_unscheduled), 1.
start_detached_switch() {
  local m=$1 out=$2 before=$3 rec
  rec=$(pending_record "$m" "$out" switch "$before") || { echo "auto-deploy: writing the pending record failed: nothing scheduled on $m" >&2; return 1; }
  echo "$rec"
  rec=${rec#pending=}
  T=30 r "$m" "$out" "$holder" <<<'g=/run/current-system/sw/bin/fleet-deploy-guard; [ -x "$g" ] || g=$1/sw/bin/fleet-deploy-guard; if [ -x "$g" ]; then "$g" hold "$2" 3600 >/dev/null; set -- "$1" "-p" "ExecStopPost=$g release $2"; else set -- "$1" "-p" "ExecStopPost=/run/current-system/sw/bin/true"; fi; systemd-run --on-active=1 --collect --unit=auto-deploy-switch -E LOCALE_ARCHIVE "$2" "$3" "$1/bin/switch-to-configuration" switch' || {
    retire_unscheduled "$rec" "$m" 'auto-deploy-switch.timer auto-deploy-switch.service'
    echo "auto-deploy: scheduling the switch failed on $m" >&2
    return 1
  }
  # only now: before this the caller's status file shows what it waits for
  [ -z "${AUTO_DEPLOY_STATUS:-}" ] || echo "$m switch-scheduled $(date +%T): it starts now; the verdict line follows (collected)" >>"$AUTO_DEPLOY_STATUS"
}

# start_detached_reboot MACHINE OUT BEFORE TANG (som, --detach; its boot
# entry is written): the pending record first, then the reboot, at once
# (1 s, as the switch). No wait for infra-space's agent jobs (Dave
# 2026-12-20: never hold off a deploy; agents are durable): a job the
# reboot cuts off resumes its session when the container is back
# (../agent-job.nix, `<job>-resume`), this caller (the nightly job)
# included. No wait for running backups either: they resume after the
# reboot (../../borgbackup-resume). MACHINE's Tang peer stays held
# until its lease runs out (1 h), and MACHINE's own lease until the reboot (/run
# starts empty): the other deployer can't reboot either meanwhile.
start_detached_reboot() {
  local m=$1 out=$2 before=$3 tang=$4 rec
  keep_held=1
  T=30 r "$m" "$out" "$holder" <<<'g=/run/current-system/sw/bin/fleet-deploy-guard; [ -x "$g" ] || g=$1/sw/bin/fleet-deploy-guard; [ -x "$g" ] || exit 0; "$g" hold "$2" 3600 >/dev/null' && claimed=''
  rec=$(pending_record "$m" "$out" reboot "$before") || { echo "auto-deploy: writing the pending record failed (boot entry written, no reboot scheduled)" >&2; return 1; }
  echo "$rec"
  rec=${rec#pending=}
  schedule_reboot "$m" 1 "$tang" || {
    retire_unscheduled "$rec" "$m" 'auto-deploy-reboot.timer auto-deploy-reboot.service'
    echo "auto-deploy: scheduling the reboot failed on $m" >&2
    return 1
  }
}

# collect RECORD: wait (bounded) for the scheduled switch or reboot the
# record names, then the verdict apply would have given: the checks'
# output on stdout and, when the record names a status file
# (deploy-parallel's), one "<m> exit=<rc> ... (collected ...)" line appended
# to it, plus "done" for a switch (a reboot's caller wrote its own). A
# record found more than an hour past its window is retired unjudged. The record moves to pending-done/ (once).
# Exit: verify_after's; 3 another collect holds it.
collect_one() {
  local f=$1 m out action st before old_boot sched until line rc cur vout confirm runtime failed
  exec 8>>"$f.lock"
  flock -n 8 || { echo "auto-deploy: $f is being collected elsewhere"; return 3; }
  [ -e "$f" ] || { rm -f "$f.lock"; return 0; }
  m=$(sed -n 's/^machine=//p' "$f")
  out=$(sed -n 's/^out=//p' "$f")
  action=$(sed -n 's/^action=//p' "$f")
  st=$(sed -n 's/^status=//p' "$f")
  before=$(sed -n 's/^before=//p' "$f" | base64 -d)
  old_boot=$(sed -n 's/^boot_id=//p' "$f")
  sched=$(sed -n 's/^scheduled=//p' "$f")
  case "$machines" in *" $m "*) ;; *) m='' ;; esac
  case $sched in '' | *[!0-9]*) sched='' ;; esac
  if [ -z "$m" ] || [ -z "$out" ] || [ -z "$sched" ] || { [ "$action" != switch ] && [ "$action" != reboot ]; }; then
    echo "auto-deploy: $f is not a valid pending record; moved to pending-done, no verdict written"
    mkdir -p "$steps/pending-done"
    mv "$f" "$steps/pending-done/" && rm -f "$f.lock"
    return 0
  fi
  echo "collect $m $action $out (scheduled $(date -d "@$sched" +%T))"
  if [ "$action" = reboot ]; then until=$((sched + 600 + 2400)); else until=$((sched + 3600)); fi
  if [ "$(date +%s)" -gt $((until + 3600)) ]; then
    # found long after its window (the container never restarted for it, e.g. a reboot that
    # never came): no verdict from today's state, which may be another deploy's
    echo "auto-deploy: $f expired unobserved; moved to pending-done, no verdict written"
    mkdir -p "$steps/pending-done"
    mv "$f" "$steps/pending-done/" && rm -f "$f.lock"
    return 0
  fi
  # switch: its timer/unit gone and the record's system running (or, not
  # running it, 60 s past the record: the record is written before the
  # switch is scheduled, so a collect right then must not judge the old
  # system); the 1 h window caps it; reboot: a new boot id (its waiter
  # waits up to 10 min for a Tang peer, then 40 min to come back)
  # (the reboot query ends in `true`: is-active's own exit 4 once the
  # waiter is gone would read as "unreachable" until the window ends)
  while :; do
    if [ "$action" = reboot ]; then
      line=$(T=20 r "$m" <<<'cat /proc/sys/kernel/random/boot_id; systemctl is-active --quiet auto-deploy-reboot.service auto-deploy-reboot.timer && echo waiting; true' 2>/dev/null) || line=''
      case $line in *waiting* | '') ;; *) [ "$line" != "$old_boot" ] && break ;; esac
    else
      line=$(T=20 r "$m" <<<'systemctl is-active --quiet auto-deploy-switch.timer auto-deploy-switch.service && echo waiting; readlink -f /run/current-system' 2>/dev/null) || line=''
      case $line in
        *waiting* | '') ;;
        *) [ "$line" != "$out" ] && [ "$(date +%s)" -lt $((sched + 60)) ] || break ;;
      esac
    fi
    [ "$(date +%s)" -lt "$until" ] || break
    sleep 1
  done
  [ "$action" != reboot ] || T=600 ask "$m" <<<'timeout 540 systemctl is-system-running --wait >/dev/null 2>&1; true' >/dev/null 2>&1 || true
  vout=$(verify_after "$m" "$out" "$action" "$before" 2>&1)
  rc=$?
  echo "$vout"
  cur=$(echo "$vout" | sed -n 's/^current=//p' | head -n 1)
  # the checks' own values, as deploy-parallel's clan path reports them
  confirm=$(echo "$vout" | sed -n 's/^confirm=//p' | tail -n 1)
  runtime=$(echo "$vout" | sed -n 's/^hermes-runtime=//p' | tail -n 1)
  [ "$rc" != 8 ] || runtime=STALE
  failed=$(echo "$vout" | sed -n 's/^new-failed=//p' | tail -n 1)
  # (deploy-run.sh takes it out when it reuses the directory for a new run)
  st=$(sed -n 's/^status=//p' "$f")
  if [ -n "$st" ] && [ -d "$(dirname "$st")" ]; then
    case $rc in
      4) echo "$m UNREACHABLE-AFTER-SWITCH exit=4 $(date +%T) (collected after the detached $action)" ;;
      *) echo "$m exit=$rc $(date +%T) current=$(echo "$cur" | cut -c12-43) confirm=${confirm:-n/a} hermes-runtime=${runtime:-n/a} new-failed=${failed:-n/a} (collected after the detached $action; 5 another system, 6 new failed units, 8 stale hermes processes)" ;;
    esac >>"$st"
    # a detached switch's caller (deploy-parallel) leaves "done" to this; a detached reboot's caller
    # wrote its own (REBOOT-SCHEDULED) and gets this verdict line after it
    [ "$action" = reboot ] || echo "done $(date +%T) (collected)" >>"$st"
  fi
  mkdir -p "$steps/pending-done"
  mv "$f" "$steps/pending-done/" && rm -f "$f.lock"
  echo "collected=$rc"
  return "$rc"
}

cmd=${1:-}
shift || true
case "$cmd" in
  lock)
    [ $# -ge 1 ] || die "usage: auto-deploy lock CMD..."
    exec 7>>"$lock"
    take_lock 7 "$lock" 3600 || exit 75
    # the command keeps the lock (descriptor 7) until it ends
    rm -f "$heldf"
    exec "$@"
    ;;
  plan)
    [ $# -gt 0 ] || set -- @machines@
    for m in "$@"; do check_machine "$m"; done
    worktree
    for m in "$@"; do
      echo "=== $m"
      got=$(plan_facts "$m") || { echo "offline"; continue; }
      echo "$got"
      out=$("${nixc[@]}" eval --raw "$wt#nixosConfigurations.$m.config.system.build.toplevel.outPath" 2>/dev/null) || { echo "eval FAILED"; continue; }
      echo "new=$out"
      if "${nixc[@]}" path-info "$out" >/dev/null 2>&1; then echo "built=yes"; else echo "built=no"; fi
      cb="$(sed -n 's/^current=//p' <<<"$got") $(sed -n 's/^booted=//p' <<<"$got")"
      if [ "$cb" = "$out $out" ]; then echo "up-to-date"; continue; fi
      if [ "${cb%% *}" = "$out" ]; then
        # runs main, booted an older generation: owed only if its boot parts differ
        bc=$(boot_changes "$m" "$out")
        if grep -q '^CHANGE unknown' <<<"$bc"; then
          echo "reboot-unknown (no answer: run plan $m again, no reason to reboot)"
          echo "$bc"
        elif [ -n "$bc" ]; then
          if is_laptop "$m"; then echo "reboot-pending (laptop: Dave's, its taskbar shows Restart Needed)"; else echo "reboot-pending (server: apply $m reboot)"; fi
          echo "$bc"
        else
          echo "up-to-date (booted an older generation with the same kernel, initrd, modules and params)"
        fi
        continue
      fi
      # a laptop with main as its next boot (`apply <m> boot`)
      if is_laptop "$m" && [ "$(sed -n 's/^profile=//p' <<<"$got")" = "$out" ]; then
        nb=$(next_boot "$m") || nb='no answer'
        case ${nb%%$'\n'*} in
          "next=$out") echo "restart-pending (laptop: main is set for its next boot and takes effect when Dave restarts it; until then it runs ${cb%% *})"; continue ;;
          "bad=$out") echo "boot-entry-bad (laptop: it failed to come up with this main, so an older system boots: look at that boot)" ;;
          *) echo "next-boot-other (laptop: its profile is main, its boot loader's next entry is not: ${nb//$'\n'/ })" ;;
        esac
      fi
      # present on the target already (an earlier copy): the full comparison
      if T=30 r "$m" "$out" <<<'test -e "$1/nixos-version"' 2>/dev/null; then
        boot_changes "$m" "$out"
        T=300 r "$m" "$out" <<<"$compare"
      else
        echo "(closure not on $m yet: the boot-parts/mount/dry-activate comparison happens in apply; kernel-modules (NVIDIA) and initrd changes only show there)"
        # main's kernel version vs the booted one (uname -r = modDirVersion)
        echo "new-kernel=$("${nixc[@]}" eval --raw "$wt#nixosConfigurations.$m.config.boot.kernelPackages.kernel.modDirVersion" 2>/dev/null)"
      fi
    done
    ;;
  apply)
    m=${1:-}; action=${2:-}; detach=${3:-}
    check_machine "$m"
    case "$action" in switch | reboot | boot) ;; *) die "usage: auto-deploy apply MACHINE switch|reboot [--detach] | apply LAPTOP boot" ;; esac
    case "$detach" in "" ) ;; --detach) [ "$m" = som ] || die "--detach is for som only" ;; *) die "unknown flag $detach" ;; esac
    if [ "$action" = reboot ] && is_laptop "$m"; then
      die "$m is a laptop: never rebooted (disk passphrase at boot); use switch, its taskbar shows Restart Needed (or boot, when the switch is refused)"
    fi
    if [ "$action" = boot ] && ! is_laptop "$m"; then
      die "$m is a server: \`boot\` alone would leave its boot entry waiting for a restart nobody does; use reboot"
    fi
    # A newer main already there (newer_there): exit 10 at once.
    newer_there "$m"
    if [ -n "${AUTO_DEPLOY_LOCK_FD:-}" ]; then
      # deploy-parallel.sh's descriptor of the lock: taken on it below, the
      # lock stays the caller's after this ends (it still waits for som's
      # switch); held by it already, that succeeds at once
      case $AUTO_DEPLOY_LOCK_FD in *[!0-9]*) die "AUTO_DEPLOY_LOCK_FD must be a number" ;; esac
      [ "$(readlink -f "/proc/self/fd/$AUTO_DEPLOY_LOCK_FD")" = "$(readlink -f "$lock")" ] || die "AUTO_DEPLOY_LOCK_FD is not $lock"
    fi
    # (it starts this script anew without the EXIT trap: nothing to clean
    # up but this file)
    rm -f "$heldf"
    # Not with a caller's lock: an older deploy-parallel.sh holds it while
    # it calls this, and those with a place may be waiting for it. (The
    # current one has a place, which clan's nix finds by itself.)
    [ -n "${AUTO_DEPLOY_LOCK_FD:-}" ] || in_place "auto-deploy apply $m $action" "$0" apply "$@"
    run_enter "$lock"
    worktree
    keep_source
    before=$(T=30 ask "$m" <<<"$facts") || die "$m offline (no answer): nothing changed"
    echo "$before" | grep -E '^(current|kernel|state|failed)='
    if [ "$m" = cm-pi ]; then
      # never start its ~6 h cross build here: only what the bump built
      top=$("${nixc[@]}" eval --raw "$wt#nixosConfigurations.cm-pi.config.system.build.toplevel.outPath") || die "eval of cm-pi failed"
      "${nixc[@]}" path-info "$top" >/dev/null 2>&1 || die "cm-pi's toplevel is not built (the Saturday bump builds it): skipping cm-pi"
    fi
    out=$(build "$m") || exit 1
    echo "toplevel=$out"
    keep "$out" || { out=$(build "$m") && keep "$out"; } || die "the built system of $m is gone from the store"
    # Exit 10, before any copy, claim or write: a stale request (an old
    # confirm card, a deploy of commits the nightly run already shipped)
    # is a clean no-op.
    if up_to_date "$m" "$out" "$rev" "$before" "$action"; then echo "auto-deploy: $said" >&2; exit 10; fi
    if [ "$action" = boot ] && next_boot_set "$m" "$out" "$rev" "$before"; then echo "auto-deploy: $said" >&2; exit 10; fi
    place_done
    # A new value of a secret may restart infra-space (restartUnits), which
    # the plan can't show before the upload. Not told apart from som's other
    # secrets: a wait too many is harmless.
    alone=''
    if [ "$m" = som ] && { [ "$action" = reboot ] || som_secrets_new; }; then alone=1; fi
    keep_on "$m$hs" "$out"
    copy_to "$m" "$out"
    kept_on "$m" "$out" || copy_to "$m" "$out"
    changes=$(boot_changes "$m" "$out"; T=300 r "$m" "$out" <<<"$compare")
    echo "$changes"
    verify_copy "$m" "$out"
    # (without an answer it is asked again under the lock: another switch of
    # that machine, which has its own lock there, may be all there is)
    if [ "$action" = switch ] && planned "$changes"; then may_switch "$m" "$changes"; fi
    # Ready: from here on one deploy at a time.
    wait=${DEPLOY_LOCK_WAIT:-3600}
    locked_out() { echo "auto-deploy: BUSY $m: the deploy lock $lock is still held after $wait s by $(lock_holder "$lock"); nothing changed on $m, try again later" >&2; exit 75; }
    # som's reboot takes this container down, and so does a switch that
    # restarts it
    if [ "$m" = som ] && restarts_us "$changes"; then alone=1; fi
    if [ -n "$alone" ] && ! run_alone "$lock" "$wait"; then
      echo "auto-deploy: BUSY $m: other deploys still run after $wait s, by $(lock_holder "${lock%.lock}.runs"); this one would kill them; nothing changed on $m, try again later" >&2
      exit 75
    fi
    if [ -n "${AUTO_DEPLOY_LOCK_FD:-}" ]; then
      take_lock "$AUTO_DEPLOY_LOCK_FD" "$lock" "$wait" || locked_out
    else
      exec 7>>"$lock"
      take_lock 7 "$lock" "$wait" || locked_out
    fi
    # A switch that outlived its deploy has no lock any more (som's detached one)
    activation_over "$m" "${DEPLOY_ACTIVATION_WAIT:-1200}" ||
      { echo "auto-deploy: BUSY $m: another deploy of it is still not over after ${DEPLOY_ACTIVATION_WAIT:-1200} s ($activating); nothing changed on $m, try again later" >&2; exit 75; }
    # A caller killed during the wait wanted no deploy any more.
    [ -z "${AUTO_DEPLOY_LOCK_FD:-}" ] || kill -0 "$PPID" 2>/dev/null || die "the caller is gone: nothing changed on $m"
    # Another deploy may have been here meanwhile: of a newer main than this
    # build's or of this very one (exit 10), or of an older one, against
    # which the checks above are made again.
    AUTO_DEPLOY_REV=$rev newer_there "$m"
    # or its self-heal guard rolled one back: exit 11 before any write (its
    # pre-switch check would refuse too, but only after vars and profile)
    said=$(T=30 ask "$m" <<<'command -v selfheal >/dev/null || exit 0; selfheal status --blocked' 2>&1)
    brc=$?
    case $brc in 255 | 124) die "$m offline (no answer to whether a deploy was rolled back): nothing changed" ;; esac
    [ $brc != 3 ] || { echo "auto-deploy: BLOCKED-ROLLED-BACK $m: ${said#selfheal: }; nothing changed on $m (after looking: selfheal clear there)" >&2; exit 11; }
    now=$(T=30 ask "$m" <<<"$facts") || die "$m offline (no answer): nothing changed"
    if up_to_date "$m" "$out" "$rev" "$now" "$action"; then echo "auto-deploy: $said" >&2; exit 10; fi
    if [ "$action" = boot ] && next_boot_set "$m" "$out" "$rev" "$now"; then echo "auto-deploy: $said" >&2; exit 10; fi
    again=''
    if [ "$(grep -E '^(current|booted|profile)=' <<<"$now")" != "$(grep -E '^(current|booted|profile)=' <<<"$before")" ]; then
      echo "$m changed while this deploy was prepared:"
      echo "$now" | grep -E '^(current|kernel|state|failed)='
      again=1
    fi
    if [ -n "$again" ] || { [ "$action" = switch ] && ! planned "$changes"; }; then
      for _ in 1 2; do
        changes=$(boot_changes "$m" "$out"; T=300 r "$m" "$out" <<<"$compare")
        echo "$changes"
        # (a reboot or a boot entry doesn't go by it)
        if [ "$action" != switch ] || planned "$changes"; then break; fi
      done
      if [ "$action" = switch ]; then
        # an answer that the look failed there: the next one fails, too
        if grep -qE '^dry-activate failed|^CHANGE unknown .*rc=[0-9]+[)]' <<<"$changes" && ! grep -qE '^Could not acquire lock|^CHANGE unknown .*rc=(255|124)[)]' <<<"$changes"; then
          die "the look at what a live switch would stop on $m fails there (see above): nothing changed"
        fi
        # no answer is not "stops nothing", nor a reason to reboot
        planned "$changes" || { echo "auto-deploy: BUSY $m: no answer to what a live switch would stop there (a look at it failed, see above); nothing changed on $m, try again later" >&2; exit 75; }
        may_switch "$m" "$changes"
      fi
    fi
    # no wait for the other runs under the lock, which they need
    if [ "$m" = som ] && [ -z "$alone" ] && { restarts_us "$changes" || som_secrets_new; }; then
      echo "auto-deploy: BUSY $m: other deploys may run, and this switch now restarts infra-space under them (its plan or a secret changed meanwhile); nothing changed on $m, try again later" >&2
      exit 75
    fi
    before=$now
    if [ "$action" = reboot ]; then
      # self-heal's flag for "may reboot unattended" (off on laptops) wins too
      ur=$(eval_raw "$wt#nixosConfigurations.$m.config.hyper.selfHeal.unattendedReboot" --apply 'b: if b then "1" else "0"')
      [ "$ur" = 1 ] || die "$m has hyper.selfHeal.unattendedReboot off (or it did not evaluate): never rebooted by a job"
      # never reboot a server that would wait for a passphrase
      unlock=$(can_auto_unlock "$m") || {
        echo "auto-deploy: REBOOT-NEEDED-MANUAL $m: $unlock; nothing changed on $m" >&2
        exit 7
      }
      echo "$m: unlock after reboot: $unlock"
    fi
    # The machine's own deploy guard (header): from here on this deploy
    # writes to it. The running system's guard decides; a machine whose
    # running system predates it uses the new system's.
    claim_out=$(T=180 r "$m" "$out" "$rev" "$holder" <<<'g=/run/current-system/sw/bin/fleet-deploy-guard
[ -x "$g" ] || g=$1/sw/bin/fleet-deploy-guard
[ -x "$g" ] || { echo "no fleet-deploy-guard in $1 or the running system (a main before the guard): nothing to claim"; exit 0; }
"$g" claim "$1" "$2" "$3"' 2>&1)
    crc=$?
    echo "$claim_out" | tail -n 3
    case $crc in
      0) claimed=$m ;;
      3)
        # claimed is not switched: that deploy may have failed
        newer_runs "$m" || newer_waits "$m" || { echo "auto-deploy: BUSY $m: a newer main was claimed there, but it does not run it (yet); nothing changed on $m, try again later" >&2; exit 75; }
        echo "auto-deploy: SKIPPED-NEWER $m: it already runs or was given a newer main than $rev (another deployer came first); nothing changed on $m$waits" >&2; exit 10 ;;
      75) echo "auto-deploy: BUSY $m: another deployer holds it right now; nothing changed on $m, try again later" >&2; exit 75 ;;
      255 | 124)
        claimed=$m
        echo "auto-deploy: BUSY $m: no answer to the claim; nothing changed on $m, try again later" >&2
        exit 75
        ;;
      *)
        # the claim may have gone through before ssh failed: give the lease
        # back (holder-checked, harmless otherwise)
        claimed=$m
        die "the deploy guard on $m refused $rev (rc=$crc): $(echo "$claim_out" | tail -n 1); nothing changed on $m"
        ;;
    esac
    upload_vars "$m" || die "uploading $m's secrets failed: nothing switched on $m"
    # the guard's check first, so a refused system never becomes the
    # profile's (the next bootloader install anywhere would make it the
    # default entry)
    T=60 ask "$m" "$out" "$action" <<<'a=$2; [ "$a" = reboot ] && a=boot; g=/run/current-system/sw/bin/fleet-deploy-guard; [ -x "$g" ] || exit 0; "$g" check "$1" "$a"' ||
      die "the deploy guard on $m refuses $out now (claimed by a newer deploy meanwhile?); nothing changed on $m"
    T=60 ask "$m" "$out" <<<'nix-env -p /nix/var/nix/profiles/system --set "$1"' || die "setting $m's profile failed"
    if [ "$action" = boot ]; then
      write_next_boot "$m" "$out" "$before"
      exit $?
    fi
    if [ "$action" = reboot ]; then
      # boot entry first, then a clean reboot a few seconds after ssh returns
      # 2400: the pre-switch store check may hash a big closure again
      T=2400 r "$m" "$out" <<<'systemd-run --wait --collect --quiet --unit=auto-deploy-boot -E LOCALE_ARCHIVE "$1/bin/switch-to-configuration" boot' || {
        T=60 r "$m" <<<'nix-env -p /nix/var/nix/profiles/system --set "$(readlink -f /run/current-system)"' >/dev/null 2>&1
        die "switch-to-configuration boot failed on $m (profile set back to the running system; nothing activated)"
      }
      # The Tang peers checked above must still answer when the reboot
      # finally runs (the wait can be long): none answers by the deadline
      # means no reboot (the boot entry stays; the next deploy reboots).
      tang=$(eval_raw "$wt#nixosConfigurations.$m.config.hyper.selfHeal.bootHealth.tangPeers" \
        --apply 'ps: builtins.concatStringsSep "," (map (p: p.address + "%" + p.dev) ps)') ||
        die "evaluating $m's Tang peers failed (boot entry written, no reboot scheduled)"
      if [ "$detach" = --detach ]; then
        start_detached_reboot "$m" "$out" "$before" "$tang" || exit 2
        echo "$m: boot entry written, reboot starts now (running backups resume after it; this job's container goes down with it; auto-deploy-collect gives the verdict after, interrupted agent jobs resume)"; exit 0
      fi
      # its Tang peers stay held until it is back (or, if it never comes,
      # for their hour)
      keep_held=1
      schedule_reboot "$m" 5 "$tang" || { keep_held=''; die "scheduling the reboot failed on $m"; }
      old=$(echo "$before" | sed -n 's/^boot_id=//p')
      echo "$m: rebooting ($(date -u +%T))"
      # back = a new boot id (40 min: encrypted pools wait for tang, a
      # failed boot falls back to the last good entry via self-heal)
      deadline=$(($(date +%s) + 2400))
      while :; do
        id=$(T=20 r "$m" <<<'cat /proc/sys/kernel/random/boot_id; systemctl is-active --quiet auto-deploy-reboot.service && echo waiting' 2>/dev/null)
        # the reboot still waits (for a Tang peer): the 40 min run from
        # when it actually reboots
        case $id in *waiting*) deadline=$(($(date +%s) + 2400)) id=${id%%$'\n'*} ;; esac
        [ -n "$id" ] && [ "$id" != "$old" ] && break
        [ "$(date +%s)" -lt "$deadline" ] || { echo "auto-deploy: $m did not come back within 40 min of the reboot" >&2; exit 4; }
        sleep 1
      done
      keep_held=''
      echo "$m: back ($(date -u +%T)), waiting for boot to settle"
      T=600 ask "$m" <<<'timeout 540 systemctl is-system-running --wait >/dev/null 2>&1; true' || true
    else
      if [ "$detach" = --detach ]; then
        start_detached_switch "$m" "$out" "$before" || exit 2
        claimed=''
        echo "$m: switch started (it may restart this job's container); the container's auto-deploy-collect gives the verdict after it (auto-deploy collect --pending), the deploy guard confirms or rolls back on its own"
        exit 0
      fi
      T=3600 r "$m" "$out" <<<'systemd-run --wait --collect --quiet --unit=auto-deploy-switch -E LOCALE_ARCHIVE "$1/bin/switch-to-configuration" switch' 2>&1 | tail -n 15
      echo "switch exit=${PIPESTATUS[0]} (4 = some unit failed during the switch; judge below)"
    fi
    verify_after "$m" "$out" "$action" "$before"
    rc=$?
    # its switch may still go on: the lease stays until it runs out
    [ "$rc" != 4 ] || claimed=''
    exit "$rc"
    ;;
  collect)
    [ $# = 1 ] || die "usage: auto-deploy collect RECORD|--pending"
    if [ "$1" = --pending ]; then
      worst=0
      for f in "$steps"/pending/*.[0-9]*; do
        case $f in *.lock | *.tmp) continue ;; esac
        [ -f "$f" ] || continue
        collect_one "$f"
        rc=$?
        [ "$rc" = 0 ] || [ "$rc" = 3 ] || worst=$rc
      done
      exit "$worst"
    fi
    case $1 in "$steps"/pending/*) ;; *) die "not a pending record: $1" ;; esac
    collect_one "$1"
    exit $?
    ;;
  *) die "usage: auto-deploy plan [MACHINE...] | apply MACHINE switch|reboot [--detach] | apply LAPTOP boot | collect RECORD|--pending | lock CMD... (apply exits 10 SKIPPED-NEWER, UP-TO-DATE or RESTART-PENDING, 11 BLOCKED-ROLLED-BACK, 75 BUSY: another deploy has the machine, or the deploy lock stayed held)" ;;
esac
