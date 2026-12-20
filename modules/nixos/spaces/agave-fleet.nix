/*
  The agave-fleet space: Dave's self-hosted Agave (docs/agave.md), the
  upstream server (`services.agave`, the flake input `agave`'s
  nixosModules.default; its server with one patch, ./agave-fleet-patches)
  in a named space on som, at
  https://agave.davhau.com. The fleet's machines dial it through their
  tunnels (../agave-tunnel.nix).

  Reached through som's SNI passthrough (hyperhermes' slots.sniBackends):
  the public IPv4's 443 for agave.davhau.com and *.agave.davhau.com (the
  apps' default addresses) passes through unterminated to the guest's 443,
  so Agave ends TLS itself and takes the tunnels' ssh on the same port
  (tunnelTls, ALPN agave-tunnel); port 80 goes to the guest's 80 for its
  own ACME HTTP-01. Not behindProxy: that would hold 443 on a proxy, which
  tunnelTls refuses. The front connects as som's nginx from the host's
  veth address (`frontPorts`, ./default.nix; the guest admits only that
  address, ./guest-base.nix), so Agave sees som as every client. DNS: an A
  record for both names at the public IPv4 (porkbun-records), no AAAA:
  som's IPv6 443 is its own nginx, which has no route by name to the guest.

  Outbound through Mullvad (`hyper.mullvadEgress.sources`), except what
  som's nix-daemon fetches for it. Confined like every space (./host.nix
  `confine`): no mesh, no LAN, no service of som but DNS. Its upstreams
  are public names: TeamClaude (teamclaude.davhau.com) and Dave's PDS
  (pds.davhau.com) are som's own, reached the public way.

  Sign-in: atproto, Dave's account dave.davhau.com (did:web, on his PDS
  pds.davhau.com, ../../../machines/som/atproto-pds.nix); `signup =
  "allowlist"` with that DID alone, so nobody else becomes a member.

  The repository: upstream's Settings > Code (SELF-HOSTING.md, "Your own
  repository"), connected to git@github.com:DavHau/hyperconfig.git, branch
  main. Agave deploys the fleet beside Hermes (docs/agave.md, "Two
  deployers"): ./agave-fleet-deploy.nix (its GitHub key, secrets store,
  `clan`, deploy and force-push handling).

  Its own keys, clan vars of som without prompts (`clan vars generate
  som`), each revocable alone (the shared GitHub keys below are not:
  ./agave-fleet-deploy.nix, "What the tenant holds"):
    space-agave-fleet-hostkey    the guest's ssh host key (./instance.nix);
                                 sshd serves it, and every tunnel pins its
                                 public half (../agave-tunnel.nix). Agave
                                 reads that half at
                                 /etc/ssh/ssh_host_ed25519_key.pub.
    space-agave-fleet-teamclaude its TeamClaude client key
                                 (hyper.teamclaudeGateway.clientKeys);
                                 Agave's anthropic keyFile, a system
                                 credential: agave-llm-anthropic alone
                                 reads it.
    space-agave-fleet-tenant-ssh the tenant's (t-infra's) ssh identity:
                                 the key it logs in to the machines with,
                                 through their tunnels. Installed as
                                 ~/.ssh/id_ed25519 before agave-setup,
                                 which keeps a key that is there
                                 (internal/priv/sys/keys.go). Root on
                                 every machine, from its tunnel only
                                 (../agave-root-access.nix).
    space-agave-fleet-tenant-age the tenant's age identity, a recipient of
                                 the clan vars
                                 (../infra-space/age-recipients.nix).
  Plus the fleet's two shared GitHub deploy keys infra-space uses
  (infra-space-github, infra-space-secrets-github; ./agave-fleet-deploy.nix
  says why). The login user `agave-fleet` (Dave's keys, afk) holds none of
  them: all are `systemCredentials`, root's in the guest.

  Agave's tenant users sit below the guest's 65536 ids (its own user
  namespace, ./host.nix privateUsers): upstream's 90000/90001 do not
  exist there. t-infra/t-infra-tun are 59000/59001, below systemd-homed's
  60001-60513 and DynamicUser's 61184-65519, above nixbld's 30000s.

  Dave stays in control: no marketplace, no VM host, no registry, no use
  reports, no installer download, no dongle updates or scans. A push
  never deploys (upstream). Its agent deploys through the tunnels, by the
  fleet's rules (skills/fleet-deploy), which the machines enforce
  (../fleet-deploy-guard).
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
  name = "agave-fleet";
  cfg = config.hyper.spaces.${name};
  vars = config.clan.core.vars.generators;
  containerUnit = "container@${name}.service";
  r = (import ./registry.nix).${name};
  guestV4 = "10.235.0.${toString (4 * r.index + 2)}";
  host = "agave.davhau.com";
  hostnames = [
    host
    "*.${host}"
  ];
  # derived from the host key credential by the guest's secrets unit
  hostKeyPub = "/run/${name}/ssh_host_ed25519_key.pub";
  # root's only (`systemCredentials`, ./default.nix)
  credDir = "/run/credentials/@system";
  tenant = "t-infra";
  # what a Claude subscription token starts with (sk-ant-oat01-)
  prefix = lib.concatStringsSep "-" [
    "sk"
    "ant"
    "oat01"
    ""
  ];
  # the guest's probe for the sync alert (below)
  syncMetrics = pkgs.writeShellApplication {
    name = "agave-fleet-sync-metrics";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.openssh
    ];
    bashOptions = [ ];
    text =
      builtins.replaceStrings [ "@knownHosts@" ]
        [
          "${pkgs.writeText "github-known-hosts" (
            lib.concatMapStrings (k: "github.com ${k}\n") (import ../../github-host-keys.nix)
          )}"
        ]
        (builtins.readFile ./agave-fleet-sync-metrics.sh);
  };
in
{
  config = lib.mkMerge [
    # Its own definitions not under its `enable` (that would recurse, as
    # ./geninf-space.nix says); inert while the space is off.
    {
      hyper.spaces.${name} = {
        # Agave's units only, never the login user (the header)
        systemCredentials = {
          teamclaude-key = vars.space-agave-fleet-teamclaude.files.key.path;
          tenant-ssh = vars.space-agave-fleet-tenant-ssh.files.id_ed25519.path;
          # Agave deploys (./agave-fleet-deploy.nix): its age identity,
          # and the fleet's two GitHub deploy keys infra-space uses too
          tenant-age = vars.space-agave-fleet-tenant-age.files.identity.path;
          github = vars.infra-space-github.files.id_ed25519.path;
          secrets-github = vars.infra-space-secrets-github.files.id_ed25519.path;
        };
        # the SNI router's passthrough (below)
        frontPorts = [
          80
          443
        ];
        # nothing to publish: Agave answers on its own name
        publish.enable = false;
        guestModules = [
          inputs.agave.nixosModules.default
          (import ./agave-fleet-deploy.nix {
            agentJobs = lib.optionals (config.containers.infra-space.config.infraSpace or { } ? agentJobs) (
              lib.attrNames config.containers.infra-space.config.infraSpace.agentJobs
            );
          })
          (
            { pkgs, ... }:
            {
              services.agave = {
                enable = true;
                # upstream with our patches (./agave-fleet-patches: the
                # repository sync while a card waits, the merge notice)
                package =
                  (import ./agave-fleet-patches {
                    inherit inputs;
                    inherit (pkgs.stdenv.hostPlatform) system;
                  }).package;
                inherit host;
                name = "hyperconfig";
                tunnelTls = true;
                acme.email = "info@davhau.com";
                signup = "allowlist";
                admins = [ "did:web:dave.davhau.com" ];
                defaultPds = "https://pds.davhau.com";
                anthropic = {
                  upstream = "https://teamclaude.davhau.com";
                  keyFile = "${credDir}/teamclaude-key";
                  oauthToken = true;
                };
                # Nothing of geninf's hosted tier: Dave decides what is
                # installed (the header).
                vmHost = null;
                marketplace = null;
                registry = null;
                reportUses = false;
                installerIso = null;
                dongleUpdates = "paused";
                dongleScan = "off";
              };

              # Below the guest's 65536 ids (the header).
              users.users.${tenant}.uid = lib.mkForce 59000;
              users.users."${tenant}-tun".uid = lib.mkForce 59001;
              users.groups.${tenant}.gid = lib.mkForce 59000;

              # The tunnels log in as t-infra-tun through an always-running
              # sshd, as on agave's own instances (not socket-activated:
              # one daemon for every tunnel and probe). guest-base admits
              # only the login user; the tunnel login is the second.
              services.openssh.settings.AllowUsers = [ "${tenant}-tun" ];
              services.openssh.startWhenNeeded = false;

              # The host key's public half where Agave reads it, from the
              # credential sshd serves (./guest-base.nix).
              environment.etc."ssh/ssh_host_ed25519_key.pub".source = hostKeyPub;

              systemd.services = {
                "${name}-secrets".serviceConfig.ExecStartPost = toString (
                  pkgs.writeShellScript "${name}-host-key-pub" ''
                    set -eu
                    ${pkgs.openssh}/bin/ssh-keygen -y -f /run/${name}/ssh_host_ed25519_key > ${hostKeyPub}.tmp
                    chmod 0644 ${hostKeyPub}.tmp
                    mv ${hostKeyPub}.tmp ${hostKeyPub}
                  ''
                );
                # The tenant's ssh identity from the clan var, in place
                # before agave-setup, which then keeps it. Runs as the
                # tenant (LoadCredential): root never writes into the
                # tenant's home, so a link planted there leads nowhere.
                # A rotated var arrives at the container's next start.
                agave-tenant-key = {
                  description = "Agave's tenant ssh key from its clan var";
                  wantedBy = [ "multi-user.target" ];
                  before = [ "agave-setup.service" ];
                  requiredBy = [ "agave-setup.service" ];
                  after = [ "${name}-secrets.service" ];
                  requires = [ "${name}-secrets.service" ];
                  path = [ pkgs.openssh ];
                  serviceConfig = {
                    Type = "oneshot";
                    RemainAfterExit = true;
                    User = tenant;
                    Group = tenant;
                    LoadCredential = "tenant-ssh";
                  };
                  script = ''
                    set -eu
                    umask 077
                    mkdir -p "$HOME/.ssh"
                    key="$HOME/.ssh/id_ed25519"
                    new=$(mktemp "$HOME/.ssh/.id_ed25519.XXXXXX")
                    trap 'rm -f "$new" "$new.pub"' EXIT
                    cat "$CREDENTIALS_DIRECTORY/tenant-ssh" > "$new"
                    ssh-keygen -y -f "$new" > "$new.pub"
                    chmod 0644 "$new.pub"
                    mv -f "$new.pub" "$key.pub"
                    mv -f "$new" "$key"
                  '';
                };
              }
              # the units that read the TeamClaude key or the host key's
              # public half wait for the credentials
              // lib.genAttrs [ "agave" "agave-setup" "agave-llm-anthropic" ] (_: {
                requires = [ "${name}-secrets.service" ];
                after = [ "${name}-secrets.service" ];
              });
            }
          )
        ];
      };
    }

    (lib.mkIf cfg.enable (
      lib.mkMerge [
        {
          clan.core.vars.generators = {
            # The tenant's age identity: its public half is a recipient of
            # the clan vars (../infra-space/age-recipients.nix), so Agave
            # decrypts what it deploys. Rotating it: regenerate, update the
            # recipient there, `clan vars fix` every machine.
            space-agave-fleet-tenant-age = {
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
            space-agave-fleet-tenant-ssh = {
              files.id_ed25519.restartUnits = [ containerUnit ];
              files."id_ed25519.pub".secret = false;
              runtimeInputs = [ pkgs.openssh ];
              script = ''
                ssh-keygen -q -t ed25519 -N "" -C "agave-fleet tenant" -f "$out"/id_ed25519
              '';
            };
            # The subscription-token prefix (`prefix`, above) is load-bearing, as for every
            # gateway key (../provider-keys.nix): Agave presents as Claude
            # Code (oauthToken) only with a key shaped like a subscription
            # token.
            space-agave-fleet-teamclaude = {
              files.key.restartUnits = [ containerUnit ];
              runtimeInputs = [ pkgs.openssl ];
              script = ''
                printf '%s%s' ${lib.escapeShellArg prefix} "$(openssl rand -hex 32)" > "$out/key"
              '';
            };
          };
        }

        # som's front, egress, gateway client and DNS (options of som's
        # modules only)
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
          hyper.teamclaudeGateway.clientKeys.${name} = "space-agave-fleet-teamclaude";
        })
        (lib.optionalAttrs (options ? hyper.porkbunRecords.records) {
          hyper.porkbunRecords.records = lib.genAttrs hostnames (_: {
            A = config.services.hyperhermes.exposure.publicIPv4;
          });
        })
        # Agave's sync with GitHub's main and its force-push gate, for the
        # alert "Agave sync stale" (../monitoring-alerts.nix): its working
        # copy stopped following main for two days unseen (2026-12-18, an
        # unanswered card held the sync; ./agave-fleet-patches). The probe
        # (./agave-fleet-sync-metrics.sh) runs in the guest as the tenant;
        # here only its well-formed agave_fleet_* lines are kept, so this
        # host reads no file the tenant controls.
        (lib.optionalAttrs (options ? hyper.textfileMetrics) {
          hyper.textfileMetrics.agave-fleet-sync = {
            unit = "agave-fleet-sync-metrics";
            interval = "5min";
            onBoot = "10min";
            keep = "agave_fleet_.*";
            service = {
              description = "Agave's sync with GitHub's main and its force-push gate, for Alloy";
              after = [ containerUnit ];
              path = [
                config.systemd.package
                pkgs.gnugrep
                pkgs.coreutils
              ];
            };
            files = [
              {
                file = "agave-fleet-sync.prom";
                command = ''
                  {
                    systemd-run -M ${name} --wait --pipe --quiet --uid=${tenant} -p RuntimeMaxSec=150 \
                      ${lib.getExe syncMetrics} </dev/null |
                      grep -E '^(# TYPE agave_fleet_[a-z_]+ gauge|agave_fleet_[a-z_]+ [0-9]+)$' ||
                      exit 1 # the last good file stays; its timestamp goes stale
                    echo "# TYPE agave_fleet_sync_probe_last_run_timestamp_seconds gauge"
                    echo "agave_fleet_sync_probe_last_run_timestamp_seconds $(date +%s)"
                  }'';
              }
            ];
          };
        })
      ]
    ))
  ];
}
