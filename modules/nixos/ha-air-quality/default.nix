# The dashboard page "Air quality" in Dave's Home Assistant (cm-pi): PM2.5 and
# the air quality index of the Apollo AIR-1, each over 7 days and a year, as
# faint values plus a bold rolling median.
#
#   page     a YAML dashboard of its own (/air-quality), declared in an HA
#            package, as tv-remote does (HA's configuration.yaml is hand-managed
#            there). The dashboards made in HA's UI live in .storage and stay
#            as they are.
#   charts   the Plotly graph card from nixpkgs, served by HA itself below
#            /local. Loaded as a frontend module and not as a dashboard
#            resource: resources in YAML would switch off managing them in the UI.
#   data     hourly long-term statistics, which HA keeps forever. ./series.js
#            leaves out the hours of a sensor fault, builds days and medians and
#            picks the axis (./series-test.js, ./test.nix).
#
# The index is a template sensor in the hand-managed configuration.yaml: the
# US EPA's AQI computed from this PM2.5 value.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  configDir = config.services.home-assistant.configDir;
  # JavaScript only, the same for every platform: no cross build
  card = pkgs.buildPackages.home-assistant-custom-lovelace-modules.plotly-chart-card;

  entities = {
    pm = "sensor.apollo_air_1_89f118_pm_2_5mm_weight_concentration";
    aqi = "sensor.air_quality_index";
  };

  # US EPA, Air Quality Index for PM2.5 as of May 2024 (40 CFR part 58,
  # appendix G, table 2): index, 24-hour PM2.5 in µg/m³; its colours, the
  # dark ones lightened for the dark theme.
  levels = [
    { aqi = 50; pm = 9.0; name = "Good"; color = "#00e400"; }
    { aqi = 100; pm = 35.4; name = "Moderate"; color = "#ffff00"; }
    { aqi = 150; pm = 55.4; name = "Unhealthy for sensitive groups"; color = "#ff7e00"; }
    { aqi = 200; pm = 125.4; name = "Unhealthy"; color = "#ff4040"; }
    { aqi = 300; pm = 225.4; name = "Very unhealthy"; color = "#b060c0"; }
    { aqi = 100000; pm = 100000; name = "Hazardous"; color = "#c03050"; }
  ];

  quantities = {
    pm = {
      title = "PM2.5";
      unit = "µg/m³";
      floor = 12;
      step = 1;
      digits = 1;
    };
    aqi = {
      title = "Air quality index";
      unit = "US AQI";
      floor = 60;
      step = 5;
      digits = 0;
    };
  };
  spans = {
    week = {
      title = "last 7 days";
      refresh_interval = 900;
      daily = false;
      days = 7;
      window = 24;
      raw = "Hourly mean";
      median = "24-hour median";
      # the day before, so that the median starts at the left edge
      before = "1d";
    };
    year = {
      title = "past year";
      refresh_interval = 3600;
      daily = true;
      days = 365;
      window = 7;
      raw = "Daily mean";
      median = "7-day median";
      before = null;
    };
  };

  chart =
    show: span:
    let
      q = quantities.${show};
      s = spans.${span};
      options = builtins.toJSON {
        inherit show;
        inherit (s) daily days window;
        inherit (q) floor step digits;
        bands = map (l: {
          inherit (l) name color;
          to = l.${show};
        }) levels;
      };
      # keeps the rows by their start, whatever the card did to the x values
      fetch = name: offset: {
        entity = entities.${name};
        internal = true;
        statistic = "mean";
        period = "hour";
        time_offset = offset;
        filters = [
          {
            fn = ''
              ({ statistics, vars }) => {
                const rows = ((vars.rows ??= {}).${name} ??= new Map());
                for (const r of statistics) rows.set(+new Date(r.start), r);
                return {};
              }'';
          }
        ];
      };
      fetches = lib.concatMap (
        name: map (fetch name) (lib.optional (s.before != null) s.before ++ [ "0s" ])
      ) (lib.unique [ "pm" show ]);
      compute = lib.last fetches // {
        filters = (lib.last fetches).filters ++ [ { fn = "(${builtins.readFile ./series.js})(${options})"; } ];
      };
      trace =
        part: extra:
        {
          entity = "";
          unit_of_measurement = q.unit;
          yaxis = "y";
          x = "$ex vars.air.${part}.x";
          y = "$ex vars.air.${part}.y";
        }
        // extra;
    in
    {
      type = "custom:plotly-graph";
      title = "${q.title}, ${s.title}";
      hours_to_show = "${toString s.days}d";
      inherit (s) refresh_interval;
      entities = lib.init fetches ++ [
        compute
        (trace "raw" {
          name = s.raw;
          mode = "lines";
          line = {
            shape = "linear";
            width = 1;
            color = "rgba(170, 210, 255, 0.6)";
          };
          text = "$ex vars.air.raw.text";
          hovertemplate = "%{text}";
        })
        (trace "median" {
          name = s.median;
          mode = "lines";
          line = {
            shape = "linear";
            width = 3;
            color = "#4fb3ff";
          };
          hovertemplate = "%{y:.${toString q.digits}f}";
        })
        (trace "cut" {
          name = "Above the axis";
          mode = "markers";
          cliponaxis = false;
          marker = {
            symbol = "triangle-up";
            size = 9;
            color = "#ff9f43";
          };
          # the faint line has the number; this one would answer for its neighbours
          hoverinfo = "skip";
          hovertemplate = null;
        })
      ];
      layout = {
        height = 300;
        # a finger on the chart scrolls the page; two fingers zoom
        dragmode = false;
        hovermode = "x unified";
        hoverlabel = {
          bgcolor = "$ex css_vars['card-background-color']";
          font.color = "$ex css_vars['primary-text-color']";
        };
        # Hiding a line there would stop the card from fetching the entity that
        # has the same place in `entities`.
        legend = {
          itemclick = false;
          itemdoubleclick = false;
        };
        margin = {
          l = 48;
          r = 16;
          t = 8;
          b = 32;
        };
        shapes = "$ex vars.air.shapes";
        annotations = "$ex vars.air.annotations";
        yaxis = {
          range = "$ex [0, vars.air.top]";
          title.text = q.unit;
        };
      };
      config = {
        scrollZoom = false;
        # its buttons cover the newest values on a phone
        displayModeBar = false;
      };
      # a phone's whole width, half a desktop's
      grid_options.columns = 12;
    };

  section = show: {
    type = "grid";
    column_span = 2;
    cards = [
      (chart show "week")
      (chart show "year")
    ];
  };

  notes = ''
    Bold line: rolling median. Faint line: hourly or daily mean, with the highest single reading as "peak". ▲ marks a value above the axis. Point at the chart (on a phone: hold a finger on it) for the numbers.

    Grey: the sensor's particle part had stopped and reported 0. These hours are left out.

    Colours: US EPA Air Quality Index for PM2.5 as of May 2024 ([40 CFR part 58, appendix G](https://www.ecfr.gov/current/title-40/chapter-I/subchapter-C/part-58/appendix-Appendix%20G%20to%20Part%2058)): good to 9.0 µg/m³ (index 50), moderate to 35.4 (100), unhealthy for sensitive groups to 55.4 (150), unhealthy to 125.4 (200). The limits are meant for 24-hour averages, not for single peaks.
  '';

  dashboard = pkgs.writeText "air-quality-dashboard.yaml" (
    builtins.toJSON {
      title = "Air quality";
      views = [
        {
          title = "Air quality";
          path = "charts";
          type = "sections";
          max_columns = 2;
          sections = [
            (section "pm")
            (section "aqi")
            {
              type = "grid";
              column_span = 2;
              cards = [
                {
                  type = "markdown";
                  content = notes;
                  grid_options.columns = "full";
                }
              ];
            }
          ];
        }
      ];
    }
  );

  package = pkgs.writeText "air_quality.yaml" (
    builtins.toJSON {
      # The browser keeps /local for a month: another build, another URL.
      frontend.extra_module_url = [
        "/local/nixos-lovelace-modules/${card.entrypoint}?${builtins.substring 11 8 "${card}"}"
      ];
      lovelace.dashboards.air-quality = {
        mode = "yaml";
        filename = "${dashboard}";
        title = "Air quality";
        icon = "mdi:air-filter";
        show_in_sidebar = true;
        require_admin = false;
      };
    }
  );
in
{
  services.home-assistant.customLovelaceModules = [ card ];

  # In HA's own start, so that a changed page restarts it (HA reads both files
  # once). configuration.yaml includes packages/ (../tv-remote). A copy, because
  # HA does not start with a dangling link, which an older system and a garbage
  # collection would leave; without the dashboard's file only its page fails.
  systemd.services.home-assistant.serviceConfig.ExecStartPre = lib.mkAfter [
    "-${pkgs.coreutils}/bin/mkdir -p ${configDir}/packages"
    "-${pkgs.coreutils}/bin/install -m 0600 ${package} ${configDir}/packages/air_quality.yaml"
  ];
}
