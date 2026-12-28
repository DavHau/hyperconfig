# How an agent gets software it lacks, without root: the `getting-software`
# skill (./software/SKILL.md) in every agent's skill roots, and the host
# setup that makes what it says work from an agent's tools.
#
#   - `nixpkgs` in the flake registry resolves locally: the host's own
#     nixpkgs where NixOS pins it (nixpkgs.flake.setFlakeRegistry, on for
#     flake-built systems; a pin of pkgs.path and `<nixpkgs>` through it
#     elsewhere), and the global registry is a pinned store file
#     (./software/flake-registry.nix) instead of a download. That download
#     went to channels.nixos.org on every first `nix` call of a fresh
#     cache; an agent whose DNS differs from the host's (a tunnelled
#     resolver, a container) got "unable to download flake-registry.json"
#     instead of `nix shell nixpkgs#x`. Host-wide, so humans' `templates#`
#     and other indirect names keep working the same way.
#   - nix-locate and comma (`, <cmd>`) with a prebuilt nix-index
#     database (./software/nix-index-db.nix), on the agents' PATH, so
#     neither tells the agent to run `nix-index` (an hour of indexing).
#     comma gets a picker that needs no terminal (./software/pick.sh) and
#     NIX_PATH `nixpkgs=flake:nixpkgs`, so it runs the registry's (pinned)
#     nixpkgs, and so does a `<nixpkgs>` in what it runs.
#
# Installs through the daemon need nothing more: any user may use it
# (allowed-users), builds and substitutions run as the daemon. The agent's
# python venv, npm and uv already write into its own home.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;

  # The database is x86_64-linux's (./software/nix-index-db.nix).
  database =
    assert pkgs.stdenv.hostPlatform.system == "x86_64-linux";
    pkgs.linkFarm "nix-index-database" {
      files = pkgs.callPackage ./software/nix-index-db.nix { };
    };

  pick = pkgs.writeShellScript "comma-pick" (builtins.readFile ./software/pick.sh);

  # nix-locate and comma with the database. comma runs the host's own nix
  # (config.nix.package), not nixpkgs' (which warns about the host's
  # settings it doesn't know). NIX_PATH for comma: with `nixpkgs=` in it,
  # comma uses `nix shell -f <nixpkgs>`, so <nixpkgs> must be the
  # registry's, not a channel (a container's may not exist).
  # COMMA_PICKER with the command as its argument.
  comma = pkgs.comma.override { nix = config.nix.package; };
  tools =
    pkgs.runCommand "hermes-software-tools" { nativeBuildInputs = [ pkgs.makeBinaryWrapper ]; }
      ''
        mkdir -p $out/bin
        makeWrapper ${pkgs.nix-index-unwrapped}/bin/nix-locate $out/bin/nix-locate \
          --set NIX_INDEX_DATABASE ${database}
        makeWrapper ${comma}/bin/comma $out/bin/comma \
          --set NIX_INDEX_DATABASE ${database} \
          --set NIX_PATH nixpkgs=flake:nixpkgs \
          --set-default COMMA_PICKER ${commaPicker}
        ln -s comma $out/bin/,
        ln -s ${adoptProfile}/bin/adopt-nix-profile $out/bin/adopt-nix-profile
      '';
  # A ~/.nix-profile made by hand becomes a real one (./upkeep.py names it).
  adoptProfile = pkgs.writeShellApplication {
    name = "adopt-nix-profile";
    runtimeInputs = [
      pkgs.coreutils
      config.nix.package
    ];
    text = ''
      export PYTHONDONTWRITEBYTECODE=1
      exec ${pkgs.python3}/bin/python3 ${
        pkgs.runCommand "adopt-nix-profile" { } ''
          mkdir $out
          cp ${./software/adopt-nix-profile.py} $out/adopt.py
          cp ${./upkeep.py} $out/upkeep.py
        ''
      }/adopt.py
    '';
  };
  # comma calls the picker with no arguments; the wrapper hands it the
  # command comma was asked for: the first operand of comma's own argv
  # (its parent), skipping the options that take a value.
  commaPicker = pkgs.writeShellScript "comma-picker" ''
    cmd=
    skip=
    while IFS= read -r -d "" a; do
      if [ -n "$skip" ]; then skip=; continue; fi
      case $a in
        -P | --picker | -F | --nixpkgs-flake | --cache-level | -c | --print-completions) skip=1 ;;
        -*) ;;
        *) cmd=$a; break ;;
      esac
    done < <(${pkgs.coreutils}/bin/tail -z -n +2 /proc/$PPID/cmdline 2>/dev/null)
    exec ${pkgs.bash}/bin/bash ${pick} "$cmd"
  '';

  skill = import ../../lib/agent-skill.nix pkgs {
    name = "getting-software";
    src = lib.fileset.toSource {
      root = ./software;
      fileset = ./software/SKILL.md;
    };
    packages = [ tools ];
  };
in
{
  options.services.hyperhermes.software.skill = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    internal = true;
    default = skill;
    description = "The getting-software skill package (every agent's skill roots carry it).";
  };

  config = lib.mkIf (cfg.agents != { }) {
    services.hyperhermes = {
      skillDirs = [ "${skill}/share/skills" ];
      extraPackages = [ tools ];
    };

    # The skill's commands (`nix shell`, `nix run`, flake references).
    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
    ];
    nix.settings.flake-registry = lib.mkDefault "${pkgs.callPackage ./software/flake-registry.nix { }}";
    # A host built without a flake (a NixOS container) gets no pin from
    # NixOS and a NIX_PATH channel that may not exist: point `nixpkgs` at
    # the nixpkgs it was built from, and `<nixpkgs>` through that.
    nix.registry.nixpkgs.to = lib.mkIf (!config.nixpkgs.flake.setFlakeRegistry) (
      lib.mkDefault {
        type = "path";
        path = pkgs.path;
      }
    );
    nix.nixPath = lib.mkIf (!config.nixpkgs.flake.setFlakeRegistry) (
      lib.mkDefault [ "nixpkgs=flake:nixpkgs" ]
    );
  };
}
