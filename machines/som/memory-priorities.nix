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
       tool bash; not execute_code's python or MCP servers, which keep the
       gateway's -100; browsers in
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
       (the gateways' own -100 is ignored there); at +700 the infra
       gateway would be killed right after the evals.
    Caps (`capped` below, runtime too): infra-space and nix-daemon, the two
       uncapped units whose agents' evals/builds reach tens of GB, get
       MemoryHigh/Max/SwapMax, so their runaway dies in its own cgroup.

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
    - ManagedOOMPreference=avoid: a guard only; oomd monitors no cgroup
      above them (system.slice is not monitored, so oomd never kills there);
    - alloy also MemoryLow 512M and CPU/IO weight 1000,
      so its sends don't stall under pressure. system.slice gets a
      MemoryLow of its own: protection holds only as far as every
      ancestor has it.
  oomd acts only on hermes-camofox.slice below (ManagedOOMMemoryPressure /
  ManagedOOMSwap = kill); it never looks at system.slice or the slots.

  Verify: `systemctl show <u> -p ManagedOOMPreference -p MemoryLow`,
  `cat /proc/$(systemctl show <u> -p MainPID --value)/oom_score_adj`,
  `oomctl` (monitored cgroups).
*/
{ lib, pkgs, ... }:
let
  # Unit -> extra `systemctl set-property` properties.
  essential = {
    "alloy.service" = [
      # Peaks ~0.5G; a leak ends in alloy's own cgroup, not the host.
      "MemoryMax=2G"
      "MemoryLow=512M"
      "CPUWeight=1000"
      "IOWeight=1000"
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
  # Caps on the big uncapped consumers, so a runaway is throttled and
  # OOM-killed inside its own cgroup (the biggest process at the highest
  # oom_score_adj there) instead of thrashing the host. Set at runtime
  # like the rest (also on inactive units, so a later start picks them
  # up): declared in serviceConfig they would restart the unit at the
  # switch, killing every running agent session or build.
  #   infra-space: its agents' nix evals of som (6-12G each, eight at
  #     once) pushed it to ~60G (RAM + zram) and the host into a 30 min
  #     thrash on 2026-12-06; single gate scripts peak at 23G, its own
  #     services need < 5G. One big job fits; two or more at once are
  #     throttled (MemoryHigh), a pile-up is killed (MemoryMax).
  #   nix-daemon: builds peaked at 30.7G RAM + 19.4G swap in 5 days, the
  #     swap mostly pushed out by the host-wide thrash; that peak fits.
  # The caps are drop-ins in /run (kept across restarts of the unit, gone
  # at reboot, when the oneshot sets them again). They add up to more
  # than RAM with the slots' caps: they stop one unit from taking the
  # host; several busy units at once are what the thrash alert is for.
  # Applying a cap below a unit's current use OOM-kills inside it at once.
  # Both units run with OOMPolicy=continue: a kill inside stops nothing.
  capped = {
    "container@infra-space.service" = [
      "MemoryHigh=30G"
      "MemoryMax=34G"
      "MemorySwapMax=8G"
    ];
    "nix-daemon.service" = [
      "MemoryHigh=32G"
      "MemoryMax=36G"
      "MemorySwapMax=16G"
    ];
  };
  # Units whose processes keep their own oom_score_adj (see header).
  keepAdj = [
    "sshd.service"
    "nix-daemon.service"
  ];
  units = lib.attrNames essential;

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
    '') capped)}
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

  systemd.slices.system.sliceConfig.MemoryLow = "1G";

  # T2: oomd kills one browser server (a root-owned leaf unit) in this
  # slice under sustained pressure (default 60 % for 30 s) or when swap is
  # 90 % full, the biggest offender first.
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
  # fan-out is throttled and OOM-killed inside fpv, not som-wide. Peak
  # seen 2026-12-03: 7.4-10 GB with up to 18 Chromiums at once.
  systemd.slices."user-1120".sliceConfig = {
    MemoryHigh = "6G";
    MemoryMax = "8G";
    MemorySwapMax = "2G";
  };
  # fpv is paused (Dave, 2026-12-04): hyperhermes' agents.<name>.paused
  # (hyperhermes/modules/core/paused.nix). Resume: delete this and deploy.
  services.hyperhermes.agents.fpv.paused = true;

  # The slots (memoryMax/memoryHigh/memorySwapMax of each go into
  # ./container-slots.nix once their budgets are settled). asof: its
  # essentials (T1) inherit -100; its batch jobs raise themselves (+500).
  # asof-agents: all T2 (+500). No oomd kill on slots (agent-slots.slice,
  # machine.slice) or user.slice: oomd descends to leaf cgroups unless
  # memory.oom.group is set, so it would pick a slot's init.scope or
  # journald (owned by the slot's uid, so no preference applies) or root's
  # ssh session (a deploy). The kernel's per-process choice and the slots'
  # own limits handle those.
  services.container-slots.slots.asof = {
    oomScoreAdjust = -100;
    # Budgets (2026-12-03, from 5 days of cgroup/journal peaks): essentials
    # (asofd, trader-live, -sleeves, -runs-export) peak ~15G, batch is
    # capped inside (asof-jobs.slice); past peak 22.7G. ~25G real worst case.
    memoryHigh = "18G";
    memoryMax = "22G";
    memorySwapMax = "10G";
  };
  services.container-slots.slots.asof-agents = {
    oomScoreAdjust = 500;
    # nmm's swarm: RAM p99 20.6G since 11-22; every peak above 24G was one
    # runaway process. nmm knows (kb/procedures/the-agents-container-has-a-
    # 24g-memory-limit-on-som.md) and sizes its inner limits below these.
    memoryHigh = "20G";
    memoryMax = "24G";
    memorySwapMax = "4G";
  };
}
