# nixpkgs-bump-kernel: move flake.lock's `nixpkgs-kernel` (the kernels' own
# nixpkgs, ../../security-fixes/kernel.nix) when that brings a newer point
# release of any kernel series than both it and the lock's `nixpkgs` have.
# Run at a workspace root, by the nightly bump after `nix flake update
# nixpkgs searxng` and by a patch-alarm run. Only flake.lock changes.
#
#   nixpkgs-bump-kernel [nixos-unstable-small|master]
#
# The channel's kernels are built and tested by Hydra (cached). `master` is
# for a fix the channel does not have yet: that kernel is built here.
# Last line `nixpkgs-bump-kernel: moved ...` or `... unchanged ...`; exit 1
# when it could not tell.

die() {
  echo "nixpkgs-bump-kernel: FAIL: $*" >&2
  exit 1
}
branch=${1:-nixos-unstable-small}
case "$branch" in nixos-unstable-small | master) ;; *) die "branch $branch" ;; esac
[ -f flake.lock ] || die "no flake.lock here"

rev_of() { jq -er --arg i "$1" '.nodes[.nodes.root.inputs[$i]].locked.rev' flake.lock || die "no input $1"; }
kernels() { # rev -> {"6.18": "6.18.71", ...}
  curl -fsS --max-time 60 "https://raw.githubusercontent.com/NixOS/nixpkgs/$1/pkgs/os-specific/linux/kernel/kernels-org.json" |
    jq -ec 'del(.testing) | map_values(.version | select(test("^[0-9]+(\\.[0-9]+){1,2}$"))) | select(length > 2)' ||
    die "no kernel list at $1"
}

base=$(rev_of nixpkgs)
old=$(rev_of nixpkgs-kernel)
new=$(git ls-remote https://github.com/NixOS/nixpkgs "refs/heads/$branch" | cut -f1)
[[ "$new" =~ ^[0-9a-f]{40}$ ]] || die "$branch has no tip"

have_base=$(kernels "$base")
have_old=$(kernels "$old")
have_new=$(kernels "$new")
# series where the candidate beats both; none may go backwards
newer=$(jq -nr --argjson a "$have_base" --argjson b "$have_old" --argjson n "$have_new" '
  def v: split(".") | map(tonumber);
  [$n | to_entries[] | select(($a[.key] // $b[.key]) != null)
    | select((.value | v) > (($a[.key] // "0") | v) and (.value | v) > (($b[.key] // "0") | v)) | .value] | join(" ")')
older=$(jq -nr --argjson b "$have_old" --argjson n "$have_new" '
  def v: split(".") | map(tonumber);
  [$n | to_entries[] | select($b[.key] != null and (.value | v) < ($b[.key] | v)) | .value] | join(" ")')
# a series the candidate dropped, where the pin is what keeps it newer than
# nixpkgs' own: moving would put its machines back on the older kernel
dropped=$(jq -nr --argjson a "$have_base" --argjson b "$have_old" --argjson n "$have_new" '
  def v: split(".") | map(tonumber);
  [$b | to_entries[] | select($n[.key] == null and $a[.key] != null and (.value | v) > ($a[.key] | v)) | .value] | join(" ")')

if [ -z "$newer" ]; then
  echo "nixpkgs-bump-kernel: unchanged (${old:0:8}; nothing newer on $branch ${new:0:8})"
  exit 0
fi
[ -z "$older" ] || die "$branch ${new:0:8} has older kernels than the pin: $older"
[ -z "$dropped" ] || die "$branch ${new:0:8} dropped a series the pin still supplies: $dropped (move its machines to another series)"

prefetch=$(nixpkgs-bump-nix flake prefetch --json "github:NixOS/nixpkgs/$new") || die "prefetch of $new"
jq --arg rev "$new" --argjson p "$prefetch" '
  .nodes.root.inputs["nixpkgs-kernel"] as $n
  | .nodes[$n].locked.rev = $rev
  | .nodes[$n].locked.narHash = $p.hash
  | .nodes[$n].locked.lastModified = $p.locked.lastModified' flake.lock >flake.lock.new || die "writing the lock"
mv flake.lock.new flake.lock
echo "nixpkgs-bump-kernel: moved ${old:0:8} -> ${new:0:8} ($branch): $newer"
