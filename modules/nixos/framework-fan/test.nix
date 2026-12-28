# checks.x86_64-linux.framework-fan: amy's fan never runs slower than under
# the embedded controller's (EC) own control. amy has no custom curve; this
# keeps a weak one from coming back.
#
# Why no curve of ours, not even for the `performance` profile:
# - The EC (Framework's source, branch fwk-lilac-27116, common/thermal.c)
#   checks each sensor against its own limits and takes the highest demand:
#   full speed at 60 C near the memory or 70 C on the board, nothing from
#   the APU below 103 C.
# - fw-fanctrl 1.1.0 sees one number, the hottest of all sensors, nearly
#   always the APU. It cannot tell "memory 60, APU 60" (EC: 100 %) from
#   "memory 45, APU 60" (EC: off). A curve that is never slower must reach
#   100 % at 60 C, and is at 76 % with an idle APU at 55 C.
# - amy's old curve gave 26 % at 60 C and 47 % at 80 C, so under long load
#   the board and the battery next to it got less air than stock. Its
#   battery swelled; whether the curve had a part in that is not known.
# What the old curve did better: with a hot APU on a still cool board it
# started the fan earlier. The EC waits until the board warms up.
{
  pkgs,
  # hardware.fw-fanctrl of the machine under test
  fan,
}:
let
  points = map (p: {
    temp = builtins.elemAt p 0;
    speed = builtins.elemAt p 1;
  });
  curve = speedCurve: {
    enable = true;
    config = {
      defaultStrategy = "s";
      strategyOnDischarging = "";
      strategies.s = {
        fanSpeedUpdateFrequency = 2;
        movingAverageInterval = 6;
        speedCurve = points speedCurve;
      };
    };
  };
  json = name: value: pkgs.writeText "${name}.json" (builtins.toJSON value);

  amy = json "amy" {
    inherit (fan) enable;
    config = if fan.enable then fan.config else { };
  };
  # amy's curve until 2026-12-28
  old = json "old" (curve [ [ 0 15 ] [ 50 20 ] [ 65 30 ] [ 75 40 ] [ 85 55 ] [ 90 75 ] [ 95 100 ] ]);
  # full speed from where the EC first wants it
  floor = json "floor" (curve [ [ 0 0 ] [ 46 35 ] [ 60 100 ] ]);
  # the same start and end, too slow in between
  cliff = json "cliff" (curve [ [ 0 0 ] [ 59 0 ] [ 60 100 ] ]);

  python = pkgs.python3.withPackages (_: [ (pkgs.python3Packages.toPythonModule pkgs.fw-fanctrl) ]);
in
pkgs.runCommand "framework-fan-test" { nativeBuildInputs = [ python ]; } ''
  run() { python3 ${./fan_floor.py} "$1"; }
  for weak in ${old} ${cliff}; do
    echo "$weak must fail:"
    rc=0; run "$weak" || rc=$?
    [ "$rc" = 10 ]
  done
  echo "a curve with full speed from 60 C must pass:"; run ${floor}
  echo "amy:"; run ${amy}
  touch $out
''
