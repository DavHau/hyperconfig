# comma's picker for agents (no tty, so no fzy). Called as
# `pick <command>`; reads the candidates on stdin (`<attr>.<output>`, in
# nix-locate's order) and prints one: test-only and bootstrap packages
# last, then the attribute named like the command, then one starting with
# it, then a top-level one before a nested one, then the shortest (the
# first on a tie). The choice and how to pick another go to stderr.
cmd=${1:-}
mapfile -t cands
best=
bestkey=
for c in "${cands[@]}"; do
  [ -n "$c" ] || continue
  attr=${c%.*}
  case $c in
    tests.* | *.tests.* | *bootstrap*) junk=1 ;;
    *) junk=0 ;;
  esac
  if [ -n "$cmd" ] && [ "$attr" = "$cmd" ]; then
    name=0
  elif [ -n "$cmd" ] && [ "${attr#"$cmd"}" != "$attr" ]; then
    name=1
  else
    name=2
  fi
  case $attr in
    *.*) nested=1 ;;
    *) nested=0 ;;
  esac
  key=$(printf '%d%d%d%04d' "$junk" "$name" "$nested" "${#attr}")
  if [ -z "$best" ] || [[ $key < $bestkey ]]; then
    best=$c
    bestkey=$key
  fi
done
[ -n "$best" ] || exit 1
if [ "${#cands[@]}" -gt 1 ]; then
  echo ", picked ${best%.*} of ${#cands[@]} packages; list them with \`, -p <cmd>\`, run another with \`nix shell nixpkgs#<attr> -c <cmd>\`" >&2
fi
printf '%s\n' "$best"
