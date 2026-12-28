# Signs our Headwind agent (./agent, unsigned in the store) on the host,
# so neither the signing key nor the shared secrets ever enter the store:
# headwind-mdm-agent-sign.service adds `hyper-secrets.properties` (the
# server's hash secret, the library API key; see ./agent/package.nix) as a
# compressed entry, signs with apksigner (v1-v3; apksigner aligns stored
# entries itself), verifies, and installs the result as
#   - <work>/files/<file>: the main app's download (Headwind serves it;
#     nginx admits only a request carrying the agent's signature for that
#     path, ./web.nix), so the server can update phones later,
#   - <stateDir>/agent/<file> (root/headwind-mdm only): the copy the
#     enrollment script fetches over ssh for `adb install`,
#   - <stateDir>/agent/agent.json (public, https://<host>/agent.json):
#     package, version, receiver component, SHA-256 of the APK and of the
#     signing certificate (hex and base64url), so the enrollment checks
#     what it installs,
#   - /run/headwind-mdm-nginx/apk-gate.conf (root:nginx 0640): nginx's
#     expected X-Request-Signature for the APK path.
# Runs at boot and whenever the APK, the key or the secrets change.
#
# The key: clan vars generator headwind-mdm-agent (prompt-free, RSA 4096,
# 100 years). NEVER rotate or regenerate it: Android only updates an app
# signed with the same key, and the device owner app cannot be uninstalled
# or replaced on a managed phone, so a new key means a factory reset of
# every enrolled phone. (A later move to another app goes through
# DevicePolicyManager.transferOwnership, which the agent's device_admin
# XML allows: ./agent/package.nix.)
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.headwindMdm;
  user = "headwind-mdm";
  vars = config.clan.core.vars.generators;
  apk = cfg.agent.package;
  file = cfg.agent.file;
  runDir = "/run/headwind-mdm-nginx";
  addSecrets = pkgs.writeText "headwind-agent-add-secrets.py" ''
    import sys, zipfile
    apk, sig, key = sys.argv[1], open(sys.argv[2]).read().strip(), open(sys.argv[3]).read().strip()
    for v in (sig, key):
        assert v and all(c in "0123456789abcdef" for c in v), "bad secret"
    with zipfile.ZipFile(apk, "a", compression=zipfile.ZIP_DEFLATED) as z:
        assert "hyper-secrets.properties" not in z.namelist()
        info = zipfile.ZipInfo("hyper-secrets.properties", date_time=(1981, 1, 1, 1, 1, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(info, f"request_signature={sig}\nlibrary_api_key={key}\n")
  '';
  sign = pkgs.writeShellScript "headwind-mdm-agent-sign" ''
    set -euo pipefail
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.findutils
        pkgs.gnugrep
        pkgs.gnused
        pkgs.jq
        pkgs.python3
        pkgs.apksigner
      ]
    }
    C=$CREDENTIALS_DIRECTORY
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    cp ${apk}/${apk.apk} "$tmp/unsigned.apk"
    chmod u+w "$tmp/unsigned.apk"
    python3 -P ${addSecrets} "$tmp/unsigned.apk" "$C/hash-secret" "$C/library-api-key"
    ANDROID_KS_PASS=$(cat "$C/password")
    export ANDROID_KS_PASS
    apksigner sign --min-sdk-version 26 \
      --ks "$C/keystore" --ks-type PKCS12 --ks-key-alias headwind-mdm-agent \
      --ks-pass env:ANDROID_KS_PASS --key-pass env:ANDROID_KS_PASS \
      --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true --v4-signing-enabled false \
      --out "$tmp/${file}" "$tmp/unsigned.apk"
    unset ANDROID_KS_PASS
    apksigner verify --min-sdk-version 26 "$tmp/${file}"
    cert=$(apksigner verify --print-certs "$tmp/${file}" | sed -n 's/^.*Signer.* certificate SHA-256 digest: //p' | sort -u)
    [ ''${#cert} = 64 ]
    b64url() { python3 -c 'import sys,base64;print(base64.urlsafe_b64encode(bytes.fromhex(sys.argv[1])).decode().rstrip("="))' "$1"; }
    certB64=$(b64url "$cert")
    sum=$(sha256sum "$tmp/${file}" | cut -d' ' -f1)
    sumB64=$(b64url "$sum")
    jq -n --arg file ${lib.escapeShellArg file} --arg url "https://${cfg.publicHost}/files/${file}" \
      --arg version ${lib.escapeShellArg cfg.agent.version} --argjson versionCode ${toString cfg.agent.versionCode} \
      --arg sha256 "$sum" --arg sha256b64 "$sumB64" --arg cert "$cert" --arg certb64 "$certB64" '{
        package: "com.hmdm.launcher",
        deviceAdminComponent: "com.hmdm.launcher/.AdminReceiver",
        version: $version, versionCode: $versionCode, file: $file, url: $url,
        apkSha256: $sha256, apkSha256Base64Url: $sha256b64,
        signingCertSha256: $cert, signingCertSha256Base64Url: $certb64
      }' > "$tmp/agent.json"
    sigApk=$(printf %s "$(cat "$C/hash-secret")${file}" | sha1sum | cut -d' ' -f1 | tr a-f A-F)
    printf 'set $headwind_apk_signature "%s";\n' "$sigApk" > "$tmp/apk-gate.conf"

    install -d -m 0711 -o root -g root ${cfg.stateDir}/agent
    install -m 0640 -o root -g ${user} "$tmp/${file}" ${cfg.stateDir}/agent/${file}.new
    mv ${cfg.stateDir}/agent/${file}.new ${cfg.stateDir}/agent/${file}
    install -m 0644 -o root -g root "$tmp/agent.json" ${cfg.stateDir}/agent/agent.json.new
    mv ${cfg.stateDir}/agent/agent.json.new ${cfg.stateDir}/agent/agent.json
    # work/ is the internet-facing Tomcat's: refuse symlinks planted there
    for d in ${cfg.stateDir}/work ${cfg.stateDir}/work/files; do
      if [ -L "$d" ]; then echo "headwind-mdm-agent-sign: $d is a symlink" >&2; exit 1; fi
    done
    install -d -m 0700 -o ${user} -g ${user} ${cfg.stateDir}/work ${cfg.stateDir}/work/files
    install -m 0600 -o ${user} -g ${user} "$tmp/${file}" ${cfg.stateDir}/work/files/.${file}.new
    mv ${cfg.stateDir}/work/files/.${file}.new ${cfg.stateDir}/work/files/${file}
    install -m 0640 -o root -g ${config.services.nginx.group} "$tmp/apk-gate.conf" ${runDir}/apk-gate.conf.new
    mv ${runDir}/apk-gate.conf.new ${runDir}/apk-gate.conf
    # the old version's files go (the main app's URL names the current one)
    find ${cfg.stateDir}/agent ${cfg.stateDir}/work/files -maxdepth 1 -name 'headwind-mdm-agent-*.apk' \
      ! -name ${lib.escapeShellArg file} -delete
  '';
in
{
  options.hyper.headwindMdm.agent.package = lib.mkOption {
    type = lib.types.package;
    description = "The unsigned agent build (packages.headwind-mdm-agent-apk).";
  };

  config = lib.mkIf cfg.enable {
    hyper.headwindMdm.agent = {
      inherit (apk) version versionCode;
      file = "headwind-mdm-agent-${apk.version}.apk";
    };

    # The agent's signing key. NEVER rotate or regenerate (header).
    clan.core.vars.generators.headwind-mdm-agent = {
      files."keystore.p12".restartUnits = [ "headwind-mdm-agent-sign.service" ];
      files.password.restartUnits = [ "headwind-mdm-agent-sign.service" ];
      # public: the certificate's SHA-256 (hex), for checks without root
      files.cert-sha256.secret = false;
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
        pkgs.gnused
        pkgs.jdk21_headless
      ];
      script = ''
        set -eu
        openssl rand -hex 24 | tr -d '\n' > "$out/password"
        keytool -genkeypair -noprompt -storetype PKCS12 \
          -keystore "$out/keystore.p12" -alias headwind-mdm-agent \
          -keyalg RSA -keysize 4096 -validity 36500 \
          -dname "CN=Headwind MDM agent (hyperconfig)" \
          -storepass:file "$out/password" -keypass:file "$out/password"
        keytool -exportcert -rfc -keystore "$out/keystore.p12" -storetype PKCS12 \
            -alias headwind-mdm-agent -storepass:file "$out/password" \
          | openssl x509 -noout -fingerprint -sha256 \
          | sed 's/.*=//; s/://g' | tr A-F a-f | tr -d '\n' > "$out/cert-sha256"
      '';
    };
    clan.core.vars.generators.headwind-mdm.files = {
      hash-secret.restartUnits = [
        "headwind-mdm.service"
        "headwind-mdm-agent-sign.service"
      ];
      library-api-key.restartUnits = [ "headwind-mdm-agent-sign.service" ];
    };

    # The enrollment download (./web.nix, /enroll/): open while this runs,
    # at most 2 h. `systemctl start headwind-mdm-enroll-window` right
    # before enrolling a phone, then read the URL from
    # /run/headwind-mdm-enroll.url (root only): a fresh random name per
    # window, so a leaked URL dies with its window.
    systemd.services.headwind-mdm-enroll-window = {
      description = "Headwind MDM: enrollment download window (2 h)";
      requires = [ "headwind-mdm-agent-sign.service" ];
      after = [ "headwind-mdm-agent-sign.service" ];
      serviceConfig = {
        Type = "simple";
        RuntimeMaxSec = "2h 5min";
        RuntimeDirectory = "headwind-mdm-enroll";
        RuntimeDirectoryMode = "0750";
        # systemd chowns the RuntimeDirectory to the unit's User:Group again
        # when the main process starts (a chgrp in ExecStartPre is undone):
        # root:nginx comes from Group= only. The URL file stays 0600.
        Group = config.services.nginx.group;
        PrivateNetwork = true;
        ProtectHome = true;
        NoNewPrivileges = true;
        ExecStartPre = pkgs.writeShellScript "headwind-mdm-enroll-open" ''
          set -eu
          t=$(${pkgs.coreutils}/bin/head -c 16 /dev/urandom | ${pkgs.coreutils}/bin/od -An -tx1 | ${pkgs.coreutils}/bin/tr -d ' \n')
          [ ''${#t} = 32 ]
          d=/run/headwind-mdm-enroll
          ${pkgs.coreutils}/bin/install -m 0640 -o root -g ${config.services.nginx.group} \
            ${cfg.stateDir}/agent/${file} "$d/$t.apk"
          umask 077
          echo "https://${cfg.publicHost}/enroll/$t.apk" > /run/headwind-mdm-enroll.url
          # Group= makes new files group nginx: keep the URL root:root
          ${pkgs.coreutils}/bin/chgrp root /run/headwind-mdm-enroll.url
          echo "enroll-window: open for 2 h (${file})"
        '';
        # ends cleanly after 2 h (RuntimeMaxSec only as a backstop)
        ExecStart = "${pkgs.coreutils}/bin/sleep 2h";
        ExecStopPost = "${pkgs.coreutils}/bin/rm -f /run/headwind-mdm-enroll.url";
      };
    };

    systemd.services.headwind-mdm-agent-sign = {
      description = "Headwind MDM: sign our agent build";
      wantedBy = [ "multi-user.target" ];
      before = [
        "headwind-mdm.service"
        "nginx.service"
      ];
      after = [
        "local-fs.target"
        "systemd-tmpfiles-setup.service"
        "systemd-tmpfiles-resetup.service"
      ];
      restartTriggers = [ sign ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = sign;
        # nginx reads the gate file at (re)load only
        ExecStartPost = "+${config.systemd.package}/bin/systemctl --no-block try-reload-or-restart nginx.service";
        LoadCredential = [
          "keystore:${vars.headwind-mdm-agent.files."keystore.p12".path}"
          "password:${vars.headwind-mdm-agent.files.password.path}"
          "hash-secret:${vars.headwind-mdm.files.hash-secret.path}"
          "library-api-key:${vars.headwind-mdm.files.library-api-key.path}"
        ];
        UMask = "0077";
        PrivateTmp = true;
        PrivateNetwork = true;
        RestrictAddressFamilies = "none";
        ProtectSystem = "strict";
        ReadWritePaths = [
          cfg.stateDir
          runDir
        ];
        ProtectHome = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        CapabilityBoundingSet = [
          "CAP_CHOWN"
          "CAP_FOWNER"
          "CAP_DAC_OVERRIDE"
        ];
      };
    };
    # nginx (its own uid, not root) includes the gate's file: a plain dir,
    # not a RuntimeDirectory (systemd would chown that back to root)
    systemd.tmpfiles.rules = [ "d ${runDir} 0750 root ${config.services.nginx.group} -" ];
    systemd.services.nginx = {
      wants = [ "headwind-mdm-agent-sign.service" ];
      after = [ "headwind-mdm-agent-sign.service" ];
    };
  };
}
