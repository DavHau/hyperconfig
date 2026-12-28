# A paused agent (services.hyperhermes.agents.<name>.paused): its account,
# state and ports stay, but nothing of it runs, at boot, on a switch or
# on demand. Resume: unset it and switch.
#
#   - its gateway, dashboard, the dashboard's boot starter and the vault
#     migration (wanted by both) are wanted by nothing, and a start of
#     any of them is skipped (a failing ExecCondition; StartLimitIntervalSec=0
#     so repeated skips never end in start-limit-hit, a failed unit),
#   - a connection to one of its forwards (a desktop polling the
#     dashboard, a browser client) starts nothing at all: the kernel resets
#     it, whoever dials (the rule below), and nginx answers for the
#     dashboard itself, 502 as for one that is down (../dashboards). An open
#     app retries about once a second for as long as it runs, and each try
#     was a failed bridge unit. The sockets stay, or another uid could bind
#     the ports; should a connection get through (hermes-firewall
#     restarting), its bridge upholds or wants no backend and is refused at
#     once. The vault broker and boot oneshots (venv, keys) stay too: they
#     run nothing of the agent's,
#   - its account does not linger (users.users.<name>.linger = false, so
#     NixOS' linger-users disables it), so logind keeps neither its user
#     manager nor /run/user/<uid>. switch-to-configuration reloads the
#     user units of every logind user whose /run/user/<uid> exists; a
#     lingering account whose manager was stopped keeps that directory
#     with a dead bus socket, and every switch then ended in "user
#     activation for <name> failed" (status 4) although the system
#     switched. linger-users runs after that reload in the switch that
#     pauses an agent, so the activation step below drops the linger
#     before it, and waits (up to 30 s) for logind to stop the manager and
#     remove the directory. A manager slower to stop than that (a busy
#     one; user@'s stop timeout is longer) costs that one switch its
#     exit 0, never the next.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;
  hlib = import ../../lib/core.nix { inherit lib; };
  paused = lib.filterAttrs (_: a: a.paused) cfg.agents;

  skipped = {
    wantedBy = lib.mkForce [ ];
    serviceConfig.ExecCondition = lib.mkForce "${pkgs.coreutils}/bin/false";
    unitConfig.StartLimitIntervalSec = lib.mkForce 0;
  };

  # The units core defines for an agent that must not run (agents.nix,
  # vault-broker.nix), under the same conditions core defines them.
  unitsOf =
    user: a:
    [
      "hermes-agent-${user}"
      "hermes-dashboard-${user}"
    ]
    ++ lib.optional (
      a.dashboardIdleExit != null && cfg.forwards.dashboard.enabledFor user
    ) "hermes-dashboard-pending-${user}"
    ++ lib.optional a.vaultBroker.enable "hermes-vault-migrate-${user}";

  forwardsOf = user: lib.attrNames (lib.filterAttrs (_: fwd: fwd.enabledFor user) cfg.forwards);

  loginctl = "${config.systemd.package}/bin/loginctl";
in
{
  options.services.hyperhermes.agents = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options.paused = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Pause this agent: its account and state stay, but its gateway,
            dashboard and user manager do not run (core's paused.nix).
            Unset it to resume.
          '';
        };
      }
    );
  };

  config = lib.mkIf (paused != { }) {
    users.users = lib.mapAttrs (_: _: { linger = lib.mkForce false; }) paused;

    systemd.services = lib.mkMerge (
      lib.mapAttrsToList (
        user: a:
        lib.genAttrs (unitsOf user a) (_: skipped)
        // lib.genAttrs (map (name: "hermes-${name}-fwd-${user}@") (forwardsOf user)) (_: {
          upholds = lib.mkForce [ ];
          wants = lib.mkForce [ ];
          after = lib.mkForce [ ];
          environment.HERMES_BRIDGE_WAIT_SECS = lib.mkForce "0";
        })
      ) paused
      ++ [
        {
          # Ahead of every rule that lets somebody dial, the features'
          # included (they insert theirs at the top with mkAfter, order 1500).
          hermes-firewall.script = lib.mkOrder 3000 (
            lib.concatStrings (
              lib.concatMap (
                user:
                map (name: ''
                  iptables -w -I ${hlib.chain} 1 -p tcp --dport ${toString (cfg.forwards.${name}.portFor user)} -j REJECT --reject-with tcp-reset
                '') (forwardsOf user)
              ) (lib.attrNames paused)
            )
          );
        }
      ]
    );

    # On a running system only: at boot (also as nixos-activation.service
    # with a systemd initrd) the system bus and logind are not up yet, and
    # linger-users does it. Bounded, and never fails the activation.
    system.activationScripts.hyperhermes-paused = {
      deps = [ "users" ];
      text = ''
        if [ -S /run/dbus/system_bus_socket ] \
          && ${config.systemd.package}/bin/systemctl is-active -q systemd-logind.service; then
          ${lib.concatMapStrings (user: ''
            if [ -e ${lib.escapeShellArg "/var/lib/systemd/linger/${user}"} ]; then
              ${pkgs.coreutils}/bin/timeout 10 ${loginctl} disable-linger ${lib.escapeShellArg user} \
                || echo "hyperhermes: disable-linger ${user} failed" >&2
              for _ in {1..60}; do
                [ -e /run/user/${toString paused.${user}.uid} ] || break
                sleep 0.5
              done
            fi
          '') (lib.attrNames paused)}
        fi
      '';
    };
  };
}
