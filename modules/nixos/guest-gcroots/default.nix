/*
  GC roots that containers register with this host's nix-daemon (imported
  by ../fast-nix-gc, so every machine has it; idle without containers).

  The problem: a container builds through this host's daemon, and the daemon
  registers its `nix build -o` links, `nix-store --add-root` links and
  profiles as indirect roots, gcroots/auto/<hash> -> the path as the guest
  names it (/home/infra/result). That path does not exist here, so every GC
  took the root for dangling, dropped it and deleted what it held.

  The fix: guest-gcroots.service looks each such path up in every
  container's tree on disk and keeps a root of its own for what the link
  names, /nix/var/nix/gcroots/guest-links/<container>/<hash> -> store path.
  So ordinary out-links and profiles just work, in every container. It runs
  when gcroots/auto changes (the path unit, and guest-gcroots-again.service
  for what came in at the end of a run) and before both GCs of
  ../fast-nix-gc, which don't start without it (../fast-nix-gc/guest-roots.sh);
  removing the link in the guest releases the path at the next run.

  Two steps, as the limits below need a walk through nix's database that can
  take many minutes on a busy disk: guest-gcroots.service only reads links
  and roots every new one at once, whatever its size;
  guest-gcroots-account.service, started after it, counts and lets go of what
  is over a limit. A GC waits for the second too, but only for
  `hyper.fastNixGc.countTimeout`, and not on a nearly full disk. So a new link can hold more than its
  container's share until it is counted: for as long as the counting fails
  or takes longer, or if someone in the container keeps making links anew,
  or under other names, while a GC waits (16 * `maxLinks` of them at most,
  and what they named before, below). Links of its own gcroots that are gone
  (4 * `maxLinks` at most) keep theirs uncounted until a run gets through.
  guest-gcroots.service may take as long as it gets on, and is stopped once
  it is stuck for `stallTimeout`. Each trigger starts both anew, so a lasting
  failure would never show as failed for long: guest-gcroots-failing@<unit>
  stays failed until <unit> succeeds again (alert: ../monitoring-alerts.nix,
  fleet-unit-failed).

  How long, and how much:
    - a link counts for `linkDays` from its registration, as on the host
      (../fast-nix-gc, --delete-older-than); registering it again (the same
      `nix build -o`) starts anew
    - a pin, a link in any directory called `gcroots` (~/gcroots/<name>),
      for `pinDays`
    - the active generation of a profile while the container runs, then
      `pinDays`
    - per container `maxLinks` links and `maxClosure` bytes, for all of them
      `maxTotalClosure`, counted beyond the running system and what other
      roots of this host hold anyway (`heldRoots`), and with what the GC
      keeps along (derivers): pins first, then profiles, then the newest
      links; pins and profiles take at most `pinShare` of each limit, so
      that old pins never leave new builds without room; the smallest user
      first, so that one container can't take the others' share
    - with less than `tightFree` free, plain links count for one day only
  `guest-gcroots list` on the host shows every link and why one is not kept,
  `guest-gcroots forget <container> <path>|--all` drops it until the guest
  registers it again. A container with a `statusFile` sees its own list.

  In doubt a link stays: a container's directory that is missing, empty or
  no longer the mount it was (its dataset not mounted) releases nothing
  (new links found there count all the same, beside what they named), nor
  does a container taken out of the configuration, until the days are over;
  a clock that jumps ages nothing that is known by more than a day; trouble with one
  container leaves the others' links alone, but fails the run; roots without a record (state.json
  lost) stay for another `linkDays`.

  Security: the guest writes everything in its tree, root there included,
  so host root takes nothing from it but the name of a store path
  (./guest-gcroots.py, read_link): openat2 resolves the path below the
  container's directory in one step, through no symlink, magic link or other
  mount; O_PATH opens no file; the link's text must match a store path, and
  once counted nix's database must have it (a root for a path that is not
  there holds nothing). The links here are ours, named by a hash. A guest can
  only root what is in the store already, once counted within its limits.
  One container can register a path that another one has: that keeps the
  other's own link, as one of its newest, within the other's limits, before
  its older plain links but never before its pins and profiles.

  Not covered: links below a symlinked directory (`refused` in the list), in
  a guest's /tmp, /etc, /run or
  another system directory (SYSTEM_DIRS; so not profiles below the guest's
  /nix/var), and a link to an old path made in the seconds between the
  run before a GC and that GC's own scan by a client that is gone by then (a
  connected one holds a temporary root). Nor new links that could not be
  read, or were not read yet, when guest-gcroots.service failed or was
  stopped and a GC on a nearly full disk went on without them: that GC drops
  their registrations. (Up to 50 per container that failed to be read, and
  the newest 100000 while the service runs on, are remembered.)

  A flood of registrations costs the container it comes from: every one is
  read, however many there are, 100000 held in memory at most, and each
  container has a bounded number of records: 8 * `maxLinks` while the links
  are read, and as many for its own gcroots' (below); half of each after a
  full run, besides own ones that are past their days or forgotten. Each
  has one root, or two while its directory may not be mounted. What a
  changed link named before stays rooted until the run is through: 8 *
  `maxLinks` such roots at most, also after several runs that were stopped.
  Its own newer links push out the older ones. For the others the run only
  takes longer, unless a GC on a nearly full disk does not wait for it
  (above).

  A container's own gcroots directory (per-container/<name> here) is its
  root's to write at any moment, so no check of it could hold: neither GC
  sees it (../fast-nix-gc/guest-roots.sh). Its links to store paths are
  copied like registered ones (kind `own`): until the sweep removes the link
  (`directDays`), `pinDays` at most, or as long as a process of the
  container names the path; `maxLinks` different paths (4 * `maxLinks`
  links, one for each path before a second one for any), their bytes in the
  pins' share, those in use first. Links there to anything else hold
  nothing. The same for a container that is not configured here.

  Every other root of this machine, and when the links in those
  directories are removed: ./sweep.nix.

  Why not something else: symlinks from the guests' paths to their trees
  here would have host root follow whatever a guest puts there, without a
  limit, and two containers' /home/agent collide. Binding each home at the
  same path on both sides does too. ../infra-space/gcroots.nix stays for
  the machines' systems (previous one, build closure).
*/
{
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.guestGcroots;
  gib = 1024 * 1024 * 1024;
  stateDir = "/var/lib/guest-gcroots";
  rootsDir = "/nix/var/nix/gcroots/guest-links";
  autoDir = "/nix/var/nix/gcroots/auto";
  # as nixpkgs' nixos-containers.nix names it
  containersDir = "/var/lib/${
    lib.optionalString (lib.versionAtLeast config.system.stateVersion "22.05") "nixos-"
  }containers";

  # "--bind=<host>[:<guest>[:<options>]]" -> { host, guest }
  flagBind =
    flag:
    let
      m = builtins.match "--bind=(/[^:]*)(:(/[^:]*)(:.*)?)?" flag;
      guest = lib.elemAt m 2;
    in
    lib.optional (m != null) {
      host = lib.elemAt m 0;
      guest = if guest == null then lib.elemAt m 0 else guest;
    };
  # Slots with scratch datasets get those binds at start, not in their config
  # (hyperhermes' container-slots-storage).
  slotStorage = config.services.container-slots.storage;
  slotScratch =
    name:
    let
      slot = config.services.container-slots.slots.${name} or null;
    in
    lib.optionals (options.services ? container-slots && slotStorage.enable && slot != null && slot.storage.enable) (
      map (guest: {
        host = "${slotStorage.scratchDir}/${name}/${lib.removePrefix "-" (lib.replaceStrings [ "/" ] [ "-" ] guest)}";
        inherit guest;
      }) (lib.unique (slotStorage.defaultScratchPaths ++ lib.attrNames slot.storage.scratchPaths))
    );
  mountsOf =
    name: c:
    [
      {
        guest = "/";
        host = "${containersDir}/${name}";
      }
    ]
    # /tmp here is everyone's; /dev and the store hold no links of a guest
    ++ lib.filter (m: !lib.any (p: lib.hasPrefix p "${m.host}/") [ "/tmp/" "/dev/" "/nix/" ]) (bindsOf name c);
  bindsOf =
    name: c:
    (
      lib.concatMap flagBind c.extraFlags
      ++ lib.mapAttrsToList (guest: b: {
        inherit guest;
        host = if b.hostPath != null then b.hostPath else guest;
      }) (lib.filterAttrs (_: b: !b.isReadOnly) c.bindMounts)
      ++ slotScratch name
    );

  configFile = pkgs.writeText "guest-gcroots.json" (
    builtins.toJSON {
      inherit autoDir rootsDir stateDir;
      ownDir = "/nix/var/nix/gcroots/per-container";
      inherit (cfg) linkDays pinDays heldRoots;
      stallSeconds = cfg.stallTimeout;
      pinShare = cfg.pinShare / 100.0;
      tightBytes = cfg.tightFree;
      # as the GCs read them (nix's defaults)
      keepDerivations = config.nix.settings.keep-derivations or true;
      keepOutputs = config.nix.settings.keep-outputs or false;
      default = {
        maxBytes = cfg.maxClosure;
        inherit (cfg) maxLinks;
      };
      maxTotalBytes = cfg.maxTotalClosure;
      containers = lib.mapAttrs (
        name: c:
        let
          own = cfg.containers.${name} or { };
        in
        {
          mounts = mountsOf name c;
          maxBytes = own.maxClosure or cfg.maxClosure;
          inherit (cfg) maxLinks;
          statusFile = own.statusFile or null;
        }
      ) config.containers;
    }
  );
  scripts = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./guest-gcroots.py
      ./sweep.py
    ];
  };
  tool = pkgs.writeShellApplication {
    name = "guest-gcroots";
    runtimeInputs = [
      config.nix.package
      pkgs.coreutils
    ];
    text = ''
      export GUEST_GCROOTS_CONFIG=${configFile}
      export GUEST_GCROOTS_SWEEP=${cfg.sweepConfig}
      case "''${1:-}" in
        all | plan | sweep | check) script=sweep.py ;;
        *) script=guest-gcroots.py ;;
      esac
      exec ${pkgs.python3}/bin/python3 -IB ${scripts}/$script "$@"
    '';
  };
  # as root, past the sandbox; a pattern, as one that matches nothing is no error
  works = unit: "-+${config.systemd.package}/bin/systemctl reset-failed guest-gcroots-failing@${unit}.servic[e]";
  sandbox = {
    Type = "oneshot";
    StateDirectory = "guest-gcroots";
    StateDirectoryMode = "0700";
    Nice = 10;
    CPUWeight = 20;
    # a guest registering roots in a loop keeps one core busy at most, per unit
    CPUQuota = "100%";
    MemoryMax = "1G";
    ProtectSystem = "strict";
    ReadWritePaths = [
      rootsDir
    ]
    ++ lib.unique (
      lib.concatMap (c: lib.optional (c.statusFile != null) "-${dirOf c.statusFile}") (lib.attrValues cfg.containers)
    );
    # (a container bound to a directory in there would need it off)
    ProtectHome = true;
    ProtectProc = "invisible";
    ProtectHostname = true;
    PrivateTmp = true;
    PrivateDevices = true;
    PrivateNetwork = true;
    RestrictAddressFamilies = [ "AF_UNIX" ];
    NoNewPrivileges = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    RestrictNamespaces = true;
    # no RestrictSUIDSGID: it blocks openat2 as a whole
    LockPersonality = true;
    SystemCallArchitectures = "native";
    SystemCallFilter = [ "@system-service" ];
  };
in
{
  imports = [ ./sweep.nix ];

  options.hyper.guestGcroots = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = config.containers != { };
      defaultText = lib.literalMD "whether this host has containers";
      description = "Honour the GC roots containers register with this host's nix-daemon.";
    };
    linkDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7;
      description = "Days a container's out-link counts from its registration.";
    };
    pinDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 90;
      description = "Days a link in a directory called `gcroots` counts from its registration.";
    };
    maxLinks = lib.mkOption {
      type = lib.types.ints.positive;
      default = 500;
      description = "Links kept per container; besides, as many different paths that links in its own gcroots name.";
    };
    maxClosure = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10 * gib;
      description = "Bytes (NAR size, beyond this host's system) one container's links may keep.";
    };
    maxTotalClosure = lib.mkOption {
      type = lib.types.ints.positive;
      default = 40 * gib;
      description = "Bytes all containers' links together may keep.";
    };
    pinShare = lib.mkOption {
      type = lib.types.ints.between 1 100;
      default = 75;
      description = "Percent of maxLinks, maxClosure and maxTotalClosure that pins and profiles may take; the rest is for plain links.";
    };
    heldRoots = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/nix/var/nix/gcroots/infra-space/*/current" ];
      description = "Globs of root-owned links to store paths that this host keeps for its own reasons, with their own bound: they count against no container.";
    };
    tightFree = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 0;
      description = "Bytes free in the store below which plain links count for one day only (../fast-nix-gc: half its `freeBelow`).";
    };
    stallTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Seconds without progress after which reading the containers' links counts as stuck and fails.";
    };
    containers = lib.mkOption {
      default = { };
      description = "Per container, where it differs from the above.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            maxClosure = lib.mkOption {
              type = lib.types.ints.positive;
              default = cfg.maxClosure;
              defaultText = lib.literalExpression "hyper.guestGcroots.maxClosure";
              description = "This container's share.";
            };
            statusFile = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Existing file (tmpfiles) in a directory only root writes, bound read-only into the container: its links as JSON.";
            };
          };
        }
      );
    };
  };

  config = lib.mkMerge [
  {
    hyper.guestGcroots = {
      inherit tool containersDir;
      # not what everyone shares
      containerDirs = lib.mapAttrs (
        name: c:
        lib.filter (d: !lib.elem d [ "/" "/tmp" "/dev" "/run" "/var" "/home" "/nix" "/nix/store" ]) (
          lib.unique (map (m: m.host) (mountsOf name c ++ bindsOf name c))
        )
      ) config.containers;
    };
  }
  # the last container gone: nothing would let go of its roots
  (lib.mkIf (!cfg.enable) { systemd.tmpfiles.rules = [ "R ${rootsDir} - - - -" ]; })
  (lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d ${rootsDir} 0755 root root -"
      "d ${autoDir} 0755 root root -"
    ];

    systemd.paths.guest-gcroots = {
      description = "A GC root was registered with the nix-daemon";
      wantedBy = [ "paths.target" ];
      after = [ "systemd-tmpfiles-setup.service" ];
      pathConfig = {
        PathChanged = autoDir;
        # a busy guest must not leave the unit failed
        TriggerLimitIntervalSec = 0;
      };
    };
    systemd.services.guest-gcroots = {
      description = "Keep what the containers' GC roots name";
      startLimitIntervalSec = 0;
      onSuccess = [
        "guest-gcroots-account.service"
        "guest-gcroots-again.service"
      ];
      # A start while -again is active would only join it: no look after this
      # run. (-again starts this one without waiting for it.)
      after = [ "guest-gcroots-again.service" ];
      # not -again: with a lasting failure that would loop
      onFailure = [
        # the other containers' new links
        "guest-gcroots-account.service"
        "guest-gcroots-failing@guest-gcroots.service"
      ];
      serviceConfig = sandbox // {
        ExecStart = "${lib.getExe tool} register";
        ExecStartPost = works "guest-gcroots";
        # extended by the tool for as long as it gets on
        NotifyAccess = "main";
        TimeoutStartSec = cfg.stallTimeout;
        # into the guests' 0700 directories, to read
        CapabilityBoundingSet = [ "CAP_DAC_READ_SEARCH" ];
      };
    };
    # The path unit sees no change while guest-gcroots.service is still
    # active: a link registered between its last look and its end would wait
    # for the next trigger.
    systemd.services.guest-gcroots-again = {
      description = "Read the containers' GC roots again if some came in at the end";
      startLimitIntervalSec = 0;
      serviceConfig = sandbox // {
        ExecCondition = "${lib.getExe tool} changed";
        # as root, past the sandbox
        ExecStart = "+${config.systemd.package}/bin/systemctl start --no-block guest-gcroots.service";
        CapabilityBoundingSet = "";
        # guest-gcroots.service waits for its end, and a GC on a nearly full
        # disk for both, 2 min in all
        TimeoutStartSec = 30;
      };
    };
    systemd.services.guest-gcroots-account = {
      description = "Hold the containers' GC roots to their limits";
      startLimitIntervalSec = 0;
      onFailure = [ "guest-gcroots-failing@guest-gcroots-account.service" ];
      serviceConfig = sandbox // {
        ExecStart = "${lib.getExe tool} account";
        ExecStartPost = works "guest-gcroots-account";
        # the GCs wait for countTimeout at most (../fast-nix-gc)
        TimeoutStartSec = "2h";
        CapabilityBoundingSet = "";
      };
    };
    systemd.services."guest-gcroots-failing@" = {
      description = "%i.service fails";
      startLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.coreutils}/bin/false";
      };
    };
  })
  ];
}
