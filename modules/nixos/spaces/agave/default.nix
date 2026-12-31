/*
  Self-hosted Agave instances: each entry of ./instances.nix is a named
  space (../default.nix, ../registry.nix) running upstream's server
  (`services.agave`, the flake input `agave`, with ./patches) at its own
  address. Everything here applies to every instance; what differs is data.
  docs/agave.md (Dave's), docs/agave-roman.md (Roman's).

  Per instance:
  - Front: som's SNI passthrough (hyperhermes' slots.sniBackends). The
    public IPv4's 443 for <host> and *.<host> (the apps' default addresses)
    passes unterminated to the guest's 443, so Agave ends TLS itself and
    takes the tunnels' ssh on the same port (tunnelTls, ALPN agave-tunnel);
    port 80 goes to the guest's 80 for its own ACME HTTP-01. Not
    behindProxy: that would hold 443 on a proxy, which tunnelTls refuses.
    The front connects as som's nginx from the host's veth address
    (`frontPorts`; the guest admits only that address, ../guest-base.nix),
    so Agave sees som as every client. DNS: A records for both names at the
    public IPv4 (porkbun-records), no AAAA: som's IPv6 443 is its own nginx,
    which has no route by name to the guest.
  - Outbound through Mullvad (`hyper.mullvadEgress.sources`), except what
    som's nix-daemon fetches for it: its address is not fixed, so nothing
    may admit it by address. Confined like every space (../host.nix
    `confine`): no mesh, no LAN, no other space, no service of som but DNS.
    som's own public names (TeamClaude, the PDS) it reaches the public way.
    A fixed-output build through som's nix-daemon has som's network;
    ../../zt-eu-lan-guard/nix-build-egress.nix keeps those off the fleet.
  - Keys, clan vars of its machine without prompts, each its own and
    revocable alone, all `systemCredentials` (root's in the guest, never the
    login user's):
      space-<name>-hostkey     the guest's ssh host key (../instance.nix),
                               which every tunnel pins
      space-<name>-teamclaude  its TeamClaude client key
      space-<name>-tenant-ssh  the tenant's ssh identity: root on the
                               computers of the fleet it manages
      space-<name>-tenant-age  the tenant's age identity: opens that
                               fleet's vars
      space-<name>-key-<k>     more ssh keys (`sshKeys`)
    ./guest.nix writes them into the tenant's home before Agave's setup.
    With `inference`, also the shared token of the inference endpoint, which
    every hermes agent on som has.
  - Rotation: regenerate the var, deploy (the container restarts). Outside
    the fleet role the previous tenant keys stay beside the new ones until
    nothing needs them (./state.nix).
  - State: `agave-export` and `agave-import` in the guest (./state.nix);
    with `awaitImport` Agave starts only after an import. The nightly backup
    is such an export, made inside the guest: this host stores the stream
    and never opens a file the guest controls. What a guest is asked by this
    host's root (backup, health) comes through a pipe, with this host's own
    limits on time and size: the guest's systemd is the guest's.
  - Health: agave_instance_* (below), alert "Agave instance down"
    (../../monitoring-alerts.nix).

  `fleetRole` is this fleet's second deployer and nothing else
  (../agave-fleet-deploy.nix: its GitHub keys, its secrets store, its
  deploy tool). An instance without it holds no credential of this fleet
  and no NixOS machine here admits its keys as root (../../agave-root-access.nix
  and ../../infra-space/age-recipients.nix name the one that has it);
  asserted below over what the container is really handed, tested by
  checks.spaces.
*/
{
  config,
  lib,
  pkgs,
  inputs,
  options,
  ...
}:
let
  registry = import ../registry.nix;
  vars = config.clan.core.vars.generators;
  tenant = "t-infra";
  # root's only (`systemCredentials`, ../default.nix)
  credDir = "/run/credentials/@system";
  # Load-bearing, as for every gateway key (../../provider-keys.nix): Agave
  # presents as Claude Code (oauthToken) only with a key shaped like a
  # subscription token.
  tokenPrefix = lib.concatStringsSep "-" [
    "sk"
    "ant"
    "oat01"
    ""
  ];

  # How the endpoint's qwen takes its thinking levels (as agave's hosted tier
  # sets it).
  qwen = {
    compat = {
      thinkingFormat = "qwen-chat-template";
      whenThinking.thinkingFormat = "openai";
    };
    thinking = {
      mode = "effort";
      defaultLevel = "medium";
      efforts = [
        "low"
        "medium"
        "xhigh"
      ];
    };
  };

  instanceModule = {
    options = {
      host = lib.mkOption {
        type = lib.types.str;
        description = "The instance's public name; its apps are at *.<host>.";
      };
      settings = lib.mkOption {
        type = lib.types.attrs;
        default = { };
        description = "`services.agave` settings of this instance, over the shared ones.";
      };
      inference = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Offer the fleet's inference endpoint's models beside Claude.";
      };
      installer = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Offer upstream's installer image (Add a computer); about 2 GB in the system.";
      };
      fleetRole = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "This instance deploys this fleet (the header). One instance at most.";
      };
      awaitImport = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Keep Agave stopped until `agave-import` ran: an instance that moves here must not start empty.";
      };
      providerKeys = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "The space's `providerKeys` (../default.nix): the shared keys of Dave's harnesses for the login user.";
      };
      memoryMax = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Memory limit of the whole container.";
      };
      sshKeys = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "More ssh keys of the tenant: <k> -> path below its home (clan var space-<name>-key-<k>).";
      };
      tenantFiles = lib.mkOption {
        type = lib.types.attrsOf lib.types.attrs;
        default = { };
        description = "More files in the tenant's home (./guest.nix `space.agave.tenantFiles`).";
      };
    };
  };

  # Evaluated apart from this configuration: which options an instance sets
  # must not depend on the options themselves.
  cfg =
    (lib.evalModules {
      modules = [
        {
          options.instances = lib.mkOption {
            type = lib.types.attrsOf (lib.types.submodule instanceModule);
          };
          config.instances = import ./instances.nix { inherit lib; };
        }
      ];
    }).config.instances;
  enabled = lib.filterAttrs (name: _: config.hyper.spaces.${name}.enable) cfg;
  deployers = lib.attrNames (lib.filterAttrs (_: i: i.fleetRole) cfg);

  # This fleet's own keys, for the instance with the fleet role alone.
  fleetCredentials = {
    github = vars.infra-space-github.files.id_ed25519.path;
    secrets-github = vars.infra-space-secrets-github.files.id_ed25519.path;
  };

  spaceOf = name: i: {
    inherit (i) providerKeys;
    systemCredentials = {
      teamclaude-key = vars."space-${name}-teamclaude".files.key.path;
      tenant-ssh = vars."space-${name}-tenant-ssh".files.id_ed25519.path;
      tenant-age = vars."space-${name}-tenant-age".files.identity.path;
    }
    // lib.mapAttrs' (
      k: _: lib.nameValuePair "key-${k}" vars."space-${name}-key-${k}".files.id_ed25519.path
    ) i.sshKeys
    // lib.optionalAttrs i.inference {
      inference-token = vars.inference-api-key.files.token.path;
    }
    // lib.optionalAttrs i.fleetRole fleetCredentials;
    # the SNI router's passthrough
    frontPorts = [
      80
      443
    ];
    # the service's data, not a workspace: in the snapshotted root
    scratchHome = false;
    # nothing to publish: Agave answers on its own name
    publish.enable = false;
    guestModules = [
      ./guest.nix
      ./state.nix
      (
        { pkgs, ... }:
        {
          space.agave = {
            inherit (i) awaitImport;
            # this fleet's vars are re-encrypted by its own admins
            keepPrevious = !i.fleetRole;
            settings = lib.recursiveUpdate {
              enable = true;
              package =
                (import ./patches {
                  inherit inputs;
                  inherit (pkgs.stdenv.hostPlatform) system;
                }).package;
              inherit (i) host;
              tunnelTls = true;
              acme.email = "info@davhau.com";
              anthropic = {
                upstream = "https://teamclaude.davhau.com";
                keyFile = "${credDir}/teamclaude-key";
                oauthToken = true;
              };
              inference =
                if i.inference then
                  {
                    upstream = "https://inference.p0.contact";
                    tokenFile = "${credDir}/inference-token";
                    provider = {
                      api = "openai-completions";
                      discovery.type = "litellm";
                      modelOverrides = lib.genAttrs [ "qwen" "Qwen3.8-27B-FP8" ] (_: qwen);
                    };
                  }
                else
                  null;
              # Nothing of geninf's hosted tier unless the instance asks.
              vmHost = null;
              marketplace = null;
              registry = null;
              reportUses = false;
              dongleUpdates = "paused";
              dongleScan = "off";
            } (lib.optionalAttrs (!i.installer) { installerIso = null; } // i.settings);
            tenantFiles = {
              ".ssh/id_ed25519" = {
                credential = "tenant-ssh";
                sshKey = true;
              };
              ".config/age/identities".credential = "tenant-age";
            }
            // lib.mapAttrs' (
              k: path:
              lib.nameValuePair path {
                credential = "key-${k}";
                sshKey = true;
              }
            ) i.sshKeys
            // i.tenantFiles;
          };
        }
      )
    ]
    ++ lib.optional i.fleetRole ../agave-fleet-deploy.nix;
  };

  hostOf =
    name: i:
    let
      containerUnit = "container@${name}.service";
      guestV4 = "10.235.0.${toString (4 * registry.${name}.index + 2)}";
      hostnames = [
        i.host
        "*.${i.host}"
      ];
      sshKey = comment: {
        files.id_ed25519.restartUnits = [ containerUnit ];
        files."id_ed25519.pub".secret = false;
        runtimeInputs = [ pkgs.openssh ];
        script = ''
          ssh-keygen -q -t ed25519 -N "" -C "${comment}" -f "$out"/id_ed25519
        '';
      };
    in
    lib.mkMerge [
      {
        clan.core.vars.generators = {
          "space-${name}-tenant-ssh" = sshKey "${name} tenant";
          "space-${name}-tenant-age" = {
            files.identity.restartUnits = [ containerUnit ];
            files.recipient.secret = false;
            runtimeInputs = [ pkgs.age ];
            script = ''
              # classic X25519: age refuses to mix a post-quantum recipient
              # with the classic (TPM) ones the vars already have
              age-keygen -pq=false -o "$out/identity" 2>/dev/null
              age-keygen -y "$out/identity" > "$out/recipient"
            '';
          };
          "space-${name}-teamclaude" = {
            files.key.restartUnits = [ containerUnit ];
            runtimeInputs = [ pkgs.openssl ];
            script = ''
              printf '%s%s' ${lib.escapeShellArg tokenPrefix} "$(openssl rand -hex 32)" > "$out/key"
            '';
          };
        }
        // lib.mapAttrs' (
          k: _: lib.nameValuePair "space-${name}-key-${k}" (sshKey "${name} ${k}")
        ) i.sshKeys
        // lib.optionalAttrs i.inference {
          inference-api-key.files.token.restartUnits = [ containerUnit ];
        };
        systemd.services."container@${name}".serviceConfig = lib.mkIf (i.memoryMax != null) {
          MemoryMax = i.memoryMax;
        };
      }

      # The front, egress, gateway client and DNS (options of som's modules
      # only).
      (lib.optionalAttrs (options ? services.hyperhermes.slots.sniBackends) {
        services.hyperhermes.slots.sniBackends.${name} = {
          inherit hostnames;
          https = "${guestV4}:443";
          http = "http://${guestV4}:80";
        };
      })
      (lib.optionalAttrs (options ? hyper.mullvadEgress.sources) {
        hyper.mullvadEgress.sources = [ "ve-${name}" ];
      })
      (lib.optionalAttrs (options ? hyper.teamclaudeGateway.clientKeys) {
        hyper.teamclaudeGateway.clientKeys.${name} = "space-${name}-teamclaude";
      })
      (lib.optionalAttrs (options ? hyper.porkbunRecords.records) {
        hyper.porkbunRecords.records = lib.genAttrs hostnames (_: {
          A = config.services.hyperhermes.exposure.publicIPv4;
        });
      })

      # The nightly off-host backup: an `agave-export` made inside the
      # guest. Its unit fails alone (failed-unit alert); the machine's
      # backup goes on.
      (lib.optionalAttrs (options ? hyper.backupDumps) {
        systemd.services."agave-backup-${name}" = {
          description = "Export of the Agave instance ${name} for the backup";
          path = [
            config.systemd.package
            pkgs.coreutils
          ];
          serviceConfig = {
            Type = "oneshot";
            UMask = "0077";
            Nice = 19;
            IOSchedulingClass = "idle";
            TimeoutStartSec = "30min";
          };
          script = ''
            set -euo pipefail
            d=/var/backup/agave/${name}
            install -d -m 0700 /var/backup/agave "$d"
            trap 'rm -f "$d/state.tar.new"' EXIT
            # the guest gets a pipe, never the file; the caps are this host's
            max=$((20 * 1024 * 1024 * 1024))
            rc=0
            timeout 1600 systemd-run -M ${name} --wait --pipe --quiet --collect -p RuntimeMaxSec=1500 \
              /run/current-system/sw/bin/agave-export </dev/null |
              timeout 1610 head -c "$max" > "$d/state.tar.new" || rc=$?
            [ "$(stat -c %s "$d/state.tar.new")" -lt "$max" ] ||
              { echo "the export of ${name} reached $max bytes: not kept" >&2; exit 1; }
            [ "$rc" = 0 ] || exit "$rc"
            # empty: nothing imported yet
            [ ! -s "$d/state.tar.new" ] || mv "$d/state.tar.new" "$d/state.tar"
          '';
        };
        clan.core.state."agave-${name}" = {
          folders = [ "/var/backup/agave/${name}" ];
          preBackupScript = "${config.systemd.package}/bin/systemctl start agave-backup-${name}.service || true";
        };
      })
    ];
in
{
  config = lib.mkMerge (
    [
      # Not under `enable` (that would recurse, as ../geninf-space.nix
      # says); inert while the space is off.
      { hyper.spaces = lib.mapAttrs spaceOf cfg; }
      {
        assertions = [
          {
            # the one ../../agave-root-access.nix and
            # ../../infra-space/age-recipients.nix admit
            assertion = lib.all (n: n == "agave-fleet") deployers;
            message = "spaces/agave/instances.nix: fleetRole is agave-fleet's alone, not ${toString deployers}";
          }
        ]
        ++ lib.mapAttrsToList (name: i: {
          # what nspawn is really handed, whoever added it
          assertion =
            i.fleetRole
            || (
              config.containers.${name}.bindMounts == { }
              && lib.all (
                flag:
                if lib.hasPrefix "--load-credential=" flag then
                  lib.hasInfix "/space-${name}-" flag
                  || (i.inference && lib.hasSuffix ":${vars.inference-api-key.files.token.path}" flag)
                else if lib.hasPrefix "--bind-ro=/run/space-sockets/${name}:" flag then
                  # only its own watch's (../../pebble-link), its own phone's
                  # (../../headwind-mdm/phone-access.nix) and that phone's adb (../../phone-adb);
                  # another service is added here on purpose
                  lib.all (
                    s:
                    lib.any (number: s.user == "headwind-mdm" && s.socket == "/run/headwind-mdm-phone/${number}.sock") (
                      lib.attrNames (
                        lib.filterAttrs (_: d: (d.space or null).name or null == name) (
                          config.hyper.headwindMdm.devices or { }
                        )
                      )
                    )
                    || lib.any (
                      w:
                      w.space != null
                      && w.space.name == name
                      && s.user == w.id
                      && lib.any (d: lib.hasPrefix "/run/${d}/" s.socket) [
                        w.id
                        w.release.id
                      ]
                    ) (lib.attrValues (config.hyper.pebbleLink.instances or { }))
                    || lib.any (
                      p:
                      p.space != null
                      && p.space.name == name
                      && s.user == p.id
                      && lib.hasPrefix "/run/${p.id}/" s.socket
                    ) (lib.attrValues (config.hyper.phoneAdb.instances or { }))
                  ) (lib.attrValues config.hyper.spaces.${name}.hostSockets)
                else if lib.hasPrefix "--bind" flag then
                  # its own login user's home, its own firmware directory (../pebble-workshop.nix)
                  lib.any (d: lib.hasPrefix "--bind=/var/lib/spaces/${name}/${d}:" flag) [
                    "home"
                    "pebble-firmware"
                  ]
                else
                  flag == "--private-users-ownership=map"
              ) config.containers.${name}.extraFlags
            );
          message = "spaces/agave: ${name} is handed a credential or directory that is not its own (space-${name}-*) without fleetRole";
        }) enabled;
      }

      # Does each instance answer HTTPS on its name? Asked as root on this
      # host, straight at the guest. One that still waits for its import
      # reports imported 0 and never alerts.
      (lib.optionalAttrs (options ? hyper.textfileMetrics) {
        hyper.textfileMetrics.agave-instances = lib.mkIf (enabled != { }) {
          unit = "agave-instances-metrics";
          interval = "2min";
          onBoot = "5min";
          keep = "agave_instance_.*";
          service = {
            description = "Health of the self-hosted Agave instances, for Alloy";
            path = [
              config.systemd.package
              pkgs.curl
              pkgs.coreutils
            ];
            serviceConfig = {
              TimeoutStartSec = "3min";
              MemoryMax = "256M";
            };
          };
          files = [
            {
              file = "agave-instances.prom";
              command = ''
                {
                  echo "# TYPE agave_instance_imported gauge"
                  echo "# TYPE agave_instance_up gauge"
                  ${lib.concatStrings (
                    lib.mapAttrsToList (name: i: ''
                      imported=1 up=0
                      ${lib.optionalString i.awaitImport ''
                        # only the guest's own "no" counts: one that is down must alert
                        [ "$(timeout 30 systemd-run -M ${name} --wait --pipe --quiet --collect -p RuntimeMaxSec=20 \
                          /run/current-system/sw/bin/sh -c 'test -e /var/lib/agave-import/imported || echo no' </dev/null | timeout 35 head -c 16)" != no ] || imported=0
                      ''}
                      curl -fsk -o /dev/null --max-time 15 --max-filesize 1000000 \
                        --resolve ${i.host}:443:10.235.0.${toString (4 * registry.${name}.index + 2)} \
                        https://${i.host}/auth/login && up=1
                      echo "agave_instance_imported{agave=\"${name}\"} $imported"
                      echo "agave_instance_up{agave=\"${name}\"} $up"
                    '') enabled
                  )}
                  echo "# TYPE agave_instance_probe_last_run_timestamp_seconds gauge"
                  echo "agave_instance_probe_last_run_timestamp_seconds $(date +%s)"
                }'';
            }
          ];
        };
      })
    ]
    ++ lib.mapAttrsToList (
      name: i: lib.mkIf config.hyper.spaces.${name}.enable (hostOf name i)
    ) cfg
  );
}
