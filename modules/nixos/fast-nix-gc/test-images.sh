# nix-test-images-clean (./default.nix, every 10 min): deletes the disk
# images of finished VM tests from the store.
#
# A test with virtualisation.useBootLoader builds its whole system into a
# nixos-disk-image (0.5-5 GB on disk each; som 2026-12-28: nine within 4 h,
# 20 GB). Nothing holds it once the test is over, but the free-space GC
# spares what is younger than 3 h, the daily one than a day. While a build
# uses it, its nix-daemon worker holds a temp root; not so for a build that
# another machine sends here, until its VM runs. So none goes before it and
# its test are an hour old ($1, seconds; ctime: nix sets the mtime to 1970).
# (`nixos-disk-image` is the default name of nixpkgs' make-disk-image, and
# that of ../spaces/test-daemon.nix' images: an
# image built on purpose without a root goes as well.)
# The test's driver and VM scripts refer to the image: they go along
# (--also-referrers), or nix would call the image alive.
#
# Roots are looked up first, although nix checks them again itself: each
# delete reads all of /nix/store/.links (som: 2.5 million files), also when
# it then deletes nothing.
#
# Looking up roots and deleting both drop the links in gcroots/auto that lead
# nowhere on this host, which is how containers' links look: like a GC, only
# after ../guest-gcroots has read them (WITH_GUEST_ROOTS, ./default.nix).
#
# Never beside a GC of ours, nor waiting for one: the next run is soon.
lock=/run/fast-nix-gc/lock
exec 9>>"$lock"
flock -n 9 || exit 0
# nor behind another process on nix's own lock: ours would keep the
# free-space GC from running meanwhile
gc_lock=/nix/var/nix/gc.lock
gc_lock_free() { [ ! -e "$gc_lock" ] || flock -n "$gc_lock" true; }
gc_lock_free || exit 0
# Nearly full, with-guest-gcroots goes on without the containers' links, and
# the free-space GC spares nothing recent: these images are its job then.
nearly_full() {
  local avail
  avail=$(df -B1 --output=avail /nix/store | tail -n1 | tr -d ' ')
  ((avail < ${FLOOR:-0}))
}
if nearly_full; then exit 0; fi

shopt -s nullglob
min_age=${1:-3600}
valid=()
for p in /nix/store/*-nixos-disk-image; do
  # not one being built: that is no valid path yet
  if nix-store --check-validity "$p" 2>/dev/null; then valid+=("$p"); fi
done
[ "${#valid[@]}" -gt 0 ] || exit 0

# old enough, with everything that refers to it (a changed test script makes
# a new driver on the same image)
is_old() { # IMAGE; sets $users
  local newest
  mapfile -t users < <(nix-store --query --referrers-closure "$1")
  [ "${#users[@]}" -gt 0 ] || return 1
  newest=$(stat -c %Z -- "${users[@]}" | sort -n | tail -n1) || return 1
  ((EPOCHSECONDS - newest >= min_age))
}
old=()
for p in "${valid[@]}"; do
  if is_old "$p"; then old+=("$p"); fi
done
[ "${#old[@]}" -gt 0 ] || exit 0

if [ -n "${WITH_GUEST_ROOTS:-}" ]; then "$WITH_GUEST_ROOTS" true || exit 0; fi
if nearly_full; then exit 0; fi
roots=$(nix-store --gc --print-roots | sed 's/.* -> //' | sort -u)
[ -n "$roots" ] || exit 0
images=()
for p in "${old[@]}"; do
  # again: the containers' links may have taken minutes
  is_old "$p" || continue
  if ! printf '%s\n' "${users[@]}" | grep -xFf <(printf '%s\n' "$roots") >/dev/null; then images+=("$p"); fi
done
[ "${#images[@]}" -gt 0 ] || exit 0
gc_lock_free || exit 0
nix --extra-experimental-features nix-command store delete --skip-alive --also-referrers "${images[@]}"
for p in "${images[@]}"; do
  [ -e "$p" ] || echo "deleted $p"
done
