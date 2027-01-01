/*
  The system inside the infra-space container (./default.nix sets the
  options below from the host side). One user, `infra`, with fleet root
  through the shared infra-space key; hermes and afk plug in through the
  host's hyper.infraSpace.guestModules.

  Not hyperhermes' nixosModules.slot: it expects the slots host (keys and
  host key bind-mounted under /var/lib/container-slot), which this host is
  not. Plain sshd instead, key-only, `infra` only.

  Secrets: every credential the host passes (hyper.infraSpace.credentials)
  is a system credential here, for guest units to take with
  LoadCredential=<name>; infra-space-secrets.service also installs each at
  /run/infra-space/secrets/<name>, owner infra, 0400, for the interactive
  user and the tools it runs (ssh, git, clan). /run is the guest's
  own tmpfs: nothing secret sits on a path bound from the host.

  TPM: /dev/tpmrm0 is the host's, which grants `infra` (only) access on
  it (./default.nix). infra's age identity, sealed to it, lives at
  ~/.config/age/identities: made here once per member, never copied out.
  It decrypts the clan vars (their recipients: ./age-recipients.nix).

  Clan vars store: clan's external age store, the git checkout
  ~/clan-secrets of DavHau/hyperconfig-secrets, into which clan commits
  every var it writes. Only the `clan` wrapper (below) points clan at it
  (CLAN_AGE_STORE_DIR, set nowhere else, so a raw clan-cli fails for want
  of it instead of running on a store out of sync). The wrapper is on
  PATH and at /etc/infra-space/clan, which hyperconfig's own clan (the
  devshell's, first on PATH where direnv loads its .envrc, and the flake
  apps': ../../../tools/clan-system) execs whenever it exists: plain
  `clan` in ~/hyperconfig is the wrapper too, on every member. Both
  instances and Dave write to it, so it is kept in sync with GitHub's
  main by clan-secrets-sync: `pull` rebases local commits onto it, `push`
  pushes them, never forced. Run by the wrapper (pull before, push after
  the real clan, holding the sync's lock throughout) and by
  infra-space-secrets-push on every commit and every 5 minutes, so
  commits made otherwise go up too; a run fired while the wrapper holds
  the lock (clan's own commits) does nothing: the wrapper's push takes
  them up. A conflict (one var written on both sides) is never resolved
  here: the rebase is aborted, the run fails and the push unit stays
  failed, which makes the wrapper refuse until infra resolves it by hand
  (./hermes-skill/SKILL.md, "Secrets store conflict"). Reads that never
  write the store (`--help`, `vars list|get|check`, `select`, `show`,
  `machines list`) skip the lock and the sync and read the checkout as
  it is: usually <= 5 minutes behind GitHub (the push unit's pull),
  longer while a wrapped run holds the lock or the push unit is failed.
  For a fresh read (a var just generated on the other instance, or one
  whose absence makes a script write it) run `clan-secrets-sync pull`
  first. Otherwise a `clan vars list` waited for a running `clan
  machines update` to finish (minutes) plus ~6 s of GitHub round trips.

  Inbound: the firewall admits the host's veth addresses (hostAddress,
  hostAddress6), on every port, and nothing else; sshd opens no port of
  its own. The host's ssh proxy and services the host fronts (som's nginx)
  connect from there; a LAN peer routing to the guest through the host
  is refused here as well as on the host (./default.nix).
*/
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.infraSpace;
  secretsDir = "/run/infra-space/secrets";
  # bound from the host (./gcroots.nix)
  gcrootSocket = "/run/infra-space-gcroots/socket";
  home = "/home/infra";
  # Commits from each instance say which one made them.
  identity = {
    name = "infra-space (${cfg.member})";
    email = "infra-space@${cfg.member}.d";
  };
  # The checkouts each instance works in: hyperconfig, and the clan vars'
  # encrypted store, reached through its own deploy key (the ssh alias
  # below).
  secretsHost = "github-secrets";
  checkouts = {
    hyperconfig = {
      repo = "git@github.com:DavHau/hyperconfig.git";
      dir = "hyperconfig";
    };
    secrets = {
      repo = "${secretsHost}:DavHau/hyperconfig-secrets.git";
      dir = "clan-secrets";
    };
  };
  secretsStore = "${home}/${checkouts.secrets.dir}";
  # The `nix` everyone here runs (PATH, clan's, the bump's): at most
  # nixSlots heavy runs at once (./nix-slots.nix says why). The slots live
  # in the guest's own /run, so the limit covers this guest (the infra
  # agent, its subagents and jobs: som's heavy evaluators). One is always
  # left for deploys, so agents' own runs get nixSlots - 1.
  nixSlots = 3;
  # What all of infra's jobs may use together: agent-run's, the agents'
  # commands and execute_code run below its user manager. The gateway and
  # the dashboard (system.slice) have the rest of the container's memory, so
  # jobs that run out of it end each other, not those two. (Together they
  # stayed under 2 GiB since execute_code left their cgroups.) Exceptions,
  # in the dashboard's own unit: its chats' pty commands, and MCP servers.
  jobsGiB = if cfg.memoryLimitGiB > 8 then cfg.memoryLimitGiB - 4 else cfg.memoryLimitGiB;
  jobsSlice = "user-${toString config.space.uid}";
  slotNix = import ./nix-slots.nix {
    inherit pkgs;
    nix = config.nix.package;
    slots = nixSlots;
    limitGiB = jobsGiB;
    memStat = "/sys/fs/cgroup/user.slice/${jobsSlice}.slice/memory.stat";
  };
  pushUnit = "infra-space-secrets-push.service";
  runbook = ''the infra-space skill (modules/nixos/infra-space/hermes-skill/SKILL.md), section "Secrets store conflict"'';

  # The clan vars store's sync with GitHub (see the header); one run at a
  # time (the wrapper, the push unit and infra by hand run it). The
  # wrapper and the push unit hold the lock across both their runs and
  # tell them so (CLAN_SECRETS_SYNC_LOCKED=1).
  secretsSync = import ./clan-secrets-sync.nix {
    inherit pkgs lib runbook;
    store = secretsStore;
  };

  # The `clan` on PATH: the real one between a pull and a push of the
  # store, so every clan run starts from GitHub's vars and leaves its own
  # there. Fails loudly instead of running on a store out of sync.
  # With buildOnHost (som), `clan machines update` builds here, which is
  # the host's nix-daemon, and uploads the closures to the targets: the
  # wrapper adds `--build-host localhost` unless the caller names one.
  clanWrapper = pkgs.writeShellApplication {
    name = "clan";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      ${lib.optionalString cfg.buildOnHost ''
        # clan's top-level parser takes no options: the subcommand is
        # always $1 $2 (with their aliases m, u).
        case "''${1:-} ''${2:-}" in
          "machines update" | "machines u" | "m update" | "m u")
            named=0
            for arg in "''${@:3}"; do
              case "$arg" in
                --build-host | --build-host=*) named=1 ;;
              esac
            done
            # right after the subcommand, so a `--` later stays last
            [ "$named" = 1 ] || set -- "$1" "$2" --build-host localhost "''${@:3}"
            ;;
        esac
      ''}
      export CLAN_AGE_STORE_DIR=${secretsStore}
      store=$CLAN_AGE_STORE_DIR
      # Read-only runs (header): no lock, no pull, no push. -h/--help only
      # prints help (or is a `clan ssh -c` remote argument, which never
      # touches the store); the rest never writes the store.
      ro=0
      case "''${1:-} ''${2:-}" in
        " " | "vars list" | "vars get" | "vars check" | "va list" | "va get" | "va check" \
          | "machines list" | "m list" | "select "* | "se "* | "show "*)
          ro=1
          ;;
      esac
      for arg in "$@"; do
        case "$arg" in
          --) break ;;
          -h | --help) ro=1 ;;
        esac
      done
      if [ "$ro" = 1 ]; then
        if ${config.systemd.package}/bin/systemctl is-failed --quiet ${pushUnit}; then
          echo "clan: warning: ${pushUnit} failed, the secrets store may be out of sync with GitHub" >&2
        fi
        exec ${cfg.clanPackage}/bin/clan "$@"
      fi
      # The sync's lock for the whole run (pull, clan, push), waited for:
      # the push unit, fired by clan's commits, skips instead of running
      # under clan (secretsPush below). No checkout: the pull below says so.
      if git_dir=$(${pkgs.git}/bin/git -C "$store" rev-parse --absolute-git-dir 2>/dev/null); then
        exec 9>"$git_dir/clan-secrets-sync.lock"
        ${pkgs.util-linux}/bin/flock -n 9 || {
          echo "clan: waiting for another clan run's lock on the secrets store" >&2
          ${pkgs.util-linux}/bin/flock 9
        }
        export CLAN_SECRETS_SYNC_LOCKED=1
        # every deploy's and repair's clan waits for this lock, so whoever
        # has it waits in no line but its own (./nix-slots.sh)
        export NIX_SLOT_LOCK=$$
      fi
      if ${config.systemd.package}/bin/systemctl is-failed --quiet ${pushUnit}; then
        {
          echo "clan: ${pushUnit} failed: the secrets store may be out of sync with GitHub. Refusing to run."
          echo "See journalctl -u ${pushUnit}; once its cause is fixed, systemctl start ${pushUnit}."
          echo ${lib.escapeShellArg "If it lists conflicting files, follow ${runbook}."}
        } >&2
        exit 1
      fi
      if ! ${lib.getExe secretsSync} pull; then
        echo "clan: refusing to run on a secrets store out of sync with GitHub" >&2
        exit 1
      fi
      rc=0
      # neither the lock nor the variable for clan and what it starts
      ${pkgs.coreutils}/bin/env -u CLAN_SECRETS_SYNC_LOCKED ${cfg.clanPackage}/bin/clan "$@" 9>&- || rc=$?
      if ! ${lib.getExe secretsSync} push; then
        echo "clan: pushing the secrets store failed; its new commits are only in $CLAN_AGE_STORE_DIR" >&2
        [ "$rc" != 0 ] || rc=1
      fi
      exit "$rc"
    '';
  };

  # infra-space-secrets-push's run: pull, then push, under one try of the
  # lock. Never waits for it: the holder is a wrapped clan run, which can
  # outlast the unit's start timeout (`clan machines update`), and a unit
  # killed waiting would stay failed and block the wrapper. The wrapper's
  # push covers the commits that fired this run, so skipping is a success.
  secretsPush = pkgs.writeShellApplication {
    name = "infra-space-secrets-push";
    runtimeInputs = [
      pkgs.git
      pkgs.util-linux
    ];
    text = ''
      cd ${secretsStore}
      exec 9>"$(git rev-parse --git-dir)/clan-secrets-sync.lock"
      if ! flock -n 9; then
        echo "a clan run holds the secrets store; its own push takes these commits up"
        exit 0
      fi
      export CLAN_SECRETS_SYNC_LOCKED=1
      # in order, the push only after a successful pull
      ${lib.getExe secretsSync} pull
      ${lib.getExe secretsSync} push
    '';
  };

  # The host's GC roots for this guest's builds (./gcroots.nix). A machine:
  # sends `<machine> <drv>` to the host's root-owned socket, prints its
  # answer, fails unless it rooted. pin/unpin/list: the guest's own links,
  # which the host honours by itself (../guest-gcroots); `pin` makes one
  # that lasts and waits until the host has it.
  gcroot = pkgs.writeShellApplication {
    name = "infra-space-gcroot";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.socat
      slotNix
    ];
    text = ''
      usage() {
        echo "usage: infra-space-gcroot <machine> [<drv> | <built system or result link>]" >&2
        echo "  without a path: the toplevel of .#nixosConfigurations.<machine> of the flake here" >&2
        echo "       infra-space-gcroot candidate <machine> [<same>]            built, not on main yet: a few days, current and previous stay" >&2
        echo "       infra-space-gcroot pin <name> <store path | result link>   keep it for 90 days (again: anew)" >&2
        echo "       infra-space-gcroot unpin <name>" >&2
        echo "       infra-space-gcroot list                                    what the host keeps of our links" >&2
        exit 2
      }
      links=$(dirname ${gcrootSocket})/links.json
      pins=${home}/gcroots
      pin_name() {
        [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || { echo "infra-space-gcroot: not a pin name: $1" >&2; exit 2; }
      }
      slot=
      case "''${1:-}" in
        candidate)
          slot=" candidate"
          shift
          ;;
        pin)
          [ $# = 3 ] || usage
          pin_name "$2"
          store=$(readlink -f -- "$3")
          store=$(cut -d/ -f1-4 <<<"$store")
          mkdir -p "$pins"
          since=$(date +%s)
          nix-store --realise "$store" --add-root "$pins/$2" >/dev/null
          end=$((SECONDS + 240))
          status=
          while [ $SECONDS -lt $end ]; do
            # registered before `since` = the host has not seen this one yet
            status=$(jq -r --arg p "$pins/$2" --arg s "$store" --argjson t "$since" \
              '.[] | select(.path == $p and .store == $s and .registered >= $t - 2) | .status' "$links" 2>/dev/null) || status=
            # rooted at once, but the host's limits may still say no
            [ -z "$status" ] || [ "$status" = "kept, not counted yet" ] || break
            sleep 0.5
          done
          echo "$pins/$2 -> $store: ''${status:-the host has not taken it up within 4 min}"
          # the latter: rooted, but this host is slow to count what it holds
          [ "$status" = kept ] || [ "$status" = "kept, not counted yet" ]
          exit
          ;;
        unpin)
          [ $# = 2 ] || usage
          pin_name "$2"
          [ -L "$pins/$2" ] || { echo "infra-space-gcroot: no pin $2" >&2; exit 1; }
          rm "$pins/$2"
          echo "released $2 (the host drops it before its next GC)"
          exit
          ;;
        list)
          [ $# = 1 ] || usage
          jq -r '.[] | [.kind, .status, (if .daysLeft then "\(.daysLeft | floor) d left" else "while active" end),
            "\((.bytes // 0) / 1048576 | floor) MiB", "\(.path) -> \(.store)"] | @tsv' "$links"
          exit
          ;;
      esac
      [ $# = 1 ] || [ $# = 2 ] || usage
      machine=$1
      if [ $# = 1 ]; then
        drv=$(nix eval --raw ".#nixosConfigurations.$machine.config.system.build.toplevel.drvPath")
      else
        path=$(readlink -f -- "$2")
        case "$path" in
          *.drv) drv=$path ;;
          *) drv=$(nix-store -q --deriver "$path") ;;
        esac
      fi
      socket=${gcrootSocket}
      [ -S "$socket" ] || { echo "infra-space-gcroot: no $socket: this host keeps no roots for the guest" >&2; exit 1; }
      # the host waits out a running collection (up to 2 h)
      reply=$(printf '%s %s%s\n' "$machine" "$drv" "$slot" | socat -t 7300 -T 7300 - "UNIX-CONNECT:$socket")
      echo "$reply"
      case "$reply" in
        "ok "*) exit 0 ;;
      esac
      exit 1
    '';
  };

  githubHostKeys = import ../../github-host-keys.nix;

  # Into a temporary directory first, so a failed clone leaves nothing
  # that would stop the next attempt (the timer below, every 15 min).
  clone =
    { repo, dir }:
    pkgs.writeShellScript "infra-space-clone-${dir}" ''
      set -eu
      tmp=$(mktemp -d ${home}/.${dir}-clone.XXXXXX)
      trap 'rm -rf "$tmp"' EXIT
      # An empty remote (no commits yet: the secrets repo before its first
      # push) has no main to check out; it is cloned as it is, on an unborn
      # main the first push creates.
      if ! git clone --quiet --branch main ${repo} "$tmp/${dir}"; then
        if [ -n "$(git ls-remote --heads ${repo})" ] || ! git clone --quiet ${repo} "$tmp/${dir}"; then
          echo "cloning ${repo} failed (deploy key not registered, or no network?); trying again in 15 min" >&2
          exit 0
        fi
        git -C "$tmp/${dir}" symbolic-ref HEAD refs/heads/main
      fi
      (cd "$tmp/${dir}" && jj git init --colocate)
      mv "$tmp/${dir}" ${home}/${dir}
    '';

  # Absent until the clone succeeds: it is retried at boot and every 15
  # minutes until the checkout exists (then the condition skips it).
  cloneService = checkout: {
    description = "Clone ${checkout.dir} for infra";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    requires = [ "infra-space-secrets.service" ];
    after = [
      "network-online.target"
      "infra-space-secrets.service"
    ];
    unitConfig.ConditionPathExists = "!${home}/${checkout.dir}";
    path = [
      pkgs.git
      pkgs.jujutsu
      pkgs.openssh
      pkgs.coreutils
    ];
    environment = {
      GIT_SSH_COMMAND = "ssh -o BatchMode=yes";
      JJ_USER = identity.name;
      JJ_EMAIL = identity.email;
    };
    serviceConfig = {
      Type = "oneshot";
      User = "infra";
      Group = "infra";
      WorkingDirectory = home;
      ExecStart = clone checkout;
    };
  };
  cloneTimer = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15min";
      OnUnitInactiveSec = "15min";
    };
  };
in
{
  # The base every space shares, afk, herdr and the other members as
  # `ssh infra-space-<member>`: ../spaces/instance.nix (resolver, inbound
  # rule, the user `infra`, the credentials, sshd, git/jj/nix, Dave's
  # shell for the launcher sessions).
  imports = [
    # off unless the dashboard is published (./dashboard.nix)
    ./secret-prompt
    ./prompt-page
    ./root-only-ports.nix
  ];

  options.infraSpace = {
    member = lib.mkOption {
      type = lib.types.str;
      description = "The host's name among the members.";
    };
    members = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      description = "Every member: { address, sshPort, hostKey } (the host's hyper.infraSpace.members).";
    };
    fleetCertAuthority = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      description = "{ publicKey, hostNames } of the CA certifying the fleet's host keys.";
    };
    buildOnHost = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Make the `clan` wrapper pass `--build-host localhost` to every `clan machines update` that names no build host (the host's hyper.infraSpace.buildOnHost).";
    };
    clanPackage = lib.mkOption {
      type = lib.types.package;
      # clan puts its own nix first on its PATH: make that the slotted one.
      # age-plugin-tpm (secrets.age.plugins) bundled too: clan-cli resolves
      # a plugin it does not bundle from its own nixpkgs by name.
      default = inputs.clan-core.packages.${pkgs.stdenv.hostPlatform.system}.clan-cli.override {
        nix = slotNix;
        includedRuntimeDeps = [
          "age"
          "git"
          "nix"
          "age-plugin-tpm"
        ];
      };
      defaultText = lib.literalExpression "inputs.clan-core.packages.\${system}.clan-cli.override { nix = config.infraSpace.slotNix; includedRuntimeDeps = [ \"age\" \"git\" \"nix\" \"age-plugin-tpm\" ]; }";
      description = "The real clan-cli the `clan` wrapper runs (a stub in ./test.nix).";
    };
    memoryLimitGiB = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 0;
      description = "This container's memory limit on its host, in GiB (the host's hyper.infraSpace.memoryLimitGiB); 0: none.";
    };
    jobsMemory = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = if cfg.memoryLimitGiB > 0 then "${toString jobsGiB}G" else null;
      defaultText = lib.literalMD "4 GiB less than `memoryLimitGiB`, null without one";
      description = "MemoryMax= of all of infra's jobs together (its user slice); null: none. The nix line (./nix-slots.sh) goes by `memoryLimitGiB`.";
    };
    slotNix = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = slotNix;
      defaultText = lib.literalMD "./nix-slots.nix over config.nix.package";
      description = "The `nix` on PATH and in clan: heavy runs (eval, build, flake check/show) wait in line in /run/nix-places; with `nix-slot`, one place for several commands.";
    };
    clanWrapper = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = clanWrapper;
      defaultText = lib.literalMD "the `clan` wrapper of ./guest.nix";
      description = "The `clan` on PATH: the real one between a pull and a push of the secrets store.";
    };
    secretsSync = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = secretsSync;
      defaultText = lib.literalMD "clan-secrets-sync of ./guest.nix";
      description = "clan-secrets-sync: `pull` brings the secrets store level with GitHub (what a fresh read needs).";
    };
  };

  config = {
    space.gitIdentity = identity;

    # Fleet host keys through the CA the hosts' certificates come from,
    # GitHub by its published keys, the members' guests by their pinned
    # keys (../spaces/instance.nix): no prompt anywhere.
    programs.ssh.knownHosts = {
      fleet-ca = {
        certAuthority = true;
        inherit (cfg.fleetCertAuthority) hostNames publicKey;
      };
      inherit (import ../spaces/forge-host-keys.nix) git-geninf-io;
    }
    // lib.listToAttrs (
      lib.imap0 (
        i: key:
        lib.nameValuePair "github-${toString i}" {
          hostNames = [ "github.com" ];
          publicKey = key;
        }
      ) githubHostKeys
    );

    programs.ssh.extraConfig = ''
      Host github.com
        User git
        IdentityFile ${secretsDir}/github
        IdentitiesOnly yes

      # The secrets repo's own deploy key, against the same pinned keys.
      Host ${secretsHost}
        HostName github.com
        User git
        HostKeyAlias github.com
        IdentityFile ${secretsDir}/secrets-github
        IdentitiesOnly yes

      # agave's private repositories (its source, PRs and the inputs only
      # its own checks use), with the shared read-only key (./default.nix,
      # agave-geninf-ro). hyperconfig's input `agave` is the public mirror.
      Host git.geninf.io
        User gitea
        IdentityFile ${secretsDir}/agave-geninf-ro
        IdentitiesOnly yes

      Host ${lib.concatStringsSep " " cfg.fleetCertAuthority.hostNames}
        User root
        IdentityFile ${secretsDir}/ssh
        IdentitiesOnly yes
    '';

    # hyperconfig's devshell clan hands over to this path (header)
    environment.etc."infra-space/clan".source = lib.getExe clanWrapper;
    systemd.slices.${jobsSlice} = lib.mkIf (cfg.jobsMemory != null) {
      sliceConfig = {
        MemoryMax = cfg.jobsMemory;
        # of the container's 8 (som's memory-priorities.nix)
        MemorySwapMax = "7G";
      };
    };

    environment.systemPackages = [
      clanWrapper
      secretsSync
      gcroot
      # evals and checks on vit, here only when that is down or full
      (import ../remote-checks/package.nix {
        inherit pkgs;
        host = "vit.d";
      }).client
      # before guest-base's plain nix (same files otherwise)
      (lib.hiPrio slotNix)
    ];
    # The lines of ./nix-slots.sh (a ticket file per run), and the tickets
    # of the repairs, which wait for nobody.
    systemd.tmpfiles.rules = [
      "d ${slotNix.slotDir} 0755 root root -"
      "d ${slotNix.slotDir}/agents 1777 root root -"
      "d ${slotNix.slotDir}/deploys 1777 root root -"
      "d ${slotNix.slotDir}/repairs 1777 root root -"
      "d ${slotNix.slotDir}/locks 1777 root root -"
    ];

    # The checkouts each instance works in (cloneService above).
    systemd.services.infra-space-clone = cloneService checkouts.hyperconfig;
    systemd.timers.infra-space-clone = cloneTimer;
    systemd.services.infra-space-clone-secrets = cloneService checkouts.secrets;
    systemd.timers.infra-space-clone-secrets = cloneTimer;

    # The store's safety net (the header): every commit, however made, and
    # every 5 minutes. A failed run stays failed, and so blocks the `clan`
    # wrapper, until a later one succeeds; infra may start it itself (the
    # polkit rule below), as the conflict runbook in ./hermes-skill/SKILL.md
    # does. Skipped until the checkout exists.
    systemd.services.infra-space-secrets-push = {
      description = "Sync infra's clan secrets store with GitHub";
      wants = [ "network-online.target" ];
      requires = [ "infra-space-secrets.service" ];
      after = [
        "network-online.target"
        "infra-space-secrets.service"
      ];
      unitConfig = {
        ConditionPathExists = "${secretsStore}/.git";
        # A start per commit, and clan commits in bursts (one per
        # re-encrypted file in `clan vars fix`): systemd's default limit
        # (5 in 10 s) would fail it, blocking the wrapper, and the path
        # unit with it, which would stop watching.
        StartLimitIntervalSec = 0;
      };
      serviceConfig = {
        Type = "oneshot";
        User = "infra";
        Group = "infra";
        ExecStart = lib.getExe secretsPush;
        # a hung connection would keep it active and the triggers idle
        TimeoutStartSec = "5min";
      };
    };
    # HEAD's reflog: appended to by every commit, rebase and reset on it.
    # No trigger limit (200 in 2 s by default, then failed and no longer
    # watching): a rebase of many local commits writes it that fast.
    systemd.paths.infra-space-secrets-push = {
      wantedBy = [ "paths.target" ];
      pathConfig = {
        PathChanged = "${secretsStore}/.git/logs/HEAD";
        TriggerLimitIntervalSec = 0;
      };
    };
    systemd.timers.infra-space-secrets-push = {
      wantedBy = [ "timers.target" ];
      timerConfig.OnCalendar = "*:0/5";
    };
    security.polkit.enable = true;
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.freedesktop.systemd1.manage-units" &&
            action.lookup("unit") == "${pushUnit}" &&
            action.lookup("verb") == "start" &&
            subject.user == "infra") {
          return polkit.Result.YES;
        }
      });
    '';
  };
}
