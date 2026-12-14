# subtitle-ai: a Stremio/Nuvio subtitles add-on that makes Thai subtitles on
# the fly by translating the English OpenSubtitles file with an LLM, fast
# enough to be ready shortly after a film starts. Imported by som only (it
# wires into som's mullvad-egress and lan-front).
#
#   - App (./app, Python/aiohttp, packaged in ./package.nix with PyThaiNLP):
#     on Nuvio's subtitles request (at playback start) it looks up English
#     files at OpenSubtitles (hash match, then the release name closest to
#     the stream's filename, then downloads; anonymous legacy REST API and
#     Stremio's OpenSubtitles v3 add-on) and answers within ~2.5 s with
#     "Thai (AI)" and "English (OpenSubtitles)" entries pointing back at
#     itself. The translation starts at once: a cast/names pass (gender
#     and register per character for Thai pronouns and particles), the
#     opening batch alone, then the rest in parallel scene batches through
#     OpenRouter (default Claude Haiku; `model`). Thai rules after
#     translation: 35 visible characters per line, 2 lines, word-boundary
#     breaks (PyThaiNLP), 17 characters per second, no full stop.
#     A .srt request waits up to `wait` s for the finished file; otherwise
#     it gets the cues translated so far plus a notice cue (Thai + English,
#     "re-select this subtitle") to the end, Cache-Control no-store. Nuvio
#     downloads a subtitle once per selection, so re-selecting fetches the
#     finished file. Results are cached per source file and model in
#     /var/lib/subtitle-ai (disposable). No audio transcription: a title
#     without an English OpenSubtitles file gets no entry.
#   - Model input is untrusted (anyone uploads subtitles): no tools, the
#     prompt marks it as data, and only `[n] text` lines of the batch are
#     taken from the answer, sanitized into their own cue (./app/subtitle_ai/
#     translate.py). Spend: `dailyLimit` new translations and `dailyCost`
#     dollars per day (kept in the state dir across restarts), at most
#     `parallel` LLM requests and 6 running jobs at once.
#   - Access: Stremio/Nuvio add-ons cannot log in, so the routes live under
#     a token prefix /token/<token>/ (generator subtitle-ai-addon, 48 hex,
#     checked by the app in constant time). ../lan-front serves them on
#     `port` to the LAN/agents and, ungated (publicLocations), at
#     `publicHost` so the phone works off the LAN; ./front.nix passes only
#     the three add-on routes (strict regexes), rate-limited, no access
#     log, traversal 400, everything else 403. The add-on URL is
#       https://<publicHost>/token/<token>/manifest.json
#     (`clan vars get som subtitle-ai-addon/token`), on the LAN
#       http://<som's LAN name>:<port>/token/<token>/manifest.json.
#   - Egress: uid subtitle-ai on the DEFAULT Mullvad tunnel (a few API calls
#     per film), tunnelOnly: off the tunnel only its own listener and the
#     tunnel's DNS; the subtitle-ai-egress table refuses it the LAN and the
#     meshes (as ../comet's). The LLM key is the shared OpenRouter var
#     (openrouter-api-key/apikey, ../pi-chat-openrouter.nix), handed in as
#     a systemd credential.
#   - Loopback: only uid subtitle-ai may answer on `backendPort`, and only
#     root and nginx may dial it (../comet/native.nix's gate).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.subtitleAi;
  user = "subtitle-ai";
  uid = 1230; # ../vault-ids.nix ladder
  backend = "127.0.0.1:${toString cfg.backendPort}";
  vars = config.clan.core.vars.generators;
  package = pkgs.callPackage ./package.nix { };
  front = import ./front.nix { inherit lib; } {
    inherit backend;
    publicBase = "https://${cfg.publicHost}";
    lanBase = "http://$host:${toString cfg.port}";
  };
in
{
  imports = [ ../lan-front ];

  options.hyper.subtitleAi = {
    enable = lib.mkEnableOption "the subtitle-ai Stremio add-on (Thai subtitles translated by an LLM)";
    port = lib.mkOption {
      type = lib.types.port;
      default = 3346;
      description = "Port nginx serves the add-on on (LAN, agents, infra-space).";
    };
    backendPort = lib.mkOption {
      type = lib.types.port;
      default = 3347;
      description = "Loopback port the add-on answers nginx on.";
    };
    publicHost = lib.mkOption {
      type = lib.types.str;
      default = "subtitles.davhau.com";
      description = "Public name of the add-on (ungated token routes only); ../lan-front/public-hosts.nix.";
    };
    model = lib.mkOption {
      type = lib.types.str;
      default = "anthropic/claude-haiku-5.5";
      example = "anthropic/claude-sonnet-5.5";
      description = "OpenRouter model id the translations use (the cache is per model).";
    };
    parallel = lib.mkOption {
      type = lib.types.ints.between 1 32;
      default = 8;
      description = "LLM requests in flight at once (all jobs together).";
    };
    dailyCost = lib.mkOption {
      type = lib.types.numbers.positive;
      default = 3.0;
      description = "LLM spend per day in USD as OpenRouter reports it (a Haiku film costs ~$0.02-0.03, a Sonnet one ~$0.35-0.60); kept across restarts.";
    };
    dailyLimit = lib.mkOption {
      type = lib.types.ints.positive;
      default = 150;
      description = "New translations per day (cache hits don't count); a spend cap if the token leaks.";
    };
    wait = lib.mkOption {
      type = lib.types.ints.between 0 20;
      default = 8;
      description = "Seconds a .srt request waits for the finished file before it gets the partial one (Nuvio TV gives a download 25 s).";
    };
    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra command-line arguments of the add-on (./test.nix points it at stubs).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        # declared by ../pi-chat-openrouter.nix; the restartUnits below
        # alone would declare a generator without prompt or script
        assertion = vars.openrouter-api-key ? prompts && vars.openrouter-api-key.prompts ? apikey;
        message = "hyper.subtitleAi needs the shared openrouter-api-key var (../pi-chat-openrouter.nix).";
      }
    ];
    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
    };
    users.groups.${user}.gid = uid;

    # The add-on token (the /token/<token>/ prefix of the add-on URL).
    clan.core.vars.generators.subtitle-ai-addon = {
      # root's: the unit gets it through LoadCredential
      files.token.restartUnits = [ "subtitle-ai.service" ];
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        openssl rand -hex 24 | tr -d '\n' > "$out"/token
      '';
    };
    clan.core.vars.generators.openrouter-api-key.files.apikey.restartUnits = [ "subtitle-ai.service" ];

    # The cache is disposable: unused job records go after 30 days,
    # translations after 90 (tmpfiles' age counts from the last access).
    systemd.tmpfiles.settings.subtitle-ai = {
      "/var/lib/subtitle-ai/jobs".e.age = "30d";
      "/var/lib/subtitle-ai/subs".e.age = "90d";
    };

    systemd.services.subtitle-ai = {
      description = "subtitle-ai, the Stremio/Nuvio add-on translating subtitles into Thai";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = {
        PYTHAINLP_DATA = "/var/lib/subtitle-ai/pythainlp";
        PYTHONUNBUFFERED = "1";
      };
      serviceConfig = {
        User = user;
        Group = user;
        ExecStart = lib.escapeShellArgs (
          [
            (lib.getExe package)
            "--listen"
            "127.0.0.1"
            "--port"
            (toString cfg.backendPort)
            "--state-dir"
            "/var/lib/subtitle-ai"
            "--token-file"
            "%d/token"
            "--api-key-file"
            "%d/apikey"
            "--model"
            cfg.model
            "--parallel"
            (toString cfg.parallel)
            "--daily-limit"
            (toString cfg.dailyLimit)
            "--daily-cost"
            (toString cfg.dailyCost)
            "--wait"
            (toString cfg.wait)
          ]
          ++ cfg.extraArgs
        );
        LoadCredential = [
          "token:${vars.subtitle-ai-addon.files.token.path}"
          "apikey:${vars.openrouter-api-key.files.apikey.path}"
        ];
        StateDirectory = "subtitle-ai";
        StateDirectoryMode = "0700";
        Restart = "on-failure";
        RestartSec = 5;
        MemoryMax = "768M";
        # A runaway guard with a fair share of swap (never 0: the host must
        # be able to swap it under its own pressure); stuck reclaiming at
        # the guard, oomd ends it and Restart= brings it back.
        MemorySwapMax = "256M";
        ManagedOOMMemoryPressure = "kill";
        ManagedOOMMemoryPressureLimit = "50%";
        ManagedOOMMemoryPressureDurationSec = "20s";
        CPUWeight = 50;
        Nice = 5;
        UMask = "0077";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateIPC = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RemoveIPC = true;
        CapabilityBoundingSet = [ "" ];
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
          "~@resources"
        ];
      };
    };

    # OpenSubtitles and OpenRouter through the default tunnel only; off it,
    # its own listener and the tunnel's DNS.
    hyper.mullvadEgress = {
      users = [ user ];
      dns.services = [ "subtitle-ai" ];
      tunnelOnly.subtitle-ai = [ backend ];
    };
    networking.nftables.tables.subtitle-ai-egress = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          meta skuid ${toString uid} jump subtitle_ai
        }
        chain subtitle_ai {
          oifname "${config.hyper.mullvadEgress.tunnels.default.interface}" accept
          oifname "lo" accept
          ct state established,related accept
          meta l4proto tcp reject with tcp reset
          reject with icmpx admin-prohibited
        }
      '';
    };
    # Only subtitle-ai answers on the backend port (accept-then-drop on the
    # SYN-ACK: a listener another account binds while the unit is down gets
    # no handshake, nginx sends the token there); only root and nginx dial it.
    networking.nftables.tables.subtitle-ai-loopback = {
      family = "inet";
      content =
        let
          nginxUid = toString config.users.users.${config.services.nginx.user}.uid;
          port = toString cfg.backendPort;
        in
        ''
          chain output {
            type filter hook output priority filter - 1; policy accept;
            oifname "lo" tcp dport ${port} tcp flags syn / syn,ack meta skuid != { 0, ${nginxUid} } reject with tcp reset
            oifname "lo" tcp sport ${port} tcp flags syn,ack / syn,ack meta skuid ${toString uid} accept
            oifname "lo" tcp sport ${port} tcp flags syn,ack / syn,ack drop
          }
        '';
    };
    networking.nftables.enable = true;

    services.nginx.appendHttpConfig = front.appendHttpConfig;
    hyper.lanFront.sites.subtitle-ai = {
      inherit (cfg) port publicHost;
      inherit (front) locations lanLocations publicLocations;
    };
  };
}
