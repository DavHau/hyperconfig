# scratch-dirs-age-out [--dry-run] [--days N] [--pressure] [dir...]: delete each
# top-level entry of the scratch directories (hyper.entityStorage.
# scratchDirs, globs, or the named dirs) once nothing in its tree was
# changed or read for N days (default $SCRATCH_MAX_AGE_DAYS). The same
# rule as ~/scratch on the ZFS hosts (./scratch-age-out.sh), for plain
# directories on any filesystem (vit's ext4): scratch is what can be
# re-created (job dirs, caches, downloaded models), never backed up.
#
# Age: newest ctime anywhere in the tree (./age-out-lib.sh) AND newest
# atime of its regular files: a model or venv that is only read (loaded
# by a job, imported by a server) counts as in use. Directory atimes are
# ignored (this job's own walk updates them). With relatime the atime
# moves at most once a day, enough for a limit in days; on a noatime
# mount only changes count. A scan that opens files (grep -r, a checksum
# run) makes everything it reads look used, and nothing can tell that
# afterwards: housekeeping runs under `read-quietly` (./default.nix), which
# leaves read times alone. This job, du and find open no file.
#
# Kept, whatever their age: an entry a process uses (cwd, root, exe, an
# open file or a mapped library inside it; read fresh before each
# delete), one with another filesystem below it, a symlink at the top.
# The first hour after boot nothing is deleted: a lingering user service
# that runs out of an idle entry (a server in ~/jobs/<x>) may not have
# started yet (the timer's catch-up run right after a boot is a no-op;
# the next day's run deletes).
#
# Each delete runs as the owner of the scratch directory (runuser), never
# follows symlinks (find -P; rm does not) and never leaves the filesystem
# (-xdev, --one-file-system). A scratch directory that is a symlink, or
# whose parent is one, is skipped. Each deletion is logged with its size
# and last use, and listed for its owner with the way to get it back:
# /var/lib/scratch-removed/<owner>.tsv.
#
# Three kinds of directory, all declared (./default.nix):
# - scratchDirs: job dirs and the like, as above.
# - caches: the same rule, their own number of days; what is in them can
#   be downloaded or built again. With --pressure (hourly) only these and
#   the engine stores are looked at, with $PRESSURE_DAYS, and only while
#   less than $PRESSURE_FREE bytes are free.
#   A Hugging Face hub (a directory named `hub`) goes model by model. Its
#   files can sit in one store all models share (hub/blobs), with links
#   from the model's own directory: a model counts as read when a file it
#   links to was, and a stored file goes once no model links to it.
# - engineStores: a container engine's store (docker, podman), whole or not
#   at all: idle like the rest, no process in it, and neither a container
#   nor a volume nor a secret (their data exists nowhere else).
#
# Files of another uid inside an entry (root's, a container's) don't keep
# it: root deletes those entries (./tree-rm.py). Two root-owned .pyc files
# had kept 75 GiB on vit for good.

days=${SCRATCH_MAX_AGE_DAYS:-15}
age_out_parse_args "$@"
age_out_load_mounts

given=
case " $* " in *" --days "*) given=$days ;; esac
pressure=0
dirs=()
for a in "${args[@]}"; do
  case $a in
    --pressure) pressure=1 ;;
    -*)
      echo "unknown option $a" >&2
      exit 2
      ;;
    *) dirs+=("$a") ;;
  esac
done

# tight: less is free than caches may leave. Asked again before each
# directory: a run that waited for another may find the disk roomy again.
tight() {
  free=$(df -B1 --output=avail "$PRESSURE_FS" | tail -n1 | tr -d ' ')
  [ "$free" -lt "$PRESSURE_FREE" ]
}
if [ "$pressure" = 1 ]; then
  tight || exit 0
  echo "$(numfmt --to=iec "$free") free on $PRESSURE_FS, under $(numfmt --to=iec "$PRESSURE_FREE"): caches unused for $PRESSURE_DAYS days go"
fi

# One run at a time (daily, hourly, the first tagging of ./ext4.sh), taken
# per directory below. Root's alone (0600): whoever may open it can hold it.
if [ "$dry_run" = 0 ]; then
  lock=/run/scratch-dirs-age-out.lock
  (umask 077 && : >>"$lock")
  exec 9<>"$lock"
fi

# kind, days, path. A directory named on the command line has the kind it is
# declared with, else scratch: only the words in the list differ.
if [ ${#dirs[@]} -gt 0 ]; then
  mapfile -t patterns < <(for d in "${dirs[@]}"; do
    jq -r --arg days "$days" --arg d "$d" '[(map(select(.path == $d and .kind == "cache")) | if . == [] then "scratch" else "cache" end), $days, $d] | @tsv' "$SCRATCH_DIRS_CONFIG"
  done)
elif [ "$pressure" = 1 ]; then
  mapfile -t patterns < <(jq -r --arg d "$PRESSURE_DAYS" '.[] | select(.kind != "scratch")
    | [.kind, ([.days, ($d | tonumber)] | min), .path] | @tsv' "$SCRATCH_DIRS_CONFIG")
else
  mapfile -t patterns < <(jq -r --arg d "$days" --arg given "$given" '.[]
    | [.kind, (if $given != "" then $given else .days // $d end), .path] | @tsv' "$SCRATCH_DIRS_CONFIG")
fi

# Boot grace: see the header.
grace=${SCRATCH_BOOT_GRACE_SEC:-3600}
up=$(cut -d. -f1 /proc/uptime)
if [ "$dry_run" = 0 ] && [ "$up" -lt "$grace" ]; then
  echo "up for ${up}s only: deleting nothing in the first ${grace}s after boot"
  exit 0
fi

# tree_read ENTRY: some regular file in ENTRY's tree was read since the
# cutoff.
tree_read() {
  [ -n "$(find "$1" -xdev -ignore_readdir_race -type f -newerat "@$cutoff" -print -quit 2>/dev/null || true)" ]
}

# last_read ENTRY: epoch of the newest file atime in ENTRY's tree.
last_read() {
  find "$1" -xdev -ignore_readdir_race -type f -printf '%A@\n' 2>/dev/null |
    awk '{ t = int($1) } t > m { m = t } END { print m + 0 }' || true
}

# in_use: every path some process has as cwd, root or executable, open or
# mapped (a venv's libraries), in its command line or as its virtualenv, one
# per line. Fails when it could not look at all of them. Processes end during
# the scan: without BEGINFILE and ENDFILE awk stops at the first such file
# and leaves out all the others.
in_use() {
  local p cmdlines=() skip='BEGINFILE { if (ERRNO) nextfile } ENDFILE { }'
  find /proc -mindepth 2 -maxdepth 2 \( -name cwd -o -name root -o -name exe \) -printf '%l\n' 2>/dev/null || true
  find /proc -mindepth 3 -maxdepth 3 -path '/proc/[0-9]*/fd/*' -printf '%l\n' 2>/dev/null || true
  # A path may hold blanks: everything from the sixth field on.
  awk "$skip"' match($0, /\//) && $6 ~ /^\// { print substr($0, RSTART) }' /proc/[0-9]*/maps 2>/dev/null || return 1
  # A Python program holds none of its own files open (uvx runs out of
  # ~/.cache/uv/archive-v0). Not this script's own command line: it may be
  # called with directories.
  for p in /proc/[0-9]*; do
    [ "$p" = "/proc/$$" ] || [ "$p" = "/proc/$BASHPID" ] || cmdlines+=("$p/cmdline")
  done
  awk 'BEGIN { RS = "\0" } '"$skip"' /^\// { print }' "${cmdlines[@]}" 2>/dev/null || return 1
  awk 'BEGIN { RS = "\0" } '"$skip"' sub(/^VIRTUAL_ENV=/, "") { print }' /proc/[0-9]*/environ 2>/dev/null || return 1
}

# used CANONICAL_PATH: some process uses it or something in it, or nobody
# knows. A directory gets a fresh scan (0.3 s on vit). A plain file is looked
# up in one up to a minute old: who has it open keeps it after the delete,
# and a directory of 29000 small files would take hours.
declare -A busy=()
scanned=-60
used() {
  local t paths
  # The list has one path per line.
  case $1 in *$'\n'*) return 0 ;; esac
  # SECONDS follows the wall clock, which may be set back.
  if [ -d "$1" ] || [ "$SECONDS" -lt "$scanned" ] || [ $((SECONDS - scanned)) -ge 60 ]; then
    paths=$(in_use) || return 0
    busy=()
    while IFS= read -r t; do
      [ -z "$t" ] || busy[$t]=1
    done < <(printf '%s\n' "$paths") # no <<<: that needs room in /tmp
    # Never empty: this shell itself.
    [ ${#busy[@]} -gt 0 ] || return 0
    scanned=$SECONDS
  fi
  [ -z "${busy[$1]:-}" ] || return 0
  [ -d "$1" ] || return 1
  for t in "${!busy[@]}"; do
    case $t in "$1"/*) return 0 ;; esac
  done
  return 1
}

# hub_targets HUB ENTRY...: the stored files (HUB/blobs/...) the models
# link to, one per line. Fails when it could not read all of it.
hub_targets() {
  local hub=$1
  shift
  [ $# -gt 0 ] || return 0
  find "$@" -xdev -type l -print0 2>/dev/null | xargs -0 -r realpath -mz -- |
    awk -v p="$hub/blobs/" 'BEGIN { RS = "\0" } index($0, p) == 1'
}

# hub_use HUB ENTRY: epoch of the last read or change of the stored files.
hub_use() {
  hub_targets "$1" "$2" | xargs -d '\n' -r stat -c '%X %Z' -- 2>/dev/null |
    awk '{ if ($1 > m) m = $1; if ($2 > m) m = $2 } END { print m + 0 }' || true
}

# hub_used_now HUB ENTRY: a process has one of them open or mapped.
hub_used_now() {
  local n paths
  paths=$(in_use) || return 0
  n=$(awk 'NR == FNR { t[$0]; next } $0 in t { n++ } END { print n + 0 }' \
    <(hub_targets "$1" "$2" || true) <(printf '%s\n' "$paths"))
  [ "$n" -gt 0 ]
}

# way_back KIND ENTRY: how its owner gets it again.
way_back() {
  local n=${2##*/} rev type=
  case $n in
    models--* | datasets--* | spaces--*)
      rev=$(find "$2/snapshots" -mindepth 1 -maxdepth 1 -type d -printf '%f ' 2>/dev/null || true)
      [ "${n%%--*}" = models ] || type=" --repo-type ${n%%s--*}"
      n=${n#*--}
      echo "hf download ${n//--//}$type (had revision ${rev:-?})"
      ;;
    *)
      if [ "$1" = scratch ]; then
        echo "no copy here: run the job again"
      else
        echo "downloaded or built again at the next use"
      fi
      ;;
  esac
}

# note_removed OWNER ENTRY SIZE LAST_USE WAY: one file per owner, root's, that
# only they can read (names of one agent's jobs are not another's business)
# and not write, the newest 2000 lines. Never ends the run (a full disk).
removed=${SCRATCH_REMOVED_DIR:-/var/lib/scratch-removed}
note_removed() {
  local f=$removed/$1.tsv
  (
    umask 077
    mkdir -p "$removed" && chmod 0711 "$removed" &&
      { [ -s "$f" ] || printf 'removed\tpath\tsize\tlast use\thow to get it back\n' >"$f"; } &&
      printf '%s\t%q\t%s\t%s\t%s\n' "$(date +%FT%T%z)" "$2" "$(numfmt --to=iec "$3")" "$4" "${5//[[:cntrl:]]/ }" >>"$f" &&
      { [ "$(wc -l <"$f")" -le 2200 ] || { { head -n1 "$f" && tail -n 2000 "$f"; } >"$f.new" && mv "$f.new" "$f"; }; } &&
      setfacl -m "u:$1:r" "$f"
  ) || echo "could not write $f"
}

# engine_kept DIR: says why the store stays; fails when nothing keeps it.
engine_kept() {
  local what
  # docker: containers/, volumes/; podman the same below storage/, with
  # <driver>-containers/. Relative: podman's store is itself a containers/.
  what=$(cd "$1" && find . -mindepth 2 -maxdepth 3 -type d \( -path './containers/*' -o -path './volumes/*' \
    -o -path './storage/*-containers/*' -o -path './storage/volumes/*' \) -print -quit 2>/dev/null || true)
  [ -n "$what" ] || what=$(cd "$1" && find . -mindepth 2 -maxdepth 4 -type f -name secretsdata.json -print -quit 2>/dev/null || true)
  if [ -n "$what" ]; then
    echo "KEPT (a container, volume or secret, data that is nowhere else): $(printf '%q' "$1")"
  elif used "$1"; then
    echo "KEPT (a process uses it): $(printf '%q' "$1")"
  else
    return 1
  fi
}

# engine_store DIR OWNER: see the header. Everything in it or nothing.
engine_store() {
  local dir=$1 owner=$2 name when
  name=$(printf '%q' "$dir")
  [ -n "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit)" ] || return 0
  if has_mount_below "$dir" || tree_fresh "$dir" || tree_read "$dir"; then
    return 0
  fi
  ! engine_kept "$dir" || return 0
  tree_age "$dir"
  when=$(date -d "@$(last_read "$dir")" +%F)
  if [ "$dry_run" = 1 ]; then
    echo "WOULD DELETE $name size=$(numfmt --to=iec "${size:-0}") last-use=$when owner=$owner"
  elif engine_kept "$dir"; then
    return 0 # started during the walks above
  elif tree-rm "$dir" "$(id -u "$owner")"; then
    echo "deleted $name size=$(numfmt --to=iec "${size:-0}") last-use=$when"
    note_removed "$owner" "$dir" "${size:-0}" "$when" "container images: pull or build them again"
  else
    echo "ERROR deleting $name"
    failed=1
  fi
}

# A directory declared by its plain path (~/scratch/tmp, where TMPDIR
# points) stays, also empty: only its entries age, on their own.
declare -A stays=()
while IFS= read -r p; do stays[$p]=1; done < <(jq -r '.[].path | select(test("[*?]") | not)' "$SCRATCH_DIRS_CONFIG")

failed=0
for line in "${patterns[@]}"; do
  IFS=$'\t' read -r kind days pattern <<<"$line"
  cutoff=$((now - days * 86400))
  for dir in $pattern; do
    # An unmatched glob stays literal: no such directory, nothing to do.
    [ -d "$dir" ] || continue
    # A glob expands names users chose (/home/u/omd2-*): any symlink on
    # the way, and the deletes would run as whoever owns its target.
    real=$(realpath -e -- "$dir" 2>/dev/null) || continue
    if [ -L "$dir" ] || [ "$real" != "$dir" ]; then
      echo "SKIPPED $(printf '%q' "$dir"): a symlink on the path"
      continue
    fi
    owner=$(stat -c %U -- "$dir") || continue
    # Below a home only its user's own dirs: the user can swap any
    # component after these checks, so the deletes must run as them.
    case $dir in
      /home/*/*)
        u=${dir#/home/}
        u=${u%%/*}
        if [ "$owner" != "$u" ]; then
          echo "SKIPPED $(printf '%q' "$dir"): owned by $owner, not $u"
          continue
        fi
        ;;
    esac
    # Deletes run as the owner: a component swapped for a symlink after
    # the check above then leads only where the owner may delete anyway.
    # As root only in a dir only root can rearrange (it and every parent
    # root's, not group- or world-writable: /var/lib/<service>).
    if [ "$owner" = root ]; then
      p=$dir safe=1
      while :; do
        [ "$(stat -c '%U' -- "$p")" = root ] && [ $((0$(stat -c '%a' -- "$p") & 022)) = 0 ] || safe=0
        [ "$p" != / ] || break
        p=$(dirname -- "$p")
      done
      if [ "$safe" = 0 ]; then
        echo "SKIPPED $(printf '%q' "$dir"): root's, below a dir others can write"
        continue
      fi
    fi
    # Let a waiting run (--pressure) in between two directories.
    if [ "$dry_run" = 0 ]; then
      flock -u 9
      sleep 0.1
      flock 9
      age_out_load_mounts
    fi
    [ "$pressure" = 0 ] || tight || break 2
    if [ "$kind" = engine ]; then
      engine_store "$dir" "$owner"
      continue
    fi
    hub=
    [ "${dir##*/}" != hub ] || hub=$real
    dev=$(stat -c %d -- "$dir") || continue
    kept=0 deleted=0 freed=0
    while IFS= read -r -d '' entry; do
      edev=$(stat -c %d -- "$entry" 2>/dev/null) || continue
      if [ "$edev" != "$dev" ] || has_mount_below "$entry"; then
        echo "KEPT (another filesystem below): $(printf '%q' "$entry")"
        kept=$((kept + 1))
        continue
      fi
      if [ -L "$entry" ] || [ -n "${stays[$entry]:-}" ] || tree_fresh "$entry" || tree_read "$entry"; then
        kept=$((kept + 1))
        continue
      fi
      tree_age "$entry"
      if [ -z "${newest:-}" ] || [ "$newest" -ge "$cutoff" ]; then
        kept=$((kept + 1))
        continue
      fi
      read_at=$(last_read "$entry")
      [ "${read_at:-0}" -le "$newest" ] || newest=$read_at
      [ "$newest" -lt "$cutoff" ] || {
        kept=$((kept + 1))
        continue
      }
      # The models' shared store is no entry of its own (below), nor are
      # the locks a download holds.
      if [ -n "$hub" ]; then
        case ${entry##*/} in blobs | .locks) continue ;; esac
        stored=$(hub_use "$hub" "$entry")
        [ "${stored:-0}" -le "$newest" ] || newest=$stored
        if [ "$newest" -ge "$cutoff" ] || hub_used_now "$hub" "$entry"; then
          kept=$((kept + 1))
          continue
        fi
      fi
      # ~/.cache/huggingface also holds the login: its bulk (hub, xet,
      # datasets) is listed by itself.
      if [ "${entry##*/}" = huggingface ] && [ -e "$entry/token" ]; then
        kept=$((kept + 1))
        continue
      fi
      name=$(printf '%q' "$entry")
      when=$(date -d "@$newest" +%F)
      back=$(way_back "$kind" "$entry")
      if used "$real/${entry##*/}"; then
        echo "KEPT (a process uses it): $name last-use=$when"
        kept=$((kept + 1))
        continue
      fi
      if [ "$dry_run" = 1 ]; then
        echo "WOULD DELETE $name size=$(numfmt --to=iec "${size:-0}") last-use=$when owner=$owner"
      elif runuser -u "$owner" -- rm -rf --one-file-system -- "$entry" 2>/dev/null ||
        # Read-only dirs inside (module caches, store copies): writable
        # for the owner, then again. chmod -R skips symlinks.
        { runuser -u "$owner" -- chmod -R u+rwx -- "$entry" 2>/dev/null &&
          runuser -u "$owner" -- rm -rf --one-file-system -- "$entry" 2>/dev/null; } ||
        tree-rm "$real" "$(id -u "$owner")" "${entry##*/}"; then
        echo "deleted $name size=$(numfmt --to=iec "${size:-0}") last-use=$when"
        note_removed "$owner" "$entry" "${size:-0}" "$when" "$back"
      else
        echo "ERROR deleting $name (last-use=$when)"
        failed=1
        continue
      fi
      deleted=$((deleted + 1))
      freed=$((freed + ${size:-0}))
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0)
    # Stored files no model links to any more: a model removed above (or by
    # its owner). Skipped when the links could not all be read.
    if [ -n "$hub" ] && [ -d "$hub/blobs" ] && [ ! -L "$hub/blobs" ]; then
      models=()
      for m in "$hub"/*--*; do [ ! -d "$m" ] || models+=("$m"); done
      tmp=$(mktemp -d)
      # The second is never empty: this shell itself.
      if hub_targets "$hub" "${models[@]}" >"$tmp/keep" && in_use >>"$tmp/keep"; then
        # Only the files themselves (<2 hex>/<64 hex>). The library's own
        # notes next to them are old, too, and must stay: without the marker
        # it never uses the store again, without a file's .refs it never
        # cleans that file up.
        find "$hub/blobs" -xdev -ignore_readdir_race -regextype posix-extended \
          -regex '.*/blobs/[0-9a-f]{2}/[0-9a-f]{64}' -type f ! -newerct "@$cutoff" ! -newerat "@$cutoff" \
          -user "$owner" -printf '%b %p\n' >"$tmp/idle" 2>/dev/null || true
        gone=0 bytes=0
        while read -r blocks t; do
          if [ "$dry_run" = 0 ]; then
            rc=0
            # Under the library's lock for this file; it notes a new link in
            # .refs before it makes it. 75: linked meanwhile, or being linked.
            # shellcheck disable=SC2016
            runuser -u "$owner" -- flock -n -E 75 "$t.lock" "$BASH" -c '
              [ -z "$(find "$1.refs" -newerct "@$2" 2>/dev/null)" ] || exit 75
              rm -f -- "$1" "$1.refs"' _ "$t" "$cutoff" || rc=$?
            [ "$rc" != 75 ] || continue
            [ "$rc" = 0 ] || {
              failed=1
              continue
            }
          fi
          gone=$((gone + 1)) bytes=$((bytes + blocks * 512))
        done < <(awk 'NR == FNR { k[$0]; next } { p = $0; sub(/^[0-9]+ /, "", p) } !(p in k)' "$tmp/keep" "$tmp/idle")
        if [ "$gone" -gt 0 ]; then
          deleted=$((deleted + gone)) freed=$((freed + bytes))
          verb=deleted
          [ "$dry_run" = 0 ] || verb="WOULD DELETE"
          echo "$verb $gone stored files no model links to: $(printf '%q' "$hub/blobs") size=$(numfmt --to=iec "$bytes")"
          [ "$dry_run" = 1 ] || note_removed "$owner" "$hub/blobs" "$bytes" "before $(date -d "@$cutoff" +%F)" "$gone files of removed models, listed by themselves"
        fi
      else
        echo "$(printf '%q' "$hub"): could not read every link or process, stored files left alone"
      fi
      rm -rf "$tmp"
    fi
    [ $((deleted + kept)) -gt 0 ] || continue
    verb=deleted
    [ "$dry_run" = 0 ] || verb="would delete"
    echo "$(printf '%q' "$dir"): $verb $deleted entries ($(numfmt --to=iec "$freed")), kept $kept"
  done
done
exit "$failed"
