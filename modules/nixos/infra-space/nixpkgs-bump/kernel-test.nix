# ./kernel.sh without network: `curl` serves kernels-org.json per rev, `git
# ls-remote` the branch tips, `nixpkgs-bump-nix` the prefetch, all from
# $STUB. The pin moves when the channel has a newer kernel than both locked
# inputs (nixpkgs' channel stuck or not), and only then; never backwards;
# an unreadable list is an error, not "unchanged".
{ pkgs }:
let
  stub =
    name: text:
    pkgs.writeShellApplication {
      inherit name text;
      runtimeInputs = [ pkgs.coreutils ];
    };
  tool = import ./kernel.nix {
    inherit pkgs;
    curl = stub "curl" ''
      url=''${*: -1}
      rev=''${url#https://raw.githubusercontent.com/NixOS/nixpkgs/}
      cat "$STUB/kernels/''${rev%%/*}"
    '';
    git = stub "git" ''
      [ "$1" = ls-remote ]
      printf '%s\t%s\n' "$(cat "$STUB/tips/''${3#refs/heads/}")" "$3"
    '';
    bumpNix = stub "nixpkgs-bump-nix" ''
      [ "$1 $2 $3" = "flake prefetch --json" ]
      echo '{"hash": "sha256-new", "locked": {"lastModified": 200}}'
    '';
  };
in
pkgs.runCommand "nixpkgs-bump-kernel-test"
  {
    nativeBuildInputs = [
      tool
      pkgs.jq
    ];
  }
  ''
    export STUB=$PWD/stub
    mkdir -p $STUB/kernels $STUB/tips
    r() { printf "$1%.0s" {1..40}; }
    list() { # rev 6.18's 7.3's
      jq -n --arg a "$2" --arg b "$3" '{testing: {version: "7.4-rc6"}, "6.12": {version: "6.12.120"},
        "6.18": {version: $a}, "7.3": {version: $b}}' >"$STUB/kernels/$(r $1)"
    }
    lock() {
      jq -n --arg n "$(r $1)" --arg k "$(r $2)" '{nodes: {root: {inputs: {nixpkgs: "nixpkgs_4", "nixpkgs-kernel": "nk"}},
        nixpkgs_4: {locked: {rev: $n}}, nk: {locked: {rev: $k, narHash: "sha256-old", lastModified: 100},
        original: {ref: "nixos-unstable-small"}}}}' >flake.lock
    }
    tip() { r "$2" >"$STUB/tips/$1"; }
    expect() { # pattern pin
      nixpkgs-bump-kernel "''${@:3}" >out 2>&1 || true
      cat out
      grep -q "$1" out || { echo "FAILED: want $1"; exit 1; }
      [ "$(jq -r .nodes.nk.locked.rev flake.lock)" = "$(r $2)" ] || { echo "FAILED: pin is not $2"; exit 1; }
    }
    list 1 6.18.68 7.3.9    # nixpkgs, stuck
    list 2 6.18.68 7.3.9    # the pin
    list 3 6.18.71 7.3.11   # the small channel's tip
    list 4 6.18.72 7.3.10

    # the stuck channel of 2026-12-17: the kernel moves all the same
    lock 1 2; tip nixos-unstable-small 3
    expect "moved 22222222 -> 33333333 (nixos-unstable-small): 6.18.71 7.3.11" 3
    [ "$(jq -c '.nodes.nk | [.locked.narHash, .locked.lastModified, .original.ref]' flake.lock)" = '["sha256-new",200,"nixos-unstable-small"]' ]
    [ "$(jq -r .nodes.nixpkgs_4.locked.rev flake.lock)" = "$(r 1)" ]
    # again: nothing to do
    expect "unchanged" 3
    # nixpkgs itself has caught up
    lock 3 2
    expect "unchanged" 2
    # one series newer, another older than the pin's
    lock 1 3; tip master 4
    expect "FAIL: master 44444444 has older kernels" 3 master
    # the candidate dropped a series only the pin keeps patched
    jq 'del(."6.18") | ."7.3".version = "7.3.12" | ."6.6" = {version: "6.6.166"}' "$STUB/kernels/$(r 3)" >"$STUB/kernels/$(r 6)"
    lock 1 3; tip nixos-unstable-small 6
    expect "FAIL: .* dropped a series the pin still supplies: 6.18.71" 3
    # nixpkgs has it as new: nothing lost
    lock 3 3
    expect "moved 33333333 -> 66666666" 6
    # unreadable: an error
    lock 1 2; tip nixos-unstable-small 5
    expect "FAIL: no kernel list" 2
    if nixpkgs-bump-kernel; then echo "FAILED: exit 0 without a list"; exit 1; fi
    if nixpkgs-bump-kernel evil; then echo "FAILED: took any branch"; exit 1; fi
    touch $out
  ''
