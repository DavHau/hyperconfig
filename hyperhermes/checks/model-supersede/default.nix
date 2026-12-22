# Offline check of ../../modules/core/model-supersede.py: configs (home and
# profiles) still on a superseded seed move to the new initialModel once;
# a user's own pick, another provider, a switch back after the move and
# the rest of the file are left alone. Plus the evaluated preStart: an
# agent whose initialModel lists `supersedes` runs it over its home and
# profile configs, one without does not.
{ pkgs, self }:
let
  inherit (pkgs) lib;
  sys = import (pkgs.path + "/nixos/lib/eval-config.nix") {
    inherit (pkgs.stdenv.hostPlatform) system;
    modules = [
      self.nixosModules.core
      {
        system.stateVersion = "26.05";
        boot.loader.grub.enable = false;
        fileSystems."/" = {
          device = "none";
          fsType = "tmpfs";
        };
        services.hyperhermes.agents = {
          alice = {
            uid = 1001;
            initialModel = {
              provider = "anthropic";
              default = "claude-opus-5-6";
              supersedes = [ "claude-opus-5-5" ];
            };
          };
          bob = {
            uid = 1002;
            initialModel = {
              provider = "anthropic";
              default = "claude-opus-5-6";
            };
          };
        };
      }
    ];
  };
  preStartOf = u: sys.config.systemd.services."hermes-agent-${u}".preStart;
  alice = preStartOf "alice";
  checks = {
    alice-runs-it =
      lib.hasInfix "hermes-model-supersede anthropic claude-opus-5-6 claude-opus-5-5 " alice
      && lib.hasInfix "/.hermes/profiles/*/config.yaml" alice;
    bob-does-not = !(lib.hasInfix "hermes-model-supersede" (preStartOf "bob"));
  };
  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) checks);
in
assert lib.assertMsg (failed == [ ]) "model-supersede: failed: ${toString failed}";
pkgs.runCommand "hyperhermes-model-supersede-check"
  {
    nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.ruamel-yaml ])) ];
  }
  ''
    python3 ${./test.py} ${../../modules/core/model-supersede.py}
    touch $out
  ''
