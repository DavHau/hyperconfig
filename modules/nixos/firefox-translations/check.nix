# checks.x86_64-linux.firefox-translations: Dave's Firefox offers
# Thai->English translation on late-rendering pages and translates them
# on-device.
#
# Eval part: amy's home-manager profiles and joy's system policy carry
# every pref of ./prefs.nix. Build part: ./check.py drives the Firefox
# package amy uses, headless and offline, against local Thai pages, with
# Mozilla's th->en model and engine (./th-en-records.json, fetched here by
# hash) seeded into the fresh profile. joy's policy route is checked at
# eval only: under automation Firefox ignores local policies.json.
#
# WebGPU part: the same Firefox exposes navigator.gpu (page and worker)
# with ./webgpu.nix and not without it (./webgpu_check.py).
#
# ./th-en-records.json is a copy of the th->en records of Remote Settings'
# translations-models-v2 and the translations-wasm-v2 record
# (firefox.settings.services.mozilla.com/v1/buckets/main/collections/<c>/records).
# Refresh it when a Firefox bump stops accepting these versions.
{
  pkgs,
  amy,
  joy,
}:
let
  inherit (pkgs) lib;
  prefs = import ./prefs.nix // import ./webgpu.nix;
  hmFirefox = amy.config.home-manager.users.${amy.config.hyper.daveDesktop.user}.programs.firefox;
  missingIn =
    where: settings:
    map (k: "${where}: ${k}") (
      builtins.filter (k: !(settings ? ${k}) || settings.${k} != prefs.${k}) (builtins.attrNames prefs)
    );
  missing =
    lib.concatMap (p: missingIn "amy profile ${p}" hmFirefox.profiles.${p}.settings) (
      builtins.attrNames hmFirefox.profiles
    )
    ++ missingIn "joy policy" (
      lib.mapAttrs (_: v: v.Value) joy.config.programs.firefox.policies.Preferences
    );
  prefsJson = pkgs.writeText "firefox-translations-prefs.json" (builtins.toJSON (import ./prefs.nix));
  webgpuJson = pkgs.writeText "firefox-webgpu-prefs.json" (builtins.toJSON (import ./webgpu.nix));
  # Remote Settings attachments are content-addressed by sha256.
  fixture = lib.mapAttrs (
    _:
    map (record: {
      inherit record;
      path = pkgs.fetchurl {
        url = "https://firefox-settings-attachments.cdn.mozilla.net/${record.attachment.location}";
        sha256 = record.attachment.hash;
      };
    })
  ) (lib.importJSON ./th-en-records.json);
  fixtureJson = pkgs.writeText "firefox-translations-fixture.json" (builtins.toJSON fixture);
in
assert lib.assertMsg (missing == [ ]) "firefox-translations prefs missing: ${toString missing}";
pkgs.runCommand "firefox-translations-check"
  {
    nativeBuildInputs = [ (pkgs.python3.withPackages (p: [ p.selenium ])) ];
  }
  ''
    HOME=$TMPDIR python3 ${./webgpu_check.py} ${lib.getExe hmFirefox.finalPackage} \
      ${lib.getExe pkgs.geckodriver} ${webgpuJson} | tee $out
    HOME=$TMPDIR python3 ${./check.py} ${lib.getExe hmFirefox.finalPackage} \
      ${lib.getExe pkgs.geckodriver} ${prefsJson} ${fixtureJson} | tee -a $out
  ''
