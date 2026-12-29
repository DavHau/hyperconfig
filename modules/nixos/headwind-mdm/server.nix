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
#     only a listed number can enroll. The pinned `apps` (official APKs,
#     hash + signing cert + manifest checked at build time, ./apps.nix)
#     are copied to files/ and upserted as each app's latest version; a
#     configuration's `apps` are linked to it as "install", and its phones
#     get a configUpdated push whenever those links change. Apps added in
#     the UI stay; removing one from `apps` only stops managing it.
#   - Apps this host signs itself (`signedApps`, ./signed_apps.py): their
#     APK exists only at runtime, so headwind-mdm-signed-apps takes the
#     newest one from its directory, whenever that changes and without a
#     deploy: checked like the pinned ones, then the phones are told. The
#     agent never goes back to an older versionCode, so an app that
#     updated itself meanwhile is left alone.
#   - `reportApps` of a configuration: packages whose presence the phone
#     reports, by name only; nothing is installed or removed. The agent
#     never sends the list of all apps.
#   - `ownConfiguration` of a device: a copy of its configuration for this
#     phone alone, `phone-<number>`, for apps that only it gets
#     (./phone-access.nix). There the person answers every permission.
#   - `mdmctl` (./mdmctl.py, root here): status of a phone and the few
#     messages a set-up needs. Nothing in it locks or wipes a phone.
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
        <Connector address="${cfg.listenAddress}" port="${toString cfg.port}" protocol="HTTP/1.1"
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
      <Parameter name="proxy.addresses" value="${cfg.frontAddress}"/>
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
    options.apps = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "org.fdroid.fdroid" ];
      description = "Package names of `apps` or `signedApps` the phones on this configuration install (silently).";
    };
    options.reportApps = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        "org.example.app" = "Example";
      };
      description = ''
        Package -> name of apps to look for on these phones: `mdmctl status`
        then shows whether they are installed. Never installed or removed.
      '';
    };
    options.permissions = lib.mkOption {
      type = lib.types.attrsOf (lib.types.nonEmptyListOf (lib.types.strMatching "[A-Za-z0-9_.]+"));
      default = { };
      example = {
        "org.example.app" = [ "android.permission.BLUETOOTH_CONNECT" ];
      };
      description = ''
        Package of this configuration's `apps` -> the runtime permissions the
        agent grants it; the person decides about all others. Needs our agent
        from versionCode ${toString selectiveAgent}. A package without an entry gets
        nothing if another one of this configuration has one, else everything
        it asks for, and the person cannot take that away.
      '';
    };
  };
  # The first agent that knows the setting `grant_permissions` (./agent/package.nix).
  selectiveAgent = 16421;
  hex64 = lib.types.strMatching "[0-9a-f]{64}";
  appType = lib.types.submodule {
    options = {
      name = lib.mkOption { type = lib.types.str; };
      version = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9._+-]+";
        description = "versionName as in the APK (checked at build time).";
      };
      versionCode = lib.mkOption { type = lib.types.ints.positive; };
      url = lib.mkOption {
        type = lib.types.str;
        description = "Official download of the APK (fetched at build time).";
      };
      sha256 = lib.mkOption {
        type = hex64;
        description = "SHA-256 of the APK file.";
      };
      certSha256 = lib.mkOption {
        type = hex64;
        description = "SHA-256 of the APK's (single) signing certificate, checked with apksigner.";
      };
    };
  };
  signedAppType = lib.types.submodule {
    options = {
      name = lib.mkOption { type = lib.types.str; };
      directory = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/android-apps";
        description = "Directory with the signed APKs, readable for everybody.";
      };
      prefix = lib.mkOption {
        type = lib.types.strMatching "[a-z0-9-]+";
        example = "pebble-link-roman";
        description = "The files are `<prefix>-<digit>*.apk`; the highest versionCode counts.";
      };
      certSha256 = lib.mkOption {
        type = hex64;
        description = "SHA-256 of the APK's (single) signing certificate.";
      };
      assets = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
        description = "JSON files in the APK and what they must hold: tells apart two apps with one package name.";
      };
    };
  };
  appFile = pkg: a: "${pkg}_${toString a.versionCode}.apk";
  # The pinned APK, refused at build time unless its signature verifies,
  # it has exactly the one expected signer and its manifest names the
  # declared package, versionCode and versionName.
  appApk =
    pkg: a:
    pkgs.runCommand "headwind-mdm-app-${appFile pkg a}"
      {
        src = pkgs.fetchurl {
          inherit (a) url;
          sha256 = a.sha256;
        };
        nativeBuildInputs = [
          pkgs.apksigner
          pkgs.aapt
        ];
      }
      ''
        set -euo pipefail
        apksigner verify --print-certs "$src" > certs
        # every signer line (v1..v3 / "Signer #n") must name the one cert
        certs=$(sed -n 's/.*[Ss]igner.*certificate SHA-256 digest: \([0-9a-f]*\)$/\1/p' certs | sort -u)
        [ "$certs" = ${a.certSha256} ] \
          || { echo "${pkg}: signers are not exactly ${a.certSha256}" >&2; cat certs >&2; exit 1; }
        aapt2 dump badging "$src" > badging
        head -n1 badging | grep -qF "package: name='${pkg}' versionCode='${toString a.versionCode}' versionName='${a.version}'" \
          || { echo "${pkg}: manifest mismatch: $(head -n1 badging)" >&2; exit 1; }
        cp "$src" $out
      '';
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
      moveTo = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "https?://[A-Za-z0-9.:-]+");
        default = null;
        example = "https://mdm.example.org";
        description = ''
          Send the phone to another Headwind server. It goes only if that one
          answers with a configuration for its number, so it needs the same
          hash secret and the number registered there; else it stays here.
          Until its next restart the phone still asks this server for messages.
        '';
      };
      ownConfiguration = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Put the phone on a copy of `configuration` of its own, `phone-<number>`: what it gets there, no other phone gets.";
      };
    };
  };
  own = lib.filterAttrs (_: d: d.ownConfiguration) cfg.devices;
  configurationOf = number: d: if d.ownConfiguration then "phone-${number}" else d.configuration;
  # Those of `configurations` and the phones' own.
  configurations =
    cfg.configurations
    // lib.mapAttrs' (
      number: d:
      lib.nameValuePair (configurationOf number d) (
        cfg.configurations.${d.configuration}
        // {
          description = "As ${d.configuration}, for ${number} alone";
          askPermissions = true;
        }
      )
    ) own;
  sqlStr = s: "'" + lib.replaceStrings [ "'" ] [ "''" ] s + "'";
  # An app at one version (SQL expressions) as its latest: adopts a
  # same-package app made in the UI.
  upsertApp = pkg: a: ''
    INSERT INTO applications (pkg, name, showIcon, customerId, system, type, runAfterInstall, runAtBoot, useKiosk)
      SELECT ${sqlStr pkg}, ${sqlStr a.name}, false, 1, false, 'app', false, false, false
      WHERE NOT EXISTS (SELECT 1 FROM applications WHERE pkg = ${sqlStr pkg} AND customerId = 1);
    UPDATE applications SET name = ${sqlStr a.name}
      WHERE pkg = ${sqlStr pkg} AND customerId = 1 AND name IS DISTINCT FROM ${sqlStr a.name};
    INSERT INTO applicationVersions (applicationId, version, versionCode, url, split)
      SELECT id, ${a.version}, ${a.versionCode}, ${a.url}, false
      FROM applications WHERE pkg = ${sqlStr pkg} AND customerId = 1
      ON CONFLICT (applicationId, version) DO UPDATE SET versionCode = EXCLUDED.versionCode, url = EXCLUDED.url, split = false
      WHERE applicationVersions.versionCode IS DISTINCT FROM EXCLUDED.versionCode
        OR applicationVersions.url IS DISTINCT FROM EXCLUDED.url OR applicationVersions.split;
    UPDATE applications a SET latestVersion = v.id FROM applicationVersions v
      WHERE v.applicationId = a.id AND v.version = ${a.version}
        AND a.pkg = ${sqlStr pkg} AND a.customerId = 1 AND a.latestVersion IS DISTINCT FROM v.id;
  '';
  # Links it to a configuration (install, no icon), noting it when that
  # changed something.
  linkTo = linkIf "";
  linkIf = condition: name: pkg: ''
    WITH want AS (
      SELECT c.id AS cid, a.id AS aid, a.latestVersion AS vid FROM configurations c, applications a
      WHERE c.name = ${sqlStr name} AND c.customerId = 1 AND a.pkg = ${sqlStr pkg} AND a.customerId = 1 ${condition}),
    upd AS (
      UPDATE configurationApplications ca SET applicationVersionId = w.vid, action = 1, remove = false
      FROM want w WHERE ca.configurationId = w.cid AND ca.applicationId = w.aid
        AND (ca.applicationVersionId IS DISTINCT FROM w.vid OR ca.action <> 1 OR ca.remove)
      RETURNING ca.configurationId),
    ins AS (
      INSERT INTO configurationApplications (configurationId, applicationId, remove, showIcon, applicationVersionId, action)
      SELECT w.cid, w.aid, false, false, w.vid, 1 FROM want w
      WHERE NOT EXISTS (SELECT 1 FROM configurationApplications ca
        WHERE ca.configurationId = w.cid AND ca.applicationId = w.aid)
      RETURNING configurationId)
    INSERT INTO hw_changed SELECT configurationId FROM upd UNION SELECT configurationId FROM ins;
  '';
  # ... to every configuration that lists it.
  linkApp =
    pkg:
    lib.concatStrings (
      lib.mapAttrsToList (
        name: c: lib.optionalString (lib.elem pkg c.apps) (linkTo name pkg + grantSql name pkg c)
      ) configurations
    );
  # `permissions` as the agent's setting `grant_permissions` of that app.
  grantSql =
    name: pkg: c:
    let
      value =
        if c.permissions ? ${pkg} then sqlStr (lib.concatStringsSep "," c.permissions.${pkg}) else "NULL";
      own = ''
        s.name = 'grant_permissions'
          AND s.extRefId = (SELECT id FROM configurations WHERE name = ${sqlStr name} AND customerId = 1)
          AND s.applicationId = (SELECT id FROM applications WHERE pkg = ${sqlStr pkg} AND customerId = 1)'';
    in
    ''
      WITH gone AS (
        DELETE FROM configurationApplicationSettings s WHERE ${own} AND s.value IS DISTINCT FROM ${value}
          RETURNING s.extRefId)
      INSERT INTO hw_changed SELECT extRefId FROM gone;
      WITH new AS (
        INSERT INTO configurationApplicationSettings (applicationId, name, type, value, readonly, extRefId, lastUpdate)
          SELECT a.id, 'grant_permissions', 'STRING', ${value}, true, c.id, 0 FROM configurations c, applications a
          WHERE c.name = ${sqlStr name} AND c.customerId = 1 AND a.pkg = ${sqlStr pkg} AND a.customerId = 1
            AND ${value} IS NOT NULL AND NOT EXISTS (SELECT 1 FROM configurationApplicationSettings s WHERE ${own})
          RETURNING extRefId)
      INSERT INTO hw_changed SELECT extRefId FROM new;
    '';
  changedTable = "CREATE TEMP TABLE hw_changed (cid integer) ON COMMIT DROP; CREATE TEMP TABLE hw_moved (did integer) ON COMMIT DROP;";
  # A configUpdated push for the phones on those configurations, and for
  # those that were put on another one.
  tellPhones = ''
    WITH m AS (
      INSERT INTO pushMessages (messageType, deviceId)
      SELECT 'configUpdated', d.id FROM devices d WHERE d.configurationId IN (SELECT cid FROM hw_changed)
        OR d.id IN (SELECT did FROM hw_moved)
      RETURNING id)
    INSERT INTO pendingPushes (messageId, status, createTime)
      SELECT id, 0, (extract(epoch FROM clock_timestamp()) * 1000)::bigint FROM m;
  '';
  # An app without a URL: the agent installs nothing and reports whether the
  # package is there. No `showIcon`, version 0.
  reportSql = lib.concatStrings (
    lib.concatLists (
      lib.mapAttrsToList (
        name: c:
        lib.mapAttrsToList (
          pkg: title:
          ''
            INSERT INTO applications (pkg, name, showIcon, customerId, system, type, runAfterInstall, runAtBoot, useKiosk)
              SELECT ${sqlStr pkg}, ${sqlStr title}, false, 1, true, 'app', false, false, false
              WHERE NOT EXISTS (SELECT 1 FROM applications WHERE pkg = ${sqlStr pkg} AND customerId = 1);
            INSERT INTO applicationVersions (applicationId, version, versionCode, url, split)
              SELECT id, '0', 0, NULL, false FROM applications WHERE pkg = ${sqlStr pkg} AND customerId = 1
              ON CONFLICT (applicationId, version) DO UPDATE SET url = NULL WHERE applicationVersions.url IS NOT NULL;
            UPDATE applications a SET latestVersion = v.id FROM applicationVersions v
              WHERE v.applicationId = a.id AND v.version = '0' AND a.pkg = ${sqlStr pkg} AND a.customerId = 1
                AND a.latestVersion IS DISTINCT FROM v.id;
          ''
          + linkTo name pkg
        ) c.reportApps
      ) configurations
    )
  );
  # Signed apps the server has already, for the phones' own configurations: a phone
  # that moves there below must not be told about one without them. Only a version
  # that ./signed_apps.py checked and named: the latest one can also be what
  # another phone's agent installed (./phone_access.py, own_*).
  ownSignedSql = lib.concatStrings (
    lib.mapAttrsToList (
      number: d:
      lib.concatMapStrings (
        pkg:
        linkIf ''
          AND EXISTS (SELECT 1 FROM applicationVersions v WHERE v.id = a.latestVersion
            AND starts_with(v.url, ${sqlStr "${baseUrl}/files/${pkg}_"}))'' (configurationOf number d) pkg
      ) (lib.filter (pkg: cfg.signedApps ? ${pkg}) cfg.configurations.${d.configuration}.apps)
    ) own
  );
  # A phone's own configuration outlives a change of the one it copies: links of
  # ours that are not in the new one go. Those of the UI and of the phone's agent stay.
  unlinkSql = lib.concatStrings (
    lib.mapAttrsToList (
      number: d:
      let
        c = cfg.configurations.${d.configuration};
        gone = lib.subtractLists (c.apps ++ lib.attrNames c.reportApps) (
          lib.attrNames (cfg.apps // cfg.signedApps // reported)
        );
      in
      lib.optionalString (gone != [ ]) ''
        WITH gone AS (
          DELETE FROM configurationApplications ca USING configurations c, applications a
            WHERE ca.configurationId = c.id AND c.name = ${sqlStr (configurationOf number d)} AND c.customerId = 1
              AND ca.applicationId = a.id AND a.pkg IN (${lib.concatMapStringsSep ", " sqlStr gone})
            RETURNING ca.configurationId)
        INSERT INTO hw_changed SELECT configurationId FROM gone;
      ''
    ) own
  );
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
        ${lib.optionalString (c.askPermissions or false || c.permissions != { }) ''
          -- The fallback for apps and agents without the setting: ask, not grant.
          UPDATE configurations SET apppermissions = 'ASKALL' WHERE name = ${sqlStr name} AND customerId = 1;
        ''}
        INSERT INTO configurationApplications (configurationId, applicationId, remove, showIcon, applicationVersionId)
          SELECT c.id, a.id, false, false, a.latestVersion
          FROM configurations c, applications a
          WHERE c.name = ${sqlStr name} AND c.customerId = 1 AND a.pkg = 'com.hmdm.launcher' AND a.customerId = 1
            AND NOT EXISTS (SELECT 1 FROM configurationApplications ca WHERE ca.configurationId = c.id AND ca.applicationId = a.id);
      '') configurations
    )}
    -- the pinned apps (`apps`): adopt a same-package app made in the UI,
    -- make the pinned version its latest, link it to the configurations
    -- that list it (install, no icon); phones on a configuration whose
    -- links changed get a configUpdated push (delivered at their next
    -- long poll, at most polling.timeout later)
    ${changedTable}
    ${lib.concatStrings (
      lib.mapAttrsToList (
        pkg: a:
        upsertApp pkg {
          inherit (a) name;
          version = sqlStr a.version;
          versionCode = toString a.versionCode;
          url = sqlStr "${baseUrl}/files/${appFile pkg a}";
        }
        + linkApp pkg
      ) cfg.apps
    )}
    -- `permissions` of signed apps (nothing while the app is unknown): a
    -- shorter list must not wait for a good APK
    ${lib.concatStrings (
      lib.concatLists (
        lib.mapAttrsToList (
          name: c: map (pkg: grantSql name pkg c) (lib.filter (pkg: cfg.signedApps ? ${pkg}) c.apps)
        ) configurations
      )
    )}
    ${reportSql}
    ${ownSignedSql}
    ${unlinkSql}
    ${lib.concatStrings (
      lib.mapAttrsToList (number: d: ''
        INSERT INTO devices (number, description, lastUpdate, configurationId, customerId)
          SELECT ${sqlStr number}, ${sqlStr d.description}, 0, c.id, 1 FROM configurations c
          WHERE c.name = ${sqlStr (configurationOf number d)} AND c.customerId = 1
            AND NOT EXISTS (SELECT 1 FROM devices WHERE number = ${sqlStr number});
        WITH moved AS (
          UPDATE devices d SET configurationId = c.id FROM configurations c
            WHERE c.name = ${sqlStr (configurationOf number d)} AND c.customerId = 1
              AND d.number = ${sqlStr number} AND d.configurationId IS DISTINCT FROM c.id
            RETURNING d.id)
        INSERT INTO hw_moved SELECT id FROM moved;
      '') cfg.devices
    )}
    ${lib.concatMapStrings (n: ''
      DELETE FROM devices WHERE number = ${sqlStr n} AND customerId = 1;
    '') cfg.removedDevices}
    -- `moveTo`, on the phone's own configuration only
    ${lib.concatStrings (
      lib.mapAttrsToList (number: d: ''
        WITH sent AS (
          UPDATE configurations SET newServerUrl = ${if d.moveTo == null then "NULL" else sqlStr d.moveTo}
            WHERE name = ${sqlStr (configurationOf number d)} AND customerId = 1
              AND newServerUrl IS DISTINCT FROM ${if d.moveTo == null then "NULL" else sqlStr d.moveTo}
            RETURNING id)
        INSERT INTO hw_changed SELECT id FROM sent;
      '') own
    )}
    ${tellPhones}
    COMMIT;
  '';
  # One signed app (./signed_apps.py), :'version', :code and :'url' from its APK.
  signedSql =
    pkg: a:
    pkgs.writeText "headwind-mdm-${pkg}.sql" ''
      SET log_min_error_statement = panic;
      BEGIN;
      ${changedTable}
      ${upsertApp pkg {
        inherit (a) name;
        version = ":'version'";
        versionCode = ":code";
        url = ":'url'";
      }}
      ${linkApp pkg}
      ${tellPhones}
      COMMIT;
    '';
  signedSettings = pkgs.writeText "headwind-mdm-signed-apps.json" (
    builtins.toJSON {
      files = "${work}/files";
      url = "${baseUrl}/files";
      psql = lib.splitString " " psql ++ [
        "-d"
        "hmdm"
      ];
      apps = lib.mapAttrs (pkg: a: {
        inherit (a)
          directory
          prefix
          certSha256
          assets
          ;
        sql = signedSql pkg a;
      }) cfg.signedApps;
    }
  );
  signed = cfg.signedApps != { };
  reported = lib.mergeAttrsList (lib.mapAttrsToList (_: c: c.reportApps) configurations);
  # Runs whenever a signed APK changes, and on every switch and boot.
  signedWatch = import ../../../hyperhermes/lib/watched-path.nix { inherit lib; } {
    name = "headwind-mdm-signed-apps";
    description = "New signed APKs for Headwind MDM's phones";
    paths = lib.unique (lib.mapAttrsToList (_: a: a.directory) cfg.signedApps);
    service = {
      description = "Headwind MDM: hand the newest signed APKs to the phones";
      after = [
        "headwind-mdm-setup.service"
        "android-apps-sign.service"
      ];
      path = [
        pkgs.aapt
        pkgs.apksigner
        pkgs.coreutils
      ];
      serviceConfig = hardening // {
        Type = "oneshot";
        User = user;
        Group = user;
        ReadWritePaths = [ "${work}/files" ];
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        # A switch starts this while the setup is still stopped. That run is
        # skipped, not failed (as with Requisite=): the setup starts it again.
        ExecCondition = "${config.systemd.package}/bin/systemctl is-active --quiet headwind-mdm-setup.service";
        ExecStart = "${pkgs.python3}/bin/python3 -P ${./signed_apps.py} ${signedSettings}";
      };
    };
  };
  mdmctl = pkgs.writeShellScriptBin "mdmctl" ''
    export MDMCTL_PSQL=${lib.escapeShellArg "${pkgs.util-linux}/bin/runuser -u ${user} -- ${psql} -d hmdm"}
    exec ${pkgs.python3}/bin/python3 -P ${./mdmctl.py} "$@"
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
      description = "Tomcat's HTTP port.";
    };
    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Tomcat's address. In a container the one its host's nginx reaches.";
    };
    frontAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Address the front's nginx comes from: its X-Real-IP is believed.";
    };
    rootCommand = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Install root's `mdmctl` (./mdmctl.py).";
    };
    loopbackGate = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Only nginx and the service itself may dial the two loopback ports (nftables). Off in a container that is one person's.";
    };
    secrets = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      description = "Secret (the files of the clan vars generator `headwind-mdm`) -> its path here. By default that generator's.";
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
    psql = lib.mkOption {
      type = lib.types.str;
      internal = true;
      readOnly = true;
      default = "${psql} -d hmdm";
      description = "The command that opens the database, for uid ${user}.";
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
    removedDevices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Numbers this server forgets and refuses: phones that moved to another server. Dropping one from `devices` alone keeps it.";
    };
    apps = lib.mkOption {
      type = lib.types.attrsOf appType;
      default = { };
      description = ''
        Third-party apps by package name, pinned (URL, SHA-256, signing
        cert) and checked at build time; headwind-mdm-setup serves each as
        files/<pkg>_<versionCode>.apk and makes it the app's latest
        version. A configuration installs those in its `apps`.
      '';
    };
    signedApps = lib.mkOption {
      type = lib.types.attrsOf signedAppType;
      default = { };
      description = ''
        Apps signed on this host, by package name. The newest APK in
        `directory` is taken at runtime, so a release needs no deploy.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions =
      lib.mapAttrsToList (n: d: {
        assertion = cfg.configurations ? ${d.configuration};
        message = "hyper.headwindMdm.devices.${n}.configuration: no configuration ${d.configuration}.";
      }) cfg.devices
      ++ lib.mapAttrsToList (n: d: {
        assertion = d.moveTo == null || d.ownConfiguration;
        message = "hyper.headwindMdm.devices.${n}.moveTo needs `ownConfiguration`: every phone on a shared one would move.";
      }) cfg.devices
      ++ map (n: {
        assertion = !(cfg.devices ? ${n});
        message = "hyper.headwindMdm.removedDevices: ${n} is in `devices`, too.";
      }) cfg.removedDevices
      ++ map (n: {
        assertion = !lib.hasPrefix "phone-" n;
        message = "hyper.headwindMdm.configurations.${n}: names with phone- are the phones' own.";
      }) (lib.attrNames cfg.configurations)
      ++ lib.mapAttrsToList (n: d: {
        assertion =
          (cfg.configurations.${d.configuration} or { permissions = { }; }).permissions == { }
          || cfg.agent.versionCode >= selectiveAgent;
        message = "hyper.headwindMdm.devices.${n}: `permissions` of ${d.configuration} need an agent from versionCode ${toString selectiveAgent}; an older one grants everything.";
      }) cfg.devices
      ++ lib.concatLists (
        lib.mapAttrsToList (
          n: c:
          map (pkg: {
            assertion = lib.elem pkg c.apps;
            message = "hyper.headwindMdm.configurations.${n}.permissions: \"${pkg}\" is not in its `apps`.";
          }) (lib.attrNames c.permissions)
        ) cfg.configurations
      )
      ++ lib.concatLists (
        lib.mapAttrsToList (
          n: c:
          map (pkg: {
            assertion = cfg.apps ? ${pkg} != cfg.signedApps ? ${pkg};
            message = "hyper.headwindMdm.configurations.${n}.apps: \"${pkg}\" is not in exactly one of hyper.headwindMdm.{apps,signedApps}.";
          }) c.apps
        ) cfg.configurations
      )
      ++ map (pkg: {
        assertion = !(cfg.apps ? ${pkg} || cfg.signedApps ? ${pkg});
        message = "hyper.headwindMdm: \"${pkg}\" is in `reportApps` and in `apps` or `signedApps`; an app is installed or only looked for.";
      }) (lib.attrNames reported)
      ++ map (pkg: {
        assertion =
          builtins.match "[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+" pkg != null
          && pkg != "com.hmdm.launcher";
        message = "hyper.headwindMdm.apps.\"${pkg}\": not an Android package name (or the agent's).";
      }) (lib.attrNames (cfg.apps // cfg.signedApps // reported));

    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
      home = cfg.stateDir;
    };
    users.groups.${user}.gid = uid;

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
        LoadCredential = [ "db-password:${cfg.secrets.db-password}" ];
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
          -c log_min_error_statement=panic -c log_error_verbosity=terse -c shared_buffers=128MB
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
          "db-password:${cfg.secrets.db-password}"
          "hash-secret:${cfg.secrets.hash-secret}"
          "jwt-secret:${cfg.secrets.jwt-secret}"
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
      wants = lib.optional signed "headwind-mdm-signed-apps.service";
      restartTriggers = [ setupSql ];
      path = [
        pkgs.coreutils
        pkgs.diffutils
        pkgs.findutils
      ];
      serviceConfig = hardening // {
        Type = "oneshot";
        RemainAfterExit = true;
        User = user;
        Group = user;
        ReadWritePaths = [ "${work}/files" ];
        LoadCredential = [
          "admin-password-hash:${cfg.secrets.admin-password-hash}"
          "device-password:${cfg.secrets.device-password}"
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
        # the pinned apps' APKs (checked at build time) into Headwind's
        # files/, before the SQL points the phones at them
        ${lib.concatStrings (
          lib.mapAttrsToList (pkg: a: ''
            f=${lib.escapeShellArg (appFile pkg a)}
            if ! cmp -s ${appApk pkg a} ${work}/files/"$f"; then
              install -m 0600 ${appApk pkg a} ${work}/files/."$f".new
              mv ${work}/files/."$f".new ${work}/files/"$f"
            fi
          '') cfg.apps
        )}
        # values on stdin (printf is a builtin): never in psql's argv
        if ! { printf '\\set admin_hash %s\n\\set device_password %s\n' "$hash" "$dev"; cat ${setupSql}; } \
            | ${psql} -d hmdm -v VERBOSITY=terse -v admin_login=${lib.escapeShellArg cfg.adminLogin} >/dev/null 2>&1; then
          echo "headwind-mdm-setup: setup SQL failed (psql output suppressed)" >&2
          exit 1
        fi
        # older pinned versions, only once the SQL points away from them
        ${lib.concatStrings (
          lib.mapAttrsToList (pkg: a: ''
            find ${work}/files -maxdepth 1 -type f -name ${lib.escapeShellArg "${pkg}_[0-9]*.apk"} \
              ! -name ${lib.escapeShellArg (appFile pkg a)} -delete
          '') cfg.apps
        )}
      '';
    };

    # `signedApps`; empty without any
    systemd.services.headwind-mdm-signed-apps = lib.mkIf signed signedWatch.services.headwind-mdm-signed-apps;
    systemd.services.headwind-mdm-signed-apps-again = lib.mkIf signed signedWatch.services.headwind-mdm-signed-apps-again;
    systemd.paths = lib.mkIf signed signedWatch.paths;
    systemd.timers = lib.mkIf signed signedWatch.timers;
    environment.systemPackages = lib.optional cfg.rootCommand mdmctl;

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

    networking.nftables.enable = lib.mkIf cfg.loopbackGate true;
    networking.nftables.tables.headwind-mdm = lib.mkIf cfg.loopbackGate {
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
