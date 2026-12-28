/*
  A private /tmp and /var/tmp for every normal user (pam_namespace
  polyinstantiation). Every session of user X (ssh, console, su, X's
  systemd user manager) sees /tmp/.inst/X as /tmp and /var/tmp/.inst/X as
  /var/tmp; other users' files do not exist in that view. Root keeps the
  real directories and sees everything. /tmp/.inst and /var/tmp/.inst are
  mode 000 (pam_namespace refuses anything else), so processes outside a
  session cannot reach into the instances either.

  System services running as a user have no PAM session. To give one the
  same view, bind the instances into it:
    BindPaths = [ "/tmp/.inst/<user>:/tmp" "/var/tmp/.inst/<user>:/var/tmp" ];
  The instance dirs are pre-created for every normal user; without a "-"
  prefix a missing one stops the unit instead of leaving it on the shared
  dirs.

  Storage: with / on ZFS, /var/tmp is a dataset of its own (`dataset`,
  ./storage.sh), without snapshots and in no backup: on 2026-12-18 one
  user's 223 GB there went by every quota on som, and the root filesystem's
  snapshots kept them after they were deleted. It is mounted at boot only;
  the old contents move onto it after that boot (./move-in.sh). A generation
  from before this sees the old, now empty /var/tmp; the files are still on
  the dataset (`mount -t zfs <dataset> /mnt`). On other
  file systems (ext4) /var/tmp stays a plain directory of /, with the same
  views and ages: no snapshots there to keep anything, and no limit from
  here. `quota` limits each user on the dataset; off until Dave decides.
  Who fills it is named by the alert "Pool filling: who" (../zfs-growth).

  mount_private: NixOS mounts are shared, so without it the per-session
  bind would propagate back into the host namespace.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.perUserTmp;
  dirs = [
    "/tmp"
    "/var/tmp"
  ];
  normalUsers = lib.attrNames (lib.filterAttrs (_: u: u.isNormalUser) config.users.users);
  pam = config.security.pam.package;
  # nixpkgs builds PAM with its config dir in the store, so the stock
  # pam_namespace only ever reads the (all commented-out) namespace.conf
  # shipped there and silently does nothing. Same PAM, with only
  # pam_namespace's config paths pointed at /etc/security.
  pamNamespace = pam.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace modules/pam_namespace/pam_namespace.h \
        --replace-fail '(SCONFIG_DIR "/namespace' '("/etc/security/namespace'
    '';
  });
  # PAM services that open user sessions. login covers greetd (it includes
  # login).
  sessionServices = [
    "login"
    "sshd"
    "su"
    "systemd-user"
  ];

  onDataset = cfg.dataset != null;
  storageTool =
    name: file:
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = [
        config.boot.zfs.package
        config.systemd.package
        pkgs.coreutils
        pkgs.findutils
        pkgs.util-linux
      ];
      runtimeEnv = {
        DATASET = cfg.dataset;
        QUOTA = if cfg.quota == null then "" else cfg.quota;
      };
      text = builtins.readFile file;
    };
  storage = storageTool "per-user-tmp-storage" ./storage.sh;
  moveIn = storageTool "per-user-tmp-move-in" ./move-in.sh;

  # The one number for everything scratch-like (../entity-storage).
  days = config.hyper.entityStorage.scratchMaxAgeDays or 15;
  ages = {
    "/tmp" = "1d";
    "/var/tmp" = if days == null then "-" else "${toString days}d";
  };

  sweep = pkgs.writeShellApplication {
    name = "per-user-tmp-sweep";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      config.systemd.package
    ];
    text = builtins.readFile ./sweep.sh;
  };
in
{
  imports = [ ../zfs-growth ];

  options.hyper.perUserTmp = {
    enable = lib.mkEnableOption "a private /tmp and /var/tmp per normal user";
    dataset = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default =
        let
          root = config.fileSystems."/";
        in
        if root.fsType == "zfs" then "${root.device}/nobackup/var-tmp" else null;
      defaultText = lib.literalMD "`<root dataset>/nobackup/var-tmp` with / on ZFS, else null";
      description = "ZFS dataset for /var/tmp, created if missing, mounted from the next boot on; null: /var/tmp stays on /.";
    };
    quota = lib.mkOption {
      # ZFS takes 0 as "no limit": that is null here.
      type = lib.types.nullOr (lib.types.strMatching "[1-9][0-9]*[KMGTP]?");
      default = null;
      example = "20G";
      description = ''
        What each user may hold in /var/tmp (userquota on `dataset`); null:
        no limit. Files of a user's subuids (rootless containers) don't
        count.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.quota == null || onDataset;
        message = "hyper.perUserTmp.quota needs /var/tmp on ZFS (hyper.perUserTmp.dataset)";
      }
    ];

    hyper.zfsGrowth.ownerDatasets = lib.optional onDataset cfg.dataset;

    environment.etc."security/namespace.conf".text = lib.concatMapStrings (d: ''
      ${d} ${d}/.inst/ user root
    '') dirs;

    security.pam.services = lib.genAttrs sessionServices (
      svc:
      let
        unixOrder = config.security.pam.services.${svc}.rules.session.unix.order;
      in
      {
        rules.session = {
          # Root never enters pam_namespace, so a broken namespace setup
          # cannot lock root out too.
          namespace-skip-root = {
            order = unixOrder + 10;
            control = "[success=1 default=ignore]";
            modulePath = "${pam}/lib/security/pam_succeed_if.so";
            args = [
              "quiet"
              "uid"
              "="
              "0"
            ];
          };
          namespace = {
            order = unixOrder + 11;
            control = "required";
            modulePath = "${pamNamespace}/lib/security/pam_namespace.so";
            args = [ "mount_private" ];
          };
        };
      }
    );

    # Instances look exactly like pam_namespace makes them (the polydir's
    # mode and owner), so a pre-created one is taken as is. Each needs an
    # age of its own: tmpfiles skips paths that have their own line when it
    # ages the parent, so with "-" an instance is never cleaned. /tmp ages
    # after a day (agents fill it with scratch output; anything bigger or
    # longer-lived belongs in ~/scratch), /var/tmp like ~/scratch, but per
    # file. The glob empties the instances of all others (system users,
    # accounts that are gone) too; it never removes an instance itself, which
    # a running session may have mounted: so .inst gets no age.
    systemd.tmpfiles.rules = [
      "e /var/tmp/.inst/* - - - ${ages."/var/tmp"}"
    ]
    ++ lib.concatMap (
      d:
      [ "d ${d}/.inst 0000 root root -" ]
      ++ map (u: "d ${d}/.inst/${u} 1777 root root ${ages.${d}}") normalUsers
    ) dirs;

    systemd.services.per-user-tmp-storage = lib.mkIf onDataset {
      description = "/var/tmp on ${cfg.dataset}";
      # Wanted, not required: without it /var/tmp is on /, as before.
      # sysinit-reactivation: started on a switch too (as ../entity-storage).
      wantedBy = [
        "sysinit.target"
        "sysinit-reactivation.target"
      ];
      after = [
        "zfs-import.target"
        "zfs-mount.service"
        "local-fs.target"
      ];
      # tmpfiles makes the instances, and every service with a private /tmp
      # is ordered after it.
      before = [
        "sysinit.target"
        "sysinit-reactivation.target"
        "systemd-tmpfiles-setup.service"
        "systemd-tmpfiles-resetup.service"
        "shutdown.target"
      ];
      conflicts = [ "shutdown.target" ];
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${lib.getExe storage} ${lib.escapeShellArgs normalUsers}";
        TimeoutStartSec = "2min";
      };
    };

    systemd.services.per-user-tmp-move-in = lib.mkIf onDataset {
      description = "Move the old /var/tmp onto ${cfg.dataset}";
      wantedBy = [ "multi-user.target" ];
      after = [
        "per-user-tmp-storage.service"
        "systemd-tmpfiles-setup.service"
      ];
      restartIfChanged = false;
      serviceConfig = {
        # Not oneshot: the boot must not wait for the copying.
        Type = "exec";
        ExecStart = "${lib.getExe moveIn} ${lib.escapeShellArgs normalUsers}";
        RuntimeDirectory = "per-user-tmp-move-in";
        RuntimeDirectoryMode = "0700";
        PrivateMounts = true;
        Nice = 19;
        IOSchedulingClass = "idle";
      };
    };

    systemd.services.per-user-tmp-sweep = {
      description = "Move users' leftovers in shared /tmp and /var/tmp into their instances";
      wantedBy = [ "multi-user.target" ];
      after = [
        "local-fs.target"
        "systemd-tmpfiles-setup.service"
      ];
      before = [ "systemd-user-sessions.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe sweep} ${lib.escapeShellArgs normalUsers}";
      };
    };
  };
}
