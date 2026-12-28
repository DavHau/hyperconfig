/*
  GC roots on this host for systems built from the infra-space guest
  (a host module, imported by ./default.nix; the guest's client is
  `infra-space-gcroot`, ./guest.nix).

  Two kinds. Ordinary links the guest makes (`nix build -o`, `nix-store
  --add-root`, profiles) are honoured by ../guest-gcroots, for every
  container of this host, with a limit and an expiry; here only this
  guest's share and its view of them (`infra-space-gcroot list`, status
  file links.json next to the socket below). The machines' systems, which
  such links would keep for a week and without their build closure, get
  what follows: a cross build of cm-pi (~6 h from source) must outlast the
  week until its next bump, build-only paths included.

  How: a narrow root-owned interface. The guest connects to
  /run/infra-space-gcroots/socket (its directory bound into the guest
  read-only; the socket is 0660 root:infra-space-gcroot, a host group
  with the guest's infra gid and no members)
  and sends one line, `<machine> <drv>`. A socket-activated instance
  (Accept=yes) of infra-space-gcroot@.service, as root, accepts it only if
  <machine> is one of `gcRoots.machines` and <drv> is
  /nix/store/<hash>-nixos-system-<machine>-<version>.drv, a valid store path
  whose output is built. It roots, in /nix/var/nix/gcroots/infra-space/<machine>/:
    current    -> the system (its runtime closure)
    previous   -> the system rooted before it (rollback / the last good
                  one while a newer main is not deployed yet)
    closure/   one link per path of `nix-store -qR --include-outputs <drv>`
                  (the build closure: build-only toolchains, sources, .drvs),
                  only for `gcRoots.closureMachines` (cm-pi) and only for
                  `current`: the next cross build reuses the unchanged part.
  With a third word, `<machine> <drv> candidate`, neither `current` nor
  `previous` moves: that is for a system built but not on main yet (the
  nightly and weekly bumps, which review for hours after building; as plain
  links nine systems don't fit the guest's share). It roots, next to them:
    candidate/<system>  the system; the newest two per machine
    candidate/closure/  the build closure of the one linked last (closureMachines)
  each for `candidateDays` from its last request (tmpfiles, below), or until
  the same system becomes `current`.
  Re-rooting the same system keeps `previous`; a new one moves `current`
  to `previous` and drops the old `previous` (and the old closure). Each
  request takes nix's gc.lock shared (as nix does while adding temp roots),
  so no collection runs between the validity check and the links.

  Why this and not the alternatives: a host timer evaluating main itself
  would need a checkout, an eval of every machine (~6 GiB per full eval) and
  would root main before anything is built. Here the guest names a built
  derivation whose name looks like a known machine's system (the name is all
  that is checked): at most current+previous and two candidates per
  machine and one build closure (two with a candidate's), of whatever size
  it built. The worst it can do is replace a machine's roots, which `infra` (root on every fleet machine) could anyway.
  A flood of connections is bounded by MaxConnections (the socket's trigger
  limit is off, so it can't leave the socket failed). No global
  keep-outputs/keep-derivations: that would keep the build closure of every
  root on this host, tenants' included.

  Disk: per machine its runtime closure twice, with candidates four times
  for a few days (mostly shared with each other and this host's own
  system), plus cm-pi's build closure, ~64 GiB (14k paths, 2026-11;
  runtime 4.6 GiB), and a candidate's. A bump that moves the stdenv frees the old
  closure only once the new one is rooted, so ~2x during that build.

  Every link ends 90 days after its last request, and all of them together
  have a limit (../guest-gcroots/sweep.nix, `hostRoots` below); so do those
  of a machine dropped from `gcRoots.machines`.

  Superseded on som: /nix/var/nix/gcroots/infra-cm-pi and infra-cm-pi-new,
  hand-made roots of cm-pi's build closures (14k links each). Once
  /nix/var/nix/gcroots/infra-space/cm-pi/closure exists (the first
  Saturday bump after this deploy, or `infra-space-gcroot cm-pi <result>`
  by hand), root removes it: `rm -r /nix/var/nix/gcroots/infra-cm-pi{,-new}`;
  the next GC frees what the new closure no longer shares.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.infraSpace;
  rootsDir = "/nix/var/nix/gcroots/infra-space";
  socketDir = "/run/infra-space-gcroots";
  # the guest's infra group (./default.nix, uid); no host group has it
  guestGid = config.containers.infra-space.config.users.groups.infra.gid;
  # The guest's gid named on this host, for the socket's group: no
  # members, so no host user or service gets it (it already owns the
  # guest's home here, ./default.nix).
  socketGroup = "infra-space-gcroot";

  handler = pkgs.writeShellScript "infra-space-gcroot" ''
    set -euo pipefail
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.findutils
        pkgs.util-linux
        config.nix.package
      ]
    }
    # every nix query through the daemon (root is trusted there): this
    # unit's sandbox keeps the store and its database read-only
    export NIX_REMOTE=daemon
    umask 022
    refuse() {
      echo "refused: $*"
      echo "infra-space-gcroot: refused: $*" >&2
      exit 1
    }
    machines=" ${lib.concatStringsSep " " cfg.gcRoots.machines} "
    closureMachines=" ${lib.concatStringsSep " " cfg.gcRoots.closureMachines} "

    line=
    IFS= read -r -t 10 -n 600 line || [ -n "$line" ] || refuse "no request (expected: <machine> <drv>)"
    read -r machine drv slot rest <<<"$line" || true
    [ -z "''${rest:-}" ] && [ -n "''${drv:-}" ] && [[ ''${slot:-} == "" || $slot == candidate ]] ||
      refuse "expected: <machine> <drv> [candidate]"
    [[ $machine =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] && [[ $machines == *" $machine "* ]] ||
      refuse "unknown machine (known:$machines)"
    # the machine's own system: nixos-system-<machine>-<version>.drv, the
    # version starting with a digit (so cm's never passes for cm-pi's)
    hash='[0-9a-df-np-sv-z]{32}'
    [[ $drv =~ ^/nix/store/$hash-nixos-system-$machine-[0-9][0-9A-Za-z+._?=-]*\.drv$ ]] ||
      refuse "not a nixos system derivation of $machine: $drv"

    install -d -m 0755 ${rootsDir}
    nix-store --check-validity "$drv" 2>/dev/null || refuse "no such derivation in the store: $drv"
    out=$(nix-store -q --outputs "$drv") || refuse "cannot query the outputs of $drv"
    [[ $out != *$'\n'* && $out =~ ^/nix/store/$hash-nixos-system-$machine-[^/]*$ ]] || refuse "unexpected outputs of $drv"
    nix-store --check-validity "$out" 2>/dev/null || refuse "not built: $out"

    dir=${rootsDir}/$machine
    install -d -m 0755 "$dir"
    candidate=$dir/candidate/''${out##*/}
    if [ "''${slot:-}" = candidate ]; then
      # before any wait: a collection that holds the lock but has not read
      # the roots yet finds it (a build closure is linked only after it)
      install -d -m 0755 "$dir/candidate"
      # anew each time: its days count from the link's mtime; one left by a kill ends too
      ln -sfn "$out" "$dir/candidate/.new.$$"
      mv -T "$dir/candidate/.new.$$" "$candidate"
    fi
    # no collection until the links are in, then one request at a time
    exec 9</nix/var/nix/gc.lock
    flock -s -w 7200 9 || refuse "timed out waiting for a running garbage collection"
    exec 8>${rootsDir}/.lock
    flock -w 60 8 || refuse "timed out waiting for another request"
    # a candidate's link stays if this fails: it holds nothing that is gone
    nix-store --check-validity "$drv" && nix-store --check-validity "$out" ||
      refuse "collected meanwhile (or the store does not answer): $out"

    # DIR/closure: one link per path of the build closure, swapped in whole
    root_closure() {
      local tmp
      find "$1" -mindepth 1 -maxdepth 1 -name '.closure.*' -exec rm -rf {} +
      if [[ $closureMachines != *" $machine "* ]]; then
        rm -rf "$1/closure"
        return
      fi
      tmp=$(mktemp -d "$1/.closure.XXXXXX")
      nix-store -qR --include-outputs "$drv" | xargs -r ln -s -t "$tmp"
      chmod 0755 "$tmp"
      rm -rf "$1/closure"
      mv -T "$tmp" "$1/closure"
      msg="$msg, build closure $(find "$1/closure" -mindepth 1 -maxdepth 1 | wc -l) paths"
    }

    # by name: another request's .new.PID may be renamed while find looks
    if [ -d "$dir/candidate" ]; then
      find "$dir/candidate" -mindepth 1 -maxdepth 1 -name "*-nixos-system-*" -xtype l -delete
    fi
    if [ "''${slot:-}" = candidate ]; then
      # the newest two of those still in the store, and always this one
      find "$dir/candidate" -mindepth 1 -maxdepth 1 -name "*-nixos-system-*" -printf '%T@ %p\n' |
        sort -rn | tail -n +3 | cut -d' ' -f2- |
        while IFS= read -r l; do
          [ "$l" = "$candidate" ] || rm -f -- "$l"
        done
      msg="ok $machine: candidate $out"
      root_closure "$dir/candidate"
      echo "$msg"
      echo "infra-space-gcroot: $msg" >&2
      exit 0
    fi
    cur=$(readlink "$dir/current" || true)
    if [ -n "$cur" ] && [ "$cur" != "$out" ]; then
      ln -sfn "$cur" "$dir/.previous.new"
      mv -T "$dir/.previous.new" "$dir/previous"
    fi
    # the same one, too: its days start anew
    ln -sfn "$out" "$dir/.current.new"
    mv -T "$dir/.current.new" "$dir/current"
    msg="ok $machine: current $out, previous $(readlink "$dir/previous" || echo none)"
    root_closure "$dir"
    # no candidate any more; its closure is the one just made, if it is its
    if [ -L "$candidate" ]; then
      newest=$(find "$dir/candidate" -mindepth 1 -maxdepth 1 -name "*-nixos-system-*" -printf '%T@ %p\n' | sort -rn | head -n 1 | cut -d' ' -f2-)
      [ "$newest" != "$candidate" ] || rm -rf "$dir/candidate/closure"
      rm -f "$candidate"
    fi
    echo "$msg"
    echo "infra-space-gcroot: $msg" >&2
  '';
in
{
  imports = [ ../guest-gcroots ];

  options.hyper.infraSpace.gcRoots = {
    machines = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[a-z0-9][a-z0-9-]{0,62}");
      default = lib.remove "installer" (
        lib.attrNames (lib.filterAttrs (_: type: type == "directory") (builtins.readDir ../../../machines))
      );
      defaultText = lib.literalMD "every directory in machines/ but `installer` (its images are what gets used, never its system)";
      description = "Machines whose systems the guest may root on this host (./gcroots.nix).";
    };
    closureMachines = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "cm-pi" ];
      description = "Machines whose current system keeps its whole build closure (`nix-store -qR --include-outputs`), build-only paths included: the slow cross builds.";
    };
    candidateDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3;
      description = "Days a built but not yet merged system (`infra-space-gcroot candidate`) stays rooted.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.all (m: lib.elem m cfg.gcRoots.machines) cfg.gcRoots.closureMachines;
        message = "hyper.infraSpace.gcRoots.closureMachines must be in gcRoots.machines";
      }
      {
        assertion =
          config.users.groups.${socketGroup}.members == [ ]
          && lib.all (u: u.group != socketGroup && !(lib.elem socketGroup u.extraGroups)) (
            lib.attrValues config.users.users
          );
        message = "users.groups.${socketGroup}: no host user (nor a unit's Group=/SupplementaryGroups=) may be in it (it is the infra-space guest's gid)";
      }
    ];

    # the guest's ordinary links (../guest-gcroots): firmware and Android
    # toolchains, more than another container needs, and main's flake
    # inputs of a week (./flake-inputs.nix, about 6 GiB)
    hyper.guestGcroots.containers.infra-space = {
      maxClosure = 32 * 1024 * 1024 * 1024;
      statusFile = "${socketDir}/links.json";
    };
    # som, 2026-12: 110 GiB, two thirds of it cm-pi's build closure, which
    # is there twice while a new one is a candidate
    hyper.guestGcroots.hostRoots.infra-space-machines = {
      paths = [ "infra-space/*" ];
      last = [
        "infra-space/*/current"
        "infra-space/*/previous"
        "infra-space/*/candidate/*-nixos-system-*"
      ];
      maxClosure = 200 * 1024 * 1024 * 1024;
    };
    # what is rooted here costs its share nothing: a bump's result-<m> links
    hyper.guestGcroots.heldRoots = [
      "${rootsDir}/*/current"
      "${rootsDir}/*/previous"
      "${rootsDir}/*/candidate/*-nixos-system-*"
    ];

    systemd.tmpfiles.rules = [
      "d ${rootsDir} 0755 root root -"
      # by mtime alone: every GC reads the links
      "e ${rootsDir}/*/candidate - - - m:${toString cfg.gcRoots.candidateDays}d"
      "d ${socketDir} 0755 root root -"
      "f ${socketDir}/links.json 0640 root ${socketGroup} -"
      # the handler's lock against a collection (nix creates it on first
      # use; the handler's sandbox cannot)
      "f /nix/var/nix/gc.lock 0600 root root -"
    ];

    users.groups.${socketGroup}.gid = guestGid;

    systemd.sockets.infra-space-gcroot = {
      description = "GC roots for the infra-space guest's builds";
      wantedBy = [ "sockets.target" ];
      after = [ "systemd-tmpfiles-setup.service" ];
      listenStreams = [ "${socketDir}/socket" ];
      socketConfig = {
        Accept = true;
        # connecting takes write access: root and the guest's infra only
        # (the group below; systemd resolves SocketGroup by name)
        SocketUser = "root";
        SocketGroup = socketGroup;
        SocketMode = "0660";
        MaxConnections = 4;
        # a flooding guest would trip systemd's trigger limit and leave the
        # socket failed; with the limit off, MaxConnections is the bound
        TriggerLimitIntervalSec = 0;
      };
    };
    systemd.services."infra-space-gcroot@" = {
      description = "Root an infra-space guest's build";
      serviceConfig = {
        ExecStart = handler;
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        # a collection may hold gc.lock for an hour (the wait above)
        RuntimeMaxSec = "3h";
        ProtectSystem = "strict";
        ReadWritePaths = [ rootsDir ];
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        SystemCallFilter = [ "@system-service" ];
      };
    };

    # the guest's end of it
    # idmapped where the guest has its own user namespace
    # (../spaces/host.nix): the socket's host gid is the guest's infra
    # group there
    containers.infra-space.extraFlags = [
      "--bind-ro=${socketDir}:${socketDir}${
        lib.optionalString (config.containers.infra-space.privateUsers != "no") ":idmap"
      }"
    ];
    systemd.services."container@infra-space" = {
      wants = [ "infra-space-gcroot.socket" ];
      after = [ "infra-space-gcroot.socket" ];
    };
  };
}
