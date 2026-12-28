# Charge limit of a Framework laptop's battery (hyper.chargeLimit.percent),
# with a one-time full charge before a trip: `charge-full`.
#
# A lithium battery ages fastest while it is kept full and warm, which is
# what a laptop on a desk does all day. The limit sits in the embedded
# controller (EC); the kernel's charge_control_end_threshold does not exist
# here (cros_charge_control: "Framework charge control detected, preventing
# load"), so framework_tool is the way in.
#
# charge-limit.service (./charge-limit.sh) reads the limit back from the EC
# and sets it when it differs: at boot, after every resume and every 5 min.
# The EC keeps the value in battery-backed RAM (its source, branch
# fwk-lilac-27116: SYSTEM_BBRAM_IDX_CHARGE_LIMIT_MAX), which a battery swap
# may clear. A battery above the limit is drained to it, also on AC.
# If the EC does not take the limit, the unit fails: alert "Charge limit
# not set" (../monitoring-alerts.nix). A limit set by hand or in the BIOS is
# overwritten: change `percent` or use charge-full.
#
# `charge-full` (no password for wheel) allows 100 % and goes back by itself:
#   - when unplugged at 95 % or more (the trip has begun; unplugged asleep
#     and opened below that, it goes on until one of the next two), or
#   - 24 h after the command; asleep, at the next wake-up after that, or
#   - at a shutdown or reboot, so leave the laptop on or asleep to charge.
# `charge-full off` ends it at once, `charge-full status` shows the limit.
#
# Test: ./test.nix.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.chargeLimit;

  script = pkgs.writeShellApplication {
    name = "charge-limit";
    runtimeInputs = [
      cfg.package
      pkgs.coreutils
      pkgs.gnused
      pkgs.util-linux # flock
    ];
    text = builtins.readFile ./charge-limit.sh;
  };

  cli = pkgs.writeShellApplication {
    name = "charge-full";
    runtimeInputs = [
      pkgs.systemd
      pkgs.coreutils
    ];
    text = ''
      state=/run/charge-limit
      # What the EC read back, checked against what it should be.
      show() {
        have=$(cat "$state/limit" 2>/dev/null || true)
        if [ -e "$state/full-since" ]; then
          want=100
          echo "Charging to 100 % once, asked for at $(date -d "@$(cat "$state/full-since")" '+%a %H:%M')."
          echo "Back to ${toString cfg.percent} % when you unplug it at 95 % or more, after 24 h, or with: charge-full off"
          echo "Leave the laptop on or asleep: a shutdown ends it."
        else
          want=${toString cfg.percent}
        fi
        echo "Charge limit now: ''${have:-unknown} %"
        if [ "$have" != "$want" ]; then
          echo "It should be $want %: journalctl -u charge-limit" >&2
          exit 1
        fi
      }
      case "''${1:-on}" in
        on)
          systemctl start charge-limit-full.service
          if [ ! -e "$state/full-since" ]; then
            echo "Already nearly full and unplugged: plug it in first." >&2
            exit 1
          fi
          ;;
        off) systemctl start charge-limit-normal.service ;;
        status) ;;
        *)
          echo "usage: charge-full [on|off|status]" >&2
          exit 2
          ;;
      esac
      show
    '';
  };

  # Only notes the wish; charge-limit.service does it, so that one unit alone
  # shows whether the EC obeys.
  request =
    verb:
    lib.recursiveUpdate (unit verb) {
      serviceConfig.ExecStartPost = "-${pkgs.systemd}/bin/systemctl restart charge-limit.service";
    };

  sleepTargets = [
    "suspend.target"
    "hibernate.target"
    "hybrid-sleep.target"
    "suspend-then-hibernate.target"
  ];

  unit = verb: {
    environment.LIMIT = toString cfg.percent;
    # Every resume must get its run, however quickly they follow.
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe script} ${verb}";
      TimeoutStartSec = "2min";
      # Readable for `charge-full status`; shared by the four units.
      RuntimeDirectory = "charge-limit";
      RuntimeDirectoryPreserve = true;
      ProtectSystem = "full";
      ProtectHome = true;
      PrivateNetwork = true;
      NoNewPrivileges = true;
    };
  };
in
{
  options.hyper.chargeLimit = {
    percent = lib.mkOption {
      type = lib.types.nullOr (lib.types.ints.between 50 100);
      default = null;
      example = 80;
      description = "Charge the battery up to this percentage only (Framework laptops; header of modules/nixos/charge-limit/default.nix). null leaves the EC alone.";
    };
    package = lib.mkPackageOption pkgs "framework-tool" { };
  };

  config = lib.mkIf (cfg.percent != null) {
    environment.systemPackages = [ cli ];

    systemd.services = {
      charge-limit = lib.recursiveUpdate (unit "apply") {
        description = "Set the battery's charge limit and read it back";
        # After a sleep target = on resume (as ../amd-pstate-resume-fix.nix).
        wantedBy = [ "multi-user.target" ] ++ sleepTargets;
        after = sleepTargets;
      };
      charge-limit-full = lib.recursiveUpdate (request "request-full") {
        description = "Charge the battery to 100 % once";
      };
      charge-limit-normal = lib.recursiveUpdate (request "request-normal") {
        description = "End the one-time full charge";
      };
      # The EC keeps charging while the machine is off, so a full charge
      # must not outlive the system that would end it.
      charge-limit-shutdown = lib.recursiveUpdate (unit "normal") {
        description = "Back to the everyday charge limit at shutdown";
        wantedBy = [ "multi-user.target" ];
        restartIfChanged = false;
        serviceConfig = {
          ExecStart = "${pkgs.coreutils}/bin/true";
          RemainAfterExit = true;
          ExecStop = "${lib.getExe script} normal";
        };
      };
    };

    systemd.timers.charge-limit = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "5min";
      };
    };

    security.polkit.enable = true;
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.freedesktop.systemd1.manage-units" &&
            ["charge-limit-full.service", "charge-limit-normal.service"].indexOf(action.lookup("unit")) >= 0 &&
            action.lookup("verb") == "start" &&
            subject.isInGroup("wheel")) {
          return polkit.Result.YES;
        }
      });
    '';
  };
}
