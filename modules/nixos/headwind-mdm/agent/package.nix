# Headwind MDM's Android agent (h-mdm/hmdm-android), built from its
# release tag for our server (../default.nix), unsigned and zip-aligned, by
# hyperhermes' Android builder (gradle through mitm-cache with the lock
# ./deps.json). Wired as packages.headwind-mdm-agent-apk
# (../../../flake-parts/headwind-mdm.nix); som signs it (../agent-sign.nix).
#
# Changes to upstream, all in postPatch (no patch file to rebase):
#   - build.gradle's server settings: BASE_URL/SECONDARY_BASE_URL our
#     public name, SERVER_PROJECT "" (the web app is Tomcat's ROOT), no
#     server-URL prompt, device id entered (or pushed as hmdm_init.json)
#     rather than derived from IMEI/serial.
#   - The two shared secrets (REQUEST_SIGNATURE = the server's hash.secret,
#     LIBRARY_API_KEY) are NOT compiled in: upstream keeps them in
#     BuildConfig, i.e. in the store. They are read at runtime from the
#     classpath resource `hyper-secrets.properties` at the APK's root, which
#     the signing unit adds from clan vars before zipalign + apksigner. No
#     resource: the app throws at first use (fails closed, never falls back
#     to upstream's public defaults).
#   - `grant_permissions`, a setting of a managed app (../server.nix,
#     `permissions`): the agent grants that app these runtime permissions
#     only and leaves the others to the person, instead of granting and
#     fixing all. Applied after an install and at each configuration update;
#     what an earlier list granted and this one does not is taken back once.
#     Taking back also ends a grant the person had made before the list named
#     it, and Android then remembers it as refused; he can allow it again.
#   - reports after every configuration update. Upstream does it only while
#     its window is open, else at the next periodic job (15 min).
#   - HyperUpdateReceiver: Android ends the agent when it updates itself, and
#     upstream starts again only at the next boot or periodic job (15 min).
#   - jcenter() (shut down) -> mavenCentral(); compileSdk 34 -> 36 and
#     build-tools 36.0.0 (the builder's SDK; targetSdk stays 34, so runtime
#     behaviour is unchanged).
#   - Gradle 8 (AGP 8.13 predates Gradle 9): the flake part hands the
#     builder gradle_8.
# Upstream's res/xml/device_admin.xml already declares
# <support-transfer-ownership/> (device ownership can move to another app
# of ours later, DevicePolicyManager.transferOwnership, API 28+): the build
# asserts it so a future tag cannot silently drop it.
#
# Refresh the lock after a version bump (from the repo root):
#   nix build .#headwind-mdm-agent-apk.mitmCache.updateScript -o $TMPDIR/upd && $TMPDIR/upd
# Then take "master-index" and "play-sdk/index/snapshot" out of it again:
# lists of what Google publishes, for lint only. They change all the time, so
# with them in the lock the agent can't be built any more some weeks later.
{
  app,
  lib,
  fetchFromGitHub,
  jdk21_headless,
  baseUrl ? "https://mdm.davhau.com",
}:
let
  upstream = "6.42";
  # Ours, above upstream's 16420: the phones update by versionCode.
  version = "6.42.1";
  versionCode = 16421;
  field = name: value: ''
    grep -q 'buildConfigField("[A-Za-z]*", "${name}",' app/build.gradle
    sed -i 's|buildConfigField("\([A-Za-z]*\)", "${name}", .*)|buildConfigField("\1", "${name}", ${value})|' app/build.gradle
  '';
  str = s: ''"\\"${s}\\""'';
in
(app {
  pname = "headwind-mdm-agent";
  inherit version;
  src = fetchFromGitHub {
    owner = "h-mdm";
    repo = "hmdm-android";
    tag = "v${upstream}";
    hash = "sha256-C0kh4dGKNqRrGRLmaavnTT8MnuAOD0fG3EX9qgZy9n0=";
  };
  jdks = [ jdk21_headless ];
  task = ":app:assembleOpensourceRelease";
  apkGlob = "app/build/outputs/apk/opensource/release/app-opensource-release-unsigned.apk";
  deps = ./deps.json;
}).overrideAttrs
  (old: {
    postPatch = (old.postPatch or "") + ''
      grep -q '<support-transfer-ownership */>' app/src/main/res/xml/device_admin.xml

      sed -i 's/jcenter()/mavenCentral()/' build.gradle app/build.gradle
      sed -i 's/compileSdkVersion 34/compileSdkVersion 36\n    buildToolsVersion "36.0.0"/' app/build.gradle lib/build.gradle
      ${field "BASE_URL" (str baseUrl)}
      ${field "SECONDARY_BASE_URL" (str baseUrl)}
      ${field "SERVER_PROJECT" (str "")}
      ${field "REQUEST_SERVER_URL" ''"false"''}
      ${field "DEVICE_ID_CHOICE" (str "user")}
      ${field "TRUST_ANY_CERTIFICATE" ''"false"''}
      ${field "CHECK_SIGNATURE" ''"true"''}
      # placeholders only: the real values come from hyper-secrets.properties
      ${field "REQUEST_SIGNATURE" (str "unused")}
      ${field "LIBRARY_API_KEY" (str "unused")}

      substituteInPlace app/build.gradle \
        --replace-fail 'versionCode 16420' 'versionCode ${toString versionCode}' \
        --replace-fail 'versionName "${upstream}"' 'versionName "${version}"'

      substituteInPlace app/src/main/java/com/hmdm/launcher/util/Utils.java --replace-fail \
        'int permissionState = isLocationPermission(permission) ? locationPermissionState : otherPermissionsState;' \
        'int permissionState = isLocationPermission(permission) ? locationPermissionState : otherPermissionsState;
                String only = com.hmdm.launcher.util.HyperPermissions.listFor(context, packageName);
                if (only != null) {
                    permissionState = java.util.Arrays.asList(only.split(",")).contains(permission) ?
                            DevicePolicyManager.PERMISSION_GRANT_STATE_GRANTED : DevicePolicyManager.PERMISSION_GRANT_STATE_DEFAULT;
                    if (permissionState == DevicePolicyManager.PERMISSION_GRANT_STATE_DEFAULT &&
                            devicePolicyManager.getPermissionGrantState(adminComponentName, packageName, permission) ==
                                    DevicePolicyManager.PERMISSION_GRANT_STATE_GRANTED) {
                        // Granted by us, not by the person: DEFAULT alone would leave it granted
                        if (!devicePolicyManager.setPermissionGrantState(adminComponentName, packageName, permission,
                                DevicePolicyManager.PERMISSION_GRANT_STATE_DENIED)) {
                            Log.w(Const.LOG_TAG, "Failed to take back permission " + permission);
                            return false;
                        }
                    }
                }'
      substituteInPlace app/src/main/java/com/hmdm/launcher/helper/ConfigUpdater.java --replace-fail \
        'setSelfPermissions(settingsHelper.getConfig() != null ? settingsHelper.getConfig().getAppPermissions() : null);' \
        'setSelfPermissions(settingsHelper.getConfig() != null ? settingsHelper.getConfig().getAppPermissions() : null);
                    if (settingsHelper.getConfig() != null && settingsHelper.getConfig().getApplications() != null) {
                        for (Application app : settingsHelper.getConfig().getApplications()) {
                            if (com.hmdm.launcher.util.HyperPermissions.listFor(context, app.getPkg()) != null) {
                                Utils.autoGrantRequestedPermissions(context, app.getPkg(),
                                        settingsHelper.getConfig().getAppPermissions(), false);
                            }
                        }
                    }'
      substituteInPlace app/src/main/java/com/hmdm/launcher/helper/ConfigUpdater.java --replace-fail \
        'uiNotifier.onConfigUpdateComplete();' \
        'uiNotifier.onConfigUpdateComplete();
                } else {
                    new com.hmdm.launcher.task.SendDeviceInfoTask(context).execute(
                            com.hmdm.launcher.util.DeviceInfoProvider.getDeviceInfo(context, true, true));'
      substituteInPlace app/src/main/AndroidManifest.xml --replace-fail \
        '<service android:name=".service.PluginApiService"' \
        '<receiver android:name=".receiver.HyperUpdateReceiver" android:exported="false">
            <intent-filter>
                <action android:name="android.intent.action.MY_PACKAGE_REPLACED"/>
            </intent-filter>
        </receiver>

        <service android:name=".service.PluginApiService"'
      cat > app/src/main/java/com/hmdm/launcher/util/HyperPermissions.java <<'EOF'
      package com.hmdm.launcher.util;

      import android.content.Context;

      import com.hmdm.launcher.helper.SettingsHelper;
      import com.hmdm.launcher.json.ApplicationSetting;
      import com.hmdm.launcher.json.ServerConfig;

      public final class HyperPermissions {
          // The server's `grant_permissions` for this app, or null. Not getAppPreference(): any app can write to that map
          // through PluginApiService.
          public static String listFor(Context context, String packageName) {
              ServerConfig config = SettingsHelper.getInstance(context).getConfig();
              if (config == null || config.getApplicationSettings() == null) {
                  return null;
              }
              for (ApplicationSetting s : config.getApplicationSettings()) {
                  if (packageName.equals(s.getPackageId()) && "grant_permissions".equals(s.getName())) {
                      return s.getValue();
                  }
              }
              return null;
          }
      }
      EOF
      cat > app/src/main/java/com/hmdm/launcher/receiver/HyperUpdateReceiver.java <<'EOF'
      package com.hmdm.launcher.receiver;

      import android.content.BroadcastReceiver;
      import android.content.Context;
      import android.content.Intent;

      import com.hmdm.launcher.helper.Initializer;
      import com.hmdm.launcher.helper.SettingsHelper;

      // Starts the agent again after it updated itself.
      public class HyperUpdateReceiver extends BroadcastReceiver {
          @Override
          public void onReceive(Context context, Intent intent) {
              if (!Intent.ACTION_MY_PACKAGE_REPLACED.equals(intent.getAction())
                      || !SettingsHelper.getInstance(context.getApplicationContext()).isBaseUrlSet()) {
                  return;
              }
              Context app = context.getApplicationContext();
              SettingsHelper.getInstance(app).setMainActivityRunning(false);
              Initializer.init(app, () -> Initializer.startServicesAndLoadConfig(app));
          }
      }
      EOF

      cat > app/src/main/java/com/hmdm/launcher/HyperSecrets.java <<'EOF'
      package com.hmdm.launcher;

      import java.io.InputStream;
      import java.util.Properties;

      // The shared secrets, added to the APK at signing time (never built in).
      public final class HyperSecrets {
          public static final String REQUEST_SIGNATURE;
          public static final String LIBRARY_API_KEY;

          static {
              Properties p = new Properties();
              try (InputStream in = HyperSecrets.class.getClassLoader()
                      .getResourceAsStream("hyper-secrets.properties")) {
                  if (in == null) {
                      throw new IllegalStateException("hyper-secrets.properties missing");
                  }
                  p.load(in);
              } catch (java.io.IOException e) {
                  throw new IllegalStateException(e);
              }
              REQUEST_SIGNATURE = require(p, "request_signature");
              LIBRARY_API_KEY = require(p, "library_api_key");
          }

          private static String require(Properties p, String key) {
              String v = p.getProperty(key);
              if (v == null || v.isEmpty()) {
                  throw new IllegalStateException(key + " missing");
              }
              return v;
          }

          private HyperSecrets() {}
      }
      EOF
      for f in $(grep -rl 'BuildConfig\.\(REQUEST_SIGNATURE\|LIBRARY_API_KEY\)' app/src); do
        sed -i 's/BuildConfig\.REQUEST_SIGNATURE/com.hmdm.launcher.HyperSecrets.REQUEST_SIGNATURE/g; s/BuildConfig\.LIBRARY_API_KEY/com.hmdm.launcher.HyperSecrets.LIBRARY_API_KEY/g' "$f"
      done
      ! grep -rq 'BuildConfig\.\(REQUEST_SIGNATURE\|LIBRARY_API_KEY\)' app/src
    '';
    passthru = old.passthru // {
      packageName = "com.hmdm.launcher";
      adminReceiver = "com.hmdm.launcher/.AdminReceiver";
      inherit versionCode;
    };
  })
