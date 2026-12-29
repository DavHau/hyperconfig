# Repo hygiene lint (../../tools/hygiene, rules in ../../CONVENTIONS.md):
# unimported modules, dangling path references, off-scheme clan vars
# generator names, ssh keys pasted outside ../admin-ssh-keys.nix, machine
# files over their line budget, python run on a store file without -P,
# signals to processes picked by name. The check also audits the pin registry
# (../nixos/infra-space/inputs-bump/pins.py): every file with a fetcher is
# registered and every pattern matches. Here because land.sh runs this check
# on every commit, and the bumps before their push; checks.inputs-bump-pins,
# which tests that tool too, is run by nobody on the way to main.
# checks.<system>.hygiene fails only on violations missing from
# tools/hygiene/baseline.txt; `nix run .#hygiene -- --report` lists all of
# them (the weekly hygiene job). Text only, no eval: seconds, like
# ./repo-map.nix.
{ ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      packages.hygiene = pkgs.writeShellApplication {
        name = "hygiene";
        runtimeInputs = [
          pkgs.python3
          pkgs.git
        ];
        text = ''
          root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
          exec python3 -P ${../../tools/hygiene/hygiene.py} --root "$root" "$@"
        '';
      };

      # The whole tree: a dangling-reference check needs to see every file.
      checks.hygiene = pkgs.runCommand "hygiene-check" { nativeBuildInputs = [ pkgs.python3 ]; } ''
        PYTHONDONTWRITEBYTECODE=1 python3 ${../../tools/hygiene}/test_killname.py
        python3 -P ${../../tools/hygiene/hygiene.py} --root ${../..}
        python3 -P ${../nixos/infra-space/inputs-bump/pins.py} --root ${../..} audit
        touch $out
      '';
    };
}
