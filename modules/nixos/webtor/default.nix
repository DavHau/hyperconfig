# Webtor self-hosted (torrent streaming/downloading web app: one OCI
# image, s6 inside, ghcr.io/webtor-io/self-hosted) on som. Imported by som
# only: it wires into som's own mechanisms (mullvad-egress, lan-front,
# hyperhermes, clan state backup).
#
#   - Container: rootless podman as the static user `webtor` (uid below),
#     image pinned by tag and digest (`image`; the weekly inputs bump
#     follows upstream's releases, ../infra-space/inputs-bump/pins.json).
#     Its network is pasta: every packet the container sends to the world
#     leaves from a socket of uid `webtor` on this host.
#   - Egress: uid `webtor` is Mullvad-tunneled on the crawler tunnel
#     (../mullvad-egress `crawler`: uid rules, kill switch on the uplink), so torrent peers, trackers, DHT
#     and HTTP fetches leave from Mullvad's exit or not at all. Off the
#     tunnel the `webtor-egress` nftables table below refuses the uid
#     everything (LAN, meshes, this host's loopback, which pasta maps as
#     the container's gateway) but the tunnel's resolver and replies on
#     its own published port. DNS: pasta forwards the container's to the
#     host's resolver of the unit, which mullvad-egress' dns.services
#     confinement makes the tunnel's (127.0.0.153). The failover restarts
#     the container on an exit change (restartOnExitChange).
#   - Storage: /data (download cache, disposable) on `dataDataset`
#     (nobackup, with a quota; the autocleaner keeps it under it);
#     /pgdata and /storage (accounts, library, vault, .torrent files: not
#     disposable; /storage needs xattrs, ZFS xattr=sa) on `stateDataset`,
#     a snapshotted dataset in clan state `webtor` (som's nightly borg),
#     with a pg_dumpall taken before each backup, and `stateQuota`: every
#     agent can write there (vault pledges, torrent uploads), so it must
#     not fill the pool or bloat the backup. Both quotas are set at create
#     and re-applied on every start of the storage units.
#   - HTTP: the container publishes 8080 on 127.0.0.1:`backendPort` only;
#     ../lan-front serves it on `port` to the LAN, infra-space and every
#     noLan hermes agent (Host allowlist, no login) and, at `publicHost`,
#     behind pocket-id (any pocket-id user). DOMAIN is the public https
#     name: links and the Secure session cookie follow it, so people use
#     the public URL (a browser on http://som.lan:<port> gets CSRF errors);
#     agents use the API with a key on the LAN port.
#   - Auth: Webtor's one administrator account, ADMIN_PASSWORD from the
#     clan vars generator webtor-admin (Dave: `clan vars get som
#     webtor-admin/password`), ONLY_AUTHORIZED: pocket-id first, then
#     that password. The agents' API key (generator webtor-api, a UUID) is
#     written into Webtor's access_token table for the admin account by
#     webtor-api-key after each start; agents get it as WEBTOR_API_KEY.
#   - Resources: --cgroups=disabled keeps the container's processes in the
#     unit's cgroup, so its CPU/memory/IO limits and low priority apply.
#   - Agents: the `webtor` skill (./skill/SKILL.md).
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.hyper.webtor;
  egress = config.hyper.mullvadEgress;
  # The crawler tunnel's interface (wg-mullvad until a machine sets one).
  tunnelIface = egress.tunnels.${egress.crawler}.interface;
  user = "webtor";
  uid = 1227; # ../vault-ids.nix ladder
  # Container uids 1..65535 (postgres, nginx, ... inside) on the host;
  # none of them has a socket outside the container's network namespace.
  subIdStart = 1879048192; # 0x70000000, ../vault-ids.nix
  unit = "podman-webtor";
  backend = "127.0.0.1:${toString cfg.backendPort}";
  vars = config.clan.core.vars.generators;
  podman = config.virtualisation.podman.package;
  podmanEnv = {
    HOME = cfg.home;
    XDG_RUNTIME_DIR = "/run/user/${toString uid}";
  };
  skill = inputs.hyperhermes.lib.mkAgentSkill pkgs {
    name = "webtor";
    src = lib.fileset.toSource {
      root = ./skill;
      fileset = ./skill/SKILL.md;
    };
  };
  dataDir = "${cfg.home}/data";
  stateDir = "${cfg.home}/state";
  storageUnit =
    name: ds: dir: quota:
    {
      description = "Webtor's ZFS dataset ${name}";
      after = [ "zfs-mount.service" ];
      path = [
        config.boot.zfs.package
        pkgs.util-linux
        pkgs.coreutils
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -eu
        ds=${lib.escapeShellArg ds}
        dir=${lib.escapeShellArg dir}
        if ! zfs list -H -o name "$ds" >/dev/null 2>&1; then
          zfs create -o mountpoint="$dir" -o xattr=sa -o setuid=off -o devices=off \
            ${lib.optionalString (quota != null) "-o quota=${lib.escapeShellArg quota}"} "$ds"
        fi
        if [ "$(zfs get -H -o value mountpoint "$ds")" != "$dir" ]; then
          echo "webtor-storage: $ds is not mounted at $dir (mountpoint)" >&2
          exit 1
        fi
        [ "$(zfs get -H -o value xattr "$ds")" = sa ] || zfs set xattr=sa "$ds"
        ${lib.optionalString (quota != null) ''
          if [ "$(zfs get -H -p -o value quota "$ds")" != "$(numfmt --from=iec ${lib.escapeShellArg quota})" ]; then
            zfs set quota=${lib.escapeShellArg quota} "$ds"
          fi
        ''}
        if [ "$(zfs get -H -o value mounted "$ds")" != yes ]; then
          zfs mount "$ds"
        fi
        mountpoint -q "$dir"
        chown ${user}:${user} "$dir"
        chmod 0700 "$dir"
      '';
    };
  # As uid webtor, in the running container: root inside is webtor.
  inContainer = pkgs.writeShellScript "webtor-exec" ''
    exec ${lib.getExe podman} exec -i webtor "$@"
  '';
in
{
  imports = [ ../lan-front ];

  options.hyper.webtor = {
    enable = lib.mkEnableOption "Webtor self-hosted (torrent streaming) for the LAN, the hermes agents and pocket-id users";
    image = lib.mkOption {
      type = lib.types.str;
      # inputs bump: pins.json `webtor`
      default = "ghcr.io/webtor-io/self-hosted:2.2.3@sha256:0aa8bff5ca4b7ef13290e87d3c45f442e56ecc6074350271ff60441afe56bfc0";
      description = "Image reference, tag and digest (the digest decides).";
    };
    home = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/webtor";
      description = "Home of `webtor` (podman's image store) and parent of the datasets' mountpoints.";
    };
    dataDataset = lib.mkOption {
      type = lib.types.str;
      example = "zroot/root/nobackup/webtor-data";
      description = "ZFS dataset for /data (download cache): unbacked, with `dataQuota`.";
    };
    dataQuota = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[KMGT]";
      default = "200G";
      description = "ZFS quota of `dataDataset`.";
    };
    stateDataset = lib.mkOption {
      type = lib.types.str;
      example = "zroot/root/webtor";
      description = "ZFS dataset for /pgdata and /storage: snapshotted and backed up (clan state `webtor`), with `stateQuota`.";
    };
    stateQuota = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[KMGT]";
      default = "100G";
      description = "ZFS quota of `stateDataset` (every agent writes there; it is backed up).";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3340;
      description = "Port nginx serves Webtor on (LAN, agents, infra-space).";
    };
    backendPort = lib.mkOption {
      type = lib.types.port;
      default = 3341;
      description = "Loopback port the container publishes 8080 on (pasta, as uid webtor).";
    };
    publicHost = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Public name behind pocket-id (../lan-front); also Webtor's DOMAIN.";
    };
    agents = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Hermes agents given WEBTOR_URL and WEBTOR_API_KEY (the agents' key, the admin account's library).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.publicHost != null;
        message = "hyper.webtor.publicHost: DOMAIN is the public https name (a plain-http DOMAIN would put the session cookie on http).";
      }
    ];

    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
      home = cfg.home;
      createHome = true;
      homeMode = "0700";
      # rootless podman needs a user manager and /run/user/<uid>
      linger = true;
      subUidRanges = [
        {
          startUid = subIdStart;
          count = 65536;
        }
      ];
      subGidRanges = [
        {
          startGid = subIdStart;
          count = 65536;
        }
      ];
    };
    users.groups.${user}.gid = uid;

    # Dave's login (after pocket-id) and the container's env file.
    clan.core.vars.generators.webtor-admin = {
      files.password.deploy = false;
      files.env = {
        owner = user;
        restartUnits = [ "${unit}.service" ];
      };
      runtimeInputs = [
        pkgs.pwgen
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        pwgen -s 32 1 | tr -d '\n' > "$out"/password
        {
          printf 'ADMIN_PASSWORD=%s\n' "$(cat "$out"/password)"
          # torrent-store's record key (private trackers), kept across
          # image upgrades (README: Private torrents)
          printf 'PRIVATE_TRACKERS_KEY=%s\n' "$(openssl rand -hex 32)"
        } > "$out"/env
      '';
    };
    # The hermes agents' API key (Bearer), a row of Webtor's access_token.
    clan.core.vars.generators.webtor-api = {
      # The agents read it at start (secretEnv): a new key restarts them too.
      files.key.restartUnits = [
        "webtor-api-key.service"
      ]
      ++ map (a: "hermes-agent-${a}.service") cfg.agents;
      runtimeInputs = [ pkgs.util-linux pkgs.coreutils ];
      script = ''
        uuidgen -r | tr -d '\n' > "$out"/key
      '';
    };

    systemd.services.webtor-storage-data = storageUnit "data" cfg.dataDataset dataDir cfg.dataQuota;
    systemd.services.webtor-storage-state = (storageUnit "state" cfg.stateDataset stateDir cfg.stateQuota) // {
      postStart = ''
        install -d -o ${user} -g ${user} -m 0700 ${stateDir}/pgdata ${stateDir}/storage ${stateDir}/dump
      '';
    };

    virtualisation.podman.enable = true;
    virtualisation.oci-containers.containers.webtor = {
      inherit (cfg) image;
      pull = "missing";
      podman.user = user;
      ports = [ "${backend}:8080" ];
      volumes = [
        "${dataDir}:/data"
        "${stateDir}/pgdata:/pgdata"
        "${stateDir}/storage:/storage"
      ];
      environmentFiles = [ vars.webtor-admin.files.env.path ];
      environment = {
        DOMAIN = "https://${cfg.publicHost}";
        ONLY_AUTHORIZED = "true";
        USE_EMBED = "false";
        DISABLE_EMBED = "true";
        # /data has the dataset's quota as its size (statfs): clean from
        # 15% free (30G of 200G) until 30% is.
        CLEANER_KEEP_FREE = "15%";
        CLEANER_FREE = "30%";
      };
      extraOptions = [
        # the container's processes stay in the unit's cgroup (limits below)
        "--cgroups=disabled"
        # DNS: the container asks pasta at 169.254.1.1, pasta asks the
        # tunnel's resolver (never /etc/resolv.conf's, which depends on
        # the mount namespace of podman's pause process); no gateway
        # mapping to this host's loopback.
        "--network=pasta:--dns-forward,169.254.1.1,--dns-host,127.0.0.153,--no-map-gw"
        "--dns=169.254.1.1"
      ];
    };

    systemd.services.${unit} = {
      requires = [
        "webtor-storage-data.service"
        "webtor-storage-state.service"
      ];
      after = [
        "webtor-storage-data.service"
        "webtor-storage-state.service"
      ];
      serviceConfig = {
        # the s6 tree inside answers SIGTERM slowly (postgres shutdown)
        TimeoutStopSec = lib.mkForce 180;
        RestartSec = 15;
        # Low priority; som is busy. Transcoding (ffmpeg) is capped by these.
        MemoryHigh = "6G";
        MemoryMax = "8G";
        CPUQuota = "400%";
        CPUWeight = 20;
        IOWeight = 20;
        Nice = 10;
        OOMScoreAdjust = 500;
        TasksMax = 4096;
      };
    };

    # The agents' key into the admin account (created as Webtor creates it
    # at a login: email "admin"), name hermes-agents, read and write.
    systemd.services.webtor-api-key = {
      description = "Webtor: the hermes agents' API key";
      wantedBy = [ "${unit}.service" ];
      after = [ "${unit}.service" ];
      bindsTo = [ "${unit}.service" ];
      environment = podmanEnv;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = user;
        LoadCredential = [ "key:${vars.webtor-api.files.key.path}" ];
        TimeoutStartSec = "15min";
      };
      path = [ pkgs.coreutils ];
      # psql terse and quiet, its output dropped: an error's DETAIL/LINE
      # context would echo the key into the journal.
      script = ''
        set -eu
        key=$(cat "$CREDENTIALS_DIRECTORY/key")
        case "$key" in *[!0-9a-f-]*|"") echo "webtor-api-key: bad key" >&2; exit 1 ;; esac
        sql="SET log_min_error_statement = panic;
        INSERT INTO \"user\" (email) VALUES ('admin') ON CONFLICT (email) DO NOTHING;
        INSERT INTO access_token (token, user_id, name, scope)
          SELECT '$key', user_id, 'hermes-agents', '{api:read,api:write}' FROM \"user\" WHERE email = 'admin'
          ON CONFLICT (user_id, name) DO UPDATE SET token = EXCLUDED.token, scope = EXCLUDED.scope, expires_at = NULL;"
        # web-ui migrates the schema at its first start: wait for the table.
        for _ in $(seq 1 120); do
          if ${inContainer} su -s /bin/sh postgres -c "psql -d app -v ON_ERROR_STOP=1 -qtAc 'SELECT 1 FROM access_token LIMIT 0'" >/dev/null 2>&1; then
            if printf '%s\n' "$sql" | ${inContainer} su -s /bin/sh postgres -c "psql -d app -v VERBOSITY=terse -v ON_ERROR_STOP=1 -q" >/dev/null 2>&1; then
              exit 0
            fi
            echo "webtor-api-key: writing the key into access_token failed (psql output suppressed)" >&2
            exit 1
          fi
          sleep 5
        done
        echo "webtor-api-key: no access_token table after 10 min" >&2
        exit 1
      '';
    };

    # Backup: the state dataset (borg, clan state), with a consistent
    # database dump next to the live files.
    clan.core.state.webtor = {
      folders = [ stateDir ];
      preBackupScript = "${config.systemd.package}/bin/systemctl start webtor-pgdump.service";
    };
    systemd.services.webtor-pgdump = {
      description = "Webtor: pg_dumpall for the backup";
      environment = podmanEnv;
      serviceConfig = {
        Type = "oneshot";
        User = user;
        UMask = "0077";
      };
      script = ''
        set -eu
        if ! ${lib.getExe podman} container exists webtor; then
          echo "webtor-pgdump: container not running, keeping the last dump" >&2
          exit 0
        fi
        ${inContainer} su -s /bin/sh postgres -c pg_dumpall > ${stateDir}/dump/all.sql.new
        mv ${stateDir}/dump/all.sql.new ${stateDir}/dump/all.sql
      '';
    };

    # Egress: Mullvad only (uid rules + kill switch) on the crawler tunnel
    # (hyper.mullvadEgress.crawler, like bitmagnet and tribler: its packet
    # rate must not get the default tunnel's key refused), the tunnels'
    # DNS, restarted on an exit change (torrent peers learned the old one).
    hyper.mullvadEgress = {
      tunnels.${egress.crawler} = {
        users = [ user ];
        restartOnExitChange = [ unit ];
      };
      dns.services = [ unit ];
    };
    # Off the tunnel, uid webtor (pasta's sockets: everything the
    # container sends) gets nothing but the tunnel's resolver and the
    # replies of its published port: no LAN, no mesh, no host loopback.
    networking.nftables.tables.webtor-egress = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          meta skuid ${toString uid} jump webtor
        }
        chain webtor {
          oifname "${tunnelIface}" accept
          ct state established,related accept
          ip daddr 127.0.0.153 meta l4proto { tcp, udp } th dport 53 accept
          meta l4proto tcp reject with tcp reset
          reject with icmpx admin-prohibited
        }
      '';
    };

    # Front: streams of large files, uploads of .torrent files, Webtor's
    # own session cookie on the public vhost (the gate's never).
    hyper.lanFront.sites.webtor = {
      inherit (cfg) port publicHost;
      passCookies = [ "session" ];
      locations."/" = {
        proxyPass = "http://${backend}";
        proxyWebsockets = true;
        extraConfig = ''
          proxy_buffering off;
          proxy_request_buffering off;
          proxy_read_timeout 6h;
          proxy_send_timeout 6h;
          client_max_body_size 64m;
          proxy_max_temp_file_size 0;
        '';
      };
    };

    services.hyperhermes.skillDirs = [ "${skill}/share/skills" ];
    services.hyperhermes.agents = lib.genAttrs cfg.agents (_: {
      environment.WEBTOR_URL = "http://127.0.0.1:${toString cfg.port}";
      secretEnv.WEBTOR_API_KEY = vars.webtor-api.files.key.path;
    });
    hyper.infraSpace.guestModules = lib.optional config.hyper.infraSpace.hermes {
      infraSpace.hermes.extraSkills = [ skill ];
    };
  };
}
