# plain-growth GLOB...: what each directory holds on its own filesystem, from
# 1 GB up, what is left of the root filesystem and what the directories don't
# explain (mostly the Nix store, whose walk would take too long). Not one
# below another: it would count twice.
set -euo pipefail
shopt -s nullglob
echo "# TYPE plain_dir_used_bytes gauge"
echo "# TYPE plain_fs_avail_bytes gauge"
root=$(stat -c %d /)
sum=0
for pattern in "$@"; do
  for dir in $pattern; do
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ "$(stat -c %d -- "$dir")" = "$root" ] || continue
    # Files that vanish meanwhile make du fail, its figure still stands.
    n=$({ du -xs -B1 -- "$dir" 2>/dev/null || true; } | cut -f1)
    [[ $n =~ ^[0-9]+$ ]] || continue
    sum=$((sum + n))
    ((n >= 1000000000)) || continue
    name=${dir//[^A-Za-z0-9_.\/-]/_}
    echo "plain_dir_used_bytes{dir=\"$name\"} $n"
  done
done
read -r used avail < <(df -B1 --output=used,avail / | tail -n1)
rest=$((used - sum))
echo "plain_dir_used_bytes{dir=\"the rest (mostly /nix)\"} $((rest > 0 ? rest : 0))"
echo "plain_fs_avail_bytes $avail"
