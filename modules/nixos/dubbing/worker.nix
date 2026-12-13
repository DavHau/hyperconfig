# The GPU side of AI dubbing (docs/ai-dubbing.md) on vit: `dub-worker`,
# a native service of the static uid `dub-worker` (Nix package
# ../../../pkgs/dubbing). It leases tasks from dubd on som
# (../dubbing/default.nix) over yggdrasil with the bearer token of the
# shared generator dubbing-worker, runs `stageCommand <kind> <taskdir>`
# per task (the stage API: whole-film separate/transcribe/translate, then
# `voice` per chunk front to back) and uploads the outputs. Until the
# models are chosen the stage is the CPU stub (`dub-stub-stage`).
#
# GPU politeness: before each lease and every 5 s while a stage runs the
# worker yields if another process holds the NVIDIA card (nvidia-smi:
# captchakraken's and OCR's llama-server, an agent's GPU job, ...), or a
# unit of `yieldUnits` is active; mid-stage it stops the stage and hands
# the task back unspent (resumable: chunks are minutes long). The model
# agent's stage should load its models per task or unload when idle.
# Network: som's worker port and nothing else but loopback (IPAddressAllow);
# no listener of its own.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.hyper.dubWorker;
  user = "dub-worker";
  # vault-ids.nix ladder
  uid = 1233;
  workDir = "/var/lib/dub-worker";
  dubbing = pkgs.callPackage ../../../pkgs/dubbing { };
  somYgg = inputs.clan-core.clanLib.getPublicValue {
    flake = config.clan.core.settings.directory;
    machine = "som";
    generator = "yggdrasil";
    file = "address";
  };
in
{
  options.hyper.dubWorker = {
    enable = lib.mkEnableOption "the AI-dubbing GPU worker";
    server = lib.mkOption {
      type = lib.types.str;
      default = "http://[${somYgg}]:3370";
      defaultText = lib.literalExpression ''"http://[<som's yggdrasil address>]:3370"'';
      description = "dubd's worker API.";
    };
    serverAddress = lib.mkOption {
      type = lib.types.str;
      default = somYgg;
      description = "dubd's address, the only one the unit may reach besides loopback.";
    };
    stageCommand = lib.mkOption {
      type = lib.types.str;
      default = lib.getExe' dubbing "dub-stub-stage";
      defaultText = lib.literalExpression ''"''${dubbing}/bin/dub-stub-stage"'';
      description = "The stage program: `<cmd> <kind> <taskdir>` (docs/ai-dubbing.md, Stage API).";
    };
    kinds = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "separate"
          "transcribe"
          "translate"
          "voice"
        ]
      );
      default = [
        "separate"
        "transcribe"
        "translate"
        "voice"
      ];
      description = "Task kinds this worker takes.";
    };
    yieldUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "llama-swap.service" ];
      description = "Units whose activity makes the worker yield the GPU (besides any foreign NVIDIA process).";
    };
    yieldUrl = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "http://127.0.0.1:8080/running";
      description = "A llama-swap /running URL: a non-empty `running` list makes the worker yield.";
    };
    gpu = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Give the unit the NVIDIA devices (nvidia-smi for politeness; the models).";
    };
    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Extra environment for the stage (model paths, cache dirs).";
    };
    memoryMax = lib.mkOption {
      type = lib.types.str;
      default = "24G";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
      home = workDir;
    };
    users.groups.${user}.gid = uid;

    clan.core.vars.generators.dubbing-worker = {
      share = true;
      files.token.restartUnits = [ "dub-worker.service" ];
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        openssl rand -hex 32 | tr -d '\n' > "$out"/token
      '';
    };

    systemd.services.dub-worker = {
      description = "AI-dubbing GPU worker (leases tasks from dubd on som)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = lib.optional cfg.gpu config.hardware.nvidia.package.bin ++ [ config.systemd.package ];
      environment = {
        DUB_SERVER_URL = cfg.server;
        DUB_WORK_DIR = "${workDir}/tasks";
        DUB_STAGE_CMD = cfg.stageCommand;
        DUB_KINDS = lib.concatStringsSep "," cfg.kinds;
        DUB_YIELD_UNITS = lib.concatStringsSep " " cfg.yieldUnits;
        DUB_YIELD_URL = cfg.yieldUrl;
        DUB_NVIDIA_SMI = if cfg.gpu then "nvidia-smi" else "false";
        HOME = workDir;
        XDG_CACHE_HOME = "${workDir}/cache";
      }
      // cfg.environment;
      serviceConfig = {
        ExecStartPre = "${pkgs.coreutils}/bin/install -d -m 0700 ${workDir}/tasks ${workDir}/cache";
        ExecStart = lib.getExe' dubbing "dub-worker";
        User = user;
        Group = user;
        StateDirectory = "dub-worker";
        StateDirectoryMode = "0700";
        LoadCredential = [ "worker-token:${config.clan.core.vars.generators.dubbing-worker.files.token.path}" ];
        Restart = "always";
        RestartSec = 15;
        UMask = "0077";
        Nice = 15;
        IOSchedulingClass = "idle";
        CPUWeight = 20;
        MemoryMax = cfg.memoryMax;
        IPAddressDeny = "any";
        IPAddressAllow = [
          "localhost"
          cfg.serverAddress
        ];
        PrivateDevices = !cfg.gpu;
        DevicePolicy = "closed";
        DeviceAllow = lib.optionals cfg.gpu [
          "char-nvidiactl"
          "char-nvidia-caps"
          "char-nvidia-frontend"
          "char-nvidia-uvm"
        ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateMounts = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        CapabilityBoundingSet = [ "" ];
        LockPersonality = true;
        RemoveIPC = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
          "AF_NETLINK"
        ];
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
      };
    };
  };
}
