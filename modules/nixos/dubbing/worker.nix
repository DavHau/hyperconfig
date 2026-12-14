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
# no listener of its own. With `models.enable` the stage is the real one
# (../../../pkgs/dub-stages: the A/B's recipe; model weights at pinned
# revisions under /var/lib/dub-worker/cache/huggingface, fetched on first use) and the
# unit also reaches the internet (OpenRouter for the cast/translation/
# shortening steps with the shared `openrouter-api-key` var as a
# credential, Hugging Face, Zenodo), still no LAN or overlay but dubd.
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
  # unfree: the CUDA libraries torch-bin links; vit's RTX 5080 only
  # (compute 12.0), the CUDA libraries then match the other CUDA users on vit
  # (../hermes-agents-gpu-host.nix) instead of an all-arch nccl build
  dubStages =
    (import pkgs.path {
      inherit (pkgs.stdenv.hostPlatform) system;
      inherit (pkgs) overlays;
      config = pkgs.config // {
        allowUnfree = true;
        cudaCapabilities = [ "12.0" ];
      };
    }).callPackage
      ../../../pkgs/dub-stages
      { };
  net = import ../../../home-networks { inherit lib; };
  blocked = import ../spaces/blocked-destinations.nix;
  # with the models: the internet (OpenRouter, Hugging Face, Zenodo) but
  # no LAN, overlay or the home's public prefixes (dubd is allowed above);
  # the confined spaces' list plus multicast/broadcast
  noLan =
    blocked.v4
    ++ blocked.v6
    ++ [
      "224.0.0.0/4"
      "255.255.255.255/32"
      "ff00::/8"
    ]
    ++ net.publicLanPrefixes;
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
      default = if cfg.models.enable then lib.getExe dubStages else lib.getExe' dubbing "dub-stub-stage";
      defaultText = lib.literalExpression ''"''${dub-stages}/bin/dub-stage" with models.enable, else "''${dubbing}/bin/dub-stub-stage"'';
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
    models = {
      enable = lib.mkEnableOption ''
        the real models as the stage (../../../pkgs/dub-stages, `dub-stage`):
        weights download at pinned revisions into the worker's state dir on
        first use, translation via OpenRouter with the shared
        `openrouter-api-key` var; the unit gets internet egress (no LAN,
        no overlays besides dubd)'';
      llmModel = lib.mkOption {
        type = lib.types.str;
        default = "anthropic/claude-sonnet-5.5";
        description = "OpenRouter model of the cast, translation and shortening steps.";
      };
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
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
          // lib.optionalAttrs cfg.models.enable {
            HF_HOME = "${workDir}/cache/huggingface";
            HF_HUB_DISABLE_TELEMETRY = "1";
            TORCH_HOME = "${workDir}/cache/torch";
            TRITON_CACHE_DIR = "${workDir}/cache/triton";
            PYTHAINLP_DATA = "${workDir}/cache/pythainlp";
            DUB_LLM_MODEL = cfg.models.llmModel;
          }
          // cfg.environment;
          serviceConfig = {
            ExecStartPre = "${pkgs.coreutils}/bin/install -d -m 0700 ${workDir}/tasks ${workDir}/cache";
            ExecStart = lib.getExe' dubbing "dub-worker";
            User = user;
            Group = user;
            StateDirectory = "dub-worker";
            StateDirectoryMode = "0700";
            LoadCredential = [
              "worker-token:${config.clan.core.vars.generators.dubbing-worker.files.token.path}"
            ]
            ++ lib.optional cfg.models.enable "openrouter:${config.clan.core.vars.generators.openrouter-api-key.files.apikey.path}";
            Restart = "always";
            RestartSec = 15;
            UMask = "0077";
            Nice = 15;
            IOSchedulingClass = "idle";
            CPUWeight = 20;
            MemoryMax = cfg.memoryMax;
            IPAddressDeny = if cfg.models.enable then noLan else "any";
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
      }
      (lib.mkIf cfg.models.enable {
        assertions = [
          {
            # declared by ../pi-chat-openrouter.nix; the restartUnits below
            # alone would declare a generator without prompt or script
            assertion =
              config.clan.core.vars.generators.openrouter-api-key ? prompts
              && config.clan.core.vars.generators.openrouter-api-key.prompts ? apikey;
            message = "hyper.dubWorker.models needs the shared openrouter-api-key var (../pi-chat-openrouter.nix).";
          }
        ];
        clan.core.vars.generators.openrouter-api-key.files.apikey.restartUnits = [ "dub-worker.service" ];
      })
    ]
  );

}
