# vit's storage rules: som's agent storage economy on vit's ext4 root
# (docs/storage-layout.md, vit). Store GC: ../../modules/nixos/fast-nix-gc;
# alerts: ../../modules/nixos/monitoring-alerts.nix.
{
  # Two kinds of space per user, on ext4 project quotas: the home, tight,
  # for what stays, and scratch, looser, for what can be rebuilt or
  # downloaded again (~/scratch, ~/jobs, ~/.cache, ~/.venv and co.;
  # ../../modules/nixos/hermes-agents-gpu-host.nix,
  # ../../modules/nixos/entity-storage/ext4.nix), plus here the bulk that
  # agents keep elsewhere in their homes (scratchPaths).
  hyper.entityStorage = {
    backend = "ext4";
    # All limits in use at once still fit, checked at evaluation (Dave,
    # 2026-12-29). Measured that day, home + scratch: dave-hermes 3G (8G with
    # the game files omd2-orig shares with omd2-bgate by hard link) + 140G,
    # 23G of it retired recordings; adam 1G + 34G; janine 0.2G + 23G; daniel
    # 0.1G + 11G; stefan 2.4G + 0; the others under 30M.
    capacity = {
      # df's used + avail.
      size = "899G";
      # The store 160, the system and other homes 40, what the checks leave
      # free and one build 55, root's /var/lib/dub-bench 35 (no limit holds root).
      reserve = "290G";
    };
    defaults = {
      homeQuota = "2G";
      scratchQuota = "10G";
    };
    users = {
      # Services with state in /var/lib, 24G and 6G in use.
      dub-worker = {
        homeQuota = "35G";
        scratchQuota = "1G";
      };
      speech = {
        # Its uid is not declared; no account has this number.
        projectId = 900982;
        homeQuota = "10G";
        scratchQuota = "1G";
      };
      adam = {
        homeQuota = "3G";
        # His LTX-2.5 models (84G) fit in again next to the rest.
        scratchQuota = "120G";
      };
      stefan.homeQuota = "4G";
      daniel = {
        scratchQuota = "25G";
        scratchPaths = [ ".nuget-fpv" ];
      };
      janine = {
        scratchQuota = "40G";
        scratchPaths = [
          "models"
          ".rembg"
        ];
      };
      dave-hermes = {
        homeQuota = "10G";
        scratchQuota = "170G";
        scratchPaths = [
          "omd2-check"
          "omd2-bgate"
          "omd2-jobs/wt"
          "omd2-jobs/target"
          "fidfix*"
        ];
      };
    };
    # More scratch outside the tiers (entries unused for 15 days go).
    scratchDirs = [
      "/home/dave-hermes/omd2-*/root/work"
      # One level deeper where the entries are runs of their own: one fresh
      # one kept a tree of 60G. Not the gates': their parts belong together.
      "/home/dave-hermes/omd2-*/root/work/origreplay"
      "/home/dave-hermes/omd2-*/root/work/gate-cache"
      "/home/dave-hermes/omd2-*/root/work/postcheck-remote"
      "/var/lib/voice-realtime"
      # Root's work directories (tools/dub-bench, tools/wakeword), in nobody's
      # list until 2026-12-29. The rest of dub-bench (6G) is its inputs and
      # references: not listed.
      "/var/lib/dub-bench/runs"
      "/var/lib/wakeword"
    ];
    caches = [
      "/home/agent/.cache"
      "/var/lib/dub-bench/hf/hub"
      # Fetched again at the next dub (23G): kept longer than the agents'
      # caches unless the disk is tight.
      {
        path = "/var/lib/dub-worker/cache/huggingface/hub";
        maxAgeDays = 30;
      }
    ];
  };

  # Free-space store GC (../../modules/nixos/fast-nix-gc): the root is
  # 938G ext4 shared with the agents' homes and scratch (2026-12-19: 106G
  # avail at 89 %; store ~144G of narSize, ~6G registered per busy 6 h,
  # daily GCs freeing 0-2G). "Filesystem full" pages at 95 % of
  # used+avail (~47G avail): the GC runs well before that line, not at
  # dave.nix's laptop default of 10G, and backs off when the store has
  # nothing to give (the agents' data fills it).
  hyper.fastNixGc = {
    # above what the agents' checks leave free (40 GiB) plus the largest one, and
    # their results go after an hour (../../modules/nixos/remote-checks)
    freeBelow = 90 * 1000 * 1000 * 1000;
    freeTarget = 115 * 1000 * 1000 * 1000;
    pressureKeepRecent = "1h";
  };

  # Trim every night after the store GC, not weekly, as on som
  # (../som/storage.nix): the agents' checks write and delete tens of GB a
  # day, which the SSD counts as in use until a trim. A precaution, its effect
  # is not proven: on 2026-12-30 an fsync of 4 KiB took 0.8 to 1 s before a
  # trim and 0.2 ms after it, but the disk also had less to do by then.
  services.fstrim.interval = "02:00";
}
