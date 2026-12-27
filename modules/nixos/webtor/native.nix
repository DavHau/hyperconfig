# Webtor without podman (`hyper.webtor.native`, ./default.nix): the
# services of the self-hosted image as systemd units of the static user
# `webtor`, built from source (../../../pkgs/webtor, each at the commit the
# pinned image carries), configured as the image's s6 run scripts do
# (github.com/webtor-io/self-hosted at that tag). What ./default.nix
# shares with the container (datasets, egress, front, tokens, provision,
# backup) is unchanged; here only what the container held:
#   - Units: webtor-<component>.service, all in webtor.target and
#     webtor.slice (the container's CPU/memory/IO limits and low priority,
#     for all of them together), each hardened (read-only system, its own
#     /tmp, no capabilities). Not started: video-info and
#     subtitle-translate (no OpenSubtitles/LLM key, as in the container).
#   - Loopback: the container's private ports are this host's loopback
#     ports in ./native-names.nix. Only root and uid webtor may connect to
#     them, and only uid webtor may answer on them (a listener of another
#     uid, bound while a unit is down, gets no handshake through), so no
#     other account reaches redis, NATS, the S3 store or the internal APIs
#     (torrent-http-proxy trusts 127.0.0.1 callers). The inner nginx
#     (nginx-vod: the VOD server and the image's :8080 front) listens on
#     `backendPort`, which only nginx (../lan-front) and webtor may dial.
#   - State: PostgreSQL is this host's (services.postgresql): role
#     `webtor` (password over TCP for the Go services, whose driver dials
#     TCP only; peer over the socket for provision and dumps), databases
#     in ./native-names.nix. The S3 store (versitygw, posix backend:
#     objects are files with xattrs) on `stateDir`/storage, the download
#     cache on `dataDir`, as the container's /storage and /data. redis and
#     NATS (JetStream in memory) are caches, in RuntimeDirectory.
#   - Secrets (clan vars): PRIVATE_TRACKERS_KEY (webtor-admin, only
#     torrent-store reads it; ADMIN_PASSWORD is unset everywhere: pocket-id
#     is the login), SESSION_SECRET (webtor-session), and webtor-internal:
#     the services' shared API key/secret, the S3 key pair and the
#     postgres password (the image generated these inside the container).
#   - Scheduled jobs: the image's crontab as timers.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.webtor;
  user = "webtor";
  names = import ./native-names.nix;
  transcodeEnv = import ./transcode-env.nix { inherit lib pkgs cfg; };
  p = names.ports;
  webtor = pkgs.callPackage ../../../pkgs/webtor { };
  vars = config.clan.core.vars.generators;
  dataDir = "${cfg.home}/data";
  storageDir = "${cfg.home}/state/storage";
  lo = "127.0.0.1";
  pgPort = config.services.postgresql.settings.port;
  buckets = {
    vault = "vault";
    posters = "posters";
    subtitles = "subtitles";
    thumbnails = "thumbnails";
    subtitle-translate = "subtitle-translate";
    video-info = "video-info";
    torrent-store = "torrent-store";
  };
  # Ports of services that are not started: their names must resolve in
  # torrent-http-proxy's route table; nothing listens there.
  offPort = {
    subtitle-translate = 3364;
    video-info = 3365;
  };
  host = n: port: {
    "${n}_SERVICE_HOST" = lo;
    "${n}_SERVICE_PORT" = toString port;
  };
  # self-hosted's common.template.env, with this host's addresses
  common =
    {
      USE_PPROF = "false";
      USE_PROBE = "false";
      USE_PROM = "false";
      DATA_DIR = dataDir;
      STORAGE_DIR = storageDir;
      AWS_ENDPOINT = "http://${lo}:${toString p.s3}";
      AWS_REGION = "us-east-1";
      AWS_NO_SSL = "true";
      AWS_POSTER_CACHE_BUCKET = buckets.posters;
      AWS_USER_SUBTITLE_BUCKET = buckets.subtitles;
      AWS_THUMBNAIL_BUCKET = buckets.thumbnails;
      VAULT_AWS_BUCKET = buckets.vault;
      SUBTITLE_TRANSLATE_AWS_BUCKET = buckets.subtitle-translate;
      VIDEO_INFO_AWS_BUCKET = buckets.video-info;
      TORRENT_STORE_AWS_BUCKET = buckets.torrent-store;
      DEFAULT_TRACKERS = lib.concatStringsSep "," cfg.trackers;
      USE_INTERNAL_TORRENT_HTTP_PROXY = "true";
      PG_HOST = lo;
      PG_PORT = toString pgPort;
      PG_USER = user;
      PG_DATABASE = names.db.app;
      VAULT_PG_DATABASE = names.db.vault;
      USE_VAULT = "true";
      ENFORCE_SESSION_IP = "false";
      GIN_MODE = "release";
      DOMAIN = "https://${cfg.publicHost}";
      ONLY_AUTHORIZED = "true";
      EMBED_ONLY_AUTHORIZED = "true";
      USE_EMBED = "false";
      DISABLE_EMBED = "true";
      STREMIO_ADDON_USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/80.0.3987.149 Safari/537.36";
      DISABLE_CRON = "false";
      AI_RECOMMENDATIONS_FREE_DAILY_QUOTA = "100";
      SUBTITLE_TRANSLATE_ENABLED = "false";
      WEB_PORT = toString cfg.backendPort;
      NATS_SERVICE_HOST = lo;
      NATS_SERVICE_PORT = toString p.nats;
      REDIS_MASTER_SERVICE_HOST = lo;
      REDIS_MASTER_SERVICE_PORT = toString p.redis;
      # /data has the dataset's quota as its size (statfs): clean from
      # 15% free until 30% is (as ./default.nix's container).
      CLEANER_KEEP_FREE = "15%";
      CLEANER_FREE = "30%";
    }
    // lib.optionalAttrs (cfg.torznab.indexers != { }) { TORZNAB_ALLOW_PRIVATE_NETWORK = "true"; }
    // lib.optionalAttrs (cfg.torznab.timeout != null) { TORZNAB_TIMEOUT = cfg.torznab.timeout; }
    // lib.optionalAttrs (cfg.torznab.wait != null) { TORZNAB_WAIT = cfg.torznab.wait; }
    // {
      # ./web-ui-vault-catalog.patch (as ./default.nix's vaultCatalogEnv)
      STREMIO_VAULT_BITMAGNET_URL = toString cfg.vaultCatalog.bitmagnetUrl;
      STREMIO_VAULT_CINEMETA_URL = toString cfg.vaultCatalog.cinemetaUrl;
    }
    // host "TORRENT_STORE" p.torrent-store
    // host "MAGNET2TORRENT" p.magnet2torrent
    // host "EXTERNAL_PROXY" p.external-proxy
    // host "TORRENT_WEB_SEEDER" p.torrent-web-seeder
    // host "CONTENT_TRANSCODER" p.content-transcoder
    // host "TORRENT_ARCHIVER" p.torrent-archiver
    // host "SRT2VTT" p.srt2vtt
    // host "SUBTITLE_TRANSLATE" offPort.subtitle-translate
    // host "VIDEO_INFO" offPort.video-info
    // host "TORRENT_HTTP_PROXY" p.torrent-http-proxy
    // host "REST_API" p.rest-api
    // host "WEB_UI" p.web-ui
    // host "NGINX_VOD" p.nginx-vod
    // host "VAULT" p.vault
    // host "CONTENT_PROBER" p.content-prober
    // host "CONTENT_PROBER_HTTP" p.content-prober-http
    // host "S3" p.s3;

  internalEnv = vars.webtor-internal.files.env.path;
  serviceNames = [
    "redis"
    "nats"
    "s3"
    "torrent-store"
    "magnet2torrent"
    "torrent-web-seeder"
    "torrent-web-seeder-cleaner"
    "torrent-http-proxy"
    "content-transcoder"
    "content-prober"
    "torrent-archiver"
    "srt2vtt"
    "external-proxy"
    "rest-api"
    "vault"
    "web-ui"
    "nginx"
  ];
  units = map (n: "webtor-${n}") serviceNames;
  gatedPorts = lib.attrValues p;

  hardening = {
    User = user;
    Group = user;
    Slice = "webtor.slice";
    UMask = "0077";
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    ProtectProc = "invisible";
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    CapabilityBoundingSet = [ "" ];
    RestrictAddressFamilies = [
      "AF_INET"
      "AF_INET6"
      "AF_UNIX"
      "AF_NETLINK"
    ];
    SystemCallArchitectures = "native";
    SystemCallFilter = [
      "@system-service"
      "~@privileged"
    ];
    Restart = "on-failure";
    RestartSec = 5;
    # ADMIN_PASSWORD would put a second login in front of everyone
    # (pocket-id is the login); never from any env file.
    UnsetEnvironment = [ "ADMIN_PASSWORD" ];
  };

  svc =
    name:
    {
      exec,
      env ? { },
      envFiles ? [ ],
      rw ? [ ],
      workDir ? null,
      after ? [ ],
      extra ? { },
    }:
    lib.recursiveUpdate {
      description = "Webtor ${name}";
      wantedBy = [ "webtor.target" ];
      partOf = [ "webtor.target" ];
      requires = [ "webtor-storage-data.service" "webtor-storage-state.service" ];
      after = [
        "network-online.target"
        "webtor-storage-data.service"
        "webtor-storage-state.service"
      ]
      ++ after;
      wants = [ "network-online.target" ];
      environment = common // env;
      serviceConfig = hardening // {
        ExecStart = exec;
        EnvironmentFile = envFiles;
        ReadWritePaths = rw;
      }
      // lib.optionalAttrs (workDir != null) { WorkingDirectory = workDir; };
    } extra;

  natsUrl = "nats://${lo}:${toString p.nats}";
  nats = lib.getExe pkgs.natscli;
  # self-hosted's nats-create-stream: the stream web-ui and vault bind to,
  # with their four durable consumers (idempotent).
  natsProvision = pkgs.writeShellScript "webtor-nats-provision" ''
    set -eu
    for _ in $(seq 1 60); do
      ${nats} -s ${natsUrl} server check connection >/dev/null 2>&1 && break
      sleep 1
    done
    ${nats} -s ${natsUrl} stream info common >/dev/null 2>&1 ||
      ${nats} -s ${natsUrl} stream add common --subjects='user.*,resource.*' \
        --storage=memory --retention=limits --max-age=24h --replicas=1 --defaults >/dev/null
    consumer() {
      ${nats} -s ${natsUrl} consumer info common "$1" >/dev/null 2>&1 ||
        ${nats} -s ${natsUrl} consumer add common "$1" --filter="$2" --ack=explicit \
          --deliver=all --pull --wait=30s --replay=instant --max-deliver=-1 --defaults >/dev/null
    }
    consumer web-ui-resource-vaulted resource.vaulted
    consumer web-ui-resource-banned resource.banned
    consumer web-ui-user-updated user.updated
    consumer vault-resource-banned resource.banned
  '';

  # self-hosted's nginx.template.conf: the VOD server and the :8080 front
  # (web-ui, and /torrent-http-proxy/ bound to 127.0.0.2 so the proxy does
  # not take outside requests for internal callers).
  nginxConf = pkgs.writeText "webtor-nginx.conf" ''
    worker_processes 2;
    pid /run/webtor-nginx/nginx.pid;
    error_log stderr;
    events { worker_connections 4096; }
    http {
      access_log off;
      proxy_buffering off;
      default_type application/octet-stream;
      include ${webtor.nginx-vod}/conf/mime.types;
      client_body_temp_path /run/webtor-nginx/body;
      proxy_temp_path /run/webtor-nginx/proxy;
      fastcgi_temp_path /run/webtor-nginx/fastcgi;
      uwsgi_temp_path /run/webtor-nginx/uwsgi;
      scgi_temp_path /run/webtor-nginx/scgi;
      sendfile on;
      tcp_nopush on;
      tcp_nodelay on;
      proxy_connect_timeout 300;
      proxy_send_timeout 300;
      proxy_read_timeout 300;
      keepalive_timeout 60;
      upstream remote { server ${lo}:${toString p.torrent-http-proxy}; }
      map $http_x_tokenize $token {
        "no" "";
        default $args;
      }
      server {
        listen ${lo}:${toString p.nginx-vod};
        vod_mode remote;
        vod_upstream_location /remote;
        vod_metadata_cache metadata_cache 1024m;
        vod_response_cache response_cache 128m;
        vod_base_url "";
        vod_last_modified_types *;
        vod_dash_fragment_file_name_prefix "s";
        vod_hls_segment_file_name_prefix "s";
        vod_manifest_segment_durations_mode accurate;
        secure_token_avoid_cookies on;
        secure_token_types application/vnd.apple.mpegurl application/dash+xml text/xml;
        secure_token $token;
        vod_upstream_extra_args $token;
        location /health { return 200 "healthy\n"; }
        location ~ /remote/[^/]+/(.*) {
          internal;
          proxy_pass http://remote$http_x_full_path$is_args$args;
        }
        location /hls/ {
          vod hls;
          vod_bootstrap_segment_durations 2000;
          vod_bootstrap_segment_durations 2000;
          vod_bootstrap_segment_durations 2000;
          vod_bootstrap_segment_durations 4000;
          vod_bootstrap_segment_durations 4000;
          vod_bootstrap_segment_durations 6000;
          add_header Access-Control-Allow-Headers '*';
          add_header Access-Control-Allow-Origin '*';
          add_header Access-Control-Allow-Methods 'GET, HEAD, OPTIONS';
        }
      }
      server {
        listen ${lo}:${toString cfg.backendPort};
        location / {
          proxy_pass http://${lo}:${toString p.web-ui}/;
          proxy_set_header Host $http_host;
          proxy_set_header X-Real-IP $remote_addr;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_buffering off;
          proxy_read_timeout 300s;
        }
        location /torrent-http-proxy/ {
          proxy_pass http://remote/;
          proxy_bind 127.0.0.2;
          proxy_set_header Host $host;
          proxy_set_header X-Real-IP $remote_addr;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_buffering off;
          proxy_read_timeout 300s;
        }
      }
    }
  '';

  webUiDir = "${webtor.web-ui}/share/web-ui";
  webUiEnv = {
    # ./web-ui-resolve.patch: pocket-id gates access, so no password is not
    # an "open instance": no "set a password" banner (auto-admin unchanged).
    WEBTOR_EXTERNAL_AUTH = "true";
    WEB_HOST = lo;
    WEB_PORT = toString p.web-ui;
    TORRENT_HTTP_PROXY_SERVICE_HOST = lo;
    TORRENT_HTTP_PROXY_SERVICE_PORT = toString cfg.backendPort;
    # one account, the admin: no 24 h freeze on Vault pledges (see default.nix)
    VAULT_PLEDGE_FREEZE_PERIOD = "0s";
    VAULT_RESOURCE_ABANDONED_EXPIRE_PERIOD = "24h"; # see ./default.nix
  };
  webUiFiles = [
    internalEnv
    vars.webtor-session.files.env.path
  ];
  # self-hosted's crontab (web-ui's and vault's own subcommands)
  jobs = {
    subscription-poll = {
      at = "*-*-* *:17:00";
      args = "subscription poll";
    };
    cache-index-cleanup = {
      at = "*-*-* 00:00:00";
      args = "cache-index cleanup";
    };
    enrich-popular = {
      at = "*-*-* 00/6:00:00";
      args = "enrich popular";
    };
    notification-send = {
      at = "*-*-* 09:00:00";
      args = "notification send";
    };
    vault-reap = {
      at = "*-*-* *:00:00";
      args = "vault reap";
    };
    vault-gc-unused = {
      at = "*-*-* 04:00:00";
      args = "gc";
      vault = true;
    };
  };
in
{
  config = lib.mkIf (cfg.enable && cfg.native) {
    # The services' shared secrets (the image generated them inside the
    # container at every recreate). Generated only once native is on.
    clan.core.vars.generators.webtor-internal = {
      files.env = {
        owner = user;
        restartUnits = map (u: "${u}.service") units;
      };
      files.pg-password = {
        owner = "postgres";
        restartUnits = [ "webtor-db.service" ];
      };
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        key=$(openssl rand -hex 16)
        secret=$(openssl rand -hex 20)
        s3key=$(openssl rand -hex 10)
        s3secret=$(openssl rand -hex 20)
        pg=$(openssl rand -hex 24)
        printf '%s' "$pg" > "$out"/pg-password
        {
          for n in API_KEY WEBTOR_API_KEY EXPORT_API_KEY; do printf '%s=%s\n' "$n" "$key"; done
          for n in API_SECRET WEBTOR_API_SECRET EXPORT_API_SECRET; do printf '%s=%s\n' "$n" "$secret"; done
          for n in AWS_ACCESS_KEY_ID ROOT_ACCESS_KEY_ID; do printf '%s=%s\n' "$n" "$s3key"; done
          for n in AWS_SECRET_ACCESS_KEY ROOT_SECRET_ACCESS_KEY; do printf '%s=%s\n' "$n" "$s3secret"; done
          printf 'PG_PASSWORD=%s\n' "$pg"
        } > "$out"/env
      '';
    };
    clan.core.vars.generators.webtor-admin.files.env.restartUnits = [ "webtor-torrent-store.service" ];
    clan.core.vars.generators.webtor-session.files.env.restartUnits = [ "webtor-web-ui.service" ];

    systemd.targets.webtor = {
      description = "Webtor (native)";
      wantedBy = [ "multi-user.target" ];
    };
    systemd.slices.webtor = {
      description = "Webtor's services";
      # the container's limits, for all services together
      sliceConfig = {
        MemoryMax = "8G";
        # A runaway guard with a fair share of swap (never 0: the host must
        # be able to swap it under its own pressure); stuck reclaiming at
        # the guard, oomd ends it and Restart= brings it back.
        MemorySwapMax = "2G";
        ManagedOOMMemoryPressure = "kill";
        ManagedOOMMemoryPressureLimit = "50%";
        ManagedOOMMemoryPressureDurationSec = "20s";
        # its working set (~0.9G at rest) stays in RAM under host pressure
        MemoryLow = "1G";
        CPUWeight = 20;
        IOWeight = 20;
        TasksMax = 4096;
      };
    };

    services.postgresql.enable = true;
    systemd.services = lib.mkMerge [
      {
        webtor-db = {
      description = "Webtor's postgres role and databases";
      requires = [ "postgresql.service" ];
      after = [ "postgresql-setup.service" "postgresql.service" ];
      requiredBy = map (u: "${u}.service") [
        "webtor-web-ui"
        "webtor-vault"
      ];
      before = map (u: "${u}.service") [
        "webtor-web-ui"
        "webtor-vault"
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "postgres";
        Group = "postgres";
        LoadCredential = [ "pg:${vars.webtor-internal.files.pg-password.path}" ];
      };
      environment.PGPORT = toString pgPort;
      path = [ config.services.postgresql.finalPackage ];
      # The password is read by psql itself (backtick), never in argv.
      script = ''
        set -euo pipefail
        # this session's statements (the password) never reach the log
        q() {
          { echo "SET log_min_error_statement = panic; SET log_statement = 'none';"; cat; } |
            psql -d postgres -v ON_ERROR_STOP=1 -qtA
        }
        [ "$(echo "SELECT 1 FROM pg_roles WHERE rolname = '${user}'" | q)" = 1 ] ||
          echo 'CREATE ROLE "${user}" LOGIN' | q
        # its failed statements and their errors' DETAIL (provision's
        # carry the tokens) stay out of postgres' log; the services' own
        # database errors with them (debugging: ALTER ROLE webtor RESET
        # log_min_messages for a while)
        echo 'ALTER ROLE "${user}" SET log_min_error_statement = panic' | q
        echo 'ALTER ROLE "${user}" SET log_min_messages = fatal' | q
        printf '%s\n' "\\set pw \`cat $CREDENTIALS_DIRECTORY/pg\`" 'ALTER ROLE "${user}" PASSWORD :'"'"'pw'"'"';' | q >/dev/null
        for d in ${names.db.app} ${names.db.vault}; do
          [ "$(echo "SELECT 1 FROM pg_database WHERE datname = '$d'" | q)" = 1 ] ||
            echo "CREATE DATABASE \"$d\" OWNER \"${user}\"" | q
          # no other role of this host's postgres connects there
          echo "REVOKE CONNECT, TEMPORARY ON DATABASE \"$d\" FROM PUBLIC" | q
        done
      '';
    };
      }
      {
        webtor-redis = svc "redis" {
          # a cache (the container's had no volume either)
          exec = "${lib.getExe' pkgs.redis "redis-server"} --bind ${lo} --port ${toString p.redis} --save '' --appendonly no --dir /run/webtor-redis --protected-mode yes";
          extra.serviceConfig.RuntimeDirectory = "webtor-redis";
        };
        webtor-nats = svc "nats" {
          exec = "${lib.getExe pkgs.nats-server} --addr ${lo} --port ${toString p.nats} --jetstream --store_dir /run/webtor-nats";
          extra.serviceConfig = {
            RuntimeDirectory = "webtor-nats";
            ExecStartPost = "${natsProvision}";
          };
        };
        webtor-s3 = svc "s3 (versitygw)" {
          exec = "${lib.getExe pkgs.versitygw} --port ${lo}:${toString p.s3} posix ${storageDir}";
          env = import ./s3-env.nix;
          envFiles = [ internalEnv ];
          rw = [ storageDir ];
          extra.serviceConfig.ExecStartPre = pkgs.writeShellScript "webtor-s3-buckets" ''
            for b in ${lib.concatStringsSep " " (lib.attrValues buckets)}; do
              ${pkgs.coreutils}/bin/mkdir -p ${storageDir}/"$b"
            done
          '';
        };
        webtor-torrent-store = svc "torrent-store" {
          exec = "${lib.getExe webtor.torrent-store} serve";
          env = {
            GRPC_HOST = lo;
            GRPC_PORT = toString p.torrent-store;
            USE_S3 = "true";
            AWS_BUCKET = buckets.torrent-store;
          };
          envFiles = [
            internalEnv
            vars.webtor-admin.files.env.path
          ];
          after = [ "webtor-s3.service" ];
        };
        webtor-magnet2torrent = svc "magnet2torrent" {
          exec = lib.getExe webtor.magnet2torrent;
          env = {
            LISTEN_HOST = lo;
            LISTEN_PORT = toString p.magnet2torrent;
          };
        };
        webtor-torrent-web-seeder = svc "torrent-web-seeder" {
          exec = lib.getExe webtor.torrent-web-seeder;
          env = {
            WEB_HOST = lo;
            WEB_PORT = toString p.torrent-web-seeder;
            USE_STAT = "false";
            DEBUG_STATUS_PORT = "0";
          }
          // cfg.seederEnv;
          envFiles = [ internalEnv ];
          rw = [ dataDir ];
          after = [ "webtor-torrent-store.service" ];
        };
        webtor-torrent-web-seeder-cleaner = svc "torrent-web-seeder-cleaner" {
          exec = "${lib.getExe webtor.torrent-web-seeder-cleaner} s";
          rw = [ dataDir ];
        };
        webtor-torrent-http-proxy = svc "torrent-http-proxy" {
          exec = lib.getExe webtor.torrent-http-proxy;
          env = {
            WEB_HOST = lo;
            WEB_PORT = toString p.torrent-http-proxy;
            CONFIG_PATH = "${webtor.config}/etc/webtor/torrent-http-proxy/config.yaml";
            INTERNAL_CALLER_ADDRS = lo;
          };
          envFiles = [ internalEnv ];
        };
        webtor-content-transcoder = svc "content-transcoder" {
          exec = lib.getExe webtor.content-transcoder;
          env = {
            WEB_HOST = lo;
            WEB_PORT = toString p.content-transcoder;
            HLS_AAC_CODEC = "aac";
            # 4K/HEVC to a browser that decodes it, as it is (see default.nix)
            PASSTHROUGH_VIDEO_CODECS = "hevc";
            OUTPUT = dataDir;
          }
          // transcodeEnv;
          rw = [ dataDir ];
          workDir = "${webtor.content-transcoder}/share/content-transcoder";
          # the render node in the private /dev (./default.nix vaapiDevice)
          extra = lib.optionalAttrs (cfg.vaapiDevice != null) {
            serviceConfig = {
              BindPaths = [ cfg.vaapiDevice ];
              DeviceAllow = [ "${cfg.vaapiDevice} rw" ];
            };
          };
        };
        webtor-content-prober = svc "content-prober" {
          exec = "${lib.getExe webtor.content-prober} --host ${lo} --port ${toString p.content-prober}";
          env = {
            HTTP_PORT = toString p.content-prober-http;
            PROBE_PORT = toString p.content-prober-probe;
          };
        };
        webtor-torrent-archiver = svc "torrent-archiver" {
          exec = lib.getExe webtor.torrent-archiver;
          env = {
            WEB_HOST = lo;
            WEB_PORT = toString p.torrent-archiver;
          };
          envFiles = [ internalEnv ];
        };
        webtor-srt2vtt = svc "srt2vtt" {
          exec = lib.getExe webtor.srt2vtt;
          env = {
            WEB_HOST = lo;
            WEB_PORT = toString p.srt2vtt;
          };
        };
        webtor-external-proxy = svc "external-proxy" {
          exec = lib.getExe webtor.external-proxy;
          env = {
            WEB_HOST = lo;
            WEB_PORT = toString p.external-proxy;
            PRIVATE_NETWORK_ORIGINS = "https://${cfg.publicHost}";
          };
        };
        webtor-rest-api = svc "rest-api" {
          exec = "${lib.getExe webtor.rest-api} serve";
          env = {
            WEB_HOST = lo;
            WEB_PORT = toString p.rest-api;
            EXPORT_USE_SUBDOMAINS = "false";
            EXPORT_PATH_PREFIX = "/torrent-http-proxy/";
            EXPORT_DOMAIN = "https://${cfg.publicHost}";
            # no OpenSubtitles key: video-info off (as the image does)
            VIDEO_INFO_SERVICE_HOST = "";
            VIDEO_INFO_SERVICE_PORT = "0";
            TORRENT_HTTP_PROXY_SERVICE_HOST = lo;
            TORRENT_HTTP_PROXY_SERVICE_PORT = toString cfg.backendPort;
          };
          envFiles = [ internalEnv ];
          after = [
            "webtor-torrent-store.service"
            "webtor-magnet2torrent.service"
          ];
        };
        webtor-vault = svc "vault" {
          exec = "${lib.getExe webtor.vault} serve";
          env = {
            WEB_HOST = lo;
            WEB_PORT = toString p.vault;
            PG_DATABASE = names.db.vault;
            AWS_BUCKET = buckets.vault;
            TORRENT_HTTP_PROXY_PATH_PREFIX = "/torrent-http-proxy/";
          };
          envFiles = [ internalEnv ];
          workDir = "${webtor.vault}/share/vault";
          after = [
            "webtor-db.service"
            "webtor-nats.service"
            "webtor-s3.service"
          ];
        };
        webtor-web-ui = svc "web-ui" {
          exec = "${lib.getExe webtor.web-ui} serve";
          env = webUiEnv;
          envFiles = webUiFiles;
          workDir = webUiDir;
          after = [
            "webtor-db.service"
            "webtor-nats.service"
            "webtor-s3.service"
            "webtor-redis.service"
            "webtor-rest-api.service"
            "webtor-vault.service"
          ];
          extra.serviceConfig.TimeoutStartSec = "5min";
        };
        webtor-nginx = svc "nginx (VOD server, front)" {
          exec = "${webtor.nginx-vod}/bin/nginx -e stderr -c ${nginxConf} -g 'daemon off;'";
          extra.serviceConfig = {
            RuntimeDirectory = "webtor-nginx";
            # vod's shared memory caches
            MemoryDenyWriteExecute = lib.mkForce false;
          };
        };
      }
      (lib.mapAttrs' (
        name: j:
        lib.nameValuePair "webtor-job-${name}" {
          description = "Webtor scheduled job ${name}";
          after = [ "webtor-web-ui.service" ];
          requisite = [ "webtor-web-ui.service" ];
          environment =
            common
            // webUiEnv
            // lib.optionalAttrs (j.vault or false) {
              PG_DATABASE = names.db.vault;
              AWS_BUCKET = buckets.vault;
            };
          serviceConfig = hardening // {
            Type = "oneshot";
            Restart = "no";
            ExecStart = "${lib.getExe (if j.vault or false then webtor.vault else webtor.web-ui)} ${j.args}";
            WorkingDirectory = if j.vault or false then "${webtor.vault}/share/vault" else webUiDir;
            EnvironmentFile = webUiFiles;
          };
        }
      ) jobs)
    ];
    systemd.timers = lib.mapAttrs' (
      name: j:
      lib.nameValuePair "webtor-job-${name}" {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = j.at;
          Persistent = false;
        };
      }
    ) jobs;

    # Torrent peers learned the old exit; the DHT is rebuilt by a restart.
    hyper.mullvadEgress = {
      tunnels.${config.hyper.webtor.tunnel}.restartOnExitChange = [
        "webtor-torrent-web-seeder"
        "webtor-magnet2torrent"
      ];
      dns.services = units ++ map (j: "webtor-job-${j}") (lib.attrNames jobs);
    };

    # Who may use the internal ports: root and uid webtor dial them (the
    # front's port also nginx), only uid webtor answers on them (and only
    # postgres on postgres' port), so a listener another account binds
    # while a unit is down gets no handshake.
    networking.nftables.tables.webtor-loopback = {
      family = "inet";
      content =
        let
          gate = import ../loopback-gate.nix { inherit lib; };
          where = "hyper.webtor";
        in
        ''
          chain output {
            type filter hook output priority filter - 1; policy accept;
          ${lib.concatMapStrings (r: "  ${r}\n") (
            gate.dialRules {
              inherit config where;
              portList = gatedPorts;
              dialers = [ user ];
            }
            ++ gate.dialRules {
              inherit config where;
              portList = [ cfg.backendPort ];
              dialers = [
                user
                config.services.nginx.user
              ];
            }
            ++ gate.answerOnlyRules {
              inherit config where;
              portList = gatedPorts ++ [ cfg.backendPort ];
              owner = user;
            }
            # postgres' TCP port (webtor's services send their password
            # there): only postgres answers
            ++ gate.answerOnlyRules {
              inherit config where;
              portList = [ pgPort ];
              owner = "postgres";
            }
          )}}
        '';
    };
  };
}
