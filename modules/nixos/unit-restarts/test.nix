# The exporter's generated unit script, with the unit's own PATH, on made-up
# `systemctl show` output (escaped names, no series for a service never
# restarted), and the alert (./promql.nix, held 5 h as in
# ../monitoring-alerts.nix) through promtool: a service dying every few
# minutes or once an hour fires, also across deploys that reset its count;
# one that recovers after 2 h, one restarted every 3 h, and deploys alone fire
# nothing.
{ pkgs }:
let
  unit =
    (pkgs.nixos {
      imports = [ ./default.nix ];
      system.stateVersion = "26.05";
    }).config.systemd.services.unit-restarts-metrics;
  rules = pkgs.writeText "rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules = [
            {
              alert = "loop";
              expr = (import ./promql.nix).restartLoop;
              "for" = "5h";
            }
          ];
        }
      ];
    }
  );
  series = name: values: {
    series = ''systemd_unit_auto_restarts_total{instance="m",job="u",name="${name}.service"}'';
    inherit values;
  };
  firing = eval_time: names: {
    inherit eval_time;
    alertname = "loop";
    exp_alerts = map (name: {
      exp_labels = {
        instance = "m";
        name = "${name}.service";
      };
    }) names;
  };
  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "5m";
      tests = [
        {
          # one sample per 5 min
          interval = "5m";
          input_series = [
            (series "fast" "1+1x120")
            # once an hour
            (series "slow" "1x11 2x11 3x11 4x11 5x11 6x11 7x11 8x11 9x11")
            # a deploy every 100 min
            (series "deployed" "1+1x19 1+1x19 1+1x19 1+1x19 1+1x19 1+1x19")
            # dies for 2 h, then stays up
            (series "recovers" "1+1x24 25x96")
            # every 3 h, on purpose
            (series "rare" "1x35 2x35 3x35")
            # restarted once each time a deploy hits it
            (series "deploys-only" "1x11 _x11 1x11 _x11 1x11")
          ];
          alert_rule_test = [
            (firing "290m" [ ])
            (firing "450m" [
              "fast"
              "slow"
              "deployed"
            ])
          ];
        }
      ];
    }
  );
in
pkgs.runCommand "unit-restarts-test"
  {
    nativeBuildInputs = [
      pkgs.gawk
      pkgs.prometheus.cli
    ];
  }
  ''
    mkdir bin
    cat > bin/systemctl <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' 'Id=a.service' 'NRestarts=0' "" 'NRestarts=7' 'Id=b\x2dc@"x".service' "" 'Id=d.service' 'NRestarts=12'
    EOF
    chmod +x bin/systemctl
    mkdir out
    cat > unit.sh <<'EOF'
    set -e
    ${builtins.replaceStrings [ "/run/unit-restarts" ] [ "out" ] unit.script}
    EOF
    env -i PATH="$PWD/bin:${unit.environment.PATH}" ${pkgs.runtimeShell} unit.sh
    mv out/unit-restarts.prom got
    cat > want <<'EOF'
    # TYPE systemd_unit_auto_restarts_total counter
    systemd_unit_auto_restarts_total{name="b\\x2dc@\"x\".service"} 7
    systemd_unit_auto_restarts_total{name="d.service"} 12
    EOF
    diff want got
    promtool check metrics < got || [ $? = 3 ]
    promtool test rules ${cases}
    touch $out
  ''
