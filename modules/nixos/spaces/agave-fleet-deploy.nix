/*
  Agave deploys the fleet (docs/agave.md, "Two deployers"): what the
  agave-fleet space (./agave-fleet.nix) adds so that Dave's Agave
  manages hyperconfig as fully as Hermes' infra agent, through the same
  rules. A guest module of that space.

  - The repository: Agave's own Settings > Code makes a deploy key per
    Connect in the tenant's home (~/.ssh/fleet-remote) and pushes with it.
    The fleet has no GitHub credential that could register a new key, so
    `agave-fleet-remote-key` puts the existing write deploy key of
    DavHau/hyperconfig there (the shared clan var infra-space-github,
    Hermes' own) whenever Agave wrote one of its own (a path unit watches
    it). Agave syncs `main` (fetch, merge, push without force); GitHub's
    main stays the one truth for both agents.
  - Force-pushes of main (Dave rewrites main now and then): Agave merges
    GitHub's main into its working copy, so a rewritten main merged into
    a working copy that still holds the dropped commits would bring them
    back with its next push. The tenant's ssh to github.com (Agave's
    sync, the agent's git, the deploy) goes through `agave-fleet-gate`
    (./agave-fleet-gate.sh, a ProxyCommand from ~/.ssh/config.d/github;
    against accidents: an agent could name another host): when GitHub's
    main no longer contains the main it saw last, it fails the connection
    (so no sync fetches or pushes)
    and starts `agave-fleet-follow-main` (./agave-fleet-follow-main.sh),
    which moves the working copy onto the new main with Agave's own
    commits on top, under Agave's own remote lock. A conflict leaves the
    gate closed with a note for the agent (skills/fleet-deploy).
  - The clan vars: their encrypted store is a second repository
    (DavHau/hyperconfig-secrets) the tenant checks out at ~/clan-secrets
    with the shared var infra-space-secrets-github, kept level with
    GitHub by ../infra-space/clan-secrets-sync.nix exactly as in
    infra-space. The tenant's age identity is the clan var
    space-agave-fleet-tenant-age (its public half is a recipient of the
    vars, ../infra-space/age-recipients.nix), installed at
    ~/.config/age/identities before Agave's setup (which keeps a file
    that is there).
  - `clan` (services.agave.clanPackage, on the sandbox's PATH): every
    command runs the real clan between a pull and a push of the store, as
    infra-space's wrapper does; `clan machines update <m>...` (what the
    agent's `agave-recipes deploy` runs) becomes `agave-fleet-deploy`:
    push the working copy to GitHub's main first if it is ahead (never a
    force), then the very same `auto-deploy` Hermes runs
    (../infra-space/auto-deploy/package.nix): built from GitHub's main,
    claimed on each machine through its fleet-deploy-guard (so neither
    agent rolls back the other), laptops never rebooted, servers whose
    kernel/initrd/modules change rebooted one at a time when their root
    unlocks on its own, the Tang pair (vit <-> som) never down together,
    som last and detached.
  - Memory: the sandbox caps each agent unit at 4 GB; evaluating som takes
    ~7 GB, so the agent's unit gets 16 GB (a drop-in).
  - What the tenant holds, plainly: root on every machine, an age
    identity that decrypts every var, and the two GitHub deploy keys
    Hermes uses (write access to hyperconfig and its secrets store).
    Revoking Agave means rotating those shared keys too (regenerate
    infra-space-github / -secrets-github, update the deploy keys on
    GitHub), its age var (and `clan vars fix`), and its tenant ssh var.
    Its agent never prints a var's value (skills/fleet-deploy).
*/
# agentJobs: infra-space's agent jobs on som, which a reboot of som waits
# for (auto-deploy's --detach), whoever deploys.
{ agentJobs }:
{
  pkgs,
  lib,
  config,
  inputs,
  ...
}:
let
  tenant = "t-infra";
  home = "/home/${tenant}";
  fleet = "${home}/fleet";
  secretsStore = "${home}/clan-secrets";
  runbook = ''docs/agave.md, "Secrets store conflict"'';
  githubHostKeys = import ../../github-host-keys.nix;

  secretsSync = import ../infra-space/clan-secrets-sync.nix {
    inherit pkgs lib runbook;
    store = secretsStore;
  };

  # as infra-space's (../infra-space/guest.nix clanPackage): the vars'
  # recipients include the members' TPM identities, which age encrypts to
  # through our age-plugin-tpm
  realClan = inputs.clan-core.packages.${pkgs.stdenv.hostPlatform.system}.clan-cli.override {
    age-plugin-tpm = pkgs.callPackage ../../../pkgs/age-plugin-tpm { };
    includedRuntimeDeps = [
      "age"
      "git"
      "nix"
      "age-plugin-tpm"
    ];
  };

  autoDeploy = import ../infra-space/auto-deploy/package.nix {
    inherit pkgs lib;
    nix = config.nix.package;
    machines = import ../infra-space/auto-deploy/machines.nix;
    steps = "${home}/.cache/agave-fleet-deploy/steps";
    lock = "${home}/.cache/agave-fleet-deploy/deploy.lock";
    repo = fleet;
    remote = "remote";
    hostSuffix = "";
    holder = "agave";
    clan = lib.getExe clanStore;
    inherit agentJobs;
  };

  # the real clan between a pull and a push of the store (infra-space's
  # wrapper, ../infra-space/guest.nix, without its build-host and gcroot
  # parts)
  clanStore = pkgs.writeShellApplication {
    name = "clan-store";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.util-linux
    ];
    text = ''
      export CLAN_AGE_STORE_DIR=${secretsStore}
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
      [ "$ro" = 0 ] || exec ${lib.getExe' realClan "clan"} "$@"
      git_dir=$(git -C ${secretsStore} rev-parse --absolute-git-dir 2>/dev/null) ||
        { echo "clan: no secrets store at ${secretsStore} yet (agave-fleet-clone-secrets makes it)" >&2; exit 1; }
      exec 9>"$git_dir/clan-secrets-sync.lock"
      flock 9
      export CLAN_SECRETS_SYNC_LOCKED=1
      if ! ${lib.getExe secretsSync} pull; then
        echo "clan: refusing to run on a secrets store out of sync with GitHub (${runbook})" >&2
        exit 1
      fi
      rc=0
      env -u CLAN_SECRETS_SYNC_LOCKED ${lib.getExe' realClan "clan"} "$@" 9>&- || rc=$?
      if ! ${lib.getExe secretsSync} push; then
        echo "clan: pushing the secrets store failed; its new commits are only in ${secretsStore}" >&2
        [ "$rc" != 0 ] || rc=1
      fi
      exit "$rc"
    '';
  };

  # `clan machines update M...` = the fleet's deploy (header).
  deploy = pkgs.writeShellApplication {
    name = "agave-fleet-deploy";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.git
      pkgs.gnused
      pkgs.openssh
      autoDeploy
    ];
    bashOptions = [
      "nounset"
      "pipefail"
    ];
    text = builtins.readFile ./agave-fleet-deploy.sh;
  };

  clanWrapper = pkgs.writeShellApplication {
    name = "clan";
    # `machines update` (or `m u`) anywhere in the arguments is a deploy
    # (`clan --flake . m u sgp` too: an option's value can't hide it);
    # every deploy goes through agave-fleet-deploy, with the other
    # arguments (it skips clan's options)
    text = ''
      args=("$@")
      for ((i = 0; i + 1 < ''${#args[@]}; i++)); do
        case "''${args[$i]} ''${args[$((i + 1))]}" in
          "machines update" | "machines u" | "m update" | "m u")
            exec ${lib.getExe deploy} "''${args[@]:0:$i}" "''${args[@]:$((i + 2))}"
            ;;
        esac
      done
      exec ${lib.getExe clanStore} "$@"
    '';
  };

  # Force-push gate (header): the ProxyCommand of the tenant's GitHub ssh.
  gate = pkgs.writeShellApplication {
    name = "agave-fleet-gate";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.openssh
      pkgs.socat
      pkgs.util-linux
    ];
    bashOptions = [ ];
    text = builtins.replaceStrings [ "@knownHosts@" ] [ "${knownHosts}" ] (
      builtins.readFile ./agave-fleet-gate.sh
    );
  };
  followMain = pkgs.writeShellApplication {
    name = "agave-fleet-follow-main";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.util-linux
    ];
    bashOptions = [ ];
    text = builtins.readFile ./agave-fleet-follow-main.sh;
  };

  knownHosts = pkgs.writeText "github-known-hosts" (
    lib.concatMapStrings (k: "github.com ${k}\n") githubHostKeys
  );
  fleetMachines = import ../infra-space/auto-deploy/machines.nix;
  # Which machines a deploy of main would change (skills/fleet-deploy,
  # "After a merge"): before Agave offers a deploy on its own.
  behind = pkgs.writeShellApplication {
    name = "agave-fleet-behind";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.openssh
      config.nix.package
    ];
    bashOptions = [ ];
    text = builtins.replaceStrings [ "@machines@" ] [ (lib.concatStringsSep " " fleetMachines) ] (
      builtins.readFile ./agave-fleet-behind.sh
    );
  };
  # A fleet machine whose tunnel is down has no socket, so Agave's
  # `Match exec "test -S ..."` block does not apply and ssh would look the
  # bare name up in DNS ("Could not resolve hostname vit", 2026-12-18,
  # while som's reboot had dropped every tunnel). Say what it is instead.
  notConnected = pkgs.writeShellScript "agave-fleet-not-connected" ''
    echo "$1: not connected to Agave right now (its tunnel is down: asleep, rebooting or offline; No route to host); try again later" >&2
    exit 1
  '';
  # ~/.ssh/config.d/github (agave-tenant-keys below)
  sshConfig = pkgs.writeText "agave-fleet-ssh-github" ''
    Host ${lib.concatStringsSep " " fleetMachines}
      ProxyCommand ${notConnected} %n

    Host github-secrets
      HostName github.com
      User git
      HostKeyAlias github.com
      IdentityFile ${home}/.ssh/fleet-secrets
      IdentitiesOnly yes
      UserKnownHostsFile ${knownHosts}
      StrictHostKeyChecking yes

    Host github.com
      User git
      ProxyCommand ${lib.getExe gate} %h %p
  '';
in
{
  services.agave.clanPackage = lib.mkForce clanWrapper;
  environment.systemPackages = [
    secretsSync
    autoDeploy
    followMain
    behind
  ];
  programs.ssh.knownHosts = lib.listToAttrs (
    lib.imap0 (
      i: key:
      lib.nameValuePair "github-${toString i}" {
        hostNames = [ "github.com" ];
        publicKey = key;
      }
    ) githubHostKeys
  );

  # More memory for the agent's sandbox unit (header).
  systemd.units."agave-agent.service" = {
    overrideStrategy = "asDropin";
    text = ''
      [Service]
      MemoryMax=16G
    '';
  };

  systemd.services = {
    # The tenant's keys from clan vars (agave-fleet.nix passes them as
    # system credentials), each written as the tenant: the age identity,
    # the GitHub key Agave's sync uses for hyperconfig, the secrets
    # repository's key. Before agave-setup, which keeps what is there.
    agave-tenant-keys = {
      description = "Agave's tenant keys from their clan vars";
      wantedBy = [ "multi-user.target" ];
      before = [ "agave-setup.service" ];
      requiredBy = [ "agave-setup.service" ];
      after = [ "agave-fleet-secrets.service" ];
      requires = [ "agave-fleet-secrets.service" ];
      path = [ pkgs.openssh pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = tenant;
        Group = tenant;
        LoadCredential = [
          "tenant-age"
          "github"
          "secrets-github"
        ];
      };
      script = ''
        set -eu
        umask 077
        put() { # credential, destination
          mkdir -p "$(dirname "$2")"
          new=$(mktemp "$2.XXXXXX")
          cat "$CREDENTIALS_DIRECTORY/$1" > "$new"
          mv -f "$new" "$2"
        }
        put tenant-age "$HOME/.config/age/identities"
        put secrets-github "$HOME/.ssh/fleet-secrets"
        put github "$HOME/.ssh/fleet-remote"
        ssh-keygen -y -f "$HOME/.ssh/fleet-remote" > "$HOME/.ssh/fleet-remote.pub.new"
        chmod 0644 "$HOME/.ssh/fleet-remote.pub.new"
        mv -f "$HOME/.ssh/fleet-remote.pub.new" "$HOME/.ssh/fleet-remote.pub"
        # GitHub through the force-push gate (header); the secrets
        # repository by its own name and key. ~/.ssh/config (Agave's)
        # includes config.d/*.
        mkdir -p "$HOME/.ssh/config.d" "$HOME/.cache/agave-fleet-gate"
        cp ${sshConfig} "$HOME/.ssh/config.d/github.new"
        chmod 0644 "$HOME/.ssh/config.d/github.new"
        mv -f "$HOME/.ssh/config.d/github.new" "$HOME/.ssh/config.d/github"
      '';
    };
    # Agave's Connect makes a new deploy key in that place: put the
    # registered one back (the path unit below starts this).
    agave-fleet-remote-key = {
      description = "Put the registered GitHub key where Agave's sync reads it";
      after = [ "agave-tenant-keys.service" ];
      path = [ pkgs.openssh pkgs.coreutils pkgs.diffutils ];
      serviceConfig = {
        Type = "oneshot";
        User = tenant;
        Group = tenant;
        LoadCredential = [ "github" ];
      };
      script = ''
        set -eu
        umask 077
        k=$HOME/.ssh/fleet-remote
        # the key and its .pub both ours (Agave's Connect writes the pair
        # one after the other; either change starts this)
        if cmp -s "$CREDENTIALS_DIRECTORY/github" "$k" &&
          [ "$(ssh-keygen -y -f "$k" | cut -d' ' -f1-2)" = "$(cut -d' ' -f1-2 "$k.pub" 2>/dev/null)" ]; then
          exit 0
        fi
        new=$(mktemp "$k.XXXXXX")
        cat "$CREDENTIALS_DIRECTORY/github" > "$new"
        ssh-keygen -y -f "$new" > "$new.pub"
        chmod 0644 "$new.pub"
        mv -f "$new.pub" "$k.pub"
        mv -f "$new" "$k"
        echo "replaced the deploy key Agave made with the registered one"
      '';
    };
    # The secrets store's checkout (header), retried until it exists.
    agave-fleet-clone-secrets = {
      description = "Clone the clan vars' secrets store for Agave's tenant";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [
        "network-online.target"
        "agave-tenant-keys.service"
        # its ~/.ssh/config, which includes ours
        "agave-setup.service"
      ];
      requires = [ "agave-tenant-keys.service" ];
      unitConfig.ConditionPathExists = "!${secretsStore}/.git";
      path = [ pkgs.git pkgs.openssh pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        User = tenant;
        Group = tenant;
        WorkingDirectory = home;
      };
      script = ''
        set -eu
        tmp=$(mktemp -d ${home}/.clan-secrets-clone.XXXXXX)
        trap 'rm -rf "$tmp"' EXIT
        git clone --quiet --branch main github-secrets:DavHau/hyperconfig-secrets.git "$tmp/c"
        git -C "$tmp/c" config user.name "agave (dave's)"
        git -C "$tmp/c" config user.email "agave@agave.davhau.com"
        mv "$tmp/c" ${secretsStore}
      '';
    };
    # The store's safety net, as infra-space-secrets-push: commits made
    # outside the wrapper go up too.
    agave-fleet-secrets-push = {
      description = "Sync Agave's clan secrets store with GitHub";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      unitConfig = {
        ConditionPathExists = "${secretsStore}/.git";
        StartLimitIntervalSec = 0;
      };
      path = [ pkgs.git pkgs.util-linux pkgs.openssh ];
      serviceConfig = {
        Type = "oneshot";
        User = tenant;
        Group = tenant;
      };
      script = ''
        set -eu
        cd ${secretsStore}
        exec 9>"$(git rev-parse --git-dir)/clan-secrets-sync.lock"
        flock -n 9 || { echo "a clan run holds the store; its own push takes these commits up"; exit 0; }
        export CLAN_SECRETS_SYNC_LOCKED=1
        ${lib.getExe secretsSync} pull
        ${lib.getExe secretsSync} push
      '';
    };
  };
  systemd.services.agave-fleet-follow-main = {
    description = "Move Agave's working copy onto a force-pushed main";
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      Type = "oneshot";
      User = tenant;
      Group = tenant;
      ExecStart = lib.getExe followMain;
    };
  };
  systemd.paths.agave-fleet-follow-main = {
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${home}/.cache/agave-fleet-gate/force-pushed";
      Unit = "agave-fleet-follow-main.service";
    };
  };
  # a conflict left for the agent is retried after its fix
  systemd.timers.agave-fleet-follow-main = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnUnitInactiveSec = "10min";
    timerConfig.OnBootSec = "10min";
  };
  systemd.paths.agave-fleet-remote-key = {
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = [
        "${home}/.ssh/fleet-remote"
        "${home}/.ssh/fleet-remote.pub"
      ];
      Unit = "agave-fleet-remote-key.service";
    };
  };
  systemd.timers.agave-fleet-clone-secrets = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitInactiveSec = "15min";
    };
  };
  systemd.timers.agave-fleet-secrets-push = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "5min";
    };
  };
}
