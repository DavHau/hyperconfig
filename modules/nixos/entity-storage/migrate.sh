# entity-storage-migrate USER [--to-scratch RELPATH]... [--dry-run]
# entity-storage-migrate --finalize USER
# entity-storage-migrate --fold USER [--dry-run]
# entity-storage-migrate --finalize-fold USER
# entity-storage-migrate --fold-all [--dry-run]
#
# Moves an existing home onto its datasets (./default.nix): the backed-up
# home dataset and the scratch dataset (old ~/scratch plus --to-scratch
# paths, which stay reachable through relative symlinks; ~/.cache,
# ~/.local/share/containers and ~/.local/state/sbox go to ~/scratch/.cache,
# .containers and .sbox-state, bound back by the reconciler). The user's
# services, user manager and sessions are stopped meanwhile, and new
# logins refused (account expired), then restored afterwards. The old
# tree is kept as /home/.premigrate-USER until --finalize; any failure
# before the new home is verified puts everything back as it was.
#
# --fold: a user on the old layout (child datasets <scratch>/<u>/cache,
# containers, sbox-state mounted at those paths) gets the new one, with
# the same stop and restore: each child's content is copied into
# ~/scratch/.<name> and verified, the child is renamed (unmounted,
# canmount=noauto) to <nobackup>/scratch-retired/<u>-<name>, then the
# reconciler binds. Any failure renames the children back and mounts
# them again. Done when no child is left: a no-op after that.
# --finalize-fold destroys the retired datasets; --fold-all runs --fold
# for every managed user and reports per user.

usage() {
  cat <<EOF
usage: entity-storage-migrate USER [--to-scratch RELPATH]... [--dry-run]
       entity-storage-migrate --finalize USER
       entity-storage-migrate --fold USER [--dry-run]
       entity-storage-migrate --finalize-fold USER
       entity-storage-migrate --fold-all [--dry-run]
EOF
}

die() {
  echo "entity-storage-migrate: $*" >&2
  exit 1
}

human() {
  numfmt --to=iec-i --suffix=B "$1"
}

user=""
mode=migrate
dry_run=0
to_scratch=()
while [ $# -gt 0 ]; do
  case $1 in
    --finalize) mode=finalize ;;
    --fold) mode="fold" ;;
    --finalize-fold) mode=finalize-fold ;;
    --fold-all) mode=fold-all ;;
    --dry-run) dry_run=1 ;;
    --to-scratch)
      [ $# -ge 2 ] || die "--to-scratch needs a path"
      to_scratch+=("${2%/}")
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*) die "unknown option $1" ;;
    *)
      [ -z "$user" ] || die "one user at a time"
      user=$1
      ;;
  esac
  shift
done
[ "$mode" = migrate ] || [ ${#to_scratch[@]} = 0 ] || die "--to-scratch only with a migration"
[ "$(id -u)" = 0 ] || die "run as root"
# Our own cwd must not count as activity in the home.
cd /

if [ "$mode" = fold-all ]; then
  [ -z "$user" ] || die "--fold-all takes no user"
  self=${BASH_SOURCE[0]}
  mapfile -t all < <(jq -r '.users | keys[]' "$config")
  failed=()
  summary=()
  for u in "${all[@]}"; do
    flags=(--fold "$u")
    [ "$dry_run" = 0 ] || flags+=(--dry-run)
    echo "=== $u"
    if out=$("$self" "${flags[@]}" 2>&1); then
      rc=0
    else
      rc=$?
    fi
    printf '%s\n' "$out" | sed "s/^/$u: /"
    if [ "$rc" = 0 ]; then
      case $out in
        *"already folded"*) what="already folded" ;;
        *"not on entity storage"*) what="not migrated yet (gets the new layout directly)" ;;
        *"Dry run"*) what="would fold" ;;
        *) what="folded; finalize: entity-storage-migrate --finalize-fold $u" ;;
      esac
      summary+=("$u: $what")
    else
      summary+=("$u: FAILED (exit $rc)")
      failed+=("$u")
    fi
  done
  echo
  echo "Summary:"
  printf '  %s\n' "${summary[@]}"
  [ ${#failed[@]} = 0 ] || die "failed: ${failed[*]}"
  exit 0
fi

[ -n "$user" ] || {
  usage >&2
  exit 1
}

is_managed "$user" || die "$user is not in hyper.entityStorage.users; add it there (quotas) and deploy first"
home=$(user_field "$user" home)
group=$(user_field "$user" group)
home_quota=$(user_field "$user" homeQuota)
scratch_quota=$(user_field "$user" scratchQuota)
hds=$home_parent/$user
sds=$scratch_parent/$user
old=$homes_dir/.premigrate-$user
tmp=$homes_dir/.migrate-$user
retired_parent=${scratch_parent%/*}/scratch-retired

mounts_below() {
  findmnt -rn -o TARGET | awk -v p="$1" '$0 == p || index($0, p "/") == 1'
}

# Entries and the bytes of everything but directories (whose sizes differ
# between filesystems).
tally() {
  find "$@" -printf '%y %s\n' | awk '{ n++; if ($1 != "d") s += $2 } END { print n + 0, s + 0 }'
}

# Tests only: fail on purpose at a named point to exercise the rollback.
# ENTITY_STORAGE_MIGRATE_CRASH_AT: die there without any cleanup, as a
# power loss would.
fail_point() {
  [ "${ENTITY_STORAGE_MIGRATE_CRASH_AT:-}" != "$1" ] || kill -KILL $$
  [ "${ENTITY_STORAGE_MIGRATE_FAIL_AT:-}" != "$1" ] || die "injected failure at $1"
}

# --fold: the old layout's children to fold (indices into sub_names) are
# in `folds`. Checks that they can be folded; nothing changes.
fold_check() {
  local i c p d q x part parts under hidden=""
  fold_total=0
  for i in "${folds[@]}"; do
    c=$sds/${sub_names[$i]}
    p=$home/${sub_paths[$i]}
    d=$home/scratch/${bind_srcs[$i]}
    # No symlink on the way (rsync reads p as root). Run again after the
    # stop, when nothing of the user can swap one in any more.
    x=$home
    IFS=/ read -ra parts <<<"${sub_paths[$i]}"
    for part in "${parts[@]}"; do
      x=$x/$part
      [ ! -L "$x" ] || die "$x is a symlink"
    done
    [ "$(zget mountpoint "$c")" = "$p" ] || die "$c has mountpoint $(zget mountpoint "$c"), expected $p"
    [ "$(zget mounted "$c")" = yes ] || die "$c is not mounted; run entity-storage-reconcile $user first"
    [ "$(findmnt -n -o SOURCE --mountpoint "$p")" = "$c" ] && [ "$(findmnt -n -o FSROOT --mountpoint "$p")" = / ] || die "$p is not $c"
    [ -z "$(zfs list -H -o name -r -t all "$c" | tail -n +2)" ] || die "$c has children or snapshots; fix by hand"
    [ "$(mounts_below "$p")" = "$p" ] || die "mounted below $p"
    [ ! -L "$d" ] || die "$d is a symlink"
    if [ -e "$d" ]; then
      [ -d "$d" ] && [ -z "$(ls -A -- "$d")" ] || die "$d exists and is not an empty directory: move it away first"
    fi
    fold_total=$((fold_total + $(zget used "$c")))
  done
  # Data hidden below the old mount points would block the binds.
  under=$(mktemp -d /run/entity-storage-under.XXXXXX)
  mount --bind -o ro -- "$home" "$under"
  for i in "${folds[@]}"; do
    q=$under/${sub_paths[$i]}
    [ ! -d "$q" ] || [ -z "$(ls -A -- "$q")" ] || hidden+="  $home/${sub_paths[$i]}"$'\n'
  done
  umount -- "$under"
  rmdir -- "$under"
  [ -z "$hidden" ] || die "data is hidden below the old mount points (unmount the dataset, move the data into it, mount again):
$hidden"
  avail=$(zget available "$scratch_parent")
  echo "$user: folding ${#folds[@]} child dataset(s), $(human "$fold_total") to copy, pool space available: $(human "$avail")"
  [ "$fold_total" -lt "$avail" ] || die "the pool has no room for the copy (the children stay until --finalize-fold)"
}

# Puts the folds back to the old layout, whatever step they reached:
# no bind, the child renamed back from scratch-retired, the copy in
# ~/scratch removed (only one this run started, or, resuming, the
# interrupted run's partial one), the configured quota, no folding mark;
# then entity-storage-reconcile mounts the children again, through fds
# (never zfs mount by a path below the home). Resuming, a child the
# interrupted run already retired stays retired: it was retired only
# after every copy checked out, and its copy has been the live data
# since (bound by the reconciler after the crash). Non-zero when one
# could not be put back.
declare -A own_copy=()
# The configured quota again. ZFS refuses one below `used`, and frees of
# a deleted copy are accounted a little later: retried for a while, then
# left (bounded) with a warning; the reconciler reports it too.
set_scratch_quota() {
  local _
  for _ in $(seq 30); do
    zfs set quota="$scratch_quota" "$sds" 2>/dev/null && return 0
    sleep 1
  done
  echo "WARNING: could not set quota=$scratch_quota on $sds again; set it once there is room (zfs set quota=$scratch_quota $sds)"
}

# After the stop (nothing of the user runs, so a check by path holds):
# ~/scratch is the user's scratch dataset and no path the fold touches
# goes through a symlink the user planted before the stop.
fold_paths_ok() {
  local rel x part parts
  [ ! -L "$home/scratch" ] && [ "$(findmnt -n -o SOURCE --mountpoint "$home/scratch")" = "$sds" ] ||
    die "$home/scratch is not $sds"
  for rel in "${sub_paths[@]}"; do
    x=$home
    IFS=/ read -ra parts <<<"$rel"
    for part in "${parts[@]}"; do
      x=$x/$part
      [ ! -L "$x" ] || die "$x is a symlink; move it away (and the real directory back) first"
    done
  done
  for rel in "${bind_srcs[@]}"; do
    [ ! -L "$home/scratch/$rel" ] || die "$home/scratch/$rel is a symlink; move it away first"
  done
}
fold_rollback() {
  local i c r p d bad=0
  for i in "${folds[@]}"; do
    c=$sds/${sub_names[$i]}
    r=$retired_parent/$user-${sub_names[$i]}
    p=$home/${sub_paths[$i]}
    d=$home/scratch/${bind_srcs[$i]}
    if [ "$resume" = 1 ] && ds_exists "$r" && ! ds_exists "$c"; then
      echo "$c was retired by the interrupted run after its copy checked out: kept, $d stays"
      zfs set mountpoint=none "$r" || bad=1
      continue
    fi
    if mountpoint -q -- "$p" && [ "$(findmnt -n -v -o SOURCE --mountpoint "$p")" = "$sds" ]; then
      umount -- "$p" || {
        echo "MANUAL: could not unmount the bind at $p"
        bad=1
        continue
      }
    fi
    if ds_exists "$r" && ! ds_exists "$c"; then
      zfs rename "$r" "$c" || {
        echo "MANUAL: could not rename $r back to $c"
        bad=1
        continue
      }
    fi
    if ds_exists "$c"; then
      zfs set canmount=noauto "$c" || bad=1
      [ "$(zget mountpoint "$c")" = "$p" ] || zfs set mountpoint="$p" "$c" || bad=1
    fi
    if { [ "$resume" = 1 ] || [ -n "${own_copy[$i]:-}" ]; } &&
      [ -d "$d" ] && [ ! -L "$d" ] && ! mountpoint -q -- "$d"; then
      rm -rf --one-file-system -- "$d" || bad=1
    fi
  done
  set_scratch_quota
  if [ "$bad" = 1 ]; then
    echo "MANUAL: the fold of $user is half rolled back ($folding_prop stays on $sds)"
  elif ! zfs inherit "$folding_prop" "$sds"; then
    bad=1
    echo "MANUAL: the fold of $user is rolled back, but $folding_prop could not be cleared on $sds"
  elif ! entity-storage-reconcile "$user"; then
    bad=1
    echo "MANUAL: the fold of $user is rolled back (mark cleared), but the children are not all mounted again: fix the above, then entity-storage-reconcile $user"
  else
    echo "Folds of $user rolled back: the child datasets are mounted as before."
  fi
  return "$bad"
}

if [ "$mode" = finalize-fold ]; then
  [ "$dry_run" = 0 ] || die "--finalize-fold takes only the user"
  ds_exists "$sds" || die "$user has no scratch dataset $sds"
  [ "$(zget "$folding_prop" "$sds")" = - ] || die "a fold of $user is in progress or was interrupted ($folding_prop on $sds); run --fold $user again"
  n=0
  for i in "${!sub_names[@]}"; do
    r=$retired_parent/$user-${sub_names[$i]}
    ds_exists "$r" || continue
    ! ds_exists "$sds/${sub_names[$i]}" || die "both $r and $sds/${sub_names[$i]} exist; fix by hand"
    [ "$(findmnt -n -v -o SOURCE --mountpoint "$home/${sub_paths[$i]}")" = "$sds" ] ||
      die "$home/${sub_paths[$i]} is not bound from $sds; not destroying $r"
    [ "$(zget mounted "$r")" = no ] || die "$r is mounted"
    zfs destroy -r "$r"
    echo "destroyed $r"
    n=$((n + 1))
  done
  [ "$n" -gt 0 ] || echo "$user: nothing retired to destroy"
  exit 0
fi

if [ "$mode" = finalize ]; then
  [ "$dry_run" = 0 ] || die "--finalize takes only the user"
  ds_exists "$hds" && [ "$(findmnt -n -o SOURCE --mountpoint "$home")" = "$hds" ] ||
    die "$home is not on $hds; nothing migrated to finalize"
  [ "$(zget "$migrating_prop" "$hds")" = - ] || die "the migration of $user did not complete"
  [ -d "$old" ] || die "$old does not exist"
  [ -z "$(mounts_below "$old")" ] || die "something is mounted below $old"
  rm -rf --one-file-system -- "$old"
  echo "removed $old; its blocks stay in the snapshots of $(findmnt -n -o SOURCE --target "$homes_dir") until those expire"
  exit 0
fi

### Checks: nothing changes before the stop.

if [ "$mode" = fold ]; then
  if ! ds_exists "$hds" || ! ds_exists "$sds"; then
    echo "$user: not on entity storage yet; nothing to fold (entity-storage-migrate $user gives the new layout directly)"
    exit 0
  fi
  [ "$(zget "$migrating_prop" "$hds")" = - ] || die "the migration of $user did not complete ($migrating_prop on $hds)"
  [ "$(findmnt -n -o SOURCE --mountpoint "$home")" = "$hds" ] || die "$home is not $hds"
  [ "$(findmnt -n -o SOURCE --mountpoint "$home/scratch")" = "$sds" ] || die "$home/scratch is not $sds"
  uid=$(id -u "$user")
  resume=0
  [ "$(zget "$folding_prop" "$sds")" = - ] || resume=1
  folds=()
  for i in "${!sub_names[@]}"; do
    c=$sds/${sub_names[$i]}
    r=$retired_parent/$user-${sub_names[$i]}
    if ds_exists "$c" && ds_exists "$r"; then
      die "both $c and $r exist; fix by hand"
    fi
    if [ "$resume" = 1 ] && ds_exists "$r"; then
      folds+=("$i")
    elif ds_exists "$c"; then
      folds+=("$i")
    fi
  done
  restore_only=0
  if [ ${#folds[@]} = 0 ] && [ "$resume" = 0 ]; then
    if [ ! -s "/var/lib/entity-storage/stopped-$user" ]; then
      echo "$user: already folded (one scratch dataset)"
      exit 0
    fi
    # A run that died after the fold itself, before restoring: the
    # account is still expired and the units stopped.
    restore_only=1
    echo "$user: folded, but an interrupted run left $user stopped (/var/lib/entity-storage/stopped-$user): binding, then restoring"
  fi
  if [ "$restore_only" = 1 ]; then
    :
  elif [ "$resume" = 1 ]; then
    echo "$user: an earlier --fold was interrupted ($folding_prop on $sds): after the stop it is rolled back, then folded again"
  else
    fold_check
  fi
else

if ds_exists "$hds" || ds_exists "$sds"; then
  if ds_exists "$hds" && [ "$(zget "$migrating_prop" "$hds")" != - ]; then
    die "an earlier migration of $user was interrupted ($migrating_prop is set on $hds). Check $home and $old, then remove the new datasets (zfs destroy -r $hds; zfs destroy -r $sds) and run again"
  fi
  die "$user already has datasets ($hds or $sds); nothing to migrate"
fi
[ ! -e "$old" ] && [ ! -L "$old" ] || die "$old exists (an earlier migration not finalized?)"
[ ! -e "$tmp" ] && [ ! -L "$tmp" ] || die "$tmp exists (left over from an interrupted run?); remove it"
[ -d "$home" ] && [ ! -L "$home" ] || die "$home is not a directory"
mountpoint -q "$home" && die "$home is already a mount point"
uid=$(id -u "$user")

# The paths that become mount points must be real directories (or absent).
for rel in scratch "${intermediates[@]}" "${sub_paths[@]}"; do
  p=$home/$rel
  [ ! -L "$p" ] || die "$p is a symlink; resolve it by hand first"
  [ ! -e "$p" ] || [ -d "$p" ] || die "$p is not a directory"
done
# ~/.cache and co. go to these.
for b in "${bind_srcs[@]}"; do
  [ ! -e "$home/scratch/$b" ] && [ ! -L "$home/scratch/$b" ] || die "$home/scratch/$b exists; move it away first"
done

for i in "${!to_scratch[@]}"; do
  r=${to_scratch[$i]}
  case /$r/ in
    // | //* | */./* | */../*) die "--to-scratch $r: give a plain path relative to $home" ;;
    *[*?[\\]*) die "--to-scratch $r: no glob characters" ;;
    /scratch/* | /.cache/* | /.local/share/containers/* | /.local/state/sbox/*)
      die "--to-scratch $r: already in scratch"
      ;;
    /.local/ | /.local/share/ | /.local/state/) die "--to-scratch $r: holds scratch mount points" ;;
  esac
  p=$home
  IFS=/ read -ra parts <<<"$r"
  for part in "${parts[@]}"; do
    p=$p/$part
    [ ! -L "$p" ] || die "--to-scratch $r: $p is a symlink"
  done
  [ -e "$p" ] || die "--to-scratch $r: $p does not exist"
  [ ! -e "$home/scratch/$r" ] && [ ! -L "$home/scratch/$r" ] || die "--to-scratch $r: $home/scratch/$r exists"
  for j in "${!to_scratch[@]}"; do
    [ "$i" != "$j" ] || continue
    case ${to_scratch[$j]}/ in
      "$r"/*) die "--to-scratch $r overlaps ${to_scratch[$j]}" ;;
    esac
  done
done

[ -z "$(mounts_below "$home")" ] || die "mounted below $home (unmount or move these first):
$(mounts_below "$home")"

### Sizes.

echo "Measuring $home ..."
listing=$(du -x -B1 --max-depth=1 -- "$home" || true)
size_of() {
  local rel=$1
  [ -e "$home/$rel" ] || {
    echo 0
    return
  }
  if [[ $rel != */* ]]; then
    awk -F '\t' -v p="$home/$rel" '$2 == p { print $1 }' <<<"$listing"
  else
    { du -sx -B1 -- "$home/$rel" || true; } | cut -f1
  fi
}
total=$(awk -F '\t' -v p="$home" '$2 == p { print $1 }' <<<"$listing")
scratch_rels=(scratch "${sub_paths[@]}" "${to_scratch[@]}")
scratch_total=0
scratch_report=""
for rel in "${scratch_rels[@]}"; do
  s=$(size_of "$rel")
  s=${s:-0}
  scratch_total=$((scratch_total + s))
  [ "$s" = 0 ] || scratch_report+="    ~/$rel $(human "$s")"$'\n'
done
backed=$((total - scratch_total))
[ "$backed" -ge 0 ] || backed=0
home_quota_b=$(bytes "$home_quota")
scratch_quota_b=$(bytes "$scratch_quota")
avail=$(zget available "${home_parent%/*}")

echo "$home: $(human "$total")"
echo "  backed-up home ($hds, refquota $home_quota): $(human "$backed")"
echo "  scratch ($sds, quota $scratch_quota): $(human "$scratch_total")"
printf '%s' "$scratch_report"
echo "  pool space available: $(human "$avail")"

fits=1
if [ "$backed" -gt "$home_quota_b" ]; then
  fits=0
  echo
  echo "The backed-up part does not fit into $home_quota. Largest entries staying in it:"
  awk -F '\t' -v h="$home" '$2 != h' <<<"$listing" | sort -rn | while IFS=$'\t' read -r s p; do
    rel=${p#"$home"/}
    skip=0
    for x in "${scratch_rels[@]}"; do [ "$rel" != "$x" ] || skip=1; done
    [ "$skip" = 1 ] || printf '  %8s  %s\n' "$(human "$s")" "$rel"
  done | head -n 15 || true
  echo "Move some with --to-scratch RELPATH, or raise hyper.entityStorage.users.$user.homeQuota."
fi
if [ "$scratch_total" -gt "$scratch_quota_b" ]; then
  fits=0
  echo "The scratch part does not fit into $scratch_quota; raise hyper.entityStorage.users.$user.scratchQuota or clean up."
fi
if [ $((backed + scratch_total)) -ge "$avail" ]; then
  fits=0
  echo "The pool has no room for the copy (the old tree stays until --finalize)."
fi
[ "$fits" = 1 ] || exit 1

fi

### Who is using the home.

units_of() {
  # Every loaded unit of a type, Id only.
  systemctl list-units --all --type="$1" --plain --no-legend --no-pager |
    awk -v t=".$1" '{ for (i = 1; i <= NF; i++) if (substr($i, length($i) - length(t) + 1) == t) { print $i; break } }'
}

# Services configured to run as the user, whether running or not (a
# Restart= or a timer would bring them back during the copy).
user_services() {
  local svcs
  mapfile -t svcs < <(units_of service)
  [ ${#svcs[@]} = 0 ] || systemctl show -p Id -p User -- "${svcs[@]}" |
    awk -v u="$user" -v uid="$uid" -v RS= -F '\n' '{
      id = ""; usr = ""
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^Id=/) id = substr($i, 4)
        if ($i ~ /^User=/) usr = substr($i, 6)
      }
      # user@<uid> (User=%i) is handled with linger and the sessions.
      if ((usr == u || usr == uid) && id != "user@" uid ".service") print id
    }'
}

# System services with a process of the user's uid that do not run as
# the user (root services that drop privileges), from the processes'
# cgroups. The user manager's and the sessions' processes live in
# user.slice and go with the user manager and terminate-user.
uid_cgroup_services() {
  local pid
  for pid in $(pgrep -U "$uid" || true); do
    sed -n 's|^0::||p' "/proc/$pid/cgroup" 2>/dev/null || true
  done | awk -F / '$2 == "system.slice" { for (i = NF; i > 2; i--) if ($i ~ /\.service$/) { print $i; break } }'
}

# Sockets and timers that start one of the services above. Accept=yes
# sockets spawn instances of their template, so its User= is read from a
# probe instance.
triggers_of_services() {
  local -A is_service=()
  local s socks timers probes=() id accept triggers t
  for s in "${services[@]}"; do is_service[$s]=1; done
  mapfile -t socks < <(units_of socket)
  mapfile -t timers < <(units_of timer)
  if [ ${#socks[@]} -gt 0 ]; then
    while IFS=$'\t' read -r id accept triggers; do
      if [ "$accept" = yes ]; then
        probes+=("${id%.socket}@entity-storage-probe.service")
      else
        for t in $triggers; do
          [ -z "${is_service[$t]:-}" ] || echo "$id"
        done
      fi
    done < <(systemctl show -p Id -p Accept -p Triggers -- "${socks[@]}" |
      awk -v RS= -F '\n' '{
        id = ""; a = ""; t = ""
        for (i = 1; i <= NF; i++) {
          if ($i ~ /^Id=/) id = substr($i, 4)
          if ($i ~ /^Accept=/) a = substr($i, 8)
          if ($i ~ /^Triggers=/) t = substr($i, 10)
        }
        print id "\t" a "\t" t
      }')
  fi
  if [ ${#probes[@]} -gt 0 ]; then
    systemctl show -p Id -p User -- "${probes[@]}" |
      awk -v u="$user" -v uid="$uid" -v RS= -F '\n' '{
        id = ""; usr = ""
        for (i = 1; i <= NF; i++) {
          if ($i ~ /^Id=/) id = substr($i, 4)
          if ($i ~ /^User=/) usr = substr($i, 6)
        }
        if (usr == u || usr == uid) { sub(/@entity-storage-probe\.service$/, ".socket", id); print id }
      }'
  fi
  if [ ${#timers[@]} -gt 0 ]; then
    while IFS=$'\t' read -r id triggers; do
      for t in $triggers; do
        [ -z "${is_service[$t]:-}" ] || echo "$id"
      done
    done < <(systemctl show -p Id -p Triggers -- "${timers[@]}" |
      awk -v RS= -F '\n' '{
        id = ""; t = ""
        for (i = 1; i <= NF; i++) {
          if ($i ~ /^Id=/) id = substr($i, 4)
          if ($i ~ /^Triggers=/) t = substr($i, 10)
        }
        print id "\t" t
      }')
  fi
}

# Processes of any uid with their cwd or an open file in the home (one
# find over /proc; a shell loop over every fd is slow). Only processes
# with our root: a container's /home/<user> is another directory.
busy_in_home() {
  local root dirs=()
  root=$(stat -c %d:%i /)
  mapfile -t dirs < <(stat -L -c '%d:%i %n' /proc/[0-9]*/root 2>/dev/null |
    awk -v r="$root" '$1 == r { sub(/\/root$/, "", $2); print $2 "/cwd"; print $2 "/fd/" }')
  [ ${#dirs[@]} = 0 ] || find "${dirs[@]}" -maxdepth 1 \
    \( -lname "$home" -o -lname "$home/*" \) -printf '  %p -> %l\n' 2>/dev/null || true
}

mapfile -t services < <({
  user_services
  uid_cgroup_services
} | sort -u)
mapfile -t triggers < <(triggers_of_services | sort -u)
active_services=()
for s in "${services[@]}"; do
  ! systemctl is-active --quiet -- "$s" || active_services+=("$s")
done
active_triggers=()
for t in "${triggers[@]}"; do
  ! systemctl is-active --quiet -- "$t" || active_triggers+=("$t")
done
lingers=0
locked=0
[ ! -e "/var/lib/systemd/linger/$user" ] || lingers=1
manager=0
! systemctl is-active --quiet "user@$uid.service" || manager=1

echo
echo "Stopping for the copy (and starting again after it):"
for u in "${active_triggers[@]}" "${active_services[@]}"; do echo "  $u"; done
[ "$manager" = 0 ] || echo "  user@$uid.service"
[ "$lingers" = 0 ] || echo "  linger of $user (disabled meanwhile)"
echo "  every session of $user (loginctl terminate-user; not restored)"
if [ "$dry_run" = 1 ]; then
  echo
  echo "Dry run: nothing changed."
  exit 0
fi

### From here on, every exit goes through cleanup.

state_dir=/var/lib/entity-storage
stopped_file=$state_dir/stopped-$user
phase=checked
created=0
swapped=0

restore() {
  local u
  # First: user@ goes through PAM (systemd-user), which refuses an
  # expired account.
  [ "$locked" = 0 ] || chage -E "${expire:--1}" "$user" || echo "WARNING: could not restore the account expiry of $user (chage -E ${expire:--1} $user)"
  [ "$lingers" = 0 ] || loginctl enable-linger "$user" || echo "WARNING: loginctl enable-linger $user failed"
  [ "$manager" = 0 ] || systemctl start "user@$uid.service" || echo "WARNING: could not start user@$uid.service"
  for u in "${active_services[@]}" "${active_triggers[@]}"; do
    systemctl start -- "$u" || echo "WARNING: could not start $u"
  done
  rm -f "$stopped_file"
}

# Returns non-zero when the old home could not be put back; the user's
# units then stay stopped.
rollback() {
  echo "Rolling back."
  if [ "$mode" = fold ]; then
    fold_rollback
    return
  fi
  if [ "$swapped" = 1 ]; then
    zfs destroy -r "$sds" || echo "WARNING: zfs destroy -r $sds failed"
    zfs destroy -r "$hds" || echo "WARNING: zfs destroy -r $hds failed"
    if mountpoint -q "$home"; then
      echo "MANUAL: $home is still mounted; the old home is $old"
      return 1
    fi
    if [ -d "$home" ] && ! rmdir -- "$home"; then
      echo "MANUAL: $home is not empty; the old home is $old"
      return 1
    fi
    mv -T -- "$old" "$home" || {
      echo "MANUAL: could not move $old back to $home"
      return 1
    }
  elif [ "$created" = 1 ]; then
    zfs destroy -r "$sds" || echo "WARNING: zfs destroy -r $sds failed"
    zfs destroy -r "$hds" || echo "WARNING: zfs destroy -r $hds failed"
  fi
  rmdir -- "$tmp"/* "$tmp" 2>/dev/null || true
}

cleanup() {
  local status=$?
  set +e
  trap - EXIT INT TERM
  if [ "$phase" != finished ] && [ "$phase" != checked ]; then
    echo "entity-storage-migrate: failed (exit $status) in phase $phase" >&2
    if [ "$phase" = stopping ] || rollback; then
      restore
      echo "Restored what was stopped; $home is as before."
    else
      echo "Left $user's units stopped (list: $stopped_file); fix the above, then start them."
    fi
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

### Stop.

# One --fold per user at a time; held until exit. The reconciler skips a
# user while it is held and, after a crash (lock gone, folding mark
# still set), mounts what is there without binds (./reconcile.sh).
if [ "$mode" = fold ]; then
  exec 10>"$(fold_lock "$user")"
  flock -n 10 || die "another entity-storage-migrate --fold $user runs"
fi
phase=stopping
mkdir -p "$state_dir"
# An interrupted run left these stopped: restore them too.
prev_expire=""
if [ -s "$stopped_file" ]; then
  echo "Units left stopped by an interrupted run ($stopped_file) are restored at the end too."
  while read -r u v; do
    case $u in
      linger) lingers=1 ;;
      expire) prev_expire=$v ;;
      user@*) manager=1 ;;
      *.socket | *.timer) active_triggers+=("$u") ;;
      ?*) active_services+=("$u") ;;
    esac
  done <"$stopped_file"
fi
if [ "$mode" = fold ] && [ "$restore_only" = 1 ]; then
  # Nothing to stop or copy: the binds, then what the dead run stopped.
  # The account stays expired (and the units stopped) unless the binds
  # are there: the user's caches must not land on the home dataset.
  expire=$prev_expire
  [ "$expire" != -1 ] || expire=""
  # No saved expiry: the dead run never expired the account.
  [ -z "$prev_expire" ] || locked=1
  phase=finished
  entity-storage-reconcile "$user" || die "binding failed; $user stays stopped (list: $stopped_file). Fix the above, then run --fold $user again"
  restore
  echo "Restored what the interrupted run of $user had stopped."
  exit 0
fi
# No new logins until restore: terminate-user alone loses to a client
# that reconnects every few seconds. An expired account is refused by
# sshd and by every PAM account check; the previous expiry comes back.
expire=$(getent shadow "$user" | cut -d: -f8)
# Expired by the interrupted run: its saved expiry is the real one.
[ "$expire" != 0 ] || [ -z "$prev_expire" ] || expire=$prev_expire
[ "$expire" != -1 ] || expire=""
# The list and the real expiry replace the old file in one rename, before
# anything is stopped or expired: a crash at any point leaves either file
# whole.
{
  printf '%s\n' "${active_triggers[@]}" "${active_services[@]}"
  [ "$manager" = 0 ] || echo "user@$uid.service"
  [ "$lingers" = 0 ] || echo "linger"
  echo "expire ${expire:--1}"
} >"$stopped_file.new"
mv -f -- "$stopped_file.new" "$stopped_file"
echo "Stopping; the list is in $stopped_file until it is restored."
chage -E 0 "$user"
locked=1
for u in "${active_triggers[@]}"; do systemctl stop -- "$u"; done
# One transaction: a unit another one upholds (hyperhermes' on-demand
# dashboard, upheld by its open forward connections) would otherwise be
# started again as soon as it stopped.
[ ${#active_services[@]} = 0 ] || systemctl stop -- "${active_services[@]}"
[ "$lingers" = 0 ] || loginctl disable-linger "$user"
loginctl terminate-user "$user" 2>/dev/null || true
systemctl stop "user@$uid.service"
for _ in $(seq 30); do
  pgrep -U "$uid" >/dev/null || break
  sleep 1
done
if pgrep -U "$uid" >/dev/null; then
  die "processes of $user still run:
$(ps -o pid=,cmd= -U "$uid")"
fi
busy=$(busy_in_home)
[ -z "$busy" ] || die "processes still use $home:
$busy"
[ "$mode" = fold ] || [ -z "$(mounts_below "$home")" ] || die "mounted below $home:
$(mounts_below "$home")"
# Still in phase stopping: a refusal here only restores.
[ "$mode" != fold ] || fold_paths_ok

if [ "$mode" = fold ]; then
  ### Fold: copy each child into ~/scratch, verify, retire it, bind.

  phase=fold-copying
  if [ "$resume" = 1 ]; then
    fold_rollback || die "could not roll back the interrupted fold"
    resume=0
    folds=()
    for i in "${!sub_names[@]}"; do
      ! ds_exists "$sds/${sub_names[$i]}" || folds+=("$i")
    done
  fi
  # Again, now that nothing of the user runs.
  fold_check
  # Under the reconciler's lock: a reconcile already past its check of
  # the mark for this user finishes first, later ones see the mark.
  flock /run/entity-storage.lock zfs set "$folding_prop=yes" "$sds"
  # The copy and the child are both in the subtree for a while: room for
  # one more copy of the children (+1/8 for metadata), never unlimited:
  # after a crash here the user's units start again at boot with this
  # quota (the reconciler skips a folding user) until --fold is run
  # again. The configured quota comes back once the children are
  # retired, or with the rollback.
  zfs set quota="$(($(bytes "$scratch_quota") + fold_total + fold_total / 8))" "$sds"
  rs=(rsync -aHAXS --numeric-ids --one-file-system)
  for i in "${folds[@]}"; do
    p=$home/${sub_paths[$i]}
    d=$home/scratch/${bind_srcs[$i]}
    # Nothing of the user runs (stopped above) and fold_check refused
    # symlinks: plain paths are safe here.
    [ -d "$d" ] || install -d -m 0700 -o "$user" -g "$group" -- "$d"
    own_copy[$i]=1
    echo "Copying $p to $d ..."
    "${rs[@]}" -- "$p/" "$d/"
    chmod 0700 -- "$d"
    read -r a_n a_s < <(tally "$p" -xdev)
    read -r b_n b_s < <(tally "$d" -xdev)
    echo "  $p: $a_n entries, $(human "$a_s"); $d: $b_n entries, $(human "$b_s")"
    [ "$a_n" = "$b_n" ] && [ "$a_s" = "$b_s" ] || die "the copy of $p differs"
    fail_point fold-copied
  done

  phase=fold-swapping
  pgrep -U "$uid" >/dev/null && die "$user started a process during the copy:
$(ps -o pid=,cmd= -U "$uid")"
  busy=$(busy_in_home)
  [ -z "$busy" ] || die "processes started using $home during the copy:
$busy"
  ensure_parent "$retired_parent" none
  for i in "${folds[@]}"; do
    c=$sds/${sub_names[$i]}
    r=$retired_parent/$user-${sub_names[$i]}
    zfs umount "$c"
    zfs set canmount=noauto "$c"
    zfs rename "$c" "$r"
    # A manual zfs mount of it would shadow the bind; fold_rollback sets
    # the mountpoint back.
    zfs set mountpoint=none "$r"
    echo "retired $c as $r (canmount=noauto, mountpoint=none)"
  done
  # Usage is what it was before (the children are out of the subtree);
  # should zfs still refuse, the fold stands and the quota is reported.
  set_scratch_quota
  fail_point fold-retired
  zfs inherit "$folding_prop" "$sds"
  entity-storage-reconcile "$user"

  phase=fold-verifying
  for i in "${folds[@]}"; do
    p=$home/${sub_paths[$i]}
    [ "$(findmnt -n -v -o SOURCE --mountpoint "$p")" = "$sds" ] &&
      [ "$(findmnt -n -o FSROOT --mountpoint "$p")" = "/${bind_srcs[$i]}" ] ||
      die "$p is not bound from $home/scratch/${bind_srcs[$i]}"
  done
  fail_point fold-bound

  phase=finished
  restore
  echo
  echo "Folded $user: one scratch dataset $sds; the old children are in $retired_parent."
  echo "Once $user's services check out: entity-storage-migrate --finalize-fold $user"
  exit 0
fi

### Copy into the new datasets at temporary mount points.

phase=copying
ensure_parents
install -d -m 0700 "$tmp"
created=1
zfs create -o mountpoint="$tmp/home" -o refquota="$home_quota" -o "$migrating_prop=yes" "$hds"
# canmount=noauto below the home: only entity-storage-reconcile mounts
# it there, through fds (reconcile.sh header); zfs set mountpoint below
# remounts it while the user is stopped.
zfs create -o canmount=noauto -o mountpoint="$tmp/scratch" -o quota="$scratch_quota" "$sds"
zfs mount "$sds"

rs=(rsync -aHAXS --numeric-ids --one-file-system)
excludes=()
for rel in "${scratch_rels[@]}"; do excludes+=("--exclude=/$rel"); done
echo "Copying $home ..."
"${rs[@]}" "${excludes[@]}" -- "$home/" "$tmp/home/"
[ ! -d "$home/scratch" ] || "${rs[@]}" -- "$home/scratch/" "$tmp/scratch/"
# ~/.cache and co. into their bind sources (the reconciler binds them).
for i in "${!sub_paths[@]}"; do
  src=$home/${sub_paths[$i]}
  [ ! -d "$src" ] || "${rs[@]}" -- "$src/" "$tmp/scratch/${bind_srcs[$i]}/"
done
for r in "${to_scratch[@]}"; do
  "${rs[@]}" --relative -- "$home/./$r" "$tmp/scratch/"
  up=${r//[!\/]/}
  up=${up//\//../}
  ln -s -- "${up}scratch/$r" "$tmp/home/$r"
  chown -h "$user:$group" "$tmp/home/$r"
done
# The user is stopped, so nothing races here; the fd walk anyway.
open_home "$tmp/home" "$hds" || die "$tmp/home is not $hds"
ensure_intermediates "$user" "$group" || die "could not create ~/.local and below in $tmp/home"
exec 3<&-

### Swap.

phase=swapping
pgrep -U "$uid" >/dev/null && die "$user started a process during the copy:
$(ps -o pid=,cmd= -U "$uid")"
busy=$(busy_in_home)
[ -z "$busy" ] || die "processes started using $home during the copy:
$busy"
[ -z "$(mounts_below "$home")" ] || die "something was mounted below $home during the copy"

mv -T -- "$home" "$old"
swapped=1
zfs inherit mountpoint "$hds"
zfs set mountpoint="$home/scratch" "$sds"
# zfs may or may not have removed the old mount point directories.
find "$tmp" -mindepth 1 -maxdepth 1 -type d -empty -delete
rmdir -- "$tmp"
zfs inherit "$migrating_prop" "$hds"
entity-storage-reconcile "$user"

### Verify.

phase=verifying
read -r old_n old_s < <(tally "$old" -xdev)
# The bind sources are seen through the binds; skip them in ~/scratch.
prune=()
for b in "${bind_srcs[@]}"; do prune+=(-path "$home/scratch/$b" -prune -o); done
read -r new_n new_s < <(tally "$home" "${prune[@]}" -true)
# New: mount point directories that did not exist before, a symlink and
# the implied parent directories in scratch per --to-scratch path.
slack_n=$((${#sub_paths[@]} + ${#intermediates[@]} + 1))
slack_s=0
for r in "${to_scratch[@]}"; do
  up=${r//[!\/]/}
  slack_n=$((slack_n + 2 * ${#up} + 1))
  slack_s=$((slack_s + ${#up} * 3 + 8 + ${#r}))
done
echo "old: $old_n entries, $(human "$old_s"); new: $new_n entries, $(human "$new_s")"
[ "$new_n" -ge "$old_n" ] && [ "$new_n" -le $((old_n + slack_n)) ] ||
  die "entry counts differ beyond the expected mount points and symlinks"
[ "$new_s" -ge "$old_s" ] && [ "$new_s" -le $((old_s + slack_s)) ] ||
  die "sizes differ"
[ "$(stat -c %U "$home")" = "$user" ] || die "$home is not owned by $user"

### Restore.

phase=finished
restore
echo
echo "Migrated $user: $home is on $hds, scratch on $sds."
echo "The old tree is $old. Once $user's services and data check out:"
echo "  entity-storage-migrate --finalize $user"
