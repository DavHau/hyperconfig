# nixpkgs-bump-kernel (./kernel.sh); curl, git and the bump's nix are
# replaceable for ./kernel-test.nix.
{
  pkgs,
  bumpNix,
  curl ? pkgs.curl,
  git ? pkgs.git,
}:
pkgs.writeShellApplication {
  name = "nixpkgs-bump-kernel";
  runtimeInputs = [
    bumpNix
    curl
    git
    pkgs.coreutils
    pkgs.jq
  ];
  text = builtins.readFile ./kernel.sh;
}
