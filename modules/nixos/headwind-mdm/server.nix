# Headwind MDM Community Edition (h-mdm/hmdm-server-v7: Tomcat web app +
# PostgreSQL), NixOS-native: the upstream WAR and shared-library bundle
# pinned by hash, run by nixpkgs' Tomcat 11 on JDK 21 with its own
# PostgreSQL instance, both as the static user `headwind-mdm`, on loopback
# only. The front (nginx, pocket-id, TLS) is ./default.nix; this file is
# what ./test.nix boots as is.
#
#   - State under `stateDir`: pgdata/ (the database), work/ (Headwind's
#     base.directory: files/ = the APKs it serves, plugins/, logs/), dump/
#     (pg_dumpall for the backup). ./default.nix puts it on a ZFS dataset.
#   - Tomcat's base is rebuilt in /run/headwind-mdm at every start: conf
#     from the store, the context file (JDBC password, hash secret, JWT
#     key) rendered from clan vars, mode 0600. Only 127.0.0.1:`port`;
#     shutdown port off. PostgreSQL on 127.0.0.1:`dbPort` (password auth)
#     and a socket in /run/headwind-mdm-pg; both ports answer only uid
#     headwind-mdm and root (../loopback-gate.nix).
#   - First start: Headwind creates its schema (liquibase), then runs the
#     upstream init SQL (sql.init.script.path; demo configurations and
#     app catalogue) once. headwind-mdm-setup then (every start,
#     idempotent, psql quiet): the admin account's login/password from
#     clan vars (upstream's admin/admin never survives a start; email
#     reset off), the demo device removed, the main app (com.hmdm.launcher)
#     pointed at OUR signed agent in files/, one configuration per
#     `configurations` entry (agent mode: not the launcher, no kiosk,
#     permissive, push by HTTPS long polling, the device admin password
#     from clan vars) and the `devices` pre-registered on it. New devices
#     are never created on demand (settings.createNewDevices stays false):
#     only a listed number can enroll.
#   - Device auth: secure.enrollment=1 with hash.secret from clan vars:
#     every device call must carry SHA-1(secret + number/path), which only
#     our agent build knows (./agent-sign.nix adds it at signing).
#   - Push: HTTPS long polling only (mqtt.server.uri empty: the embedded
#     ActiveMQ broker never starts, no port 31000).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.headwindMdm;
  user = "headwind-mdm";
  uid = 1228; # ../vault-ids.nix ladder
  vars = config.clan.core.vars.generators;
  serverVersion = "7.06.1";
  war = pkgs.fetchurl {
    url = "https://h-mdm.com/files/hmdm-${serverVersion}-os.war";
    hash = "sha256-99IXgJvjjFUlx4U499c/t4ClHIEpXMPlb9mC+WpfV48=";
  };
  # The installer bundle: lib/ (the shared jars v7 expects in Tomcat's
  # lib), install/sql (the init SQL). 7.06 is the bundle for 7.06.x.
  bundle = pkgs.fetchzip {
    url = "https://h-mdm.com/files/hmdm-7.06-install-ubuntu.zip";
    hash = "sha256-vzbeHb0A4qOdULcOIal9FnmM9A3h6EMLf7YIlk1d77Q=";
  };
  tomcat = pkgs.tomcat11;
  jdk = pkgs.jdk21_headless;
  pg = pkgs.postgresql_17;
  work = "${cfg.stateDir}/work";
  pgdata = "${cfg.stateDir}/pgdata";
  pgSocket = "/run/headwind-mdm-pg";
  base = "/run/headwind-mdm";
  baseUrl = "https://${cfg.publicHost}";
  initSql = pkgs.runCommand "headwind-mdm-init.sql" { } ''
    tr -d '\r' < ${bundle}/install/sql/hmdm_init.en.sql | sed \
      -e "s|_HMDM_BASE_|${work}|g" \
      -e "s|_HMDM_VERSION_|${cfg.agent.version}|g" \
      -e "s|_HMDM_APK_|${cfg.agent.file}|g" \
      -e "s|_ADMIN_EMAIL_||g" > $out
    grep -q "INSERT INTO configurations" $out
  '';
  # Upstream's, plus: the signature-check classes log the EXPECTED
  # signature on a mismatch, which anyone can trigger; only errors from
  # them, so valid signatures never reach the journal or the log files.
  log4j = pkgs.runCommand "headwind-mdm-log4j.xml" { } ''
    tr -d '\r' < ${bundle}/install/log4j_template.xml \
      | sed -e "s|_BASE_DIRECTORY_|${work}|g" > $out
    quiet=""
    for c in com.hmdm.rest.resource.DownloadFilesServlet com.hmdm.rest.resource.SyncResource \
        com.hmdm.notification.rest.LongPollingServlet com.hmdm.notification.rest.NotificationResource \
        com.hmdm.notification.rest com.hmdm.rest.resource; do
      quiet="$quiet<logger name=\"$c\"><level value=\"ERROR\"/></logger>"
    done
    sed -i "s|<root>|$quiet<root>|" $out
    grep -q 'DownloadFilesServlet' $out
  '';
  serverXml = pkgs.writeText "headwind-mdm-server.xml" ''
    <?xml version="1.0" encoding="UTF-8"?>
    <Server port="-1" shutdown="SHUTDOWN">
      <Listener className="org.apache.catalina.startup.VersionLoggerListener" />
      <Service name="Catalina">
        <Connector address="127.0.0.1" port="${toString cfg.port}" protocol="HTTP/1.1"
                   connectionTimeout="20000" maxThreads="100" server="headwind"
                   maxPostSize="209715200" />
        <Engine name="Catalina" defaultHost="localhost">
          <Host name="localhost" appBase="webapps" unpackWARs="true" autoDeploy="false"
                deployOnStartup="true">
            <Valve className="org.apache.catalina.valves.ErrorReportValve"
                   showReport="false" showServerInfo="false" />
          </Host>
        </Engine>
      </Service>
    </Server>
  '';
  # @NAME@ placeholders filled at start from the credentials.
  contextTemplate = pkgs.writeText "headwind-mdm-ROOT.xml" ''
    <?xml version="1.0" encoding="UTF-8"?>
    <Context crossContext="true">
      <Parameter name="JDBC.driver" value="org.postgresql.Driver"/>
      <Parameter name="JDBC.url" value="jdbc:postgresql://127.0.0.1:${toString cfg.dbPort}/hmdm"/>
      <Parameter name="JDBC.username" value="hmdm"/>
      <Parameter name="JDBC.password" value="@DB_PASSWORD@"/>
      <Parameter name="base.directory" value="${work}"/>
      <Parameter name="files.directory" value="${work}/files"/>
      <Parameter name="base.url" value="${baseUrl}"/>
      <Parameter name="usage.scenario" value="private"/>
      <Parameter name="secure.enrollment" value="1"/>
      <Parameter name="hash.secret" value="@HASH_SECRET@"/>
      <Parameter name="strict.transport.security" value="1"/>
      <Parameter name="transmit.password" value="0"/>
      <Parameter name="plugins.files.directory" value="${work}/plugins"/>
      <Parameter name="plugin.devicelog.persistence.config.class" value="com.hmdm.plugins.devicelog.persistence.postgres.DeviceLogPostgresPersistenceConfiguration"/>
      <Parameter name="session.class" value="Db"/>
      <Parameter name="role.orgadmin.id" value="2"/>
      <Parameter name="swagger.host" value="${cfg.publicHost}"/>
      <Parameter name="swagger.base.path" value="/rest"/>
      <Parameter name="initialization.completion.signal.file" value="${base}/initialized"/>
      <Parameter name="log4j.config" value="file://${log4j}"/>
      <Parameter name="aapt.command" value="${pkgs.aapt}/bin/aapt2"/>
      <Parameter name="sql.init.script.path" value="${initSql}"/>
      <Parameter name="mqtt.server.uri" value=""/>
      <Parameter name="mqtt.external" value="0"/>
      <Parameter name="mqtt.auth" value="1"/>
      <Parameter name="polling.timeout" value="60"/>
      <Parameter name="device.fast.search.chars" value="5"/>
      <Parameter name="proxy.addresses" value="127.0.0.1"/>
      <Parameter name="proxy.ip.header" value="X-Real-IP"/>
      <Parameter name="jwt.secretkey" value="@JWT_SECRET@"/>
      <Parameter name="apk.trusted.url" value="${baseUrl}/files/"/>
      <Parameter name="customer.signup" value="0"/>
    </Context>
  '';
  psql = "${pg}/bin/psql -h ${pgSocket} -p ${toString cfg.dbPort} -v ON_ERROR_STOP=1 -q -X";
  configurationType = lib.types.submodule {
    options.description = lib.mkOption {
      type = lib.types.str;
      default = "Agent mode (not the launcher, no kiosk, no restrictions)";
    };
  };
  deviceType = lib.types.submodule {
    options = {
      configuration = lib.mkOption {
        type = lib.types.str;
        description = "Name of a `configurations` entry.";
      };
      description = lib.mkOption {
        type = lib.types.str;
        default = "";
      };
    };
  };
  sqlStr = s: "'" + lib.replaceStrings [ "'" ] [ "''" ] s + "'";
  setupSql = pkgs.writeText "headwind-mdm-setup.sql" ''
    SET log_min_error_statement = panic;
    BEGIN;
    -- the admin account (id 1): our login and password, no email reset
    UPDATE users SET login = :'admin_login', name = :'admin_login', password = :'admin_hash',
      passwordReset = false, passwordResetToken = NULL, authToken = NULL
      WHERE id = 1 AND (login IS DISTINCT FROM :'admin_login' OR password IS DISTINCT FROM :'admin_hash'
        OR passwordReset);
    -- any other account (none by default) cannot log in with a known password
    UPDATE users SET password = md5(random()::text) || md5(random()::text)
      WHERE id <> 1 AND login IN ('admin', 'superadmin');
    DELETE FROM devices WHERE number = 'h0001' AND lastUpdate = 0;
    UPDATE settings SET createNewDevices = false;
    -- the main app: our signed agent
    UPDATE applicationVersions SET version = ${sqlStr cfg.agent.version},
      versionCode = ${toString cfg.agent.versionCode},
      url = ${sqlStr "${baseUrl}/files/${cfg.agent.file}"}
      WHERE id = (SELECT latestVersion FROM applications WHERE pkg = 'com.hmdm.launcher' AND customerId = 1);
    ${lib.concatStrings (
      lib.mapAttrsToList (name: c: ''
        INSERT INTO configurations (name, description, type, password, iconsize, desktopheader,
            usedefaultdesignsettings, customerid, mainappid, eventreceivingcomponent, kioskmode,
            qrcodekey, autoupdate, blockstatusbar, systemupdatetype, pushoptions, keepalivetime,
            rundefaultlauncher, permissive, kioskexit)
          SELECT ${sqlStr name}, ${sqlStr c.description}, 0, :'device_password', 'SMALL', 'NO_HEADER',
            true, 1, a.latestVersion, 'com.hmdm.launcher.AdminReceiver', false,
            md5(random()::text), false, false, 0, 'polling', 300, true, true, true
          FROM applications a
          WHERE a.pkg = 'com.hmdm.launcher' AND a.customerId = 1
            AND NOT EXISTS (SELECT 1 FROM configurations WHERE name = ${sqlStr name} AND customerId = 1);
        UPDATE configurations SET description = ${sqlStr c.description}, password = :'device_password',
            mainappid = (SELECT latestVersion FROM applications WHERE pkg = 'com.hmdm.launcher' AND customerId = 1),
            eventreceivingcomponent = 'com.hmdm.launcher.AdminReceiver', kioskmode = false,
            pushoptions = 'polling', rundefaultlauncher = true, permissive = true
          WHERE name = ${sqlStr name} AND customerId = 1;
        INSERT INTO configurationApplications (configurationId, applicationId, remove, showIcon, applicationVersionId)
          SELECT c.id, a.id, false, false, a.latestVersion
          FROM configurations c, applications a
          WHERE c.name = ${sqlStr name} AND c.customerId = 1 AND a.pkg = 'com.hmdm.launcher' AND a.customerId = 1
            AND NOT EXISTS (SELECT 1 FROM configurationApplications ca WHERE ca.configurationId = c.id AND ca.applicationId = a.id);
      '') cfg.configurations
    )}
    ${lib.concatStrings (
      lib.mapAttrsToList (number: d: ''
        INSERT INTO devices (number, description, lastUpdate, configurationId, customerId)
          SELECT ${sqlStr number}, ${sqlStr d.description}, 0, c.id, 1 FROM configurations c
          WHERE c.name = ${sqlStr d.configuration} AND c.customerId = 1
            AND NOT EXISTS (SELECT 1 FROM devices WHERE number = ${sqlStr number});
        UPDATE devices SET configurationId = (SELECT id FROM configurations WHERE name = ${sqlStr d.configuration} AND customerId = 1)
          WHERE number = ${sqlStr number};
      '') cfg.devices
    )}
    COMMIT;
  '';
  hardening = {
    NoNewPrivileges = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    CapabilityBoundingSet = "";
    SystemCallArchitectures = "native";
    UMask = "0077";
  };
in
{
  options.hyper.headwindMdm = {
    enable = lib.mkEnableOption "Headwind MDM CE (server) with our own agent build";
    publicHost = lib.mkOption {
      type = lib.types.str;
      example = "mdm.example.com";
      description = "Public https name: base.url, the agent's BASE_URL, the main app's download URL.";
    };
    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/headwind-mdm";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3342;
      description = "Tomcat's loopback HTTP port.";
    };
    dbPort = lib.mkOption {
      type = lib.types.port;
      default = 3343;
      description = "PostgreSQL's loopback port.";
    };
    adminLogin = lib.mkOption {
      type = lib.types.str;
      default = "mdm-admin";
      description = "Login of the web panel's administrator (upstream's `admin` is renamed).";
    };
    agent = {
      version = lib.mkOption { type = lib.types.str; };
      versionCode = lib.mkOption { type = lib.types.ints.positive; };
      file = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9._-]+\\.apk";
        description = "File name of the signed agent in work/files (the main app's URL).";
      };
    };
    configurations = lib.mkOption {
      type = lib.types.attrsOf configurationType;
      default = { };
      description = "Device configurations kept in agent mode by headwind-mdm-setup (name -> settings).";
    };
    devices = lib.mkOption {
      type = lib.types.attrsOf deviceType;
      default = { };
      description = "Device numbers pre-registered (only these can enroll).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = lib.mapAttrsToList (n: d: {
      assertion = cfg.configurations ? ${d.configuration};
      message = "hyper.headwindMdm.devices.${n}.configuration: no configuration ${d.configuration}.";
    }) cfg.devices;

    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
      home = cfg.stateDir;
    };
    users.groups.${user}.gid = uid;

    # Server secrets. NEVER regenerate hash-secret once a phone is
    # enrolled: it is built into the signed agent and every request of an
    # installed agent is signed with it (a new one locks the phones out
    # until they get an agent signed with it, which they then cannot
    # download: the download is signed with the old one).
    clan.core.vars.generators.headwind-mdm = {
      files = {
        # Dave's web panel login (after pocket-id): `clan vars get som
        # headwind-mdm/admin-password`
        admin-password.deploy = false;
        admin-password-hash.owner = user;
        hash-secret.owner = user;
        db-password.owner = user;
        jwt-secret.owner = user;
        library-api-key = { }; # root only: the signing unit
        # the agent's on-phone admin panel (Headwind: configuration password)
        device-password.owner = user;
      };
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        set -eu
        rand() { openssl rand -hex "$1" | tr -d '\n'; }
        rand 16 > "$out"/admin-password
        # Headwind's hash: SHA-1(upper(md5(password)) + its fixed salt), hex
        md5=$(printf %s "$(cat "$out"/admin-password)" | md5sum | cut -d' ' -f1 | tr a-f A-F)
        printf %s "$md5""5YdSYHyg2U" | sha1sum | cut -d' ' -f1 | tr a-f A-F | tr -d '\n' > "$out"/admin-password-hash
        rand 20 > "$out"/hash-secret
        rand 24 > "$out"/db-password
        rand 32 > "$out"/jwt-secret
        rand 16 > "$out"/library-api-key
        rand 6 > "$out"/device-password
      '';
    };

    systemd.tmpfiles.settings.headwind-mdm = {
      # 0711: nginx reads agent.json (non-secret) below; the rest is 0700.
      ${cfg.stateDir}.d = {
        inherit user;
        group = user;
        mode = "0711";
      };
    };

    systemd.services.headwind-mdm-postgres = {
      description = "Headwind MDM: PostgreSQL";
      after = [ "network.target" ];
      path = [
        pg
        pkgs.coreutils
      ];
      serviceConfig = hardening // {
        User = user;
        Group = user;
        RuntimeDirectory = "headwind-mdm-pg";
        RuntimeDirectoryMode = "0750";
        ReadWritePaths = [ cfg.stateDir ];
        LoadCredential = [ "db-password:${vars.headwind-mdm.files.db-password.path}" ];
        TimeoutStartSec = "5min";
        TimeoutStopSec = "2min";
        KillSignal = "SIGINT";
        Restart = "on-failure";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_UNIX"
        ];
      };
      preStart = ''
        set -eu
        install -d -m 0700 ${pgdata} ${cfg.stateDir}/dump
        if [ ! -s ${pgdata}/PG_VERSION ]; then
          initdb -D ${pgdata} -U ${user} --auth-local=peer --auth-host=scram-sha-256 -E UTF8 --locale=C.UTF-8 >/dev/null
        fi
      '';
      script = ''
        exec postgres -D ${pgdata} -c listen_addresses=127.0.0.1 -c port=${toString cfg.dbPort} \
          -c unix_socket_directories=${pgSocket} -c password_encryption=scram-sha-256 \
          -c log_min_error_statement=panic -c shared_buffers=128MB
      '';
      postStart = ''
        set -eu
        for _ in $(seq 1 300); do
          ${psql} -d postgres -c "" 2>/dev/null && break
          sleep 0.2
        done
        pw=$(cat "$CREDENTIALS_DIRECTORY/db-password")
        case "$pw" in *[!0-9a-f]*|"") echo "headwind-mdm-postgres: bad db password" >&2; exit 1 ;; esac
        ${psql} -d postgres <<EOF >/dev/null 2>&1 || { echo "headwind-mdm-postgres: role setup failed (output suppressed)" >&2; exit 1; }
        SET log_min_error_statement = panic;
        SELECT 'CREATE ROLE hmdm LOGIN' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hmdm')\gexec
        ALTER ROLE hmdm PASSWORD '$pw';
        SELECT 'CREATE DATABASE hmdm OWNER hmdm' WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'hmdm')\gexec
        EOF
      '';
    };

    systemd.services.headwind-mdm = {
      description = "Headwind MDM: Tomcat";
      wantedBy = [ "multi-user.target" ];
      requires = [ "headwind-mdm-postgres.service" ];
      after = [ "headwind-mdm-postgres.service" ];
      restartTriggers = [ contextTemplate ];
      environment = {
        CATALINA_HOME = "${tomcat}";
        CATALINA_BASE = base;
        CATALINA_TMPDIR = "${base}/temp";
        JAVA_HOME = "${jdk}";
        JAVA_OPTS = "-Xmx1g -Djava.security.egd=file:/dev/urandom -Djava.awt.headless=true";
      };
      path = [
        pkgs.coreutils
        pkgs.gnused
      ];
      serviceConfig = hardening // {
        User = user;
        Group = user;
        RuntimeDirectory = "headwind-mdm";
        RuntimeDirectoryMode = "0700";
        ReadWritePaths = [ cfg.stateDir ];
        LoadCredential = [
          "db-password:${vars.headwind-mdm.files.db-password.path}"
          "hash-secret:${vars.headwind-mdm.files.hash-secret.path}"
          "jwt-secret:${vars.headwind-mdm.files.jwt-secret.path}"
        ];
        ExecStart = "${tomcat}/bin/catalina.sh run";
        SuccessExitStatus = 143;
        TimeoutStartSec = "5min";
        Restart = "on-failure";
        RestartSec = 10;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        MemoryMax = "2G";
        CPUWeight = 50;
        IOWeight = 50;
      };
      preStart = ''
        set -eu
        install -d -m 0700 ${work} ${work}/files ${work}/plugins ${work}/logs
        [ -d ${work}/emails ] || cp -r --no-preserve=mode ${bundle}/install/emails ${work}/emails
        cd ${base}
        rm -rf conf webapps work temp logs lib initialized
        mkdir -p conf/Catalina/localhost webapps work temp logs
        cp --no-preserve=mode ${tomcat}/conf/{web.xml,catalina.properties,logging.properties,context.xml} conf/
        cp --no-preserve=mode ${serverXml} conf/server.xml
        ln -s ${bundle}/lib lib
        ln -s ${war} webapps/ROOT.war
        # bash substitution only: no secret in any process's argv
        ctx=$(<${contextTemplate})
        for k in db-password hash-secret jwt-secret; do
          v=$(<"$CREDENTIALS_DIRECTORY/$k")
          case "$v" in *[!0-9a-f]*|"") echo "headwind-mdm: bad $k" >&2; exit 1 ;; esac
          case $k in
            db-password) ctx=''${ctx//@DB_PASSWORD@/$v} ;;
            hash-secret) ctx=''${ctx//@HASH_SECRET@/$v} ;;
            jwt-secret) ctx=''${ctx//@JWT_SECRET@/$v} ;;
          esac
        done
        printf '%s\n' "$ctx" > conf/Catalina/localhost/ROOT.xml
      '';
      # ready once the web app signalled its initialization
      postStart = ''
        for _ in $(seq 1 1500); do
          [ -e ${base}/initialized ] && exit 0
          sleep 0.2
        done
        echo "headwind-mdm: web app not initialized after 5 min" >&2
        exit 1
      '';
    };

    # Accounts, configurations, devices, the main app (see the header).
    systemd.services.headwind-mdm-setup = {
      description = "Headwind MDM: admin account, configurations, devices";
      wantedBy = [ "headwind-mdm.service" ];
      after = [ "headwind-mdm.service" ];
      bindsTo = [ "headwind-mdm.service" ];
      restartTriggers = [ setupSql ];
      path = [ pkgs.coreutils ];
      serviceConfig = hardening // {
        Type = "oneshot";
        RemainAfterExit = true;
        User = user;
        Group = user;
        LoadCredential = [
          "admin-password-hash:${vars.headwind-mdm.files.admin-password-hash.path}"
          "device-password:${vars.headwind-mdm.files.device-password.path}"
        ];
        TimeoutStartSec = "10min";
        RestrictAddressFamilies = [ "AF_UNIX" ];
      };
      # psql quiet, output dropped: an error's context would echo values.
      script = ''
        set -eu
        hash=$(<"$CREDENTIALS_DIRECTORY/admin-password-hash")
        dev=$(<"$CREDENTIALS_DIRECTORY/device-password")
        case "$hash$dev" in *[!0-9A-Fa-f]*|"") echo "headwind-mdm-setup: bad credential" >&2; exit 1 ;; esac
        # the init SQL runs in a startup task after liquibase: wait for it
        for _ in $(seq 1 300); do
          # init SQL done (configuration 3) and Headwind's own conversion of
          # the md5 admin password done (it would overwrite ours otherwise)
          n=$(${psql} -d hmdm -tA -c "SELECT count(*) FROM configurations WHERE id = 3
            AND NOT EXISTS (SELECT 1 FROM users WHERE length(password) = 32)" 2>/dev/null || true)
          [ "$n" = 1 ] && break
          sleep 2
        done
        [ "$n" = 1 ] || { echo "headwind-mdm-setup: init SQL never ran" >&2; exit 1; }
        # values on stdin (printf is a builtin): never in psql's argv
        if ! { printf '\\set admin_hash %s\n\\set device_password %s\n' "$hash" "$dev"; cat ${setupSql}; } \
            | ${psql} -d hmdm -v VERBOSITY=terse -v admin_login=${lib.escapeShellArg cfg.adminLogin} >/dev/null 2>&1; then
          echo "headwind-mdm-setup: setup SQL failed (psql output suppressed)" >&2
          exit 1
        fi
      '';
    };

    # pg_dumpall before each backup (./default.nix's clan state)
    systemd.services.headwind-mdm-pgdump = {
      description = "Headwind MDM: pg_dumpall for the backup";
      serviceConfig = hardening // {
        Type = "oneshot";
        User = user;
        Group = user;
        ReadWritePaths = [ cfg.stateDir ];
        RestrictAddressFamilies = [ "AF_UNIX" ];
      };
      script = ''
        set -eu
        ${pg}/bin/pg_dumpall -h ${pgSocket} -p ${toString cfg.dbPort} > ${cfg.stateDir}/dump/all.sql.new
        mv ${cfg.stateDir}/dump/all.sql.new ${cfg.stateDir}/dump/all.sql
      '';
    };

    networking.nftables.enable = true;
    networking.nftables.tables.headwind-mdm = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
        ${
          lib.concatMapStrings (r: "  ${r}\n") (
            let
              gate = import ../loopback-gate.nix { inherit lib; };
            in
            gate.allowOnlyRules {
              inherit config;
              where = "hyper.headwindMdm (tomcat)";
              inherit (cfg) port;
              users = [
                user
                config.services.nginx.user
              ];
            }
            ++ gate.allowOnlyRules {
              inherit config;
              where = "hyper.headwindMdm (postgres)";
              port = cfg.dbPort;
              users = [ user ];
            }
          )
        }}
      '';
    };
  };
}
