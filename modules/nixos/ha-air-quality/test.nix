# ./default.nix in a container (checks.x86_64-linux.ha-air-quality): Home
# Assistant with a hand-managed configuration.yaml as on cm-pi, made-up
# statistics, and Chromium on the page (./page_check.py) at phone and desktop
# width. Covered: all four charts are drawn by the card from HA's own files with
# no request elsewhere; a stop of the sensor is a gap in both lines, a spike is
# cut off but marked; a finger on a chart scrolls the page; the dashboards made
# in the UI and their resources stay editable there. ./series-test.js covers
# the rules for the data.
{ pkgs }:
let
  browsers = pkgs.playwright-driver.browsers.override {
    withFirefox = false;
    withWebkit = false;
    withFfmpeg = false;
  };
  python = pkgs.python3.withPackages (ps: [ ps.playwright ]);
  scripts = pkgs.lib.fileset.toSource {
    root = ./.;
    fileset = pkgs.lib.fileset.unions [
      ./series.js
      ./series-test.js
    ];
  };
  configuration = pkgs.writeText "configuration.yaml" ''
    frontend:
      themes: !include_dir_merge_named themes
    history:
    recorder:
    homeassistant:
      name: test
      time_zone: Asia/Bangkok
      latitude: 13.7
      longitude: 100.5
      elevation: 0
      unit_system: metric
      country: TH
      packages: !include_dir_named packages
  '';
in
pkgs.testers.runNixOSTest {
  name = "ha-air-quality";
  globalTimeout = 900;

  containers.ha = {
    imports = [ ./default.nix ];
    services.home-assistant = {
      enable = true;
      config = null;
      extraComponents = [
        "frontend"
        "history"
        "recorder"
      ];
    };
    systemd.tmpfiles.rules = [
      "C /var/lib/hass/configuration.yaml 0600 hass hass - ${configuration}"
    ];
    fonts.packages = [ pkgs.dejavu_fonts ];
    environment.systemPackages = [ pkgs.nodejs ];
    environment.variables = {
      PLAYWRIGHT_BROWSERS_PATH = "${browsers}";
      PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS = "1";
    };
  };

  testScript = ''
    import json

    ha.wait_for_unit("home-assistant.service")
    ha.wait_until_succeeds("curl -sf http://127.0.0.1:8123/manifest.json", timeout=300)

    with subtest("the rules for the data"):
        ha.succeed("node ${scripts}/series-test.js")

    with subtest("the page"):
        ha.succeed("mkdir /tmp/out && node ${scripts}/series-test.js /tmp/stats.json")
        status, out = ha.execute(
            "${python}/bin/python3 -P ${./page_check.py} http://127.0.0.1:8123 /tmp/stats.json /tmp/out 2>/tmp/err"
        )
        assert status == 0, (out[:3000], ha.succeed("tail -c 3000 /tmp/err"))
        sizes = json.loads(out)["sizes"]
        assert set(sizes) == {"phone", "desktop"}, set(sizes)
        for size, page in sizes.items():
            assert ["air-quality", "yaml"] in page["dashboards"], page["dashboards"]
            assert ["map", "storage"] in page["dashboards"], page["dashboards"]
            tops = [chart["range"][1] for chart in page["charts"]]
            assert tops == [12, 12, 60, 60], tops
            for chart in page["charts"]:
                raw, median, cut = chart["traces"]
                year = "year" in chart["title"]
                gaps = sum(y is None for y in raw["y"])
                assert (50 <= gaps <= 52) if year else gaps == 0, (size, chart["title"], gaps)
                assert chart["faults"] == int(year), (size, chart["title"], chart["faults"])
                assert all(y is None or y > 0 for y in raw["y"] + median["y"])
                assert year or len(cut["y"]) == 1, (size, chart["title"], cut)

    with subtest("dashboards and resources stay managed in the UI"):
        for size, page in sizes.items():
            assert page["resources"] == "storage", page["resources"]
            assert page["saved"] == size, page["saved"]
  '';
}
