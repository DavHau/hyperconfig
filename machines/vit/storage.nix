# vit's storage rules: som's agent storage economy on vit's ext4 root
# (docs/storage-layout.md, vit). Store GC: ../../modules/nixos/fast-nix-gc;
# alerts: ../../modules/nixos/monitoring-alerts.nix.
{
  # The GPU agents' homes: som's economy on ext4 project quotas (10G home,
  # the rest scratch: ~/scratch, ~/jobs, ~/.cache and co.;
  # ../../modules/nixos/hermes-agents-gpu-host.nix,
  # ../../modules/nixos/entity-storage/ext4.nix). Their bulk elsewhere in
  # the home, sorted into scratch once (2026-12-16, sizes then):
  # dave-hermes' OMD2 replay trees (omd2-check 93G, -bgate 16G), the
  # worktrees and build dirs of omd2-jobs and the fidfix runs, janine's
  # model downloads (models 5G, .rembg 2G), daniel's NuGet cache. Each
  # agent's own code, config and tooling stays home (2.4G at most; with
  # dave-hermes' original game files omd2-orig, 2.2G, not re-creatable
  # by a script).
  hyper.entityStorage = {
    backend = "ext4";
    users = {
      dave-hermes = {
        scratchQuota = "400G";
        scratchPaths = [
          "omd2-check"
          "omd2-bgate"
          "omd2-jobs/wt"
          "omd2-jobs/target"
          "fidfix10"
          "fidfix18"
          "fidfix47"
        ];
      };
      janine.scratchPaths = [
        "models"
        ".rembg"
      ];
      daniel.scratchPaths = [ ".nuget-fpv" ];
    };
    # More scratch outside the tiers (entries unused for 15 days go):
    # dave-hermes' OMD2 work trees, `agent`'s cache, the realtime voice
    # service's files.
    scratchDirs = [
      "/home/dave-hermes/omd2-*/root/work"
      "/home/agent/.cache"
      "/var/lib/voice-realtime"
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
}
