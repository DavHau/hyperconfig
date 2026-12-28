/*
  hyper.spaces.<name>.pebbleWorkshop: a space builds faces, apps and firmware
  for its owner's Pebble watch by itself (../pebble-workshop, the same package
  infra-space uses). Off by default; it needs `pebblectl` and the control
  socket of the owner's own link (../pebble-link) to reach a real watch.

  What the guest gets:
    - `pebble-workshop` on PATH and its skill. In an Agave (./agave) the skill
      is linked into the tenant's ~/.omp/agent/skills like upstream's own: an
      update of this repository updates it, and nothing of the tenant's is
      overwritten, because the project, his notes and his faces are his files
      (~/fleet/pebble).
    - /var/lib/pebble-firmware: a ZFS dataset of its own for PebbleOS trees,
      compiler caches and images, with a hard quota, without snapshots and
      backup. In an Agave the agent's sandbox may write there.

  Limits, so that its builds don't take this host's CPUs and memory:
    - faces and apps compile in the guest's own processes, not on this host's
      nix-daemon: the agent's sandbox (4 GB) and the container's memory limit
      hold, with 2 GB of swap (/dev/shm counts, too);
    - `cpus` pins the whole container, at a low weight against the others. No
      CPUQuota: ../../../machines/som/memory-priorities.nix;
    - the disk only for the firmware directory: the guest's home and what it
      has built in this host's store have no quota, as in every space;
    - the firmware's compiler is fetched by this host's nix-daemon, once; the
      limits for what a container's links keep in the store hold
      (../guest-gcroots).
  No /dev/kvm: the emulated watch is an ARM processor, which KVM cannot help.
*/
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  enabled = lib.filterAttrs (_: s: s.enable && s.pebbleWorkshop.enable) config.hyper.spaces;
  mount = "/var/lib/pebble-firmware";
  hostDir = name: "/var/lib/spaces/${name}/pebble-firmware";
  workshop = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.pebble-workshop;

  guest =
    {
      config,
      options,
      lib,
      ...
    }:
    let
      agave = config.services.agave.enable or false;
      user = if agave then "t-infra" else config.space.user;
      home = config.users.users.${user}.home;
      skill = "/etc/pebble-workshop/skill";
    in
    {
      config = lib.mkMerge [
        # The agent's transient units see the system read-only (upstream's
        # sandbox.go); this opens the one directory.
        (lib.optionalAttrs (options.space ? agave) { space.agave.agentWritePaths = [ mount ]; })
        {
          environment.systemPackages = [ workshop ];
          environment.etc."pebble-workshop/skill".source = "${workshop}/share/pebble-workshop/skill";
          # The dataset's root belongs to the guest's root (idmapped).
          systemd.tmpfiles.rules = [ "d ${mount} 0700 ${user} ${config.users.users.${user}.group} -" ];

          systemd.services.pebble-workshop-skill = {
            description = "Link the watch skill for ${user}'s agents";
            # with agave-setup: an import (./agave/import.sh) replaces the home
            wantedBy = [ "multi-user.target" ] ++ lib.optional agave "agave-setup.service";
            partOf = lib.optional agave "agave-setup.service";
            after = lib.optional agave "agave-setup.service";
            restartTriggers = [ workshop ];
            unitConfig.ConditionPathIsDirectory = home;
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              User = user;
            };
            # Only our own link is replaced: anything else there is the tenant's own version.
            script = ''
              d=${home}/${if agave then ".omp/agent/skills" else ".agents/skills"}
              mkdir -p "$d"
              l=$d/pebble-watch
              if [ ! -e "$l" ] && [ ! -L "$l" ]; then
                ln -s ${skill} "$l"
              elif [ "$(readlink "$l")" != ${skill} ]; then
                echo "$l is not our link, left alone"
              fi
            '';
          };
        }
      ];
    };
in
{
  options.hyper.spaces = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { config, ... }:
        {
          options.pebbleWorkshop = {
            enable = lib.mkEnableOption "building for the owner's Pebble watch in this space";
            dataset = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "zroot/root/nobackup/pebble-firmware";
              description = "Parent ZFS dataset for the firmware directory (<this>/<name>, created on demand). null: no firmware builds, the directory is the guest's own.";
            };
            quota = lib.mkOption {
              type = lib.types.strMatching "[0-9]+[MG]";
              default = "12G";
              description = "Hard limit of the firmware directory: a tree with its builds takes 3 GB, compiler caches 3 GB.";
            };
            cpus = lib.mkOption {
              type = lib.types.str;
              example = "12-15,28-31";
              description = "Processors the whole container may use, as systemd's AllowedCPUs.";
            };
          };
          config.guestModules = lib.mkIf config.pebbleWorkshop.enable [ guest ];
        }
      )
    );
  };

  config = {
    assertions = lib.mapAttrsToList (name: s: {
      assertion = s.pebbleWorkshop.dataset == null || config.boot.supportedFilesystems.zfs or false;
      message = "hyper.spaces.${name}.pebbleWorkshop.dataset needs ZFS on this host";
    }) enabled;

    containers = lib.mapAttrs (
      name: s:
      lib.mkIf (s.pebbleWorkshop.dataset != null) {
        extraFlags = [ "--bind=${hostDir name}:${mount}:idmap" ];
      }
    ) enabled;

    systemd.services = lib.mkMerge (
      lib.mapAttrsToList (
        name: s:
        let
          ds = "${s.pebbleWorkshop.dataset}/${name}";
          dir = hostDir name;
          unit = "space-pebble-firmware-${name}";
        in
        {
          "container@${name}" = {
            wants = lib.mkIf (s.pebbleWorkshop.dataset != null) [ "${unit}.service" ];
            after = lib.mkIf (s.pebbleWorkshop.dataset != null) [ "${unit}.service" ];
            serviceConfig = {
              AllowedCPUs = s.pebbleWorkshop.cpus;
              CPUWeight = 50;
              MemorySwapMax = "2G";
              # Without the dataset a build would fill the root pool, and the
              # space has more to do than firmware: it starts with an empty,
              # read-only directory there, and the failed unit alerts.
              ExecStartPre = lib.mkIf (s.pebbleWorkshop.dataset != null) (
                lib.mkBefore [
                  "+${pkgs.writeShellScript "${unit}-or-empty" ''
                    PATH=${
                      lib.makeBinPath [
                        pkgs.coreutils
                        pkgs.util-linux
                      ]
                    }
                    mountpoint -q ${dir} || { mkdir -p ${dir} && mount -t tmpfs -o ro,size=4k,nosuid,nodev none ${dir}; }
                  ''}"
                ]
              );
            };
          };
        }
        // lib.optionalAttrs (s.pebbleWorkshop.dataset != null) {
          # Not in the container's own unit: that one may not open /dev/zfs.
          # `wants`, so that a new quota does not restart the container.
          ${unit} = {
            description = "Firmware directory of ${name}, a dataset with a quota";
            after = [ "zfs-mount.service" ];
            path = [
              config.boot.zfs.package
              pkgs.coreutils
              pkgs.util-linux
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              # the container waits for this unit
              TimeoutStartSec = 60;
            };
            script = ''
              trap '[ $? = 0 ] || echo "${name} starts without its firmware directory; once this unit is fixed, restart container@${name}" >&2' EXIT
              # its parent is root's 0700 (./host.nix), so the guest can't swap it for a link
              [ ! -L ${dir} ] || { echo "${dir} is a symlink" >&2; exit 1; }
              if ! zfs list -H -o name ${ds} >/dev/null 2>&1; then
                zfs list -H -o name ${s.pebbleWorkshop.dataset} >/dev/null 2>&1 ||
                  zfs create -o canmount=off -o mountpoint=none ${s.pebbleWorkshop.dataset}
                zfs create -o mountpoint=${dir} -o setuid=off -o devices=off -o com.sun:auto-snapshot=false ${ds}
              fi
              zfs set quota=${s.pebbleWorkshop.quota} ${ds}
              [ "$(zfs get -H -o value mounted ${ds})" = yes ] || zfs mount ${ds}
              mountpoint -q ${dir}
            '';
          };
        }
      ) enabled
    );
  };
}
