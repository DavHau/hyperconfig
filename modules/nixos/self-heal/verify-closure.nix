# Self-heal part 7: never boot or switch into a corrupt closure
# (docs/self-heal.md). Every `switch-to-configuration boot|switch` of the
# new system first checks the store paths it brings (its closure minus the
# running and booted systems' closures) against the Nix database's hashes
# (`nix store verify --no-trust`), repairs damaged ones from the
# substituters (`nix-store --repair-path`), and refuses the switch, so no
# boot entry is written, when that fails: the deploy tools report
# REBOOT-REFUSED-CORRUPT. ./verify-closure.sh has the why (vit 2026-12-16:
# a kernel panic minutes after a closure copy left 79 registered paths
# with empty or truncated files; the next reboot came up without D-Bus).
# NIXOS_NO_CHECK=1 skips it, like every pre-switch check (the deploy
# guard's rollback to the running system uses that, on purpose).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.selfHeal;
  vcfg = cfg.verifyClosure;
  script = pkgs.writeShellScript "verify-closure" (builtins.readFile ./verify-closure.sh);
in
{
  options.hyper.selfHeal.verifyClosure = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = cfg.enable;
      defaultText = lib.literalExpression "config.hyper.selfHeal.enable";
      description = "Verify (and repair) the new store paths before every boot entry and live switch; refuse when corrupt.";
    };
    substituters = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "http://som.d:5000" ];
      description = "Where damaged paths are re-fetched from (signatures stay required). Empty: the machine's own substituters (ncro, which races the fleet's caches).";
    };
    timeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1800;
      description = "Seconds the check may take (hashing a big new closure); past it the switch goes on, with a warning.";
    };
  };

  config = lib.mkIf (cfg.enable && vcfg.enable) {
    # Exit 9 = corrupt and not repairable: block. Anything else (a crash,
    # a timeout) lets the switch go on: the check must never be what
    # keeps a machine from being deployed.
    system.preSwitchChecks.self-heal-verify-closure = ''
      case "$2" in boot|switch|test) ;; *) exit 0 ;; esac
      # the RUNNING system's nix first: the new closure's own may be the damaged part
      export PATH=/run/current-system/sw/bin:${lib.makeBinPath [ config.nix.package pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.gnugrep ]}:$PATH
      rc=0
      out=$(${pkgs.coreutils}/bin/timeout ${toString vcfg.timeout} ${script} "$1" ${lib.escapeShellArgs vcfg.substituters} 2>&1) || rc=$?
      echo "$out" >&2
      mkdir -p /run/selfheal
      bad=0
      [ "$rc" != 9 ] || bad=1
      printf '# TYPE selfheal_store_corrupt gauge\nselfheal_store_corrupt %s\n' "$bad" > /run/selfheal/store-verify.prom.tmp &&
        mv /run/selfheal/store-verify.prom.tmp /run/selfheal/store-verify.prom
      if [ "$rc" = 9 ]; then
        echo "selfheal: refusing to $2 into $1: corrupt store paths (docs/self-heal.md, part 7)" >&2
        exit 1
      fi
      [ "$rc" = 0 ] || echo "selfheal: closure verification did not finish (rc=$rc), switching anyway" >&2
      exit 0
    '';
  };
}
