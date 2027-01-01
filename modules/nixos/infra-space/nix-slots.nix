# The `nix` on infra-space's PATH: at most `slots` heavy runs (eval,
# build, flake check/show) at once, the rest wait in order, and deploys
# never wait for the agents' runs; and `nix-slot`, which runs a sequence of
# commands in one place of that line (./nix-slots.sh). Why:
# eight parallel `nix eval` of som's toplevel (6-12 GiB each) from the
# infra agent's subagents thrashed som on 2026-12-06. Every other nix
# command passes straight through. Used by ./guest.nix (PATH, the lines'
# directories, the `clan` wrapper), ./nixpkgs-bump.nix (nixpkgs-bump-nix)
# and ./nix-slots-test.nix.
{
  pkgs,
  nix,
  # not /run/nix-slots: any script could flock the slot files there, the
  # deploys' included, and one did for an hour (2026-12-28)
  slotDir ? "/run/nix-places",
  slots ? 3,
  maxDeploys ? 2,
  # seconds a nix-slot keeps its place at most
  maxAgent ? 2 * 3600,
  maxDeploy ? 8 * 3600,
  # seconds between the turns of one owner's queued runs, about one run's time
  turn ? 600,
  # The memory limit in GiB of the cgroup whose memory.stat `memStat` is (the
  # agents' jobs together, ./guest.nix; 0: none) and what one more run is expected to
  # take: evals of som take 6-12 GiB. A bigger one has the swap as its margin.
  limitGiB ? 0,
  runGiB ? 12,
  # GiB the host must have available for a run beside another one (0: no
  # look at the host). The guest sees the host's /proc/meminfo and ZFS cache.
  hostGiB ? 9,
  memInfo ? "/proc/meminfo",
  arcStats ? "/proc/spl/kstat/zfs/arcstats",
  # seconds a run waits for memory at most
  tightMax ? 600,
  memStat ? "/sys/fs/cgroup/memory.stat",
  logger ? "${pkgs.util-linux}/bin/logger",
  # oom_score_adj of a running heavy nix
  oomAdj ? 700,
}:
let
  script =
    name:
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = [
        pkgs.util-linux # setpriv
        pkgs.coreutils
      ];
      # a place that is taken is no error
      bashOptions = [ ];
      text =
        "cmd=${name}\n"
        +
          builtins.replaceStrings
            [
              "@nix@"
              "@slotDir@"
              "@slots@"
              "@maxDeploys@"
              "@maxAgent@"
              "@maxDeploy@"
              "@logger@"
              "@oomAdj@"
              "@turn@"
              "@limitGiB@"
              "@runGiB@"
              "@tightMax@"
              "@memStat@"
              "@hostGiB@"
              "@memInfo@"
              "@arcStats@"
            ]
            (
              [
                "${nix}"
                slotDir
              ]
              ++ map toString [
                slots
                maxDeploys
                maxAgent
                maxDeploy
                logger
                oomAdj
                turn
                limitGiB
                runGiB
                tightMax
                memStat
                hostGiB
                memInfo
                arcStats
              ]
            )
            (builtins.readFile ./nix-slots.sh);
    };
in
# nix's other binaries (nix-store, nix-build, ...) and its share/ beside
# the wrapper; the wrapper's bin/nix wins. Those binaries are relative
# links to `nix` (a multi-call binary keyed on its argv[0]), which the join
# copies as they are: they would land on the wrapper, which runs the real
# nix as `nix` (`nix-store -r` -> "unrecognised flag"). So they point at
# the real nix again.
pkgs.symlinkJoin {
  name = "nix-slots-${nix.version or "nix"}";
  paths = [
    (script "nix")
    (script "nix-slot")
    nix
  ];
  postBuild = ''
    for f in $out/bin/*; do
      [ "$(basename "$f")" != nix ] && [ "$(readlink "$f")" = nix ] && ln -sfn ${nix}/bin/nix "$f"
    done
    true
  '';
  passthru = {
    inherit slotDir;
    version = nix.version or "";
  };
}
