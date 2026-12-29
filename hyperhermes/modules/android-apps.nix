# Dave's builds of the Hermes phone apps (../pkgs/android-apps),
# signed with our own key and served for Obtainium at
# https://<host>/apps/ (services.hyperhermes.androidApps).
#
# Signing: the clan vars generator android-app-signing (shared, prompt-free,
# secret; nixosModules.clan fills keystoreFile/passwordFile from it) holds
# one PKCS#12 keystore with key `hermes`. The key never enters the store:
# android-apps-sign.service signs the store's unsigned, aligned APKs with
# apksigner (v1-v3) into /var/lib/android-apps whenever the APKs or the key
# change, and nginx serves that directory. Losing the key means every
# phone must uninstall (data lost) to take the next build: back it up
# (`clan vars get <machine> android-app-signing/keystore.p12`).
#
# Serving: plain HTTPS, no sign-in. The APKs hold no secret (the apps ask
# for the server address and log in on the phone), Obtainium cannot pass
# an SSO login, and the same apps are public on GitHub. The index page
# lists every APK; Obtainium's "HTML" source on https://<host>/apps/
# picks the newest link (the README says how).
#
# Releases: an app with passthru.versionCode never goes back. Its packages are
# kept as links <releasesDir>/<pname>/<versionCode> (GC roots), and the unit
# signs the highest one: the configured package, or one a tool linked there
# since (hyperconfig's modules/nixos/pebble-link/release.nix), which then
# restarts the unit. For one versionCode the first package stays. To go back on
# purpose, remove the link and restart the unit.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes.androidApps;
  dir = "/var/lib/android-apps";
  apps = lib.attrValues cfg.apps;
  released = lib.filter (a: a ? versionCode) apps;
  sign = pkgs.writeShellScript "android-apps-sign" ''
    set -euo pipefail
    umask 022
    ANDROID_KS_PASS=$(cat "$CREDENTIALS_DIRECTORY/password")
    export ANDROID_KS_PASS
    tmp=$(mktemp -d ${dir}/.sign.XXXXXX)
    trap 'rm -rf "$tmp"' EXIT
    # sign_apk NAME APK (chained: `if sign_apk` switches errexit off)
    sign_apk() {
      ${pkgs.apksigner}/bin/apksigner sign --min-sdk-version ${toString cfg.minSdk} \
        --ks "$CREDENTIALS_DIRECTORY/keystore" --ks-type PKCS12 --ks-key-alias hermes \
        --ks-pass env:ANDROID_KS_PASS --key-pass env:ANDROID_KS_PASS \
        --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true --v4-signing-enabled false \
        --out "$tmp/$1" "$2" &&
        ${pkgs.apksigner}/bin/apksigner verify --min-sdk-version ${toString cfg.minSdk} "$tmp/$1"
    }
    signed=()
    # sign_release PNAME VERSIONCODE PACKAGE: the highest release, this one included
    sign_release() {
      local links=${cfg.releasesDir}/$1 newest=0 code link apk
      for link in "$links"/*; do
        code=''${link##*/}
        [[ $code =~ ^[1-9][0-9]{0,9}$ && -L $link ]] || continue
        # its package is gone from the store: no release
        [ -e "$link" ] || { rm -f -- "$link"; continue; }
        [ "$code" -le "$newest" ] || newest=$code
      done
      if [ "$2" -gt "$newest" ]; then
        # fails if a release tool was faster; then its package counts
        ln -sT "$3" "$links/$2" || [ -e "$links/$2" ]
        newest=$2
      elif [ "$2" -lt "$newest" ]; then
        echo "$1: keeping versionCode $newest, newer than this system's $2"
      elif ! ${pkgs.diffutils}/bin/cmp -s "$3"/*-unsigned.apk "$links/$2"/*-unsigned.apk; then
        echo "$1: versionCode $2 is already released with other contents, keeping those: raise it" >&2
      fi
      apk=$(echo "$links/$newest"/*-unsigned.apk)
      code=''${apk##*/}
      if ! { [ -f "$apk" ] && sign_apk "''${code%-unsigned.apk}.apk" "$apk"; }; then
        echo "$1: cannot sign versionCode $newest ($(readlink "$links/$newest"))" >&2
        rm -f -- "$tmp/''${code%-unsigned.apk}.apk"
        # Signed before, or this system's own: the fault is elsewhere, and what
        # is served stays.
        [ ! -e "${dir}/''${code%-unsigned.apk}.apk" ] && [ "$(readlink "$links/$newest")" != "$3" ] || return 1
        # A release that cannot be signed is none: the next one counts, so it
        # holds up neither this app nor the others.
        rm -f -- "$links/$newest"
        sign_release "$@"
        return
      fi
      signed+=("$links/$newest")
    }
    ${lib.concatMapStrings (
      a:
      if a ? versionCode then
        "sign_release ${a.pname} ${toString a.versionCode} ${a}\n"
      else
        "sign_apk ${a.pname}-${a.version}.apk ${a}/${a.apk}\n"
    ) apps}
    {
      echo '<!doctype html>'
      echo '<html lang="en"><head><meta charset="utf-8"><title>Hermes apps</title></head><body>'
      echo "<h1>Hermes apps (Dave's builds)</h1><ul>"
      for f in "$tmp"/*.apk; do
        f=''${f##*/}
        echo "<li><a href=\"$f\">$f</a></li>"
      done
      echo '</ul></body></html>'
    } > "$tmp/index.html"
    chmod 0644 "$tmp"/*
    # Move the new set in first, then drop only the stale files, so no
    # request falls into a gap; old versions go.
    keep=$(cd "$tmp" && ls)
    mv "$tmp"/* ${dir}/
    # Older releases go only now: until here they are what is served.
    for s in "''${signed[@]}"; do
      for link in "''${s%/*}"/*; do
        code=''${link##*/}
        if [[ $code =~ ^[1-9][0-9]{0,9}$ ]] && [ "$code" -lt "''${s##*/}" ]; then rm -f -- "$link"; fi
      done
    done
    for f in ${dir}/*; do
      case " $(echo $keep) " in *" $(basename "$f") "*) ;; *) rm -f -- "$f" ;; esac
    done
    find ${dir} -maxdepth 1 -name '.sign.*' -type d -exec rm -rf -- {} +
  '';
in
{
  options.services.hyperhermes.androidApps = {
    enable = lib.mkEnableOption "Dave's signed builds of the Hermes phone apps at https://<host>/apps/";
    host = lib.mkOption {
      type = lib.types.str;
      example = "hermes.example.com";
      description = "nginx virtual host (an existing one) that serves /apps/.";
    };
    apps = lib.mkOption {
      type = lib.types.attrsOf lib.types.package;
      description = ''
        Unsigned APK packages (passthru.apk names the file). With passthru.versionCode an older one
        never replaces a newer one (the header); its file is then `<name>-unsigned.apk`.
      '';
    };
    releasesDir = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "/nix/var/nix/gcroots/android-apps";
      description = "Released packages, <pname>/<versionCode> -> store path (the header).";
    };
    minSdk = lib.mkOption {
      type = lib.types.ints.positive;
      default = 26;
      description = "Lowest Android API level the signatures must cover (the apps' lowest minSdk).";
    };
    keystoreFile = lib.mkOption {
      type = lib.types.str;
      description = "PKCS#12 keystore with key `hermes` (runtime path, never the store).";
    };
    passwordFile = lib.mkOption {
      type = lib.types.str;
      description = "The keystore's and key's password (runtime path).";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d ${dir} 0755 root root -"
      "d ${cfg.releasesDir} 0755 root root -"
    ]
    ++ map (a: "d ${cfg.releasesDir}/${a.pname} 0755 root root -") released;

    systemd.services.android-apps-sign = {
      description = "Sign the Hermes phone app builds for /apps/";
      wantedBy = [ "multi-user.target" ];
      # Re-signs on every switch that changes an APK (the script's store path).
      restartTriggers = [ sign ];
      # Restarted after the switch's reload, not stopped before it: a release
      # tool's restart in between would run the old script, and count as started.
      stopIfChanged = false;
      # Nor may a few releases in a row make a switch's restart fail. The unit
      # never restarts by itself, so there is no loop to limit.
      startLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        LoadCredential = [
          "keystore:${cfg.keystoreFile}"
          "password:${cfg.passwordFile}"
        ];
        PrivateTmp = true;
        ProtectSystem = "strict";
        ReadWritePaths = [
          dir
          cfg.releasesDir
        ];
        NoNewPrivileges = true;
        # Offline signing: no network, no capabilities, no other homes.
        PrivateNetwork = true;
        RestrictAddressFamilies = "none";
        CapabilityBoundingSet = "";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ExecStart = sign;
      };
    };

    services.nginx.virtualHosts.${cfg.host}.locations = {
      # Public (the header): ahead of the host's sign-in.
      "^~ /apps/" = {
        alias = "${dir}/";
        extraConfig = ''
          auth_request off;
          types { application/vnd.android.package-archive apk; text/html html; }
          default_type application/octet-stream;
          add_header X-Content-Type-Options nosniff always;
          add_header Cache-Control "no-cache" always;
          add_header Content-Security-Policy "default-src 'none'; frame-ancestors 'none'" always;
        '';
      };
    };
  };
}
