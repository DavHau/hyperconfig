# The `nix` on infra-space's PATH: at most `slots` heavy runs (eval,
# build, flake check/show) at once, the rest wait in order; the last slot
# is for deploys only (./nix-slots.sh). Why:
# eight parallel `nix eval` of som's toplevel (6-12 GiB each) from the
# infra agent's subagents thrashed som on 2026-12-06. Every other nix
# command passes straight through. Used by ./guest.nix (PATH, slot files,
# the `clan` wrapper), ./nixpkgs-bump.nix (nixpkgs-bump-nix) and
# ./nix-slots-test.nix.
{
  pkgs,
  nix,
  slotDir ? "/run/nix-slots",
}:
let
  script = pkgs.writeShellApplication {
    name = "nix";
    runtimeInputs = [
      pkgs.util-linux # flock
      pkgs.coreutils # sleep
    ];
    # a failed flock is a busy slot, not an error
    bashOptions = [ ];
    text =
      builtins.replaceStrings [ "@nix@" "@slotDir@" ] [ "${nix}" slotDir ]
        (builtins.readFile ./nix-slots.sh);
  };
in
# nix's other binaries (nix-store, nix-build, ...) and its share/ beside
# the wrapper; the wrapper's bin/nix wins. Those binaries are relative
# links to `nix` (a multi-call binary keyed on its argv[0]), which the join
# copies as they are: they would land on the wrapper, which runs the real
# nix as `nix` (`nix-store -r` -> "unrecognised flag"). So they point at
# the real nix again.
pkgs.symlinkJoin {
  name = "nix-slots-${nix.version or "nix"}";
  paths = [
    script
    nix
  ];
  postBuild = ''
    for f in $out/bin/*; do
      [ "$(basename "$f")" != nix ] && [ "$(readlink "$f")" = nix ] && ln -sfn ${nix}/bin/nix "$f"
    done
    true
  '';
  passthru = {
    inherit script slotDir;
    version = nix.version or "";
  };
}
