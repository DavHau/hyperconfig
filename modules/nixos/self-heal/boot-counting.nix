# Self-heal part 3: boot counting on the systemd-boot machines (amy joy nas
# som vit; docs/self-heal.md has the full walk-through). A generation that
# never boots healthy falls back to the last good boot entry on its own.
#
# systemd-boot's Automatic Boot Assessment, through nixpkgs'
# boot.loader.systemd-boot.bootCounting (its installer with
# ./boot-entries.patch: an unchanged generation keeps its entry, whatever
# date its store path has): every NEW entry file is written as
# nixos-<hash>+2.conf; systemd-boot renames it +1-1, +0-2 as it picks it
# (before the kernel loads) and sets LoaderBootCountPath; in stage 2
# systemd-bless-boot-generator (only on such a counted boot) pulls in
# systemd-bless-boot.service, which waits for boot-complete.target and then
# drops the counter (blessed = plain nixos-<hash>.conf). An entry at +0 is
# "bad": loader.conf's `preferred <profile entry>` skips it and
# `default nixos-*` picks the newest entry that is not bad.
#
# This file adds the health gate: selfheal-boot-healthy.service is
# RequiredBy + Before boot-complete.target, so a boot is only blessed once
# `selfheal health --level boot` passes (sshd listening; with
# bootHealth.requireGateway also a link up and any default route's gateway
# answering ICMP/ARP; never the internet, the mesh, tang or nas's data
# pools, so an upstream outage cannot mark a good generation bad). It
# retries for bootHealth.timeout; if the boot is still unhealthy it reboots,
# so systemd-boot spends the next try, but ONLY on a try-counted entry
# (LoaderBootCountPath + `systemd-bless-boot status` indeterminate/dirty),
# at most `tries` times per entry, never while `selfheal hold` or a switch
# runs, and on vit/som only while a Tang peer (bootHealth.tangPeers)
# answers (two-phase: own tangd.socket stopped first, peer checked again
# 15 s later; the peer is polled for up to 1 h), so the two never wait at
# their unlock for each other. A blessed
# or uncounted entry never reboots from here: no loop. A `switch` or
# `boot` of the system profile renames its bad (+0-N) entry back to +<tries>
# (selfheal.py retry_profile_entry, from the deploy guard's pre-switch
# check), but not auto-deploy's `boot`.
# Because the unit only exists in the transaction of a counted boot (the
# generator pulls boot-complete.target in), uncounted boots never run it.
#
# Stage 2 only: the unit is a normal system unit, so on vit (LUKS + tang)
# and som (ZFS + tang) it starts after the root is unlocked; the counter
# was already spent when systemd-boot picked the entry, so the unlock wait
# itself costs nothing, but every power-cycle while stuck at the unlock
# prompt costs one try.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.selfHeal;
  bcfg = cfg.bootCounting;
  hcfg = cfg.bootHealth;
  sdboot = config.boot.loader.systemd-boot.enable;

  # nixpkgs' installer names an entry by a hash of its contents, and those
  # hold a "built on" date, the ctime of the system's store path. The daily
  # nix-optimise moves that ctime, so the next install wrote each such
  # generation as a new +2 entry and removed the blessed one (amy,
  # 2026-12-31: no blessed entry left). Patched after the build, because the
  # module offers no option for its script. If the patch stops applying
  # after a nixpkgs bump: port it, or drop it once the installer keeps such
  # entries itself (./boot_entries_test.py says, it runs in this build).
  keepEntries =
    installer:
    pkgs.runCommand "install-systemd-boot-keep-entries"
      {
        nativeBuildInputs = [ pkgs.python3 ];
        preferLocalBuild = true;
      }
      ''
        builder=$(grep -oE '${builtins.storeDir}/[^/ ]+-systemd-boot/bin/systemd-boot' ${installer})
        mkdir -p $out/bin $out/libexec
        cp $builder $out/libexec/systemd-boot
        chmod u+w $out/libexec/systemd-boot
        patch --fuzz=0 --no-backup-if-mismatch $out/libexec/systemd-boot ${./boot-entries.patch}
        python3 -B -P ${./boot_entries_test.py} $out/libexec/systemd-boot
        substitute ${installer} $out/bin/install-systemd-boot \
          --replace-fail "$builder" $out/libexec/systemd-boot
        chmod +x $out/bin/install-systemd-boot
      ''
    + "/bin/install-systemd-boot";

  # holds the system LoaderEntryDefault's entry boots (selfheal.py, check_root)
  defaultRoot = "selfheal-boot-default";
in
{
  # hostRoots, below
  imports = [ ../guest-gcroots ];

  # only adds `apply` to nixpkgs' option
  options.system.build.installBootLoader = lib.mkOption {
    apply = installer: if cfg.enable && bcfg.enable && sdboot then keepEntries installer else installer;
  };

  options.hyper.selfHeal = {
    bootCounting = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.enable && sdboot;
        defaultText = lib.literalExpression "config.hyper.selfHeal.enable && config.boot.loader.systemd-boot.enable";
        description = "systemd-boot boot counting with the local health gate (selfheal-boot-healthy.service).";
      };
      tries = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2;
        description = "Boots a new entry gets before systemd-boot falls back to the previous one.";
      };
    };

    bootHealth = {
      requireGateway = lib.mkOption {
        type = lib.types.bool;
        default = !cfg.roaming;
        defaultText = lib.literalExpression "!config.hyper.selfHeal.roaming";
        description = ''
          The boot gate also needs a link up and a default gateway answering.
          Off on roaming laptops: they boot offline on purpose, then sshd up
          is enough.
        '';
      };
      requireReach = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          The boot gate needs the machine reachable for real: the mesh
          daemons active and an anchor answering over an overlay, or someone
          reached this boot from outside (`selfheal confirm` over ssh, the
          Tang peer's peer-info). Roaming machines pass while they have no
          uplink or no internet. An upstream outage (gateway answers,
          internet and the anchors' public addresses silent) waits
          `upstreamWait` and never restarts.
        '';
      };
      coreUnits = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default =
          [
            "dbus.service"
            "systemd-logind.service"
          ]
          ++ lib.optional config.networking.networkmanager.enable "NetworkManager.service"
          ++ lib.optional config.systemd.network.enable "systemd-networkd.service";
        defaultText = lib.literalMD "D-Bus, logind, and NetworkManager / systemd-networkd where enabled";
        description = "Units the boot gate needs active (a generation that breaks them is not blessed).";
      };
      upstreamWait = lib.mkOption {
        type = lib.types.ints.positive;
        default = 3600;
        description = "Seconds the gate keeps waiting past `timeout` while only an upstream outage keeps the machine unreachable; then it stays up unblessed, never restarts.";
      };
      timeout = lib.mkOption {
        type = lib.types.ints.positive;
        default = 900;
        description = "Seconds the boot gate retries before the boot counts as failed.";
      };
      interval = lib.mkOption {
        type = lib.types.ints.positive;
        default = 10;
        description = "Seconds between the boot gate's health checks.";
      };
      tangPollInterval = lib.mkOption {
        type = lib.types.ints.positive;
        default = 30;
        description = "Seconds between peer checks while the restart waits only for a Tang peer.";
      };
      tangPollTimeout = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 3600;
        description = "Seconds the gate keeps polling for a Tang peer before it gives up and stays up unblessed.";
      };
      tangWithdraw = lib.mkOption {
        type = lib.types.ints.positive;
        default = 15;
        description = "Seconds between stopping our own Tang and the second peer check (longer than a peer's check-to-restart latency).";
      };
      tangPeers = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              address = lib.mkOption {
                type = lib.types.str;
                example = "fe80::7a6e:1";
                description = "The peer's Tang address (its hyper.tangServer.address).";
              };
              dev = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "br0";
                description = "This machine's stage-2 LAN interface the link-local address is scoped to.";
              };
            };
          }
        );
        default = [ ];
        description = ''
          Tang servers that unlock this machine's root (vit and som unlock
          each other). Before restarting, the gate stops its own
          tangd.socket, waits `tangWithdraw` s and checks again, so two
          gates expiring together both stay up. The gate restarts the machine only while at least one
          answers on TCP 7654: otherwise both could end up waiting at their
          unlock for each other. Set where hyper.tangClient.servers is.
        '';
      };
    };
  };

  config = lib.mkIf (cfg.enable && bcfg.enable) {
    assertions = [
      {
        assertion = sdboot;
        message = "hyper.selfHeal.bootCounting needs boot.loader.systemd-boot (NixOS has no boot counting for GRUB or extlinux).";
      }
      {
        # mutual tang (vit <-> som): never restart without a peer to unlock us
        assertion = (config.hyper.tangClient.servers or [ ]) == [ ] || hcfg.tangPeers != [ ];
        message = "hyper.selfHeal.bootHealth.tangPeers must name the Tang peers of hyper.tangClient.servers (docs/self-heal.md, encrypted roots).";
      }
      {
        # the two-phase check withdraws our own Tang (tangd.socket) first
        assertion = hcfg.tangPeers == [ ] || (config.hyper.tangServer.enable or false);
        message = "hyper.selfHeal.bootHealth.tangPeers is meant for mutual Tang peers: this machine must run hyper.tangServer too.";
      }
    ];

    hyper.selfHeal.extraCliConfig.bootDefaultRoot = "/nix/var/nix/gcroots/${defaultRoot}";
    # in use for as long as there is a default to fall back to, however old
    hyper.guestGcroots.hostRoots.selfheal-boot-default = {
      paths = [
        defaultRoot
        "${defaultRoot}.new"
      ];
      inUseWhile = "/sys/firmware/efi/efivars/LoaderEntryDefault-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f";
      # a whole system, like the older generations
      maxClosure = config.hyper.guestGcroots.systemMaxClosure;
    };

    boot.loader.systemd-boot.bootCounting = {
      enable = true;
      inherit (bcfg) tries;
    };

    systemd.services.selfheal-boot-healthy = {
      description = "selfheal: reachability gate of boot-complete.target (boot counting)";
      requiredBy = [ "boot-complete.target" ];
      before = [ "boot-complete.target" ];
      after = [
        "network-online.target"
        "sshd.service"
        "sshd.socket"
        "selfheal-boot.service"
      ] ++ hcfg.coreUnits ++ lib.optionals hcfg.requireReach cfg.meshUnits;
      # Only for the gateway/reach: a laptop judged offline must not wait
      # for a network that is not there.
      wants = lib.optional (hcfg.requireGateway || hcfg.requireReach) "network-online.target";
      # A switch never re-runs the gate of a boot already assessed.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${cfg.package}/bin/selfheal boot-health";
        # gate + upstream wait + Tang peer polling + withdraw, plus slack
        TimeoutStartSec = hcfg.timeout + hcfg.upstreamWait + hcfg.tangPollTimeout + hcfg.tangWithdraw + 300;
      };
    };

    # After systemd-bless-boot renamed this boot's entry (blessed): make it
    # the firmware default (LoaderEntryDefault), so a later generation that
    # fails falls back to the last BLESSED entry, not to the newest entry
    # that is merely not bad. Never before the rename: the default lookup
    # ignores counters.
    systemd.services.selfheal-boot-default = {
      description = "selfheal: the blessed boot entry becomes the boot default";
      wantedBy = [ "boot-complete.target" ];
      after = [
        "systemd-bless-boot.service"
        "boot-complete.target"
      ];
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${cfg.package}/bin/selfheal boot-default";
      };
    };
  };
}
