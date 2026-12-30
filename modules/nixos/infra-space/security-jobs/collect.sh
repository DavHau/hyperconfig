# sec-collect: read-only collectors of the security nights (../security-jobs.nix),
# a plain helper the infra agent runs itself. Nothing on a machine is changed
# (ssh commands are read-only listings). Run at a hyperconfig checkout's root
# (evaluation uses it).
#
#   sec-collect inventory DIR [MACHINE...]   packages + vulnix per machine
#                                            (no MACHINE: also the hosts the spaces
#                                            operate, by `patch-watch packages`)
#   sec-collect exposure DIR [MACHINE...]    listeners, nft, declared firewall
#   sec-collect snapshot DIR [MACHINE...]    tripwire state (current system,
#                                            authorized keys, nft hashes)
#
# MACHINE defaults to @machines@.
#
# inventory: the system a machine RUNS (/run/current-system), listed over
# ssh, first for all machines and the spaces' hosts; then the checkout's
# toplevel (eval) for a machine that is offline. The closure's names and
# versions (`pname<TAB>version`, from the store path names) go to <m>.pkgs,
# the system to <m>.system, `live` or `main-offline` to <m>.from. Last,
# `vulnix -j -C <system>` (NVD data cached in ~/.cache/vulnix) to
# <m>.vulnix.json; for a live system not in som's store it scans the
# checkout's toplevel, marked `vulnix-from=main`. An evaluation or a scan
# gets 10 minutes. What is missing has a FAIL line and no file.
#
# exposure: per machine `ss -tulpnH` (live listeners), `nft -s list
# ruleset` (or iptables-save), and the declared side by eval:
# networking.firewall.{enable,allowedTCPPorts,allowedUDPPorts,
# allowedTCPPortRanges,interfaces,trustedInterfaces}, openssh settings.

# writeShellApplication sets -e; failures here are handled one by one.
set +e -uo pipefail

machines=(@machines@)
NIX=${NIX:-nixpkgs-bump-nix}
command -v "$NIX" >/dev/null || NIX=nix
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

die() {
  echo "sec-collect: $*" >&2
  exit 2
}
[ $# -ge 2 ] || die "usage: sec-collect inventory|exposure|snapshot DIR [MACHINE...]"
cmd=$1
out=$2
shift 2
all=1
[ $# -gt 0 ] && machines=("$@") && all=
[ -f flake.nix ] || die "run it at a hyperconfig checkout's root"
mkdir -p -- "$out" || die "mkdir $out failed"

on() { timeout 120 ssh "${ssh_opts[@]}" "$1.d" "$2"; }
reachable() { timeout 20 ssh "${ssh_opts[@]}" "$1.d" true 2>/dev/null; }

# store path names -> pname<TAB>version, the version from the first -<digit>
# on, as nix splits a name; where the last -<digit> differs, that split too
# (font-5-free-1.2). Only the last one made glibc-2.44-94 a package
# "glibc-2.44", which no advisory names (CVE-2026-136270, missed 2026-12-08).
names() {
  sed -E 's|^/nix/store/[a-z0-9]{32}-||' | grep -Ev '\.(drv|patch|sh|tar\..*|zip)$|-(source|doc|man|dev|info|completions)$' |
    sed -nE 'h; s/^(.+)-([0-9].*)$/\1\t\2/p; g; s/-([0-9])/\t\1/p' | sort -u
}

eval_limit=600
eval_attr() {
  timeout "$eval_limit" "$NIX" eval --raw ".#nixosConfigurations.$1.config.system.build.toplevel$2" 2>/dev/null
}

# Three passes, the ones that need no evaluation first: on a busy som an
# eval waits long for a nix slot (2026-12-28: amy, offline and first in the
# list, kept every live machine's list back for the whole 10 minutes).
inventory_live() {
  local m=$1 sys=
  rm -f -- "$out/$m".{system,pkgs,from,vulnix.json,vulnix.err}
  if ! reachable "$m"; then
    echo "$m: offline, its list follows from main's evaluation"
    return
  fi
  sys=$(on "$m" 'readlink /run/current-system')
  # pipefail: a listing that broke off is no list
  if [ -z "$sys" ] || ! on "$m" "nix-store -qR $sys" | names >"$out/$m.pkgs" || [ ! -s "$out/$m.pkgs" ]; then
    rm -f -- "$out/$m.pkgs"
    echo "$m: FAIL reachable, but listing its system failed: main's evaluation follows instead"
    return
  fi
  echo "$sys" >"$out/$m.system"
  echo live >"$out/$m.from"
  echo "$m: live $(wc -l <"$out/$m.pkgs") packages"
}

inventory_offline() {
  local m=$1 sys
  [ ! -e "$out/$m.pkgs" ] || return 0
  sys=$(eval_attr "$m" .outPath) || {
    echo "$m: FAIL no live system and no eval within $eval_limit s"
    return
  }
  echo "$sys" >"$out/$m.system"
  echo main-offline >"$out/$m.from"
  if ! nix-store -qR "$sys" 2>/dev/null | names >"$out/$m.pkgs" || [ ! -s "$out/$m.pkgs" ]; then
    rm -f -- "$out/$m.pkgs"
    echo "$m: FAIL offline, and main's system for it is not in this store: no list"
    return
  fi
  echo "$m: main-offline $(wc -l <"$out/$m.pkgs") packages"
}

inventory_vulnix() {
  local m=$1 sys from main
  [ -e "$out/$m.system" ] || return 0
  sys=$(cat "$out/$m.system")
  from=$(cat "$out/$m.from")
  if "$NIX" path-info "$sys" >/dev/null 2>&1; then
    timeout "$eval_limit" vulnix -j -C "$sys" >"$out/$m.vulnix.json" 2>"$out/$m.vulnix.err"
  elif main=$(eval_attr "$m" .drvPath); then
    # live system not in this store: main's toplevel derivation instead
    # (close, not exact: say so)
    from="$from,vulnix-from=main"
    timeout "$eval_limit" vulnix -j "$main" >"$out/$m.vulnix.json" 2>"$out/$m.vulnix.err"
  else
    echo "$m: FAIL vulnix: no eval within $eval_limit s"
    return
  fi
  # not by its exit code: 2 means it found something
  if ! jq -e 'type == "array"' "$out/$m.vulnix.json" >/dev/null 2>&1; then
    rm -f -- "$out/$m.vulnix.json"
    echo "$m: FAIL vulnix: no answer ($eval_limit s at most), see $m.vulnix.err"
    return
  fi
  echo "$m: $from $(jq length "$out/$m.vulnix.json") vulnix entries"
}

declared() {
  timeout "$eval_limit" "$NIX" eval --json ".#nixosConfigurations.$1.config" --apply 'c: {
    firewall = { inherit (c.networking.firewall) enable allowedTCPPorts allowedUDPPorts allowedTCPPortRanges allowedUDPPortRanges trustedInterfaces; interfaces = builtins.mapAttrs (_: i: { inherit (i) allowedTCPPorts allowedUDPPorts; }) c.networking.firewall.interfaces; };
    nftables = c.networking.nftables.enable;
    openssh = { inherit (c.services.openssh) enable ports openFirewall; settings = { inherit (c.services.openssh.settings) PasswordAuthentication PermitRootLogin KbdInteractiveAuthentication; }; };
  }' 2>"$out/$1.declared.err"
}

exposure() {
  local m=$1
  if ! reachable "$m"; then
    echo "$m: offline"
    return
  fi
  on "$m" 'ss -tulpnH' >"$out/$m.ss" 2>&1
  on "$m" 'nft -s list ruleset 2>/dev/null || iptables-save' >"$out/$m.nft" 2>&1
  echo "$m: $(wc -l <"$out/$m.ss") listeners, $(wc -l <"$out/$m.nft") ruleset lines"
}

snapshot() {
  local m=$1
  if ! reachable "$m"; then
    echo "$m offline" >>"$out/snapshot"
    return
  fi
  {
    echo "$m system $(on "$m" 'readlink /run/current-system')"
    echo "$m keys $(on "$m" 'cat /etc/ssh/authorized_keys.d/* /root/.ssh/authorized_keys 2>/dev/null | sha256sum' | cut -c1-16)"
    echo "$m nft $(on "$m" 'nft -s list ruleset 2>/dev/null | sha256sum' | cut -c1-16)"
  } >>"$out/snapshot"
}

case "$cmd" in
  inventory)
    for m in "${machines[@]}"; do inventory_live "$m"; done
    # the other clans' hosts we operate: names and versions, no vulnix
    [ -z "$all" ] || patch-watch packages "$out" || echo "patch-watch packages: FAIL, some hosts are missing above"
    echo "live lists done; evaluations and vulnix follow (slow on a busy som)"
    for m in "${machines[@]}"; do inventory_offline "$m"; done
    for m in "${machines[@]}"; do inventory_vulnix "$m"; done
    ;;
  exposure)
    for m in "${machines[@]}"; do exposure "$m"; done
    for m in "${machines[@]}"; do declared "$m" >"$out/$m.declared.json" || echo "$m: declared: eval failed"; done
    ;;
  snapshot)
    : >"$out/snapshot"
    echo "main $(git ls-remote origin refs/heads/main | cut -f1)" >>"$out/snapshot"
    for m in "${machines[@]}"; do snapshot "$m"; done
    sort -o "$out/snapshot" "$out/snapshot"
    cat "$out/snapshot"
    ;;
  *) die "unknown subcommand: $cmd" ;;
esac
