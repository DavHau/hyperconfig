usage() {
  echo "usage: clan-unlock <machine> [<host|ip> [port]]" >&2
  echo "  pipes <machine>'s disk passphrase from clan vars into its initrd's unlock" >&2
  echo "  without a host: its fixed link-local address, via the machine next to it" >&2
  exit 2
}

machine=${1:-}
[ -n "$machine" ] || usage
[[ $machine =~ ^[a-zA-Z0-9_-]+$ ]] || usage
port=${3:-2222}

# The checkout it runs in (devshell, infra-space's ~/hyperconfig), else Dave's.
if [ -z "${CLAN_FLAKE:-}" ] && top=$(git rev-parse --show-toplevel 2>/dev/null) && [ -e "$top/tools/clan-unlock" ]; then
  CLAN_FLAKE=$top
fi
flake=${CLAN_FLAKE:-/home/grmpf/synced/projects/hyperconfig}

# Where the initrd is and which passphrase it wants, from the machine's
# hyper.unlockTarget (modules/nixos/unlock-target.nix), evaluated now: the
# jump host's clan-managed host key under its yggdrasil address, the
# initrd's where clan holds it (modules/nixos/initrd-ssh.nix).
# shellcheck disable=SC2016 # nix's ${}, not the shell's
target=$(nix eval --json "$flake#nixosConfigurations" --apply "cs: let
  m = \"$machine\";
  t = cs.\${m}.config.hyper.unlockTarget;
  defined = cs ? \${m} && cs.\${m}.options ? hyper && cs.\${m}.options.hyper ? unlockTarget
    && cs.\${m}.options.hyper.unlockTarget.address.isDefined;
  via = cs.\${t.via}.config;
  gens = cs.\${m}.config.clan.core.vars.generators;
  viaGens = via.clan.core.vars.generators;
in if !defined then null else {
  jump = viaGens.yggdrasil.files.address.value;
  jumpKey = viaGens.openssh.files.\"ssh.id_ed25519.pub\".value;
  dest = \"\${t.address}%\${via.hyper.unlockTarget.lanInterface}\";
  var = t.passphraseVar;
  initrdKey = if gens ? initrd-ssh then gens.initrd-ssh.files.\"ssh_host_ed25519_key.pub\".value else null;
}") || {
  echo "clan-unlock: cannot evaluate $machine in $flake" >&2
  exit 1
}
if [ "$target" = null ]; then
  echo "clan-unlock: $machine has no hyper.unlockTarget" >&2
  exit 1
fi
field() { jq -r ".$1 // empty" <<<"$target"; }
jump=$(field jump)
var=$(field var)

pinned=$(mktemp)
trap 'rm -f "$pinned"' EXIT
echo "$jump $(field jumpKey)" >"$pinned"
initrd_key=$(field initrdKey)
[ -z "$initrd_key" ] || echo "$machine-initrd $initrd_key" >>"$pinned"

# Pinned keys first (read-only), then where first-use keys get recorded.
known="${XDG_STATE_HOME:-$HOME/.local/state}/clan-unlock.known_hosts $pinned"
jumpssh=(ssh -o ConnectTimeout=10 -o UserKnownHostsFile="$pinned" -o StrictHostKeyChecking=yes)
if [ -n "${2:-}" ]; then
  proxy=()
  dest=$2
else
  proxy=(-o "ProxyCommand=${jumpssh[*]} -W [%h]:%p root@$jump")
  dest=$(field dest)
fi

# Which of the initrd's sshd and the booted system's answers, each probe
# bounded: a booted machine's firewall drops the initrd port silently, and a
# plain connect to it would hang for minutes. Run on the jump host when
# there is one (the link-local address is only reachable from its link).
# root's login shell may be fish, hence the explicit bash.
# shellcheck disable=SC2016 # expands in that bash, not here
probe='for p in "$1" 22; do
  if timeout 5 bash -c "exec 3<>/dev/tcp/$0/$p" 2>/dev/null; then echo "$p"; exit; fi
done
echo none'
if [ ${#proxy[@]} -eq 0 ]; then
  state=$(bash -c "$probe" "$dest" "$port")
else
  state=$("${jumpssh[@]}" "root@$jump" "bash -c '$probe' '$dest' '$port'") || {
    echo "clan-unlock: cannot reach $jump to get to $machine" >&2
    exit 1
  }
fi
case "$state" in
  "$port") ;;
  22)
    echo "clan-unlock: $machine is already booted (its ssh answers, the initrd's does not)" >&2
    exit 1
    ;;
  *)
    echo "clan-unlock: nothing answers at $dest: $machine is off, or its initrd has no network" >&2
    exit 1
    ;;
esac

# The system's clan first: in infra-space it is the wrapper that points clan
# at the age store (modules/nixos/infra-space/guest.nix); the bundled one
# (or a devshell's) lacks CLAN_AGE_STORE_DIR there.
clan=/run/current-system/sw/bin/clan
[ -x "$clan" ] || clan=clan
passphrase=$("$clan" vars get --flake "$flake" "$machine" "$var")
if [ -z "$passphrase" ]; then
  echo "clan-unlock: no $var for $machine" >&2
  exit 1
fi

# The initrd sshd has its own host key; HostKeyAlias keeps one entry per
# machine whichever address reached it.
printf '%s' "$passphrase" | ssh \
  "${proxy[@]}" \
  -p "$port" \
  -o ConnectTimeout=10 \
  -o HostKeyAlias="$machine-initrd" \
  -o StrictHostKeyChecking=accept-new \
  -o UserKnownHostsFile="$known" \
  "root@$dest" \
  unlock
