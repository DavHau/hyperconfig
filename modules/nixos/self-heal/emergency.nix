# Self-heal part 6: emergency/rescue mode on a running or booting machine
# (docs/self-heal.md). A failing mount (local-fs.target OnFailure) or a
# switch that isolates emergency.target stops sshd, the mesh daemons and
# dbus with no timeout: a headless machine then sits dark until someone
# power-cycles it (nas, 2026-11-19, 15 days). The hardware watchdog can't
# help there (PID 1 keeps petting it), so:
#
# 1. selfheal-emergency-reboot.service, wanted by emergency.target and
#    rescue.target, prints a countdown on every console and reboots after
#    `delay` (`selfheal emergency-reboot`). Boot counting
#    (./boot-counting.nix) then falls back if the generation fails again at
#    boot. Never when emergency/rescue was asked for on the kernel command
#    line, nor after a root login on the console (sulogin spawned a shell),
#    nor while `/run/selfheal-hold` exists (`selfheal hold`) or a
#    `selfheal hold <minutes>` runs.
# 2. The initrd's emergency shell takes root's password: the hash of clan
#    var user-password-root (the clan `users` instance in
#    modules/flake-parts/nixosConfigurations.nix) goes into the initrd as an
#    initrd secret (appended at boot loader install from the machine's
#    decrypted var, never into the store or this public repo) and becomes
#    the initrd's /etc/shadow before sulogin reads it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.selfHeal;
  ecfg = cfg.emergencyReboot;
  icfg = cfg.initrdEmergencyAccess;
  initrdHash = "/etc/selfheal/root-password-hash";

  # The initrd with its secrets lands in /boot. A FAT ESP mounted without
  # fmask/umask 0077 (nas, edi, amy at the time of writing) is readable by
  # every local user, and root's hash (root-only in /run/user-secrets) must
  # not become readable by them. Such machines keep the shell locked until
  # their /boot mount is root-only (a mount option change for their own
  # config, applied at a reboot; old generations' initrds stay on the ESP
  # until they are collected).
  # Where the boot loader writes the initrds: the ESP for systemd-boot,
  # /boot for GRUB (on the root fs when it isn't a mount of its own).
  bootDir =
    if config.boot.loader.systemd-boot.enable then config.boot.loader.efi.efiSysMountPoint else "/boot";
  bootFs = config.fileSystems.${bootDir} or null;
  # vfat applies the last fmask/umask: every one of them must be 0077.
  masks = lib.filter (o: builtins.match "(umask|fmask)=.*" o != null) (bootFs.options or [ ]);
  bootPrivate =
    bootFs == null
    || bootFs.fsType != "vfat"
    || (masks != [ ] && lib.all (o: builtins.match "(umask|fmask)=0*77" o != null) masks);
in
{
  options.hyper.selfHeal = {
    emergencyReboot = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.enable && cfg.unattendedReboot;
        defaultText = lib.literalExpression "config.hyper.selfHeal.enable && config.hyper.selfHeal.unattendedReboot";
        description = ''
          Reboot a machine stuck in emergency or rescue mode after `delay`
          seconds, with a countdown on the console. Off on roaming laptops
          (someone sits in front of them).
        '';
      };
      delay = lib.mkOption {
        type = lib.types.ints.positive;
        default = 600;
        description = "Seconds from entering emergency/rescue mode to the reboot.";
      };
    };

    initrdEmergencyAccess = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.enable && config.boot.loader.supportsInitrdSecrets && bootPrivate;
        defaultText = lib.literalMD "self-heal on, a boot loader with initrd secrets (systemd-boot, GRUB), and a /boot other users can't read (not FAT, or FAT with fmask/umask 0077)";
        description = ''
          Unlock the initrd's emergency shell with root's password (the hash
          from `hashFile`, an initrd secret). Needs a boot loader with
          initrd secrets (systemd-boot, grub; not cm-pi's) and a /boot only
          root can read (the initrd copy holds the hash).
        '';
      };
      hashFile = lib.mkOption {
        type = lib.types.str;
        default = config.clan.core.vars.generators.user-password-root.files.user-password-hash.path or "";
        defaultText = lib.literalMD "the clan var `user-password-root/user-password-hash` on the machine";
        description = ''
          Path ON THE MACHINE (read at boot loader install, not at eval) of a
          file holding root's crypt(3) hash.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    (lib.mkIf ecfg.enable {
      hyper.selfHeal.extraCliConfig.emergencyDelay = ecfg.delay;

      systemd.services.selfheal-emergency-reboot = {
        description = "selfheal: reboot out of emergency/rescue mode unless someone is at the console";
        wantedBy = [
          "emergency.target"
          "rescue.target"
        ];
        # emergency.target conflicts with sysinit.target: no default deps.
        unitConfig.DefaultDependencies = false;
        conflicts = [ "shutdown.target" ];
        before = [ "shutdown.target" ];
        restartIfChanged = false;
        serviceConfig = {
          Type = "simple";
          ExecStart = "${cfg.package}/bin/selfheal emergency-reboot";
        };
      };
    })

    (lib.mkIf (icfg.enable && icfg.hashFile != "") {
      # append-initrd-secrets copies it at every boot loader install; the
      # var is on the machine before clan's `boot` and `switch` steps run
      # (neededFor = users, present on every machine). A missing file fails
      # the install of the current generation (a new machine's first
      # install before its vars exist): turn this off there.
      boot.initrd.secrets.${initrdHash} = icfg.hashFile;
      # Reads the appended cpio directly, so it also works when emergency
      # mode starts before sysinit.target (initrd-nixos-copy-secrets).
      boot.initrd.systemd.services.selfheal-emergency-access = {
        description = "selfheal: root's password for the initrd emergency shell";
        wantedBy = [
          "sysinit.target"
          "emergency.target"
          "rescue.target"
        ];
        before = [
          "sysinit.target"
          "emergency.service"
          "rescue.service"
          "shutdown.target"
        ];
        conflicts = [ "shutdown.target" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          f=/.initrd-secrets${initrdHash}
          [ -s "$f" ] || exit 0
          IFS= read -r h < "$f" || [ -n "$h" ]
          case "$h" in
            '$'*) ;;
            *) echo "selfheal: $f is no crypt hash, emergency shell stays locked"; exit 0 ;;
          esac
          case "$h" in
            *:*) echo "selfheal: $f contains ':', emergency shell stays locked"; exit 0 ;;
          esac
          umask 077
          rm -f /etc/shadow
          printf 'root:%s:::::::\n' "$h" > /etc/shadow
        '';
      };
    })
  ]);
}
