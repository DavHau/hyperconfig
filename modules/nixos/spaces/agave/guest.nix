/*
  A self-hosted Agave instance, the guest's side (./default.nix has the
  host's and the design): upstream's `services.agave` from the instance's
  data (`space.agave`, set by ./default.nix from ./instances.nix), the
  tenant's keys and files, the host key's public half.

  The tenant's keys: `agave-tenant-keys` writes every entry of
  `space.agave.tenantFiles` into the tenant's home before agave-setup,
  which keeps an ssh key and an age identity that are there
  (internal/priv/sys/keys.go). It runs as the tenant (LoadCredential), so
  root never writes into the tenant's home and a link planted there leads
  nowhere. It overwrites: the clan vars win over whatever the home holds.
  A rotated var arrives at the container's next start (its restartUnits).

  Agave's tenant users sit below the guest's 65536 ids (its own user
  namespace, ../host.nix privateUsers): upstream's 90000/90001 do not
  exist there. t-infra/t-infra-tun are 59000/59001, below systemd-homed's
  60001-60513 and DynamicUser's 61184-65519, above nixbld's 30000s.
*/
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.space.agave;
  inherit (config.space) name;
  tenant = "t-infra";
  secretsUnit = "${name}-secrets.service";
  # derived from the host key credential by the guest's secrets unit
  hostKeyPub = "/run/${name}/ssh_host_ed25519_key.pub";
  credentialsOf = lib.unique (
    lib.filter (c: c != null) (map (f: f.credential) (lib.attrValues cfg.tenantFiles))
  );
in
{
  imports = [ inputs.agave.nixosModules.default ];

  options.space.agave = {
    settings = lib.mkOption {
      type = lib.types.attrs;
      description = "The instance's `services.agave` settings.";
    };
    agentMemoryMax = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "16G";
      description = "Memory limit of the agent's sandbox unit; null is upstream's 4G.";
    };
    agentWritePaths = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Directories outside the tenant's home that the agent's sandbox unit may write to.";
    };
    tenantFiles = lib.mkOption {
      default = { };
      description = "Path below the tenant's home -> what agave-tenant-keys writes there at every start.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            credential = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "System credential holding the content (0600).";
            };
            text = lib.mkOption {
              type = lib.types.nullOr lib.types.lines;
              default = null;
              description = "The content itself, public (0644).";
            };
            sshKey = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "An ssh private key: its public half goes to <path>.pub.";
            };
          };
        }
      );
    };
  };

  config = {
    assertions = lib.mapAttrsToList (path: f: {
      assertion = (f.credential == null) != (f.text == null);
      message = "space.agave.tenantFiles.\"${path}\" needs exactly one of credential and text";
    }) cfg.tenantFiles;

    services.agave = cfg.settings;

    # Below the guest's 65536 ids (the header).
    users.users.${tenant}.uid = lib.mkForce 59000;
    users.users."${tenant}-tun".uid = lib.mkForce 59001;
    users.groups.${tenant}.gid = lib.mkForce 59000;

    # The tunnels log in as t-infra-tun through an always-running sshd, as
    # on agave's own instances (not socket-activated: one daemon for every
    # tunnel and probe). guest-base admits only the login user; the tunnel
    # login is the second.
    services.openssh.settings.AllowUsers = [ "${tenant}-tun" ];
    services.openssh.startWhenNeeded = false;

    # The host key's public half where Agave reads it, from the credential
    # sshd serves (../guest-base.nix).
    environment.etc."ssh/ssh_host_ed25519_key.pub".source = hostKeyPub;

    # What the agent's transient sandbox unit gets beyond upstream's settings.
    systemd.units."agave-agent.service" =
      lib.mkIf (cfg.agentMemoryMax != null || cfg.agentWritePaths != [ ])
        {
          overrideStrategy = "asDropin";
          text = lib.concatLines (
            [ "[Service]" ]
            ++ lib.optional (cfg.agentMemoryMax != null) "MemoryMax=${cfg.agentMemoryMax}"
            ++ map (p: "ReadWritePaths=-${p}") cfg.agentWritePaths
          );
        };

    systemd.services = {
      "${name}-secrets".serviceConfig.ExecStartPost = toString (
        pkgs.writeShellScript "${name}-host-key-pub" ''
          set -eu
          ${pkgs.openssh}/bin/ssh-keygen -y -f /run/${name}/ssh_host_ed25519_key > ${hostKeyPub}.tmp
          chmod 0644 ${hostKeyPub}.tmp
          mv ${hostKeyPub}.tmp ${hostKeyPub}
        ''
      );
      agave-tenant-keys = {
        description = "Agave's tenant keys and files from the instance's configuration";
        wantedBy = [ "multi-user.target" ];
        before = [ "agave-setup.service" ];
        requiredBy = [ "agave-setup.service" ];
        after = [ secretsUnit ];
        requires = [ secretsUnit ];
        path = [
          pkgs.openssh
          pkgs.coreutils
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = tenant;
          Group = tenant;
          LoadCredential = credentialsOf;
        };
        script = ''
          set -eu
          umask 077
          new="" pub=""
          trap 'rm -f "$new" "$pub"' EXIT
          put() { # source, destination, mode
            mkdir -p "$(dirname "$2")"
            new=$(mktemp "$2.XXXXXX")
            cat "$1" > "$new"
            chmod "$3" "$new"
            mv -f "$new" "$2"
          }
          public() { # private key: its public half beside it
            pub=$(mktemp "$1.pub.XXXXXX")
            ssh-keygen -y -f "$1" > "$pub"
            chmod 0644 "$pub"
            mv -f "$pub" "$1.pub"
          }
          ${lib.concatStrings (
            lib.mapAttrsToList (
              path: f:
              let
                source =
                  if f.credential != null then
                    ''"$CREDENTIALS_DIRECTORY/${f.credential}"''
                  else
                    pkgs.writeText "agave-tenant-file" f.text;
              in
              ''
                put ${source} "$HOME/${path}" ${if f.credential != null then "0600" else "0644"}
              ''
              + lib.optionalString f.sshKey ''
                public "$HOME/${path}"
              ''
            ) cfg.tenantFiles
          )}
        '';
      };
    }
    # the units that read a provider's key or the host key's public half
    # wait for the credentials
    // lib.genAttrs
      (
        [
          "agave"
          "agave-setup"
        ]
        ++ lib.optional (config.services.agave.anthropic != null) "agave-llm-anthropic"
        ++ lib.optional (config.services.agave.inference != null) "agave-llm-inference"
      )
      (_: {
        requires = [ secretsUnit ];
        after = [ secretsUnit ];
      });
  };
}
