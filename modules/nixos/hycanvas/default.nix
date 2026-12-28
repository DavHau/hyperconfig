# HyCanvas (design editor: posts, slides, whiteboards, docs, video) as a
# public service without a login: upstream's unmodified release
# (../../../pkgs/hycanvas) on loopback behind nginx (./front.nix, which also
# explains the guest accounts and the request limits).
#
#   - Server: one Go binary (API, realtime, web app, ffmpeg for video) as
#     the static user `hycanvas`; its own PostgreSQL on a unix socket only.
#     Configuration is env only and always complete, so upstream's setup
#     wizard never starts. No admin account exists, no default password.
#   - State: uploads and designs on `dataset`, the database on `pgDataset`,
#     a copy of both for the backup on `dumpDataset`, each with a ZFS quota set at
#     create and re-applied at every start: strangers can fill neither the
#     pool nor, with files, the database. Per guest account: `userQuota` of
#     uploads, `designQuota` of saved designs (./guard.sql, which also stops
#     new rows at `databaseLimit`). hycanvas-sweep removes leftovers
#     (./sweep.sql, unreferenced files); hycanvas-usage fails, and so alerts,
#     when a dataset gets full: guests' work is never deleted to make room.
#     Exported files go after two days. No ZFS snapshots (deleted files would
#     count against the quota for months); the copy is in clan state
#     `hycanvas` (nightly borg). A failed copy never fails the host's backup.
#   - Known limit: a saved design with an absurd page size can make a video
#     export run the server out of memory; it is back seconds later.
#   - Egress: the server fetches what visitors name (images by URL, pages to
#     import, their own AI provider), so it leaves only through a
#     ../mullvad-egress tunnel and reaches no LAN, mesh or local port
#     (`tunnelOnly`); the crawler tunnel, so abuse can't burn the exit the
#     agents share.
#   - AI: with `ai.keyFile`, every workspace uses that provider and key. The
#     key stays on the server, encrypted with ai-secret in the database;
#     guests can neither read nor redirect it (./guard.sql, ./front.nix).
#     HyCanvas speaks the plain Messages API, which Anthropic answers with a
#     headerless 429 on subscription-backed credentials, so its requests pass
#     through a loopback shim (./ai-proxy.py, unit hycanvas-ai) that applies
#     the same Claude Code wire bypass as hyperhermes' claude-auth patch.
#     The shim authenticates hycanvas's own key (credential ai-key) before it
#     reads a body; nginx reaches it through /<proxyPath>/ on the baseUrl host.
#     No limit on text AI use yet: a login is to come first.
#   - Images: with `ai.image.keyFile` every workspace's image provider is the
#     same shim, which adds the provider's key (HyCanvas never has it), fixes
#     model and size and stops at `ai.image.dailyLimitUsd` (./image_budget.py,
#     counted from the cost reported per image). The shim is a user of its
#     own: the server, which decodes strangers' files, could read the
#     credentials of a process of its own user.
#   - Loopback: only this user answers on `port`, only nginx and root dial it.
# Test: ./test.nix (checks.x86_64-linux.hycanvas).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.hycanvas;
  exposure = config.services.hyperhermes.exposure;
  user = "hycanvas";
  uid = 1237; # ../vault-ids.nix ladder
  aiUser = "hycanvas-ai";
  aiUid = 1238;
  dataDir = "/var/lib/hycanvas";
  pgDir = "/var/lib/hycanvas-pg";
  dumpDir = "/var/lib/hycanvas-dump";
  pgSocket = "/run/hycanvas-pg";
  pg = pkgs.postgresql_17;
  backend = "127.0.0.1:${toString cfg.port}";
  package = pkgs.callPackage ../../../pkgs/hycanvas { };
  vars = config.clan.core.vars.generators.hycanvas-secrets.files;
  psql = "${pg}/bin/psql -X -q -v ON_ERROR_STOP=1 -h ${pgSocket} -U ${user} hycanvas";
  guard = pkgs.replaceVars ./guard.sql {
    inherit (cfg)
      dailyRows
      databaseLimit
      designQuota
      journalQuota
      userQuota
      ;
  };
  # Three encodes at a time, others wait; under memory pressure an encode
  # is killed before the server.
  ffmpeg = pkgs.writeShellApplication {
    name = "ffmpeg";
    runtimeInputs = [
      pkgs.util-linux
      pkgs.coreutils
    ];
    text = ''
      echo 1000 > /proc/self/oom_score_adj
      for _ in $(seq 300); do
        for slot in 1 2 3; do
          exec 9> "$TMPDIR/ffmpeg-slot-$slot"
          if flock -n 9; then exec ${pkgs.ffmpeg-headless}/bin/ffmpeg "$@"; fi
        done
        sleep 1
      done
      echo "ffmpeg: no free slot" >&2
      exit 1
    '';
  };
  aiPython = pkgs.python3.withPackages (ps: [ ps.cryptography ]);
  # The provider URL stored in the database is the public gateway host plus
  # the shim's path prefix; nginx strips the prefix and hands the request to
  # the loopback shim, which forwards to the configured upstream baseUrl.
  aiHost = builtins.elemAt (builtins.match "https://([^/:]+).*" cfg.ai.baseUrl) 0;
  aiBaseUrl = "${lib.removeSuffix "/" cfg.ai.baseUrl}/${cfg.ai.proxyPath}";
  images = cfg.ai.image.keyFile != null;
  aiProxy = pkgs.runCommand "hycanvas-ai-proxy" { } ''
    mkdir -p $out
    cp ${./ai-proxy.py} $out/ai_proxy.py
    cp ${./image_budget.py} $out/image_budget.py
    cp ${../../../hyperhermes/modules/claude-auth/anthropic_billing_bypass.py} $out/anthropic_billing_bypass.py
  '';
  bytes = default: description: lib.mkOption {
    type = lib.types.ints.positive;
    inherit default description;
  };
  front = pkgs.callPackage ./front.nix { } {
    inherit backend images;
    inherit (package) frontend;
  };
  hardening = {
    User = user;
    Group = user;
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
    CapabilityBoundingSet = "";
    # builds run outside this sandbox and its tunnel
    InaccessiblePaths = [ "-/nix/var/nix/daemon-socket" ];
    SystemCallArchitectures = "native";
    SystemCallFilter = [
      "@system-service"
      "~@privileged"
    ];
  };
  quotaType = lib.types.strMatching "[0-9]+[KMGT]";
in
{
  imports = [ ../porkbun-records ];

  options.hyper.hycanvas = {
    enable = lib.mkEnableOption "the public design editor";
    host = lib.mkOption {
      type = lib.types.str;
      example = "canvas.example.com";
      description = "Public https name (no login).";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3372;
      description = "Loopback port of the server.";
    };
    dataset = lib.mkOption {
      type = lib.types.str;
      example = "zroot/root/hycanvas";
      description = "ZFS dataset of uploads and designs (${dataDir}).";
    };
    quota = lib.mkOption {
      type = quotaType;
      default = "10G";
      description = "ZFS quota of `dataset`.";
    };
    pgDataset = lib.mkOption {
      type = lib.types.str;
      example = "zroot/root/hycanvas-pg";
      description = "ZFS dataset of the database (${pgDir}).";
    };
    pgQuota = lib.mkOption {
      type = quotaType;
      default = "8G";
      description = "ZFS quota of `pgDataset`.";
    };
    dumpDataset = lib.mkOption {
      type = lib.types.str;
      example = "zroot/root/hycanvas-dump";
      description = "ZFS dataset of what the backup reads: files and database dump (${dumpDir}).";
    };
    dumpQuota = lib.mkOption {
      type = quotaType;
      default = "16G";
      description = "ZFS quota of `dumpDataset`: a copy of `dataset`, the last dump and the next.";
    };
    databaseLimit = bytes (2500 * 1024 * 1024) "Database size at which nothing new is stored; under half of `pgQuota`, as compacting needs a second copy.";
    userQuota = bytes (500 * 1024 * 1024) "Bytes of uploads one guest account may store.";
    designQuota = bytes (300 * 1024 * 1024) "Bytes of saved design versions one guest account may store.";
    dailyRows = bytes (10 * 1024 * 1024) "Bytes of all other rows one guest account may store a day.";
    journalQuota = bytes (60 * 1024 * 1024) "Bytes of realtime edit journal, and of templates, one guest account may store.";
    ai = {
      keyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Runtime path of the API key all guests' AI features use; null: guests bring their own.";
      };
      provider = lib.mkOption {
        type = lib.types.str;
        default = "anthropic";
        description = "Provider id of upstream's registry (backend/internal/ai/registry.go).";
      };
      baseUrl = lib.mkOption {
        type = lib.types.strMatching "https://.+[^/]";
        example = "https://gateway.example.com";
        description = "Address of the provider; requests reach the shim at `baseUrl`/`proxyPath`.";
      };
      model = lib.mkOption {
        type = lib.types.str;
        example = "claude-opus-5-6";
        description = "Model id.";
      };
      proxyPort = lib.mkOption {
        type = lib.types.port;
        default = 3373;
        description = "Loopback port of the Claude Code wire shim (./ai-proxy.py) in front of `baseUrl`.";
      };
      proxyPath = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9._-]+";
        default = "hycanvas-ai";
        description = "Path on the `baseUrl` host that nginx routes to the shim.";
      };
      claudeCodeVersion = lib.mkOption {
        type = lib.types.strMatching "[0-9]+\\.[0-9]+\\.[0-9]+";
        default = lib.fileContents ../../../hyperhermes/modules/claude-auth/claude-code-version;
        defaultText = lib.literalMD "the version in `hyperhermes/modules/claude-auth/claude-code-version` (2.1.311)";
        description = "Claude Code version the shim advertises in the billing header, the user-agent and Anthropic's minimum-version check.";
      };
      image = {
        keyFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Runtime path of the image provider's API key, read by the shim only; null: no images. Needs `ai.keyFile`.";
        };
        provider = lib.mkOption {
          type = lib.types.enum [ "openrouter" ];
          default = "openrouter";
          description = "Provider id of upstream's registry; the shim speaks OpenRouter's image API.";
        };
        baseUrl = lib.mkOption {
          type = lib.types.strMatching "https://.+[^/]";
          default = "https://openrouter.ai/api/v1";
          description = "API root of the image provider; images are made at `baseUrl`/images.";
        };
        model = lib.mkOption {
          type = lib.types.str;
          example = "google/gemini-nano-banana-3";
          description = "Image model id.";
        };
        dailyLimitUsd = lib.mkOption {
          type = lib.types.numbers.positive;
          default = 10;
          description = "US dollars all guests together may spend on images per UTC day; then image requests are refused.";
        };
      };
    };
    tunnel = lib.mkOption {
      type = lib.types.str;
      default = config.hyper.mullvadEgress.crawler;
      defaultText = lib.literalExpression "config.hyper.mullvadEgress.crawler";
      description = "The ../mullvad-egress tunnel the server leaves through.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = exposure.enable && exposure.mode == "public";
        message = "hyper.hycanvas needs services.hyperhermes.exposure in public mode (TLS, DNS).";
      }
      {
        assertion = cfg.ai.keyFile == null || cfg.ai.provider == "anthropic";
        message = "hyper.hycanvas.ai: the wire shim speaks the Anthropic Messages API; provider must be anthropic when keyFile is set.";
      }
      {
        assertion = images -> cfg.ai.keyFile != null;
        message = "hyper.hycanvas.ai.image: images go through the shim of hyper.hycanvas.ai, which needs ai.keyFile.";
      }
    ];

    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
    };
    users.groups.${user}.gid = uid;
    users.users.${aiUser} = lib.mkIf (cfg.ai.keyFile != null) {
      uid = aiUid;
      isSystemUser = true;
      group = aiUser;
    };
    users.groups.${aiUser} = lib.mkIf (cfg.ai.keyFile != null) { gid = aiUid; };

    # A new jwt-secret only ends sessions (the guests' browsers sign in
    # again); a new ai-secret makes the stored AI provider keys unreadable.
    clan.core.vars.generators.hycanvas-secrets = {
      files.jwt-secret.restartUnits = [ "hycanvas.service" ];
      files.ai-secret.restartUnits = [ "hycanvas.service" ];
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        openssl rand -hex 32 | tr -d '\n' > "$out"/jwt-secret
        openssl rand -hex 32 | tr -d '\n' > "$out"/ai-secret
      '';
    };

    systemd.services.hycanvas-storage = {
      description = "Design editor: ZFS datasets";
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
        ensure() {
          ds=$1 dir=$2 quota=$3
          if ! zfs list -H -o name "$ds" >/dev/null 2>&1; then
            zfs create -o mountpoint="$dir" -o setuid=off -o devices=off -o exec=off -o com.sun:auto-snapshot=false -o quota="$quota" "$ds"
          fi
          if [ "$(zfs get -H -o value mountpoint "$ds")" != "$dir" ]; then
            echo "hycanvas-storage: $ds is not mounted at $dir (mountpoint)" >&2
            exit 1
          fi
          if [ "$(zfs get -H -p -o value quota "$ds")" != "$(numfmt --from=iec "$quota")" ]; then
            zfs set quota="$quota" "$ds"
          fi
          if [ "$(zfs get -H -o value mounted "$ds")" != yes ]; then
            zfs mount "$ds"
          fi
          mountpoint -q "$dir"
          chown ${user}:${user} "$dir"
          chmod 0700 "$dir"
        }
        ensure ${lib.escapeShellArgs [ cfg.dataset dataDir cfg.quota ]}
        ensure ${lib.escapeShellArgs [ cfg.pgDataset pgDir cfg.pgQuota ]}
        ensure ${lib.escapeShellArgs [ cfg.dumpDataset dumpDir cfg.dumpQuota ]}
      '';
    };

    systemd.services.hycanvas-postgres = {
      description = "Design editor: PostgreSQL";
      requires = [ "hycanvas-storage.service" ];
      after = [ "hycanvas-storage.service" ];
      path = [
        pg
        pkgs.coreutils
      ];
      serviceConfig = hardening // {
        Type = "notify";
        RuntimeDirectory = "hycanvas-pg";
        RuntimeDirectoryMode = "0700";
        ReadWritePaths = [ pgDir ];
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        KillSignal = "SIGINT";
        KillMode = "mixed";
        TimeoutStartSec = "5min";
        TimeoutStopSec = "2min";
        Restart = "always";
        RestartSec = 5;
        MemoryMax = "1536M";
        OOMScoreAdjust = 300;
        CPUWeight = 50;
        IOWeight = 50;
      };
      preStart = ''
        set -eu
        if [ ! -s ${pgDir}/data/PG_VERSION ]; then
          rm -rf ${pgDir}/data.new
          initdb -D ${pgDir}/data.new -U ${user} --auth=peer -E UTF8 --locale=C.UTF-8 >/dev/null
          echo 'CREATE DATABASE hycanvas;' | postgres --single -D ${pgDir}/data.new postgres >/dev/null
          mv ${pgDir}/data.new ${pgDir}/data
        fi
      '';
      script = ''
        exec postgres -D ${pgDir}/data -c listen_addresses= \
          -c unix_socket_directories=${pgSocket} -c shared_buffers=128MB -c max_wal_size=512MB -c wal_level=minimal -c max_wal_senders=0
      '';
    };

    systemd.services.hycanvas = {
      description = "Design editor (HyCanvas)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ] ++ lib.optional (cfg.ai.keyFile != null) "hycanvas-ai.service";
      requires = [ "hycanvas-postgres.service" ];
      after = [
        "hycanvas-postgres.service"
        "network-online.target"
      ]
      ++ lib.optional (cfg.ai.keyFile != null) "hycanvas-ai.service";
      path = [
        ffmpeg
        (lib.getBin pkgs.ffmpeg-headless) # ffprobe
      ];
      environment = {
        NODE_ENV = "production";
        COOKIE_SECURE = "true";
        BIND_HOST = "127.0.0.1";
        PORT = toString cfg.port;
        APP_URL = "https://${cfg.host}";
        FRONTEND_URL = "https://${cfg.host}";
        DATABASE_URL = "postgres:///hycanvas?host=${pgSocket}&user=${user}";
        STORAGE_DRIVER = "local";
        LOCAL_STORAGE_PATH = "${dataDir}/storage";
        UPLOAD_SPOOL_DIR = "${dataDir}/spool";
        # video work files count against the quota, not som's /tmp
        TMPDIR = "${dataDir}/tmp";
        ASSET_QUOTA_BYTES = toString cfg.userQuota;
        USER_STORAGE_QUOTA_BYTES = toString cfg.userQuota;
        AUTH_MAGICLINK_LOGIN_ENABLED = "false";
        BRAND_STARTER_KIT = "off";
        GOMEMLIMIT = "2500MiB";
      };
      preStart = ''
        rm -rf ${dataDir}/tmp
        mkdir -p ${dataDir}/{storage,spool,tmp}
      '';
      script = ''
        JWT_SECRET=$(<"$CREDENTIALS_DIRECTORY/jwt-secret")
        AI_SECRET=$(<"$CREDENTIALS_DIRECTORY/ai-secret")
        export JWT_SECRET AI_SECRET
        exec ${lib.getExe package}
      '';
      postStart = ''
        set -e
        for _ in $(seq 120); do
          # listening means migrated; this user may not dial its own port
          if ${pkgs.gnugrep}/bin/grep -q "^ *[0-9]*: 0100007F:${lib.fixedWidthString 4 "0" (lib.toHexString cfg.port)} [0-9A-F:]* 0A " /proc/net/tcp; then
            {
              cat ${guard}
              ${lib.optionalString (cfg.ai.keyFile != null) "${aiPython}/bin/python3 -P ${./ai-default.py} ${
                lib.escapeShellArgs (
                  [ cfg.ai.provider cfg.ai.model aiBaseUrl ]
                  ++ lib.optionals images [ cfg.ai.image.provider cfg.ai.image.model "${aiBaseUrl}/image" ]
                )
              }"}
            } > "$TMPDIR/guard.sql"
            ${psql} -1 -f "$TMPDIR/guard.sql"
            rm "$TMPDIR/guard.sql"
            exit 0
          fi
          sleep 0.5
        done
        exit 1
      '';
      serviceConfig = hardening // {
        WorkingDirectory = dataDir;
        ReadWritePaths = [ dataDir ];
        LoadCredential = [
          "jwt-secret:${vars.jwt-secret.path}"
          "ai-secret:${vars.ai-secret.path}"
        ]
        ++ lib.optional (cfg.ai.keyFile != null) "ai-key:${cfg.ai.keyFile}";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        Restart = "always";
        RestartSec = 5;
        # Renders and video exports run in here, started by anyone.
        MemoryMax = "4G";
        MemorySwapMax = "1G";
        OOMPolicy = "continue"; # a killed encode is not the server
        CPUQuota = "1200%";
        ManagedOOMMemoryPressure = "kill";
        ManagedOOMMemoryPressureLimit = "50%";
        ManagedOOMMemoryPressureDurationSec = "20s";
        OOMScoreAdjust = 500;
        TasksMax = 1024;
        CPUWeight = 20;
        IOWeight = 20;
        Nice = 10;
      };
    };

    systemd.services.hycanvas-ai = lib.mkIf (cfg.ai.keyFile != null) {
      description = "Design editor: Claude Code wire shim for AI";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment = {
        PYTHONDONTWRITEBYTECODE = "1";
      }
      // lib.optionalAttrs images {
        HYCANVAS_IMAGE_UPSTREAM = cfg.ai.image.baseUrl;
        HYCANVAS_IMAGE_MODEL = cfg.ai.image.model;
        HYCANVAS_IMAGE_DAILY_USD = toString cfg.ai.image.dailyLimitUsd;
      };
      script = ''
        exec ${aiPython}/bin/python3 ${aiProxy}/ai_proxy.py ${toString cfg.ai.proxyPort} ${
          lib.escapeShellArg cfg.ai.baseUrl
        } ${lib.escapeShellArg cfg.ai.claudeCodeVersion}
      '';
      serviceConfig = hardening // {
        User = aiUser;
        Group = aiUser;
        LoadCredential = [
          "ai-key:${cfg.ai.keyFile}"
        ]
        ++ lib.optional images "image-key:${cfg.ai.image.keyFile}";
        StateDirectory = "hycanvas-ai"; # the day's image spend
        StateDirectoryMode = "0700";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        Restart = "always";
        RestartSec = 5;
        # text up to 360M, eight images of up to 25M held about three times,
        # and room: running out would take text down with the images
        MemoryMax = "1536M";
        CPUWeight = 20;
        Nice = 10;
      };
    };

    systemd.tmpfiles.settings.hycanvas = {
      "${dataDir}/storage/designs/*/exports".e.age = "2d";
      "${dataDir}/spool".e.age = "2d";
    };

    systemd.services.hycanvas-sweep = {
      description = "Design editor: remove leftovers";
      startAt = "minutely";
      # not the server: it may be down because the dataset is full
      requisite = [ "hycanvas-postgres.service" ];
      after = [
        "hycanvas-postgres.service"
        "hycanvas.service"
      ];
      path = [ pkgs.findutils ];
      serviceConfig = hardening // {
        Type = "oneshot";
        TimeoutStartSec = "15min";
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        ReadWritePaths = [ dataDir ];
        Nice = 10;
      };
      # The server stores a file before its row, so a refused save leaves one
      # behind: files without a row go two minutes after their last write or
      # rename (ctime). Deleted rows give their space back to the database
      # limit only by a rewrite of the tables: near the limit, once an hour.
      script = ''
        set -euo pipefail
        export LC_ALL=C
        ${psql} -f ${./sweep.sql}
        [ -d ${dataDir}/storage ] || exit 0
        cd ${dataDir}/storage
        mkdir -p designs assets
        find designs assets \( -path 'assets/*' -o -path '*/snapshots/*' \) -type f -cmin +2 | sort > /tmp/files
        ${psql} -At -c 'SELECT blob_url FROM design_snapshots UNION SELECT storage_key FROM assets
          UNION SELECT storage_key FROM direct_uploads' | sort > /tmp/used
        comm -23 /tmp/files /tmp/used | while IFS= read -r f; do
          find "$f" -cmin +2 -delete || [ ! -e "$f" ]
        done
        find designs assets -mindepth 1 -type d -empty -mmin +10 -delete
        size=$(${psql} -At -c 'SELECT pg_database_size(current_database())')
        free=$(df -B1 --output=avail ${pgDir} | tail -n1)
        if [ "$size" -gt ${toString (cfg.databaseLimit / 100 * 80)} ] && [ "$free" -gt "$size" ] \
          && [ -z "$(find ${dataDir}/vacuumed -mmin -60 2>/dev/null)" ]; then
          touch ${dataDir}/vacuumed && ${psql} -c 'VACUUM FULL'
        fi
      '';
    };

    systemd.services.hycanvas-usage = {
      description = "Design editor: storage below 85 percent";
      startAt = "hourly";
      after = [ "hycanvas-storage.service" ];
      serviceConfig = hardening // {
        Type = "oneshot";
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
      };
      script = ''
        set -eu
        rc=0
        for dir in ${dataDir} ${pgDir}; do
          pct=$(df --output=pcent "$dir" | tail -n1 | tr -dc 0-9)
          echo "$dir: $pct%"
          [ "$pct" -lt 85 ] || rc=1
        done
        size=$(${psql} -At -c 'SELECT pg_database_size(current_database())')
        echo "database: $size of ${toString cfg.databaseLimit}"
        [ "$size" -lt ${toString (cfg.databaseLimit / 100 * 85)} ] || rc=1
        exit $rc
      '';
    };

    systemd.services.hycanvas-pgdump = {
      description = "Design editor: frozen copy for the backup";
      requires = [ "hycanvas-postgres.service" ];
      after = [ "hycanvas-postgres.service" ];
      serviceConfig = hardening // {
        Type = "oneshot";
        TimeoutStartSec = "30min";
        ReadWritePaths = [ dumpDir ];
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
      };
      script = ''
        set -eu
        rm -f ${dumpDir}/hycanvas.new
        ${pg}/bin/pg_dump -Fc -h ${pgSocket} -U ${user} hycanvas > ${dumpDir}/hycanvas.new
        mv ${dumpDir}/hycanvas.new ${dumpDir}/hycanvas.dump
        mkdir -p ${dumpDir}/storage
        rc=0
        ${pkgs.rsync}/bin/rsync -a --delete-before --exclude='/designs/*/exports' \
          ${dataDir}/storage/ ${dumpDir}/storage/ || rc=$?
        [ "$rc" = 0 ] || [ "$rc" = 24 ] # 24: files deleted meanwhile
      '';
    };
    clan.core.state.hycanvas = {
      # Only the copy: borg fails the whole host's job when a file vanishes
      # or changes while it reads, which any visitor could cause.
      folders = [ dumpDir ];
      # A failing pre-backup command would cancel the backup of every other
      # service on the host: keep the last dump; the failed unit alerts.
      preBackupScript = ''
        ${config.systemd.package}/bin/systemctl start hycanvas-pgdump.service \
          || echo "hycanvas: dump failed, backing up the last one" >&2
      '';
    };

    hyper.mullvadEgress = {
      tunnels.${cfg.tunnel}.users = [ user ] ++ lib.optional (cfg.ai.keyFile != null) aiUser;
      dns.services = [ "hycanvas" ] ++ lib.optional (cfg.ai.keyFile != null) "hycanvas-ai";
      tunnelOnly = {
        hycanvas = [ backend ];
      } // lib.optionalAttrs (cfg.ai.keyFile != null) {
        hycanvas-ai = [ "127.0.0.1:${toString cfg.ai.proxyPort}" ];
      };
    };

    networking.nftables.enable = true;
    networking.nftables.tables.hycanvas-loopback = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter - 1; policy accept;
        ${lib.concatMapStrings (r: "  ${r}\n") (
          (import ../loopback-gate.nix { inherit lib; }).ownedPortRules {
            inherit config;
            where = "hyper.hycanvas";
            portList = [ cfg.port ];
            owner = user;
            dialers = [ config.services.nginx.user ];
          }
          ++ lib.optionals (cfg.ai.keyFile != null) (
            (import ../loopback-gate.nix { inherit lib; }).ownedPortRules {
              inherit config;
              where = "hyper.hycanvas.ai";
              portList = [ cfg.ai.proxyPort ];
              owner = aiUser;
              dialers = [ config.services.nginx.user ];
            }
          )
        )}}
      '';
    };

    services.nginx.additionalModules = [ pkgs.nginxModules.njs ];
    services.nginx.appendHttpConfig = front.appendHttpConfig;
    # nginx's default of 512 connections is shared by all sites of the host
    services.nginx.eventsConfig = "worker_connections 8192;";
    services.nginx.appendConfig = "worker_rlimit_nofile 32768;";
    services.nginx.virtualHosts = lib.mkMerge [
      {
        hycanvas = exposure.virtualHost cfg.host // {
          serverName = cfg.host;
          inherit (front) extraConfig locations;
        };
      }
      # The wire shim lives behind a path on the provider host (the gateway
      # vhost, or the test's fake provider): the server finds it through the
      # configured baseUrl, with a URL isSafeBaseURL accepts.
      (lib.mkIf (cfg.ai.keyFile != null) {
        ${aiHost}.locations."^~ /${cfg.ai.proxyPath}/" = {
          proxyPass = "http://127.0.0.1:${toString cfg.ai.proxyPort}/";
          extraConfig = ''
            client_max_body_size 32m;
            proxy_read_timeout 300s;
            proxy_request_buffering off;
            proxy_set_header Connection "";
          '';
        };
      })
    ];
    # another site's page must not drive a visitor's guest account
    services.hyperhermes.exposure.fetchMetadataGate.virtualHosts = [ "hycanvas" ];
    security.acme.certs.${cfg.host} = exposure.acmeCert cfg.host;
    hyper.porkbunRecords.records.${cfg.host} = {
      A = exposure.publicIPv4;
      AAAA = exposure.publicIPv6;
    };
  };
}
