# GPU host for som's hermes agents: one account per agent, same uid as
# there, reachable only with the agent's own key. Names and uids come from
# ../../machines/som/hermes-agents-data.nix (the agents with `gpu`), the
# public keys from som's clan vars (hermes-agent-ssh-<agent>,
# hyperhermes.nixosModules.clan), so the list lives in one place and this
# host never evaluates som.
#
# Per account: reader on /vault/parquet (`vault-ro`, with the agent's
# `vault`), linger (detached
# jobs survive the ssh session), bash, and a writable python venv at
# ~/.venv over a CUDA python set (torch etc.),
# first on PATH in login shells. The venv is --system-site-packages, so it
# only holds what the agent pip-installs on top.
#
# Network: the agents reach vit with plain ssh sessions only (`ssh vit.d
# <cmd>`, rsync; the gpu-host and tv-camera skills, nothing uses -L/-R/-D),
# so no agent account gets any sshd forwarding (TCP, unix sockets, X11,
# agent, tunnels; stefan's, also Stefan's own login, is excepted here, but
# as a noLan user it gets the guard's no-forwarding below anyway). An
# agent with `lan = false` in the data file (all but dave-hermes) also gets
# the same uid guard as on som (./zt-eu-lan-guard, `noLan`): its jobs here
# reach the internet and, on vit's own addresses, only their own
# listeners and DNS (no `localPorts` here: a local service they come to
# need goes there, with its owner); no LAN or yggdrasil; replies to
# som's ssh are established traffic.
# vit's nix-daemon trusts no agent (trusted-users root, dave, wheel;
# remote building is som's), but any user may ask it for a build
# (allowed-users = *); the guard's nix-build-egress (also here) leaves
# those builds' fetchers the internet only.
#
# Storage: an account's ~/jobs (one dir per job, results fetched back to
# som) and ~/.cache (models, uv, ollama) are scratch: not backed up, each
# entry deleted once unused for 15 days (./entity-storage scratchDirs,
# docs/storage-layout.md); the gpu-host skill
# (../../machines/som/hermes-gpu-skill/SKILL.md) tells the agents.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  agentsHost = "som";
  # The agents with `gpu`.
  agents = lib.filterAttrs (_: a: a.gpu) (import ../../machines/som/hermes-agents-data.nix);
  publicKeyOf =
    name:
    inputs.clan-core.clanLib.getPublicValue {
      flake = config.clan.core.settings.directory;
      machine = agentsHost;
      generator = inputs.hyperhermes.lib.clan.agentSshGenerator name;
      file = "key.pub";
    };

  # The same import as ./dubbing/worker.nix, without `cudaSupport`: with it
  # torch-bin's libnvshmem (and ucx, openmpi, ... below it, which the cache
  # only has without CUDA) is a second build next to the dubbing stages'.
  # Whatever needs CUDA asks for it itself (torch-bin always, numba below).
  pkgsCuda = import pkgs.path {
    inherit (pkgs.stdenv.hostPlatform) system;
    inherit (pkgs) overlays;
    config = pkgs.config // {
      allowUnfree = true;
      # vit's RTX 5080 only (compute 12.0): one arch instead of nixpkgs'
      # default list, a fraction of nvcc's time and /build size.
      cudaCapabilities = [ "12.0" ];
    };
  };
  # torch is nixpkgs' torch-bin (the official CUDA wheel, sm_120 included,
  # as ../../pkgs/dub-stages uses): the source build (magma, nvcc) took
  # over an hour of every nixpkgs bump's vit build, and with it the
  # agents' torch is the same wheel the dubbing stages run.
  python = pkgsCuda.python3.override {
    self = python;
    packageOverrides = final: prev: {
      torch = final.torch-bin;
      # the one other package of the agents' set with a CUDA switch
      numba = prev.numba.override { cudaSupport = true; };
    };
  };
  pythonVenv = inputs.hyperhermes.lib.pythonVenv pkgs;
  venvOf =
    name:
    pythonVenv.mkUnit {
      suffix = "-${name}";
      user = name;
      group = "users";
      stateDir = "/home/${name}";
      inherit python;
      # The agents' python set on som, built against CUDA here (torch:
      # the prebuilt wheel, above).
      packages = inputs.hyperhermes.lib.pythonPackages;
    };
in
{
  imports = [
    ./vault-ids.nix
    ./zt-eu-lan-guard
    ./entity-storage
    ./rust-build-cache.nix
    ./disk-hygiene
    ./zfs-growth
  ];

  # The agents' storage economy, as on som (./entity-storage, the storage
  # skill): a small home for what must stay, everything else in the
  # scratch tier (~/scratch, ~/.cache and ~/jobs here), aged out after 15
  # idle days. The host picks the backend (vit: ext4) and may move more
  # of an agent's dirs into scratch (scratchPaths).
  hyper.entityStorage = {
    enable = true;
    defaults.homeQuota = lib.mkDefault "10G";
    users = lib.mapAttrs (_: _: { scratchPaths = [ "jobs" ]; }) agents;
    # ~/jobs ages out with the scratch tier (scratchPaths); ~/.cache here
    # too (unlike som's), Hugging Face's hub one model at a time.
    caches = lib.concatMap (name: [
      "/home/${name}/.cache"
      "/home/${name}/.cache/huggingface/hub"
      "/home/${name}/.cache/huggingface/xet"
      "/home/${name}/.cache/huggingface/datasets"
      # One package at a time: uv's cache never gets old as a whole.
      "/home/${name}/.cache/uv/archive-v0"
    ]) (lib.attrNames agents);
    # TMPDIR (below).
    scratchDirs = map (name: "/home/${name}/scratch/tmp") (lib.attrNames agents);
    engineStores = lib.concatMap (name: [
      "/home/${name}/.local/share/docker"
      "/home/${name}/.local/share/containers"
    ]) (lib.attrNames agents);
    # Caches make room before the store GC (hyper.fastNixGc) and the
    # builds (hyper.remoteChecks) run short; below the GC's target, or the
    # disk would count as tight right after one.
    pressure.freeBelow = lib.mkDefault (105 * 1000 * 1000 * 1000);
  };
  # Who grows, long before the disk is full ("Disk growing: who").
  hyper.zfsGrowth.plainDirs = lib.mkDefault [
    "/home/*"
    "/var/lib/*"
    "/root"
    "/var/tmp"
    "/var/log"
  ];

  hyper.ztEuLanGuard.noLan.users = lib.attrNames (lib.filterAttrs (_: a: !a.lan) agents);

  # The agents build with this host's nix-daemon (allowed-users = *), so no
  # unsandboxed `__noChroot` builds (./nix-gc.nix's "relaxed" lets a build
  # user see the whole host filesystem); strict refuses them outright. Their
  # fixed-output builds' network: ./zt-eu-lan-guard/nix-build-egress.nix.
  nix.settings.sandbox = lib.mkForce true;

  # Every agent-only account: no forwarding of any kind (the noLan users
  # get the same from the guard as well). stefan's is also Stefan's own
  # login (./users/stefan-vault.nix, his keys), left as it was.
  services.openssh.extraConfig = lib.mkAfter ''
    Match User ${lib.concatStringsSep "," (lib.attrNames (removeAttrs agents [ "stefan" ]))}
      DisableForwarding yes
      PermitTunnel no
      PermitListen none
      PermitOpen none
    Match all
  '';

  users.users = lib.mapAttrs (name: a: {
    isNormalUser = true;
    inherit (a) uid;
    extraGroups = lib.optional a.vault "vault-ro";
    shell = pkgs.bash;
    linger = true;
    openssh.authorizedKeys.keys = [ (publicKeyOf name) ];
  }) agents;

  systemd.services = lib.mkMerge (lib.mapAttrsToList (name: _: (venvOf name).services) agents);

  # The agents' login shells (their jobs run under `bash -l`) also get
  # som's tool-cache defaults (../../hyperhermes/modules/slot/vars.nix, as
  # ./toolchain-cache-dirs sets them for everyone on som), so downloads
  # land in ~/.cache, the scratch tier; the host's own users keep theirs.
  # And TMPDIR there: /tmp is memory on this host (tmpfs). Units of their
  # user manager (`systemd-run --user`) have no login shell: the same
  # variables from an environment generator.
  environment.etc."systemd/user-environment-generators/50-agent-scratch".source =
    pkgs.writeShellScript "agent-scratch-env" ''
      case $(${pkgs.coreutils}/bin/id -u) in
        ${lib.concatMapStringsSep "|" (a: toString a.uid) (lib.attrValues agents)}) ;;
        *) exit 0 ;;
      esac
      [ -n "''${HOME:-}" ] || exit 0
      ${lib.concatStrings (
        lib.mapAttrsToList (k: v: "echo \"${k}=${v}\"\n") (import ../../hyperhermes/modules/slot/vars.nix)
      )}
      if ${pkgs.coreutils}/bin/mkdir -p "$HOME/scratch/tmp" 2>/dev/null; then
        echo "TMPDIR=$HOME/scratch/tmp"
      fi
    '';
  environment.extraInit = lib.concatStrings (
    lib.mapAttrsToList (name: a: ''
      if [ "$(${pkgs.coreutils}/bin/id -u)" = "${toString a.uid}" ]; then
        export PATH="${(venvOf name).venv}/bin:$PATH"
        ${lib.concatStrings (
          lib.mapAttrsToList (k: v: "export ${k}=\"${v}\"\n") (import ../../hyperhermes/modules/slot/vars.nix)
        )}
        if [ -d "$HOME/scratch/tmp" ] || ${pkgs.coreutils}/bin/mkdir -p "$HOME/scratch/tmp" 2>/dev/null; then
          export TMPDIR="$HOME/scratch/tmp"
        fi
      fi
    '') agents
  );

  # Standalone executables from pip wheels.
  programs.nix-ld.enable = true;
  programs.nix-ld.libraries = pythonVenv.nixLdLibraries;
}
