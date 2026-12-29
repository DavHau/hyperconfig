# Tells every agent about faults in its own account that nothing else
# reports (./upkeep.py, every 30 min):
#   - a unit of its user manager that has failed, or keeps dying and being
#     restarted, for 2 h (Restart=always never counts as failed);
#   - a program its units, unit files or ~/.local/bin name in /nix/store that
#     is gone, or that neither a profile nor the host's system holds: the
#     store cleanup removes it. A link made by hand is no GC root, and a
#     `nix build -o` link is one for days only (2026-12-28: an agent's
#     downloader had been restarting every 30 s for days on such a link);
#   - a storage limit of its own that is 80 % used, here or on a machine where
#     it has an account (`upkeep.storage`, asked over ssh as the agent).
#
# The message goes to the agent the fault belongs to, into a new chat session
# through ./agent-notify.nix, once per fault; one that went away and came
# back is told again, at most once a day. It repairs and protects nothing
# itself.
#
# Root reads nothing in a home: the facts come from a child with the agent's
# uid and go back to that agent only. A failed job started with systemd-run is
# left to whoever started it; units called expect-fail-* are never reported.
# The host's own system units: its monitoring.
#
#   hermes-upkeep list     root: all agents' faults now, sends nothing
#
# The service fails when an agent could not be checked, or has had a message
# that could not be delivered, for three passes. Test: ../../checks/upkeep.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;
  agents = lib.attrNames (lib.filterAttrs (_: a: !(a.paused or false)) cfg.agents);

  script = pkgs.runCommand "hermes-upkeep.py" { nativeBuildInputs = [ pkgs.python3 ]; } ''
    cp ${./upkeep.py} upkeep.py
    cp ${./upkeep_test.py} upkeep_test.py
    python3 -m unittest -v upkeep_test
    cp upkeep.py $out
  '';
  tool = pkgs.writeShellScriptBin "hermes-upkeep" ''
    export HERMES_UPKEEP_AGENTS=${lib.escapeShellArg (lib.concatStringsSep " " agents)}
    export HERMES_UPKEEP_SYSTEMCTL=${config.systemd.package}/bin/systemctl
    export HERMES_UPKEEP_SSH=${pkgs.openssh}/bin/ssh
    export HERMES_UPKEEP_STORAGE=${lib.escapeShellArg (builtins.toJSON cfg.upkeep.storage)}
    export PATH=${
      lib.makeBinPath [
        pkgs.bash
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.gnused
      ]
    }
    export HERMES_UPKEEP_NIX_STORE=${config.nix.package}/bin/nix-store
    exec ${pkgs.python3}/bin/python3 -I ${script} "$@"
  '';
in
{
  options.services.hyperhermes.upkeep.storage = lib.mkOption {
    type = lib.types.attrsOf (lib.types.listOf (lib.types.strMatching "~[A-Za-z0-9/._-]*"));
    default = { };
    example = {
      "" = [ "~" ];
      "gpu.example" = [ "~/jobs" ];
    };
    description = ''
      Directories whose limit an agent is told about once it is 80 % used:
      "" is this machine, any other name an ssh host. Skipped where one is
      missing or has no limit of its own, or the agent can't log in.
    '';
  };

  config = lib.mkIf (agents != [ ]) {
    environment.systemPackages = [ tool ];
    systemd.services.hermes-upkeep = {
      description = "Tell the hermes agents about their failing units and unprotected programs";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe tool} run";
        StateDirectory = "hermes-upkeep";
        StateDirectoryMode = "0700";
        TimeoutStartSec = "1h";
        MemoryMax = "1G";
        OOMPolicy = "continue";
        Nice = 10;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        PrivateTmp = true;
      };
    };
    systemd.timers.hermes-upkeep = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnActiveSec = "15min";
        OnUnitInactiveSec = "30min";
      };
    };
  };
}
