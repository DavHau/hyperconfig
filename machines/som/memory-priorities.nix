/*
  Who dies first when som runs out of memory: the kernel OOM killer
  (per process, by oom_score_adj) and systemd-oomd (whole cgroups, by
  memory pressure / swap) must both take the expendable work first and
  never the host's essentials or its monitoring.

  Tiers (som):
    T0 never: kernel-ish and the paths in: sshd (sets -1000 itself),
       systemd-journald, systemd-networkd/-resolved, yggdrasil,
       zerotierone (wireguard is in-kernel), zfs-zed, nix-daemon (oomd
       only: its builds are T3), alloy (monitoring), nginx,
       teamclaude (the agents' gateway), systemd-logind, nscd (NSS for
       sshd/PAM), tang (tangd.socket lives in pid 1).
       pocket-id runs on edi, not here.
    T1 important: the hermes gateways and dashboards
       (hyperhermes core, services.hyperhermes.oom: -100, oomd avoid,
       OOMPolicy=continue), the asof slot's essentials (asofd, trader-live:
       the slot runs at -100 like the gateways, only its batch jobs raise themselves to
       +500; negative values set inside a slot don't apply). The other
       containers stay at 0.
    T2 expendable: what the agents spawn (terminal commands, foreground
       and background, and everything under them at +300 via hyperhermes'
       tool bash; execute_code's python in its own scope at +300; not MCP
       servers, which keep the gateway's -100; browsers in
       hermes-camofox.slice; agents' user managers in user.slice), the
       asof-agents slot (swarm sessions, evals, builds: +500),
       geninf-space (+300), agent slots (agent-slots.slice).
    T3 first to die: the heavy nix work. infra-space's heavy nix runs
       (+700: its agents' evals of som, 6-12G each; its `nix` raises
       itself, modules/nixos/infra-space/nix-slots.sh) and nix builds
       (+800: the daemon's value, inherited by every builder). Killing
       one costs a rerun, not a session. The infra-space container
       itself runs at -100 (T1, its gateways): it has its own user
       namespace, so nothing inside can go below the container's value
       (the gateways' own -100 is ignored there). Inside, infra's jobs share
       a limit 4G below the container's, so they never take the gateways'
       memory (modules/nixos/infra-space/guest.nix, jobsGiB), each job has
       its own (services.hyperhermes.longJobs.memory), and deploys and
       landings (agent-run's *-ship, *-land) come late. At +700 the infra
       gateway would be killed right after the evals.
    Guards (`capped` below, runtime too): infra-space and nix-daemon, the
       two units whose agents' evals/builds reach tens of GB, get
       MemoryMax/SwapMax, so a runaway dies in its own cgroup.
    No MemoryHigh anywhere: a cgroup at its MemoryHigh reclaims and swaps
       its own pages in a loop even with the host's RAM free, in kernel
       time no CPU weight bounds while cores are idle (2026-12-14: a
       slot's job slice at its MemoryHigh burned 25 of 32 cores and
       stalled som). Memory limits
       are MemoryMax runaway guards well above normal peaks, paired with
       systemd-oomd's pressure kill and a CPUWeight, never a CPUQuota
       (hyperhermes container-slots.nix header, Memory limits never stall
       the host). Reservations (MemoryLow) keep the important services'
       working sets in RAM when the host itself runs short; the ZFS cache,
       which no cgroup holds, has a floor for that (zfsArcMin below).

  T0 is applied at runtime by one oneshot (no restart of the units:
  restarting the mesh daemons mid-deploy cuts the deploy's own ssh), which
  every T0 unit pulls in again whenever it (re)starts. A unit dropped
  from the list keeps its runtime drop-ins (/run/systemd/system.control)
  until reboot:
    - oom_score_adj -300 on every process of the unit. The kernel's score
      is rss+swap plus adj/1000 of RAM+swap (~120G here): -300 lets a unit
      hold ~36G more than anything at 0 before it is chosen, yet a leak in
      an uncapped essential still ends there instead of killing everything
      else; -900/-1000 would make them immune. Not sshd, which sets -1000
      itself and hands its saved value to sessions; not nix-daemon, whose
      cgroup holds the builds;
    - ManagedOOMPreference=avoid: oomd's host-wide swap kill (-.slice,
      below) takes them last; nothing in system.slice is watched by
      pressure except services that declare it for themselves;
    - alloy also MemoryLow 512M and CPU weight 1000,
      so its sends don't stall under pressure; nginx and postgresql
      MemoryLow (`reserved`), webtor 1G (its module), the gateways 256M
      each (hyperhermes memoryLow). system.slice gets a MemoryLow covering them:
      protection holds only as far as every ancestor has it.
  oomd kills under memory pressure in hermes-camofox.slice (also by
  swap), agent-slots.slice and every container slot with a memoryMax
  (container-slots pressureKill: the leaf cgroup reclaiming most, after
  50 % full stall for 20 s); host-wide, the biggest swap user once RAM
  and swap are both 90 % full (ManagedOOMSwap on -.slice; the T0 units
  are `avoid`). In system.slice it kills by pressure only the services
  that declare it for themselves (the guarded media services).

  The disk has no such order. IOWeight does nothing here: the NVMe disks
  run without an I/O scheduler that knows weights (`none`; io.cost is off),
  and ZFS writes from its own threads, so no cgroup is charged for them
  (measured 2026-12-28: 2.7 GB written in 20 s, 0 of it charged; reads are).
  What holds instead: services that must answer fast don't need the disk
  (MemoryMin, no swap, below), and the number of heavy nix runs at once is
  limited (modules/nixos/infra-space/nix-slots.sh). CPU weights do work:
  builds and infra-space rank below the rest of their slice (weights
  count only between siblings: machine.slice and system.slice stay equal).

  Verify: `systemctl show <u> -p ManagedOOMPreference -p MemoryLow`,
  `cat /proc/$(systemctl show <u> -p MainPID --value)/oom_score_adj`,
  `oomctl` (monitored cgroups).
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Unit -> extra `systemctl set-property` properties.
  essential = {
    "alloy.service" = [
      # Peaks ~0.5G; a leak ends in alloy's own cgroup, not the host.
      "MemoryMax=2G"
      "MemoryLow=512M"
      "CPUWeight=1000"
    ];
    "systemd-journald.service" = [ ];
    "systemd-networkd.service" = [ ];
    "systemd-resolved.service" = [ ];
    "yggdrasil.service" = [ ];
    "zerotierone.service" = [ ];
    "zfs-zed.service" = [ ];
    "nginx.service" = [ ];
    "teamclaude.service" = [ ];
    "nix-daemon.service" = [ ];
    "sshd.service" = [ ];
    "systemd-logind.service" = [ ];
    "nscd.service" = [ ];
  };
  # Guards on the big consumers, so a runaway is OOM-killed inside its own
  # cgroup (the biggest process at the highest
  # oom_score_adj there) instead of thrashing the host. Set at runtime
  # like the rest (also on inactive units, so a later start picks them
  # up): declared in serviceConfig they would restart the unit at the
  # switch, killing every running agent session or build.
  #   infra-space: its agents' nix evals of som (6-12G each, eight at
  #     once) pushed it to ~60G (RAM + zram) and the host into a 30 min
  #     thrash on 2026-12-06; single gate scripts peak at 23G, its own
  #     services need < 5G. A pile-up of evals is killed (MemoryMax; the
  #     heavy nix runs at +700, so an eval goes first).
  #   nix-daemon: builds peaked at 30.7G RAM + 19.4G swap in 5 days, the
  #     swap mostly pushed out by the host-wide thrash; that peak fits.
  # The caps are drop-ins in /run (kept across restarts of the unit, gone
  # at reboot, when the oneshot sets them again). They add up to more
  # than RAM with the slots' caps: they stop one unit from taking the
  # host; several busy units at once are what the thrash alert is for.
  # Applying a cap below a unit's current use OOM-kills inside it at once.
  # Both units run with OOMPolicy=continue: a kill inside stops nothing.
  # MemoryHigh=infinity removes the soft caps an earlier version set at
  # runtime (the drop-ins in /run stay until reboot otherwise).
  # No pressure kill on these two: oomd picks a leaf cgroup, which in
  # infra-space can be an admin gateway and in nix-daemon is the daemon
  # itself (one cgroup for daemon and builds). Only the host-wide swap
  # kill (-.slice, RAM and swap both 90 % full, when the kernel OOM killer
  # is next anyway) can reach them.
  capped = {
    "container@infra-space.service" = [
      "MemoryHigh=infinity"
      # its nix wrapper keeps the agents' runs below it
      "MemoryMax=${toString config.hyper.infraSpace.memoryLimitGiB}G"
      "MemorySwapMax=8G"
      # agents' evals, VMs and emulators; among the containers only (header)
      "CPUWeight=50"
    ];
    "nix-daemon.service" = [
      "MemoryHigh=infinity"
      "MemoryMax=36G"
      "MemorySwapMax=16G"
      # builds, after the services people wait for (voice, web, gateways)
      "CPUWeight=20"
    ];
  };
  # Units whose processes keep their own oom_score_adj (see header).
  keepAdj = [
    "sshd.service"
    "nix-daemon.service"
  ];
  units = lib.attrNames essential;
  # Reservations (MemoryLow) of the important services (header), at
  # runtime like `capped`: declared they would restart the unit.
  reserved = {
    "nginx.service" = [ "MemoryLow=256M" ];
    "postgresql.service" = [ "MemoryLow=1G" ];
    # webtor reserves its own (modules/nixos/webtor, both variants).
  };

  # On the way of every voice request (the watch comes in through nginx,
  # Home Assistant is reached over yggdrasil): unit -> MiB never swapped out.
  waitedFor = {
    "nginx.service" = 512;
    "yggdrasil.service" = 96;
  };

  apply = pkgs.writeShellScript "memory-priorities" ''
    PATH=${lib.makeBinPath [ pkgs.systemd pkgs.coreutils pkgs.findutils ]}
    ${lib.concatMapStrings (u: ''
      if systemctl is-active -q ${u}; then
        systemctl set-property --runtime ${u} ManagedOOMPreference=avoid ${lib.escapeShellArgs essential.${u}} \
          || echo "memory-priorities: set-property ${u} failed" >&2
        ${lib.optionalString (!lib.elem u keepAdj) ''
          cg=$(systemctl show -p ControlGroup --value ${u})
          if [ -n "$cg" ] && [ -d "/sys/fs/cgroup$cg" ]; then
            find "/sys/fs/cgroup$cg" -name cgroup.procs -exec cat {} + 2>/dev/null |
              while read -r pid; do
                echo -300 > "/proc/$pid/oom_score_adj" 2>/dev/null || :
              done
          fi
        ''}
      fi
    '') units}
    ${lib.concatStrings (lib.mapAttrsToList (u: props: ''
      systemctl set-property --runtime ${u} ${lib.escapeShellArgs props} \
        || echo "memory-priorities: set-property ${u} failed" >&2
    '') (capped // reserved))}
    ${lib.concatStrings (lib.mapAttrsToList (u: mib: ''
      systemctl set-property --runtime ${u} MemoryMin=${toString mib}M MemorySwapMax=0 \
        || echo "memory-priorities: set-property ${u} failed" >&2
    '') waitedFor)}
    exit 0
  '';
in
{
  systemd.services.memory-priorities = {
    description = "Protect som's essential units from the OOM killers";
    # Again whenever one of them (re)starts: a new main process starts at 0.
    wantedBy = [ "multi-user.target" ] ++ units;
    after = units;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = apply;
      # multi-user.target waits for it at boot.
      TimeoutStartSec = 60;
    };
  };

  # One job or command of an agent on som itself. Above the default of 24G:
  # two of dave-hermes' commands needed 24.1 and 29.1 GiB and finished (30
  # days to 2027-01-01). It is there for a runaway only.
  services.hyperhermes.longJobs.memory.max = "32G";

  # The ZFS cache. Max: it had grown to ~19 GiB of the 64 GiB, more than any
  # slot. Min: agents' jobs (single processes of up to 25 GiB, two at once)
  # pushed it to 2 GiB. Measured over 97 min on 2026-12-29: below 3 GiB the
  # whole host read some 875 GB/h from disk, at 5-6 GiB 260 (few samples),
  # above that 90-200. It was below 6 GiB for 15 % of the time, 4.3 GiB
  # short at most: up to that much more goes to swap (27 GiB were free then).
  # The limits of the jobs (longJobs.memory) only end a runaway. A MemoryHigh is out for the
  # reason in the header, and it would leave containers and nix builds free
  # to do the same. In a VM at 1:16 (two runs each; the times don't carry
  # over) 24G made such jobs 1.4 times as slow, 16G 7-9 times, and at 31G
  # the cache still fell in one run.
  hyper.zfsArcMax = 14 * 1024 * 1024 * 1024;
  hyper.zfsArcMin = 6 * 1024 * 1024 * 1024;

  # alloy 0.5G + nginx/postgresql/webtor 2.25G + the gateways' 256M each
  # (~25 agents: 6.4G), rounded up.
  systemd.slices.system.sliceConfig.MemoryLow = "10G";
  # What must never be swapped out, because Dave waits for its answer: the
  # voice agent (residentMemory), voice-gateway, voice-sophon*, pebble-link
  # (MemoryMin= and MemorySwapMax=0 in their modules) and, at runtime, nginx
  # and yggdrasil (`waitedFor`). 2026-12-28: the idle voice agent was two
  # thirds in swap and an aircon request took 44 s. A unit's MemoryMin=
  # holds only up to the MemoryMin= of its slice, so that is their sum, plus
  # systemd-oomd's own 64M. Not covered: trusted mode (infra-space's agent).
  systemd.slices.system.sliceConfig.MemoryMin = "${
    toString (
      64
      + lib.foldl' (sum: mib: sum + mib) 0 (lib.attrValues waitedFor)
      + lib.foldl' (sum: s: sum + lib.toInt (lib.removeSuffix "M" s.serviceConfig.MemoryMin)) 0 (
        lib.filter (s: s.serviceConfig ? MemoryMin && !(s.serviceConfig ? Slice)) (
          lib.attrValues config.systemd.services
        )
      )
    )
  }M";
  services.hyperhermes.memoryLow = 256;

  # T2: oomd kills one browser server (a root-owned leaf unit) in this
  # slice under sustained pressure (default 60 % for 30 s) or when swap is
  # 90 % full, the biggest offender first.
  # Host-wide safety net: RAM and swap both nearly full.
  systemd.slices."-".sliceConfig.ManagedOOMSwap = "kill";
  systemd.slices.hermes-camofox.sliceConfig = {
    ManagedOOMMemoryPressure = "kill";
    ManagedOOMSwap = "kill";
  };
  systemd.services."container@geninf-space".serviceConfig.OOMScoreAdjust = 300;
  # T1 for infra-space's gateways, its heavy nix raises itself to T3;
  # T3 for builds (header). Declared, so a switch restarts both units:
  # nix-daemon's running builds survive (KillMode=process), infra-space
  # restarts.
  systemd.services."container@infra-space".serviceConfig.OOMScoreAdjust = -100;
  systemd.services.nix-daemon.serviceConfig.OOMScoreAdjust = 800;

  # fpv's own work (its CI, headless Chromiums, liftoff services) runs in
  # its user manager, not in the gateway's unit: cap it there so a
  # fan-out is OOM-killed inside fpv, not som-wide. Peak seen 2026-12-03:
  # 7.4-10 GB with up to 18 Chromiums at once; a guard, no MemoryHigh.
  systemd.slices."user-1120".sliceConfig = {
    MemoryMax = "12G";
    MemorySwapMax = "2G";
  };
  # fpv is paused (Dave, 2026-12-04): hyperhermes' agents.<name>.paused
  # (hyperhermes/modules/core/paused.nix). Resume: delete this and deploy.
  services.hyperhermes.agents.fpv.paused = true;

  # The slots (memoryMax/memorySwapMax of each go into
  # ./container-slots.nix once their budgets are settled). asof: its
  # essentials (T1) inherit -100; its batch jobs raise themselves (+500).
  # asof-agents: all T2 (+500). oomd's pressure kill watches each slot
  # (container-slots pressureKill, on with memoryMax): it kills the leaf
  # cgroup with the highest reclaim (pgscan) rate, which in a slot stalled
  # at a limit is the job pressing on it; a slot's init.scope or journald
  # (owned by the slot's uid, so no preference applies) reclaims little
  # and comes after it. oomd cannot see a guest's ManagedOOMPreference
  # (its cgroups are owned by the slot's uid): a guest keeps its essentials
  # out of the pick with MemoryLow= (reclaim, and so oomd's pgscan
  # ranking, skips protected memory) and its job slice's MemoryMax well
  # below the slot's memoryMax. No pressure kill on user.slice (root's ssh
  # session: a deploy); the -.slice swap kill reaches it only with RAM and
  # swap both full.
  services.container-slots.slots.asof = {
    oomScoreAdjust = -100;
    # Guard (2026-12-03, from 5 days of cgroup/journal peaks): essentials
    # peak ~15G, batch is capped inside (its job slice, 10G); past peak
    # 22.7G, ~25G real worst case.
    memoryMax = "28G";
    memorySwapMax = "10G";
  };
  services.container-slots.slots.asof-agents = {
    oomScoreAdjust = 500;
    # nmm's swarm: RAM p99 20.6G since 11-22; every peak above 24G was one
    # runaway process. nmm knows (kb/procedures/the-agents-container-has-a-
    # 24g-memory-limit-on-som.md) and sizes its inner limits below these.
    memoryMax = "24G";
    memorySwapMax = "4G";
  };
}
