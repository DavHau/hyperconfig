# Headwind MDM (../../modules/nixos/headwind-mdm) at https://mdm.davhau.com/:
# the admin UI behind pocket-id + its own login, the phones' agent API
# public. State (database, APKs) backed up. docs/headwind-mdm.md.
{
  config,
  inputs,
  pkgs,
  ...
}:
let
  stores = [
    "org.fdroid.fdroid"
    "com.aurora.store"
  ];
in
{
  imports = [ ../../modules/nixos/headwind-mdm ];

  hyper.headwindMdm = {
    enable = true;
    publicHost = "mdm.davhau.com";
    stateDataset = "zroot/root/headwind-mdm";
    stateQuota = "10G";
    agent.package = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.headwind-mdm-agent-apk;
    configurations.agent-mode.apps = stores;
    # With the phone app of one watch (./pebble-link-roman.nix). Its builds
    # differ only in the server they accept, not in package or signer, hence
    # `assets`; no other phone gets this one.
    configurations.agent-mode-watch = {
      description = "Agent mode with the Pebble watch app";
      apps = stores ++ [ "com.davhau.pebblelink" ];
      # As over a cable (GRANTS in pebble-link/e2e/run.py). Microphone,
      # contacts, calendar, call log and phone state are the person's choice.
      permissions."com.davhau.pebblelink" = map (p: "android.permission.${p}") [
        "BLUETOOTH_CONNECT"
        "BLUETOOTH_SCAN"
        "ACCESS_FINE_LOCATION"
        "ACCESS_COARSE_LOCATION"
        "ACCESS_BACKGROUND_LOCATION"
        "POST_NOTIFICATIONS"
        "health.WRITE_STEPS"
        "health.WRITE_HEART_RATE"
        "health.WRITE_SLEEP"
        "health.WRITE_EXERCISE"
        "health.WRITE_EXERCISE_ROUTE"
        "health.WRITE_HEART_RATE_VARIABILITY"
        "health.WRITE_ACTIVE_CALORIES_BURNED"
        "health.WRITE_TOTAL_CALORIES_BURNED"
      ];
      # Two apps for one watch fight over it (OtherPebbleAndroidApps.kt in the app's source).
      reportApps = {
        "coredevices.coreapp" = "Pebble (Core Devices)";
        "com.getpebble.android.basalt" = "Pebble (old)";
        "com.anopticlabs.gravel" = "Gravel";
        "com.matejdro.micropebble" = "microPebble";
        "io.rebble.cobble" = "Cobble";
        "nodomain.freeyourgadget.gadgetbridge" = "Gadgetbridge";
      };
    };
    signedApps."com.davhau.pebblelink" = {
      name = "Pebble Link";
      prefix = "pebble-link-roman";
      certSha256 = config.hyper.pebbleLink.instances.roman.release.signer;
      assets."assets/pebble-link.json".host = config.hyper.pebbleLink.instances.roman.host;
    };
    apps = import ../../modules/nixos/headwind-mdm/apps.nix;
    devices.papa-pixel10a = {
      configuration = "agent-mode-watch";
      description = "Pixel 10a (GrapheneOS)";
    };
  };
}
