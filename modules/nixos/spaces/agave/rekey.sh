# agave-rekey: the age files a fleet's tenant opens, for a change of its
# age identity (./state.nix; docs/agave-roman.md, "Keys"). Plain bash, age,
# git and coreutils, so the same file runs on an instance that is not ours
# (`bash -s -- to <old> <new> < rekey.sh`, as its tenant).
#
#   check [dir]            identity on stdin: does it open everything the
#                          tenant must open? Prints what it does not, exits 1.
#                          What it cannot judge counts as "no". Only
#                          <dir>/secrets: a store elsewhere (agave-fleet's
#                          ~/clan-secrets) is not looked at.
#   to <recipient>...      re-encrypts what clan does not manage
#                          (secrets/connections, secrets/model-sources:
#                          Agave's own; secrets/devices: a fleet's own) in the
#                          fleet at $AGAVE_FLEET (~/fleet) to exactly these
#                          recipients and commits it: all files or none. The
#                          identities that open them now: $AGAVE_IDENTITIES (a
#                          list of files, by default the tenant's and its
#                          replaced ones).
#
# clan's own files (secrets/age-keys, secrets/clan-vars) are `clan vars
# fix`'s, which takes its recipients from clan.nix and keys/*.age. A secret
# only a computer opens is encrypted to that computer's key, not to the
# tenant's, and needs no change.
#
# Values pass through pipes only, never a file, never the output.
set -euo pipefail

# sidecar, computers' keys: is it encrypted to computers alone?
only_computers() {
  local want
  want=$(grep -v '^$' "$1" || true)
  [ -n "$want" ] && [ -n "$2" ] &&
    [ -z "$(grep -vxF -f <(printf '%s\n' "$2" | grep -v '^$') <<<"$want" || true)" ]
}

check() {
  local dir=${1:-${AGAVE_FLEET:-$HOME/fleet}} identity bad=0 f files links pubs m
  identity=$(cat)
  [ -f "$dir/flake.nix" ] || { echo "no fleet in $dir"; return 1; }
  [ -e "$dir/secrets" ] || [ -L "$dir/secrets" ] || return 0
  # assigned apart, `|| return`: a directory find cannot read must fail this
  # (errexit is off in a function called from a condition)
  links=$(find "$dir/secrets" -type l) || return 1
  if [ -n "$links" ]; then
    echo "links below secrets, not followed: $links"
    return 1
  fi
  files=$(find "$dir/secrets" -type f -name '*.age') || return 1
  # of computers whose own key is among the files checked; clan writes these
  # without a newline
  pubs=$(for f in "$dir"/secrets/age-keys/machines/*/pub; do
    [ ! -f "$f" ] || [ ! -f "${f%/pub}/key.age" ] || { cat "$f"; echo; }
  done)
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if age -d -i <(printf '%s\n' "$identity") "$f" >/dev/null 2>&1; then
      continue
    fi
    if [ -e "$f.recipients" ]; then
      # for computers' keys only: shared between computers
      if [[ $f == "$dir"/secrets/clan-vars/* ]] && only_computers "$f.recipients" "$pubs"; then
        continue
      fi
    elif [[ $f == "$dir"/secrets/clan-vars/per-machine/* ]]; then
      # no list of recipients: a computer's own secret, opened through that
      # computer's key, which is one of the files checked here
      m=${f#"$dir"/secrets/clan-vars/per-machine/}
      [ ! -f "$dir/secrets/age-keys/machines/${m%%/*}/key.age" ] || continue
    fi
    echo "not open to this identity: ${f#"$dir"/}"
    bad=1
  done <<<"$files"
  return "$bad"
}

to() {
  local fleet=${AGAVE_FLEET:-$HOME/fleet} f args=() ids=() i changed=()
  [ $# -gt 0 ] || { echo "to: no recipient given" >&2; return 2; }
  for i in "$@"; do
    [[ $i =~ ^age1[a-z0-9]+$ ]] || { echo "not an age recipient: $i" >&2; return 2; }
    args+=(-r "$i")
  done
  for i in ${AGAVE_IDENTITIES:-$HOME/.config/age/identities $HOME/.config/sops/age/keys.txt}; do
    [ ! -e "$i" ] || ids+=(-i "$i")
  done
  cd "$fleet"
  # all of them first, beside the old ones
  for f in secrets/connections/*.age secrets/model-sources/*.age secrets/devices/*.age; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    changed+=("$f")
    # pipefail: a file that did not decrypt never replaces the old one
    if ! age -d "${ids[@]}" "$f" | age -e "${args[@]}" >"$f.rekey"; then
      for i in "${changed[@]}"; do rm -f "$i.rekey"; done
      echo "could not re-encrypt $f; nothing changed" >&2
      return 1
    fi
  done
  [ ${#changed[@]} -gt 0 ] || return 0
  for f in "${changed[@]}"; do
    chmod 0644 "$f.rekey"
    mv -f "$f.rekey" "$f"
  done
  # outside the agent's sandbox: no hook of the repository runs here (a
  # filter its config names still does, as the tenant)
  local git=(git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c commit.gpgSign=false)
  "${git[@]}" add -- "${changed[@]}"
  "${git[@]}" commit -q -m "secrets: re-encrypted for a new age identity" -- "${changed[@]}"
  echo "re-encrypted ${#changed[@]} files"
}

cmd=${1:-}
[ $# -eq 0 ] || shift
case "$cmd" in
check | to) "$cmd" "$@" ;;
*)
  echo "usage: agave-rekey check [dir] | to <recipient>..." >&2
  exit 2
  ;;
esac
