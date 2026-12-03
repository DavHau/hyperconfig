/*
  Forge API access for som's hermes agents: `tea` (Gitea's CLI) with one
  login per forge host, as a bot account whose API token is a clan var.
  The same mechanism as the spaces' forge logins (./spaces/forges.nix;
  shared pieces in ./spaces/forge-cli.nix), for an agent account on the
  host instead of a space guest.

  hermes-agent-forges-<agent>.service, a oneshot running as the agent
  itself, reads each token as a systemd credential and writes tea's
  config.yml (0600) to /run/hermes-agent-forges/<agent>/tea/ on tmpfs; jq
  inlines the token with --rawfile, never on a command line. Root writes
  nothing into a directory the agent owns: systemd creates tea/ (0700 the
  agent, its RuntimeDirectory, kept after the oneshot exits) under a
  root-owned /run/hermes-agent-forges/<agent>, so no other agent reads it
  and the agent cannot swap it. hyperhermes' hardening
  (hyperhermes/modules/core/hardening.nix) hides no part of /run from the
  agent's own units. The agent's PATH (extraPackages) gets a `tea` wrapper
  with XDG_CONFIG_HOME pointing there and `hermes-forge-check`
  (./spaces/forge-check.sh: each login authenticates as its user, and the
  repositories it can push to); jq is in every agent's PATH already.

  The agent wants the unit and starts after it, but does not require it:
  the forge is optional, so a missing or broken token leaves the agent
  running without forge access (`hermes-forge-check` and the unit's
  journal say why).

  API only (https), no git ssh keys. Whoever declares the token's var sets
  its restartUnits to hermes-agent-forges-<agent>.service: tea reads its
  config on every call, so the agent itself needs no restart.

  Set: hyper.hermesForges.<agent>.<host> = { user; tokenFile; } (e.g.
  machines/som/davhau-bot.nix). How to use the forge is a skill of the
  site's (the agent's skillDirs).
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.hermesForges;
  forgeCli = import ./spaces/forge-cli.nix { inherit lib pkgs; };
  runDirOf = agent: "/run/hermes-agent-forges/${agent}";
  configFileOf = agent: "${runDirOf agent}/tea/config.yml";
  # The credential of each login is named after its host.
  templateOf =
    agent: forges:
    forgeCli.template "hermes-agent-forges-${agent}-tea-logins.json" (lib.mapAttrs (host: f: {
      inherit (f) user;
      credential = host;
    }) forges) (lib.head (lib.attrNames forges));
  teaOf = agent: forgeCli.tea "tea-hermes-${agent}" (runDirOf agent);
  writeConfig = forgeCli.writeConfig "hermes-agent-forges-config";
in
{
  options.hyper.hermesForges = lib.mkOption {
    default = { };
    description = ''
      hermes agent -> forge host (Gitea/Forgejo, https://<host>) -> the
      account the agent acts as there and the file with its API token: a
      `tea` login each, named after the host (the first host is tea's
      default).
    '';
    type = lib.types.attrsOf (
      lib.types.attrsOf (
        lib.types.submodule {
          options = {
            user = lib.mkOption {
              type = lib.types.str;
              description = "The account the token belongs to (`hermes-forge-check` expects it).";
            };
            tokenFile = lib.mkOption {
              type = lib.types.str;
              description = "Host path of the raw API token (a clan var), root-readable; never a store path.";
            };
          };
        }
      )
    );
  };

  config = lib.mkIf (cfg != { }) {
    assertions = lib.concatLists (
      lib.mapAttrsToList (
        agent: forges:
        [
          {
            assertion = forges != { };
            message = "hyper.hermesForges.${agent}: no forge";
          }
        ]
        ++ lib.mapAttrsToList (host: f: {
          assertion = !lib.hasPrefix builtins.storeDir f.tokenFile;
          message = "hyper.hermesForges.${agent}.${host}.tokenFile is in the Nix store";
        }) forges
      ) cfg
    );

    services.hyperhermes.agents = lib.mapAttrs (agent: _: {
      extraPackages = [
        (teaOf agent)
        (forgeCli.check "hermes-forge-check" (teaOf agent) (configFileOf agent))
      ];
    }) cfg;

    systemd.services = lib.mapAttrs' (
      agent: forges:
      lib.nameValuePair "hermes-agent-forges-${agent}" {
        description = "tea logins of hermes agent ${agent} (forge API tokens)";
        wantedBy = [
          "multi-user.target"
          "hermes-agent-${agent}.service"
        ];
        before = [ "hermes-agent-${agent}.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = agent;
          Group = config.users.users.${agent}.group;
          # tea/ only, owned by the agent; systemd creates its parents root-owned 0755.
          RuntimeDirectory = "hermes-agent-forges/${agent}/tea";
          RuntimeDirectoryMode = "0700";
          RuntimeDirectoryPreserve = true;
          # Readable by the service user (systemd copies them for it).
          LoadCredential = lib.mapAttrsToList (host: f: "${host}:${f.tokenFile}") forges;
          ExecStart = pkgs.writeShellScript "hermes-agent-forges-${agent}" ''
            exec ${lib.getExe writeConfig} ${templateOf agent forges} "$CREDENTIALS_DIRECTORY" \
              ${configFileOf agent} ${agent}
          '';
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = true;
        }
        // config.services.hyperhermes.backendBindRules agent;
      }
    ) cfg;
  };
}
