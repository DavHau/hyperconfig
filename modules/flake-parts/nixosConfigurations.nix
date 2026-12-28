{ self, lib, inputs, ... }: let
  allSystems = [ "x86_64-linux" "aarch64-linux" ];

  pkgsCross = lib.genAttrs allSystems (
    buildSystem:
      lib.genAttrs allSystems (
        crossSystem:
          import inputs.nixpkgs {
            inherit crossSystem;
            system = buildSystem;
          }
      )
  );

  # som's hermes agents (machines/som/hermes-dashboards.nix): the pocket-id
  # clients hyperhermes' lib.sso.oidcClients derives (one confidential
  # client and one group per agent for its dashboard at
  # https://<agent>.<domain>/, joined by the agent's account(s), the front
  # door's client `hermes`, and the confidential client hermes-serve for
  # every agent's private serve ports, https://<port>.<agent>.<domain>/,
  # with a host-wildcard callback per agent; hyperhermes' dashboards and
  # publish modules say why confidential, why every app login asks for the
  # passkey, and why a pattern is safe).
  somDashboards = import ../../machines/som/hermes-dashboards.nix;
  hermesSso = inputs.hyperhermes.lib.sso;
  somHermesClients = hermesSso.oidcClients {
    inherit (somDashboards) domain accounts frontDoor;
    publish = true;
  };
  # The infra-space agent's dashboard on som (modules/nixos/infra-space/
  # dashboard.nix): one more client and group of the same convention, for
  # the account in its data file. Not in hermes-dashboards.nix: that agent
  # runs in som's container, not on som, and has no serve ports.
  infraSpaceDashboard = import ../nixos/infra-space/dashboard-account.nix;
  infraSpaceAccounts = { ${infraSpaceDashboard.name} = infraSpaceDashboard.account; };
  infraSpaceClients = hermesSso.oidcClients {
    inherit (somDashboards) domain;
    accounts = infraSpaceAccounts;
  };
  # The spaces on som publish their port windows behind the serve ports'
  # login (modules/nixos/spaces/publish.nix): the client hermes-serve gets
  # a callback pattern per space and admits its group space-<name>, which
  # the space's owners (registry.nix) join.
  somSpaces = lib.filterAttrs (_: s: lib.head s.machines == "som") (import ../nixos/spaces/registry.nix);
  spaceGroupOf = name: "space-${name}";
  spaceGroups = lib.foldlAttrs (acc: name: s:
    lib.foldl' (a: o: a // { ${o} = (a.${o} or [ ]) ++ [ (spaceGroupOf name) ]; }) acc (s.owners or [ "dave" ])
  ) { } somSpaces;
  dashboardGroups = lib.zipAttrsWith (_: lib.concatLists) [
    (hermesSso.accountGroups (somDashboards.accounts // infraSpaceAccounts))
    spaceGroups
  ];
  withDashboardGroups = users:
    let
      unknown = lib.filter (a: !(users ? ${a})) (
        lib.concatMap hermesSso.ownersOf (lib.attrValues somDashboards.accounts)
      );
    in
      assert lib.assertMsg (unknown == [ ])
        "machines/som/hermes-dashboards.nix names accounts the oidc instance does not declare: ${toString unknown}";
      lib.mapAttrs (name: u: u // { groups = (u.groups or [ ]) ++ dashboardGroups.${name} or [ ]; }) users;
  # som's public LAN fronts admit any pocket-id account: pocket-id needs a
  # group per client, so every declared user joins `lan-front`.
  lanFrontHosts = import ../../modules/nixos/lan-front/public-hosts.nix;
  withLanFrontGroup = lib.mapAttrs (_: u: u // { groups = (u.groups or [ ]) ++ [ "lan-front" ]; });
  homeNetworks = import ../../home-networks { inherit lib; };
  # zt-eu members outside the clan: authorized at every start of edi's
  # controller (zerotier-autoaccept-zt-eu).
  ztEuAllowedIds = [
    "2f4e835d67" # stefan's laptop (external)
    "49278f6f8c" # Roman's laptop computer-a (his own fleet, joins in its config)
    "9c08b4011b" # Roman's device, requested 2026-12-10, approved by Dave 2026-12-11
  ] ++ map (r: r.ztNodeId) homeNetworks.routers;
  fleetMachines = lib.attrNames (lib.filterAttrs (_: type: type == "directory") (builtins.readDir ../../machines));
in {
  flake =
    let
      clan = (inputs.clan-core.lib.clan {
        inherit self;

        pkgsForSystem = system: import inputs.nixpkgs {
          inherit system;
          config = import ../nixos/nixpkgs-config.nix {inherit lib;};
        };

        specialArgs = {
          inherit inputs pkgsCross self;
        };

        meta.name = "DavClan";
        meta.domain = "d";

        # Vars are encrypted with clan's age backend, decryptable only by
        # the TPM age identities of the infra-space containers on som and
        # amy (../nixos/infra-space/age-recipients.nix). The encrypted store
        # is not in this repo: it is DavHau/hyperconfig-secrets, checked out
        # in each container at CLAN_AGE_STORE_DIR and kept in sync by its
        # `clan` wrapper (../nixos/infra-space/guest.nix).
        vars.settings.secretStore = "age";
        vars.settings.age.externalStore = true;
        vars.settings.recipients.default = lib.attrValues (import ../nixos/infra-space/age-recipients.nix);
        secrets.age.plugins = [ "age-plugin-tpm" ];

        modules = {
          nix-cache = ../../modules/clan/nix-cache;
          wireguard = ../../modules/clan/wireguard;
          ncps = inputs.ncps + "/clanServices/ncps";
          cctl = ../../modules/clan/cctl;
          remote-building = ../../modules/clan/remote-building;
          oidc = ../../modules/clan/oidc;
        };

        # add machines to their hosts
        inventory = {
          machines = {
            installer.tags = [ "wifi-home" ];
            cm-pi.tags = [ "wifi-home" ];
            som.deploy.targetHost = "root@som.d";
            # `clan machines update edi`/`sgp` builds on the machine running
            # it and copies the closure over; neither machine evaluates or
            # builds the flake itself (sgp has 1 vCPU, 1G RAM).
            edi.deploy.buildHost = "localhost";
            sgp.deploy.buildHost = "localhost";
          };

          instances = {
            # Root password on every machine (replaces the deprecated clan
            # `admin` service; its root-password vars were moved over to
            # user-password-root, so the passwords stayed the same).
            user-root = {
              module.name = "users";
              module.input = "clan-core";
              roles.default.tags.all = { };
              roles.default.settings = {
                user = "root";
                prompt = true;
              };
            };
            # The clan-managed zerotier network. Its controller (edi) also
            # bridges the home LANs (../../home-networks): it authorizes the
            # site routers and routes their LANs (../nixos/zt-eu-sites.nix).
            zt-eu = {
              module.name = "zerotier";
              roles.peer.tags.all = {};
              # No routes or DNS from other members, and no connections of
              # theirs through a machine, on every zt* interface.
              roles.peer.extraModules = [
                ../nixos/zerotier-no-ra
                ../nixos/zerotier-no-forward.nix
              ];
              roles.controller.machines.edi = {};
              # Roman adds and removes further devices of his himself, at
              # runtime: ../nixos/zt-member-api (never these ids).
              roles.controller.extraModules = [
                ../nixos/zt-eu-sites.nix
                ../nixos/zt-member-api
                {
                  hyper.ztMemberApi = {
                    interface = "ztxwywyczu";
                    protectedIds = ztEuAllowedIds;
                  };
                }
              ];
              roles.controller.settings.allowedIds = ztEuAllowedIds;
            };
            # clan's age backend ignores vars' restartUnits
            # (../nixos/clan-vars-restart-units.nix does them), on every
            # machine of the inventory.
            clan-vars-restart-units = {
              module.name = "importer";
              module.input = "clan-core";
              roles.default.tags.all = { };
              roles.default.extraModules = [ ../nixos/clan-vars-restart-units.nix ];
            };
            # The ssh client's keepalive default (a last `Host *` with
            # ServerAliveInterval 15 / CountMax 4,
            # ../../hyperhermes/modules/ssh-keepalive.nix), on every
            # machine of the inventory; the containers' guests import it
            # themselves (spaces' guest-base, isolated apps, slots).
            ssh-keepalive = {
              module.name = "importer";
              module.input = "clan-core";
              roles.default.tags.all = { };
              roles.default.extraModules = [ ../../hyperhermes/modules/ssh-keepalive.nix ];
            };
            # Every machine but the installer keeps a mirror of the secrets
            # repo (../nixos/clan-secrets-mirror.nix); the installer only
            # boots from RAM and has no state to keep it in. Taken from
            # ../../machines, so new machines get it too.
            clan-secrets-mirror = {
              module.name = "importer";
              module.input = "clan-core";
              roles.default.machines = lib.genAttrs (lib.remove "installer" fleetMachines) (_: { });
              roles.default.extraModules = [ ../nixos/clan-secrets-mirror.nix ];
            };
            # Dave's Agave reaches every machine but the installer (RAM
            # only, never deployed) through its tunnel
            # (../nixos/agave-tunnel.nix); laptops included.
            agave-tunnel = {
              module.name = "importer";
              module.input = "clan-core";
              roles.default.machines = lib.genAttrs (lib.remove "installer" fleetMachines) (_: { });
              roles.default.extraModules = [ ../nixos/agave-tunnel.nix ];
            };
            dave-user = { #
              module.name = "users";
              roles.default.tags.all = { }; #
              roles.default.settings = {
                user = "dave"; #
                groups = [
                  "wheel" # Allow using 'sudo'
                  "networkmanager" # Allows to manage network connections.
                  "video" # Allows to access video devices.
                  "input" # Allows to access input devices.
                ];
              };
            };
            joy-user = {
              module.name = "users";
              roles.default.machines.joy = {};
              roles.default.settings = {
                user = "joy";
                groups = [
                  "wheel" # Allow using 'sudo'
                  "networkmanager" # Allows to manage snetwork connections.
                  "video" # Allows to access video devices.
                  "input" # Allows to access input devices.
                ];
              };
            };
            wifi-home = {
              module.name = "wifi";
              module.input = "clan-core";
              roles.default.settings.networks.home = {};
              roles.default.tags.wifi-home = {};
              roles.default.extraModules = [ ../nixos/wifi-secrets-mode.nix ];
            };
            nix-cache = {
              module.name = "nix-cache";
              module.input = "self";
              roles.server.machines = {
                amy = { };
                som = { };
                vit = { };
                bam = { };
              };
              roles.client.tags.all = { };
            };
            # TODO: enable backups again
            dave-backup = {
              module.name = "borgbackup";
              module.input = "clan-core";
              # nas.d (yggdrasil), not `nas` (192.168.194.2 on the old
              # zerotier net af415e486f4514ce, whose external controller
              # denies som since som's 2026-12-11 reboot). Same server,
              # same key.
              roles.server.machines.nas.settings.address = "nas.d";
              roles.client.machines.amy = {};
              # som: the hermes agents' homes and state, nightly
              # (modules/nixos/hermes-agents-backup).
              roles.client.machines.som = {};
              # edi: the login accounts and passkeys (pocket-id), Grafana's
              # database, the zerotier controller. bam: Vikunja, Nextcloud.
              # Their databases: ../nixos/{postgres-dumps,backup-dumps.nix}.
              roles.client.machines.edi = {};
              roles.client.machines.bam = {};
              roles.client.settings.exclude = import ../backup-exclude.nix ++ [
                # rewritten every few seconds; borg fails on a file that
                # changes under it
                "/var/lib/zerotier-one/metrics.prom"
              ];
              roles.server.settings.directory = "/pool11/enc/clan-backup";
            };
            sshd = {
              module.name = "sshd";
              module.input = "clan-core";
              roles.server.tags.all = {};
              # Fleet-wide `agent` account (sbox ssh identity); reaches all
              # machines through this all-tags instance. infra-space's
              # fleet root key rides along the same way, in a key file of
              # its own (fleet-access.nix says why).
              roles.server.extraModules = [
                ../../modules/nixos/agent-user.nix
                ../../modules/nixos/infra-space/fleet-access.nix
              ];
              # Root on every machine.
              roles.server.settings.authorizedKeys = import ../admin-ssh-keys.nix;
              roles.client.tags.all = {};
            };
            remote-building = {
              module.name = "remote-building";
              module.input = "self";
              roles.builder.machines.som = {};
              roles.client.machines.amy.settings.barToggle = true;
            };

            # Pocket ID at id.davhau.com (modules/clan/oidc). som's hermes
            # dashboards sign in with hermes' own OIDC login, one confidential
            # client and group hermes-<agent> per agent, and the agents'
            # private serve ports with client hermes-serve, open to those
            # groups, all derived from machines/som/hermes-dashboards.nix
            # (hyperhermes' lib.sso.oidcClients). The
            # `hermes` group opens som's front door (the redirect at
            # hermes.davhau.com) and the mail owner page.
            oidc = {
              module.name = "oidc";
              module.input = "self";
              roles.server.machines.edi.settings = {
                appUrl = "https://id.davhau.com";
                appName = "DavHau";
                logo = ../../assets/davhau-avatar.png;
                users = withLanFrontGroup (withDashboardGroups {
                  dave = {
                    email = "need-more-ram@davhau.com";
                    displayName = "Dave";
                    admin = true;
                    groups = [ "apps" "hermes" "stats" "voices" "voice" "pds" ];
                  };
                  stefan = { displayName = "Stefan"; groups = [ "hermes" ]; };
                  pinpox = { displayName = "Pinpox"; groups = [ "hermes" ]; };
                  adam = { displayName = "Adam"; groups = [ "hermes" ]; };
                  j = { displayName = "J"; groups = [ "hermes" ]; };
                  willi = { displayName = "Willi"; groups = [ "hermes" ]; };
                  domi = { displayName = "Domi"; groups = [ "hermes" ]; };
                  # `usage`: the TeamClaude usage pages at stats.davhau.com/usage/,
                  # nothing else of Grafana (modules/nixos/monitoring-grafana-sso.nix).
                  rti = { displayName = "Rti"; groups = [ "hermes" "usage" ]; };
                  chris = { displayName = "Chris"; groups = [ "hermes" ]; };
                  b3x = { displayName = "B3x"; groups = [ "hermes" ]; };
                  egg = { displayName = "Egg"; groups = [ "hermes" ]; };
                  momentum = { displayName = "Momentum"; groups = [ "hermes" ]; };
                  # `pds`: his own account on our PDS, the sign-in to his Agave
                  # (docs/agave-roman.md).
                  roman = { displayName = "Roman"; groups = [ "hermes" "pds" ]; };
                  daniel = { displayName = "Daniel"; groups = [ "hermes" ]; };
                  # TODO(janine's email): unknown, so none set (pocket-id's
                  # email is optional here, like the others'); add hers here.
                  janine = { displayName = "Janine"; groups = [ "hermes" ]; };
                  # TODO(wolfgang's and anke's email): unknown, none set; add here.
                  wolfgang = { displayName = "Wolfgang"; groups = [ "hermes" ]; };
                  anke = { displayName = "Anke"; groups = [ "hermes" ]; };
                  # TODO(wiwo's email): unknown, none set; add here.
                  wiwo = { displayName = "Wiwo"; groups = [ "hermes" ]; };
                  nico = { displayName = "Nico"; groups = [ "apps" ]; };
                  # Torrent services only (webtor, bitmagnet, tribler, jackett,
                  # subtitles: the lan-front group every account gets); no `hermes`.
                  philon = { displayName = "Philon"; };
                  hsjobeki = { displayName = "Hsjobeki"; };
                  # The lan-front services plus his own hermes agent (no vault).
                  amunsen = { displayName = "Amunsen"; groups = [ "hermes" ]; };
                  # The coding agent's account for end-to-end login tests
                  # (`pocket-id-enroll agent` on edi gives it a one-time
                  # session, no passkey needed). In `hermes` on purpose: it
                  # owns no agent, so it exercises the front door's 403 path.
                  agent = { email = "agent@davhau.com"; displayName = "Agent"; groups = [ "apps" "hermes" ]; };
                });
              };
              roles.client.machines.bam.settings.clients = {
                nextcloud = {
                  name = "Nextcloud";
                  callbackURLs = [ "https://nc.davhau.com/apps/user_oidc/code" ];
                  allowedGroups = [ "apps" ];
                };
                vikunja = {
                  name = "Vikunja";
                  callbackURLs = [ "https://tasks.davhau.com/auth/openid/davhau" ];
                  allowedGroups = [ "apps" ];
                };
              };
              roles.client.machines.cm-pi.settings.clients.home-assistant = {
                name = "Home Assistant";
                callbackURLs = [ "https://bearhouse.davhau.com/auth/oidc/callback" ];
                public = true;
                allowedGroups = [ "apps" ];
              };
              # som's oauth2-proxy front door `hermes`: hermes.davhau.com
              # (redirects to the account's dashboard), whose client the agent
              # mail owner page shares (hyperhermes' mail module, its own
              # oauth2-proxy, its own callback), the private serve
              # ports' oauth2-proxy (hermes-serve), plus one client per agent
              # dashboard, and infra-space's (from its own data file).
              roles.client.machines.som.settings.clients = somHermesClients // infraSpaceClients // {
                ${hermesSso.publishClientId} = somHermesClients.${hermesSso.publishClientId} // {
                  callbackURLs = somHermesClients.${hermesSso.publishClientId}.callbackURLs
                    ++ lib.mapAttrsToList (name: _: "https://*.${name}.${somDashboards.domain}${hermesSso.publishLoginPrefix}/callback") somSpaces;
                  allowedGroups = somHermesClients.${hermesSso.publishClientId}.allowedGroups
                    ++ map spaceGroupOf (lib.attrNames somSpaces);
                };
                # som's public LAN fronts (modules/nixos/lan-front): one
                # oauth2-proxy for <site>.davhau.com, any pocket-id account
                # (group lan-front, given to every user above).
                lan-front = {
                  name = "som services";
                  callbackURLs = lib.mapAttrsToList (_: host: "https://${host}/oauth2/callback") lanFrontHosts;
                  pkce = true;
                  allowedGroups = [ "lan-front" ];
                };
                # The voice unlock app at voice.davhau.com (som's
                # voice-gateway, modules/nixos/voice-gateway), Dave only.
                voice = {
                  name = "Voice unlock";
                  callbackURLs = [ "https://voice.davhau.com/callback" ];
                  pkce = true;
                  allowedGroups = [ "voice" ];
                };
                # Sign-in to our atproto PDS (machines/som/atproto-pds.nix,
                # the button on its login page; tranquil's fixed callback).
                # The group only opens the PDS's door: each account there
                # takes exactly one user's id, and an id without an account
                # gets a sign-up page that wants an invite code.
                # A passkey tap on every sign-in (unless one happened at
                # id.davhau.com in the last minute): a PDS sign-in grants Agave,
                # which runs the fleet, so a link someone else started must
                # never complete silently on his live pocket-id session.
                atproto-pds = {
                  name = "atproto PDS";
                  callbackURLs = [ "https://pds.davhau.com/oauth/sso/callback" ];
                  pkce = true;
                  allowedGroups = [ "pds" ];
                  requiresReauthentication = true;
                };
                hermes = somHermesClients.hermes // {
                  callbackURLs = somHermesClients.hermes.callbackURLs ++ [
                    "https://mailgate.${somDashboards.frontDoor}/oauth2/callback"
                  ];
                };
              };
              # Grafana at stats.davhau.com (modules/nixos/monitoring-grafana-sso.nix):
              # `stats` = server admin, `usage` = the usage pages only.
              roles.client.machines.edi.settings.clients.grafana = {
                name = "Grafana";
                callbackURLs = [ "https://stats.davhau.com/login/generic_oauth" ];
                pkce = true;
                allowedGroups = [ "stats" "usage" ];
              };
              # vit's TTS voice picker at voices.davhau.com, Dave only
              # (modules/nixos/wyoming-local-speech/voices-sso.nix).
              roles.client.machines.edi.settings.clients.voices = {
                name = "Voices";
                callbackURLs = [ "https://voices.davhau.com/oauth2/callback" ];
                pkce = true;
                allowedGroups = [ "voices" ];
              };
            };

            p2p-ssh-iroh = {
              module.name = "p2p-ssh-iroh";
              module.input = "clan-core";
              roles.server.tags.all = {};
              # A dumbpipe that keeps listening.
              roles.server.extraModules = [ ../nixos/p2p-ssh-iroh ];
            };

            # VPNs
            # The overlay over all the other VPNs: one address per machine,
            # peered over every underlay. Patched for no-transit
            # (`hyper.yggdrasil.noTransit`, on for the roaming laptops):
            # ../nixos/yggdrasil.
            yggdrasil = {
              roles.default.tags = ["all"];
              roles.default.extraModules = [ ../nixos/yggdrasil ];
              # clan's default minus container/VM veths and bridges.
              roles.default.settings.multicastInterfaces =
                import ../nixos/yggdrasil/multicast-interfaces.nix { inherit lib; };
            };
            wg-casa = {
              module.name = "wireguard";
              module.input = "self";
              roles.controller = {
                machines.nas.settings = {

                  ipv4.enable = true;
                  ipv4.address = "10.42.1.1/24";

                  externalPeers = {
                    dave-handy = {
                      allowInternetAccess = true;
                      ipv4.address = "10.42.1.50/32";
                    };
                    papa-handy = {
                      allowInternetAccess = true;
                      ipv4.address = "10.42.1.51/32";
                    };
                    papa-laptop = {
                      allowInternetAccess = true;
                      ipv4.address = "10.42.1.52/32";
                    };
                    papa-tv-stick = {
                      allowInternetAccess = true;
                      ipv4.address = "10.42.1.53/32";
                    };
                  };
                };
                settings = {
                  # Public endpoint where this controller can be reached
                  endpoint = "wg-casa.bruch-bu.de";
                  # Optional: Change the UDP port (default: 51820)
                  port = 51820;
                };
              };
            };
            wg-edi = {
              module.name = "wireguard";
              module.input = "clan-core";
              roles.controller.machines.edi.settings = {
                endpoint = "casa.bruch-bu.de";
                # Different port from wg-casa (which lives on the same NAT/WAN IP)
                port = 51821;
              };
              roles.peer.machines = lib.genAttrs [
                "amy" "bam" "cm-pi" "joy" "nas"
                "vit" "installer"
              ] (_: { });
            };
            # Fast local star for the vault NFS traffic: bam is the controller
            # with its LAN address as endpoint, so peers exchange traffic with
            # bam directly over the LAN (no hairpin through a remote hub, unlike
            # wg-edi). Kernel WireGuard - saturates 2.5GbE where the userspace
            # meshes (yggdrasil ~365 Mbit/s measured) cap out. The wg key list
            # doubles as the NFS mount ACL (see modules/nixos/vault-nfs-server.nix).
            wg-vault = {
              module.name = "wireguard";
              module.input = "self";
              roles.controller.machines.bam.settings = {
                # bam's static LAN alias (not the DHCP lease, which has
                # changed before; not provider IPv6, which rotates). Defined
                # in modules/nixos/vault-nfs-server.nix.
                endpoint = "192.168.8.250";
                # 51820/51821/51822 are taken by wg-casa/wg-edi/vibepn.
                port = 51823;
              };
              roles.peer.machines = lib.genAttrs [ "amy" "vit" "som" ] (_: { });
            };

            # clan-core monitoring: Alloy on every machine pushes metrics
            # (Mimir) and journal logs (Loki) to edi over zt-eu (edi.d);
            # Grafana at http://edi.d/grafana/. The service sets no retention,
            # so the server role adds it plus a loopback ring fix. Alerts
            # (Grafana unified alerting, Telegram) live in monitoring-alerts.nix;
            # clients tune Alloy's uploads (monitoring-client.nix: timeouts,
            # backoff, frugal laptops), add ZFS pool health and capacity for
            # its pool rules, disk health (disk-health/), and the recurring tasks' freshness
            # (recurring-tasks/).
            monitoring = {
              module.name = "monitoring";
              module.input = "clan-core";
              roles.client.tags.all = {};
              roles.client.extraModules = [
                ../../modules/nixos/monitoring-client.nix
                ../../modules/nixos/monitoring-zfs-pools.nix
                ../../modules/nixos/zfs-growth
                ../../modules/nixos/unit-restarts
                ../../modules/nixos/disk-health
                ../../modules/nixos/io-stalls
                ../../modules/nixos/recurring-tasks
              ];
              roles.server.machines.edi.settings.grafana.enable = true;
              roles.server.extraModules = [
                ../../modules/nixos/monitoring-server.nix
                ../../modules/nixos/monitoring-alerts.nix
                ../../modules/nixos/monitoring-alert-digest
                # the decision brief's sender (infra-space/decisions.nix)
                ../../modules/nixos/telegram-send
                ../../modules/nixos/monitoring-teamclaude
                ../../modules/nixos/monitoring-exec-usage.nix
              ];
            };
          };
        };
      });
    in
      {
        inherit (clan.config) clanInternals nixosConfigurations;
        clan = clan.config;
      };
}
