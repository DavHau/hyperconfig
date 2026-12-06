# auto-deploy: the nightly deploy's mechanics (../auto-deploy.nix); the
# agent decides, this script does the steps the same way every time.
#
#   auto-deploy plan [MACHINE...]       per machine: what main@origin changes
#   auto-deploy apply MACHINE switch    live switch, health, selfheal confirm
#   auto-deploy apply MACHINE reboot    `boot` + clean reboot, wait, verify
#   auto-deploy apply MACHINE switch|reboot --detach
#                                        som only: everything up to the
#                                        activation, which starts 180 s later
#                                        on som (it restarts this container)
#   auto-deploy lock CMD...             CMD under the fleet deploy lock
#
# Every apply deploys the toplevel of origin/main at the time of the call
# (a throwaway worktree, like deploy-parallel.sh), built on som with the
# bump's limits, GC-rooted (infra-space-gcroot). It holds @lock@ (flock,
# shared with deploy-parallel.sh, which the interactive sessions and the
# security nights deploy through: one deploy at a time)
# for the whole apply. Secrets: clan's own `vars upload --directory`
# output, streamed to the target's secret location over the `.d` name and
# swapped in, as clan's upload does (a bare upload dials the raw mesh IP,
# which fails host-key checks). Root's shell on targets is fish: every
# remote step is a bash script on stdin.
repo=/home/infra/hyperconfig
lock=@lock@
nixc=(@nix@ --max-jobs 2 --cores 8)
clan=/run/current-system/sw/bin/clan
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
machines=" @machines@ "

die() { echo "auto-deploy: $*" >&2; exit 2; }
r() { local m=$1; shift; timeout "${T:-60}" ssh "${ssh_opts[@]}" "$m.d" bash -s -- "$@"; }
laptops=" amy joy " # reboot only idle at night; disk passphrase at boot
is_laptop() { case "$laptops" in *" $1 "*) ;; *) return 1 ;; esac; }
check_machine() { case "$machines" in *" $1 "*) ;; *) die "not a fleet machine: $1 (one of:$machines)" ;; esac; }

wt=''
rev=''
vd=''
steps=@steps@
cleanup() {
  [ -z "$vd" ] || rm -rf "$vd" "$vd.log"
  [ -z "$wt" ] || { git -C "$repo" worktree remove --force "$wt" >/dev/null 2>&1; git -C "$repo" worktree prune; }
}
trap cleanup EXIT
worktree() { # origin/main in a throwaway worktree: sets wt and rev
  git -C "$repo" fetch -q origin || die "git fetch failed"
  rev=$(git -C "$repo" rev-parse origin/main) || die "no origin/main"
  wt=$(mktemp -d "${TMPDIR:-/tmp}/auto-deploy.XXXXXX")
  git -C "$repo" worktree add -q --detach "$wt" "$rev" || die "worktree failed"
  mkdir -p "$steps"
  echo "rev $rev"
}

# Read-only facts on the target.
facts='cur=$(readlink -f /run/current-system); boot=$(readlink -f /run/booted-system)
echo "current=$cur"; echo "booted=$boot"; echo "kernel=$(uname -r)"
echo "boot_id=$(cat /proc/sys/kernel/random/boot_id)"
echo "state=$(systemctl is-system-running 2>/dev/null)"
echo "failed=$(systemctl list-units --failed --plain --no-legend 2>/dev/null | cut -d" " -f1 | sort | tr "\n" " ")"
echo "localtime=$(date "+%F %H:%M %Z")"; echo "hour=$(date +%H)"
loginctl list-sessions --no-legend 2>/dev/null | while read -r s _; do
  t=$(loginctl show-session "$s" -p Type --value 2>/dev/null)
  case $t in wayland|x11) ;; *) continue ;; esac
  [ "$(loginctl show-session "$s" -p Active --value)" = yes ] || continue
  echo "desktop=$s user=$(loginctl show-session "$s" -p Name --value) idle=$(loginctl show-session "$s" -p IdleHint --value) idle_since=$(loginctl show-session "$s" -p IdleSinceHint --value) locked=$(loginctl show-session "$s" -p LockedHint --value)"
done'

# What booting T would change, read on the target (T present there).
compare='T=$1; B=$(readlink -f /run/booted-system); C=$(readlink -f /run/current-system)
same() { [ "$(readlink -f "$1")" = "$(readlink -f "$2")" ]; }
same "$B/kernel" "$T/kernel" || echo "CHANGE kernel $(basename "$(dirname "$(readlink -f "$B/kernel")")") -> $(basename "$(dirname "$(readlink -f "$T/kernel")")")"
same "$B/initrd" "$T/initrd" || echo "CHANGE initrd"
cmp -s "$B/kernel-params" "$T/kernel-params" || echo "CHANGE kernel-params"
for f in $(cd "$T/etc/systemd/system" && ls -d zfs-import* *.mount 2>/dev/null) $(cd "$C/etc/systemd/system" && ls -d zfs-import* *.mount 2>/dev/null); do
  cmp -s "$C/etc/systemd/system/$f" "$T/etc/systemd/system/$f" 2>/dev/null || echo "CHANGE mount-unit $f"
done | sort -u
cmp -s "$C/switch-inhibitors" "$T/switch-inhibitors" 2>/dev/null || echo "CHANGE switch-inhibitors (systemd/dbus: a live switch is refused)"
echo "--- dry-activate"
"$T/bin/switch-to-configuration" dry-activate 2>&1 | grep -E "^would (stop|restart|start|reload)|NOT" | cut -c1-400 | head -n 40'

# A laptop may reboot now: night there (00-05) and every active graphical
# session idle (logind IdleHint, set after 60 min without input), or none.
gate='h=$(date +%H); case $h in 0[0-5]) ;; *) echo "not night ($h h)"; exit 7 ;; esac
loginctl list-sessions --no-legend 2>/dev/null | { while read -r s _; do
  case $(loginctl show-session "$s" -p Type --value 2>/dev/null) in wayland|x11) ;; *) continue ;; esac
  [ "$(loginctl show-session "$s" -p Active --value)" = yes ] || continue
  [ "$(loginctl show-session "$s" -p IdleHint --value)" = yes ] || { echo "session $s not idle"; exit 7; }
done; }'
laptop_gate() { # MACHINE: exit 7 unless it may reboot right now
  local why
  why=$(T=30 r "$1" <<<"$gate") && return 0
  echo "auto-deploy: not rebooting $1: ${why:-unreachable} (exit 7: switch now if safe, reboot a later night)" >&2
  exit 7
}

build() { # MACHINE -> toplevel path (built or substituted on som, rooted)
  local m=$1 out
  out=$("${nixc[@]}" build --no-link --print-out-paths "$wt#nixosConfigurations.$m.config.system.build.toplevel" 2>"$steps/build-$m.log") ||
    { echo "auto-deploy: build of $m failed, last lines:" >&2; tail -n 30 "$steps/build-$m.log" >&2; return 1; }
  infra-space-gcroot "$m" "$out" >/dev/null 2>&1 || echo "auto-deploy: gcroot for $m failed (not fatal)" >&2
  echo "$out"
}

upload_vars() { # MACHINE: clan's own vars output, swapped in on the target
  local m=$1 d loc rc
  loc=$("${nixc[@]}" eval --raw "$wt#nixosConfigurations.$m.config.clan.core.vars.age.secretLocation" 2>/dev/null) ||
    { echo "auto-deploy: evaluating $m's secret location failed" >&2; return 1; }
  case "$loc" in /etc/?*) ;; *) echo "auto-deploy: unexpected secret location '$loc'" >&2; return 1 ;; esac
  d=$(mktemp -d /dev/shm/auto-deploy-vars.XXXXXX) || return 1
  vd=$d # removed by the EXIT trap if this run is killed midway
  (cd "$wt" && "$clan" vars upload "$m" --directory "$d/v") >"$d.log" 2>&1
  rc=$?
  if [ $rc = 0 ]; then
    tar -C "$d/v" --owner=0 --group=0 -czf - . |
      timeout 300 ssh "${ssh_opts[@]}" "$m.d" "bash -c 'L=$loc; N=\$L.new; rm -rf \$N && install -d -m 700 \$N && tar -C \$N -xzf - && chmod -R u=rX,go= \$N && chmod 700 \$N && { rm -rf \$L.old; [ ! -e \$L ] || mv \$L \$L.old; } && mv \$N \$L && rm -rf \$L.old'"
    rc=$?
  else
    cat "$d.log" >&2
  fi
  rm -rf "$d" "$d.log"
  vd=''
  return $rc
}

cmd=${1:-}
shift || true
case "$cmd" in
  lock)
    [ $# -ge 1 ] || die "usage: auto-deploy lock CMD..."
    exec flock -w 3600 -E 75 "$lock" "$@"
    ;;
  plan)
    [ $# -gt 0 ] || set -- @machines@
    for m in "$@"; do check_machine "$m"; done
    worktree
    for m in "$@"; do
      echo "=== $m"
      if ! T=30 r "$m" <<<"$facts" 2>/dev/null; then echo "offline"; continue; fi
      out=$("${nixc[@]}" eval --raw "$wt#nixosConfigurations.$m.config.system.build.toplevel.outPath" 2>/dev/null) || { echo "eval FAILED"; continue; }
      echo "new=$out"
      if "${nixc[@]}" path-info "$out" >/dev/null 2>&1; then echo "built=yes"; else echo "built=no"; fi
      cb=$(T=30 r "$m" <<<'echo "$(readlink -f /run/current-system) $(readlink -f /run/booted-system)"')
      if [ "$cb" = "$out $out" ]; then echo "up-to-date"; continue; fi
      if [ "${cb%% *}" = "$out" ]; then
        echo "reboot-pending (runs main, booted an older generation)"
        T=300 r "$m" "$out" <<<"$compare"
        continue
      fi
      # present on the target already (an earlier copy): the full comparison
      if T=30 r "$m" "$out" <<<'test -e "$1/nixos-version"' 2>/dev/null; then
        T=300 r "$m" "$out" <<<"$compare"
      else
        echo "(closure not on $m yet: kernel/mount/dry-activate comparison happens in apply)"
        # main's kernel version vs the booted one (uname -r = modDirVersion)
        echo "new-kernel=$("${nixc[@]}" eval --raw "$wt#nixosConfigurations.$m.config.boot.kernelPackages.kernel.modDirVersion" 2>/dev/null)"
      fi
    done
    ;;
  apply)
    m=${1:-}; action=${2:-}; detach=${3:-}
    check_machine "$m"
    case "$action" in switch | reboot) ;; *) die "usage: auto-deploy apply MACHINE switch|reboot [--detach]" ;; esac
    case "$detach" in "" ) ;; --detach) [ "$m" = som ] || die "--detach is for som only" ;; *) die "unknown flag $detach" ;; esac
    if [ "$action" = reboot ] && is_laptop "$m"; then laptop_gate "$m"; fi
    exec 7>>"$lock"
    flock -w 3600 7 || die "the deploy lock $lock is still held after 1 h (an interactive deploy?): not deploying $m"
    worktree
    before=$(T=30 r "$m" <<<"$facts") || die "$m unreachable"
    echo "$before" | grep -E '^(current|kernel|state|failed)='
    if [ "$m" = cm-pi ]; then
      # never start its ~6 h cross build here: only what the bump built
      top=$("${nixc[@]}" eval --raw "$wt#nixosConfigurations.cm-pi.config.system.build.toplevel.outPath") || die "eval of cm-pi failed"
      "${nixc[@]}" path-info "$top" >/dev/null 2>&1 || die "cm-pi's toplevel is not built (the Saturday bump builds it): skipping cm-pi"
    fi
    out=$(build "$m") || exit 1
    echo "toplevel=$out"
    if NIX_SSHOPTS="${ssh_opts[*]}" timeout 14400 "${nixc[@]}" copy --substitute-on-destination --no-check-sigs \
      --to "ssh-ng://root@$m.d?compress=true" "$out" >"$steps/copy-$m.log" 2>&1; then :; else
      tail -n 20 "$steps/copy-$m.log" >&2; die "copying the closure to $m failed: nothing changed on $m"
    fi
    changes=$(T=300 r "$m" "$out" <<<"$compare")
    echo "$changes"
    if [ "$action" = switch ] && echo "$changes" | grep -qE '^CHANGE (mount-unit|switch-inhibitors)|^would stop .*(sshd|NetworkManager|wpa_supplicant|zerotierone|yggdrasil|systemd-networkd)'; then
      echo "auto-deploy: a live switch of $m would stop network/ssh/mounts or is inhibited: use reboot (or hold $m)" >&2
      exit 3
    fi
    # kernel changes mean boot + reboot; only a laptop that may not reboot
    # tonight switches now and reboots a later night
    if [ "$action" = switch ] && echo "$changes" | grep -qE '^CHANGE (kernel|initrd|kernel-params)'; then
      is_laptop "$m" || { echo "auto-deploy: $m's kernel/initrd/params change: use reboot" >&2; exit 3; }
      echo "$m: kernel changes, switching live; reboot pending (a later idle night)"
    fi
    upload_vars "$m" || die "uploading $m's secrets failed: nothing switched on $m"
    T=60 r "$m" "$out" <<<'nix-env -p /nix/var/nix/profiles/system --set "$1"' || die "setting $m's profile failed"
    if [ "$action" = reboot ]; then
      # boot entry first, then a clean reboot a few seconds after ssh returns
      T=600 r "$m" "$out" <<<'systemd-run --wait --collect --quiet --unit=auto-deploy-boot -E LOCALE_ARCHIVE "$1/bin/switch-to-configuration" boot' ||
        die "switch-to-configuration boot failed on $m (profile set; nothing activated)"
      delay=5; [ "$detach" = --detach ] && delay=180
      if is_laptop "$m"; then laptop_gate "$m"; fi # judged again right before
      T=30 r "$m" "$delay" <<<'systemd-run --on-active="$1" --collect --unit=auto-deploy-reboot systemctl reboot' || die "scheduling the reboot failed on $m"
      if [ "$detach" = --detach ]; then echo "$m: boot entry written, reboot in ${delay}s (this job's container goes down with it)"; exit 0; fi
      old=$(echo "$before" | sed -n 's/^boot_id=//p')
      echo "$m: rebooting ($(date -u +%T))"
      if is_laptop "$m"; then
        # its disk passphrase waits for Dave: nothing to wait for tonight
        echo "$m: rebooted, awaiting disk passphrase (exit 8; the next run checks booted == main)"
        exit 8
      fi
      # back = a new boot id (40 min: encrypted pools wait for tang, a
      # failed boot falls back to the last good entry via self-heal)
      deadline=$(($(date +%s) + 2400))
      while :; do
        id=$(T=20 r "$m" <<<'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)
        [ -n "$id" ] && [ "$id" != "$old" ] && break
        [ "$(date +%s)" -lt "$deadline" ] || { echo "auto-deploy: $m did not come back within 40 min of the reboot" >&2; exit 4; }
        sleep 1
      done
      echo "$m: back ($(date -u +%T)), waiting for boot to settle"
      T=600 r "$m" <<<'timeout 540 systemctl is-system-running --wait >/dev/null 2>&1; true' || true
    else
      if [ "$detach" = --detach ]; then
        T=30 r "$m" "$out" <<<'systemd-run --on-active=180 --collect --unit=auto-deploy-switch -E LOCALE_ARCHIVE "$1/bin/switch-to-configuration" switch' || die "scheduling the switch failed on $m"
        echo "$m: switch starts in 180s (it restarts this job's container); the deploy guard confirms or rolls back on its own"
        exit 0
      fi
      T=3600 r "$m" "$out" <<<'systemd-run --wait --collect --quiet --unit=auto-deploy-switch -E LOCALE_ARCHIVE "$1/bin/switch-to-configuration" switch' 2>&1 | tail -n 15
      echo "switch exit=${PIPESTATUS[0]} (4 = some unit failed during the switch; judge below)"
    fi
    after=$(T=60 r "$m" <<<"$facts") || { echo "auto-deploy: $m unreachable after the $action (its deploy guard rolls back within ~15 min)" >&2; exit 4; }
    echo "$after" | grep -E '^(current|booted|kernel|state|failed)='
    cur=$(echo "$after" | sed -n 's/^current=//p')
    [ "$cur" = "$out" ] || { echo "auto-deploy: $m runs $cur, not $out" >&2; exit 5; }
    if [ "$action" = reboot ]; then
      [ "$(echo "$after" | sed -n 's/^booted=//p')" = "$out" ] || { echo "auto-deploy: $m booted another generation (self-heal fallback?)" >&2; exit 5; }
    fi
    new_failed=$(comm -13 <(echo "$before" | sed -n 's/^failed=//p' | tr ' ' '\n' | sort -u) <(echo "$after" | sed -n 's/^failed=//p' | tr ' ' '\n' | sort -u) | grep . | tr '\n' ' ')
    echo "new-failed=${new_failed:-none}"
    T=200 r "$m" <<<'command -v selfheal >/dev/null || exit 0; for i in $(seq 90); do selfheal confirm >/dev/null 2>&1 && { echo confirm=ok; exit 0; }; sleep 1; done; echo confirm=FAILED; exit 1'
    [ -z "$new_failed" ] || exit 6
    ;;
  *) die "usage: auto-deploy plan [MACHINE...] | apply MACHINE switch|reboot [--detach] | lock CMD..." ;;
esac
