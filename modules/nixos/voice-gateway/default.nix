/*
  voice-gateway (som): Home Assistant's Voice PE talks to hermes.

    satellite -> HA "Local (vit)" pipeline (STT/TTS on vit) -> conversation
    agent hermes_conversation (./hermes_conversation, on cm-pi: ./cm-pi.nix)
    -> POST [som ygg]:haPort/v1/converse (shared secret, cm-pi's ygg
    address only) -> ./gateway.py -> one of
      untrusted (default): the lean `voice` hermes agent's api_server
        (./voice_agent.py, settings ./voice-agent.json; HA through its MCP
        server as the non-admin HA user voice-agent, ./cm-pi.nix; unsafe HA
        calls vetoed in code by the voice-guard plugin ./hermes-plugin +
        ./guard.py), also for Sophon's ask_hermes (/v1/ask, ../voice-sophon),
      trusted: the infra agent's api_server in the infra-space container
        (../infra-space/voice-api.nix), session `voice`.

  Trusted mode is bound to the satellite device that asked and ends after
  idleMinutes without a request from it, or when an agent calls the MCP
  tool voice_trusted_mode_off (served here on mcpPort, one bearer token per
  agent; there is no unlock tool). Unlock: "unlock" on a known satellite
  opens one request (90 s, 3 per 10 min, bound to that satellite; handled
  here, never forwarded to an agent) confirmed by any one of:
    - the phone app Voice Unlock (./android, served signed at
      https://hermes.davhau.com/apps/): the request reaches it end-to-end
      encrypted (RFC 8291) by UnifiedPush through the ntfy app; Dave's
      fingerprint unlocks a Keystore EC key (per use, strong biometric,
      StrongBox where present, invalidated by a new fingerprint) that signs
      (request id, nonce, satellite, expiry, key id); POST /api/approve
      checks it against the enrolled keys, single use, 3 bad signatures end
      the request. Deny ends it. Keys are enrolled by a pairing the app
      signs and Dave confirms with a fresh passkey login on
      https://voice.davhau.com/pair/<id> (fingerprint shown on both; the
      key attestation is required: TEE/StrongBox, fingerprint per use, no
      timeout; its root is recorded, Google's or not); /keys lists and
      removes them. state.json (0600) holds them;
    - the one-time code: 6 digits (CSPRNG, 60 s, 3 wrong attempts end the
      request, 6 in total lock spoken codes until an unlock by phone or
      passkey, compared in constant time, never logged), shown in the
      phone app (and its notification, mirrored to a Pebble, and the
      Pebble watchapp ./pebble), and on amy's noctalia bar (./desk.nix:
      deskPort, amy's ygg address only, bearer var voice-desk-token).
      Dave says the digits (EN/DE/TH words or digits) to the satellite;
      only an utterance of digits (plus fillers like "the code is") is an
      attempt; 6+ digits inside other speech are refused without comparing
      (no oracle), an open code said at another satellite or the Sophon
      bridge voids its request; neither reaches an agent. Accepted exposure (a 60 s code
      that only works spoken at the bound satellite): apps with
      notification access read it on the phone, and PebbleKit intents go
      to the Pebble apps by package name;
    - the passkey link: ntfy push (edi, ./edi.nix, topic voice-unlock, no
      code in it) with https://voice.davhau.com/unlock/<id> (single use)
      -> pocket-id with prompt=login&max_age=0 (pocket-id re-authenticates
      with a passkey assertion that requires user verification, its
      default) -> the callback checks nonce, auth_time within 60 s, user
      dave, group voice.
  Every trusted request is logged to the journal (timestamp, transcript).

  Follow-up listening (gateway.py `turn`): /v1/converse answers
  {speech, continue_conversation}; hermes_conversation hands the flag to
  HA, and the satellite reopens its microphone without the wake word. Set
  when the agent ends its reply with the marker [listen] (a real question,
  choice or confirmation; a bare "?" does not count), or in conversation
  mode ("let's talk" / "lass uns reden" ... "that's all" / "das war's",
  per device, ends after 5 min or on a silent/filler follow-up). Outside
  conversation mode at most 10 follow-ups in a row; filler transcripts
  ("you", "Oh.") on a reopened mic end the chain unanswered. Every user
  message carries the current local time.

  Listeners: haPort, webPort and deskPort on som's ygg address, admitted
  from cm-pi's, edi's and amy's ygg addresses respectively; mcpPort on 127.0.0.1 (the voice
  agent) and the infra-space veth host address (the infra agent). Local
  uids other than root and the agents reach the ygg listeners only through
  their secrets (the ha secret, OIDC); the nft output rule below refuses
  them anyway.
*/
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.hyper.voiceGateway;
  vars = config.clan.core.vars.generators;
  hlib = inputs.hyperhermes.lib;
  user = "voice-gateway";
  uid = 1209; # ../vault-ids.nix ladder
  ygg =
    machine:
    inputs.clan-core.clanLib.getPublicValue {
      flake = config.clan.core.settings.directory;
      inherit machine;
      generator = "yggdrasil";
      file = "address";
    };
  somYgg = ygg "som";
  cmPiYgg = ygg "cm-pi";
  ediYgg = ygg "edi";
  deskYgg = map ygg cfg.deskMachines;
  vethHost = config.containers.infra-space.hostAddress;
  infraGuest = config.containers.infra-space.localAddress;

  # The voice agent's api_server: a root-held loopback port bridged to the
  # agent's backend (hyperhermes' forwards: nobody else can squat it while
  # the agent is down), owner-only plus this service's uid.
  apiBackendBase = 26000;
  # The infra agent's api_server proxy on the guest's veth address.
  voiceApiPort = 9123;
  apiPort = 28642;
  voiceUid = config.services.hyperhermes.agents.voice.uid;

  cred = name: "/run/credentials/voice-gateway.service/${name}";
  # The lean voice agent's config.yaml keys (./voice-agent.json, shared
  # with ./voice_agent.py and tools/voice-bench).
  voiceAgentSettings = lib.importJSON ./voice-agent.json;
  # hermes plugin voice-guard: ./hermes-plugin with the rules (./guard.py).
  voiceGuardPlugin = pkgs.runCommand "hermes-voice-guard" { } ''
    mkdir $out
    cp ${./hermes-plugin}/* $out/
    cp ${./guard.py} $out/guard.py
    cp ${./policy.py} $out/policy.py
  '';
  # The voice agent's own skills (read-only, Nix): the curator's procedure.
  voiceSkills = pkgs.runCommand "hermes-voice-skills" { } ''
    mkdir -p $out/share
    cp -r ${./skills} $out/share/skills
  '';
  # The nightly curation pass (./skills/voice-curator): a cron job of the
  # voice agent pinned to Claude Opus (the voice turns stay on p0's Qwen).
  # Model id from hermes' catalog (hermes_cli/models_catalog_static.py).
  curatorModel = {
    provider = "anthropic";
    model = "claude-opus-5-6";
    reasoningEffort = "medium";
  };
  python = pkgs.python3.withPackages (ps: [
    ps.aiohttp
    ps.pyjwt
    ps.cryptography
  ]);
  gateway =
    pkgs.runCommand "voice-gateway"
      {
        nativeBuildInputs = [
          (pkgs.python3.withPackages (ps: [
            ps.aiohttp
            ps.pytest
            ps.pyjwt
            ps.cryptography
          ]))
        ];
      }
      ''
        mkdir -p $out/bin $out/lib
        for f in gateway.py guard.py policy.py voice_agent.py voice-agent.json weather.py unlock.py; do
          cp ${./.}/$f $out/lib/$f
          cp ${./.}/$f $f
        done
        cp ${./test_gateway.py} test_gateway.py
        cp ${./test_weather.py} test_weather.py
        cp -r ${./hermes-plugin} hermes-plugin
        python -m pytest -q -p no:cacheprovider test_gateway.py test_weather.py
        cat > $out/bin/voice-gateway <<EOF
        #!${pkgs.runtimeShell}
        exec ${python}/bin/python3 $out/lib/gateway.py "\$@"
        EOF
        chmod +x $out/bin/voice-gateway
      '';

  settings = {
    stateDir = "/var/lib/voice-gateway";
    publicUrl = "https://${cfg.publicHost}";
    allowedDevices = cfg.satelliteDevices;
    deviceNames = cfg.satelliteNames;
    idleMinutes = cfg.idleMinutes;
    unlockPhrases = [
      "unlock"
      "trusted mode"
      "trusted mode on"
      "entsperren"
      "trusted modus"
      "trusted modus an"
    ];
    # Fallback only while the infra agent is unreachable; normally the
    # agents end trusted mode through the MCP tool.
    offPhrases = [
      "trusted mode off"
      "lock"
      "trusted modus aus"
    ];
    unlockRate = [
      3
      600
    ];
    unlock = {
      requestTtl = 90;
      codeTtl = 60;
      maxCodeFails = 3;
      # Wrong codes in total (any requests) that lock spoken codes
      # (state.json) until an unlock by phone or passkey.
      codeLockFails = 6;
      maxSigFails = 3;
      pairTtl = 600;
      pairRate = [
        5
        3600
      ];
      # UnifiedPush endpoints the app may register (the gateway POSTs
      # there with its ntfy token): our ntfy only.
      pushHosts = [ cfg.ntfyHost ];
      # Google's hardware attestation roots (SPKI SHA-256,
      # https://android.googleapis.com/attestation/root): a pairing whose
      # chain ends elsewhere is still accepted (GrapheneOS on a Pixel
      # chains to Google), but the confirm page says "unknown".
      attestationRoots = [
        "feb2ea7551ee316ed4bb443c8293b884dbfdea40b603ee3e4f4a897e4580fbae"
        "3ee44512a1af2beb39c889490c60ea3f82e43f5d5a5532f5ab9419f676cd07ec"
      ];
      cancelPhrases = [
        "cancel"
        "abbrechen"
        "stop"
        "ยกเลิก"
      ];
    };
    inherit (cfg) replyTimeout;
    # Sophon's ask_hermes: after this long the gateway answers "I'm on it"
    # (Sophon speaks it at once) and the agent's answer goes to Dave's phone
    # when it is done (research, terminal work); household turns take ~1 s.
    askStillSeconds = 15;
    # The voice agent's own pushes (cron reminders through the ntfy relay).
    pushRate = [
      20
      3600
    ];
    agents = {
      voice = {
        url = "http://127.0.0.1:${toString apiPort}";
        keyFile = cred "voice-api-key";
        session = "voice";
        # the lean voice agent's thinking level (./voice-agent.json)
        reasoningEffort = voiceAgentSettings.agent.reasoning_effort;
      }
      // lib.optionalAttrs (cfg.voiceModel != null) { inherit (cfg.voiceModel) provider model; };
      infra = {
        url = "http://${infraGuest}:${toString voiceApiPort}";
        keyFile = cred "infra-api-key";
        session = "voice";
      };
    };
    ntfy = {
      url = "https://${cfg.ntfyHost}";
      topic = "voice-unlock";
      tokenFile = cred "ntfy-token";
    };
    ha = {
      url = "http://cm-pi.d:8123";
      satellite = cfg.satelliteEntity;
      tokenFile = cred "ha-token";
    };
    oidc = {
      inherit (config.hyper.oidc) issuer;
      clientId = "voice";
      secretFile = cred "oidc-secret";
      user = "dave";
      group = "voice";
      maxAuthAge = 60;
    };
    haSecretFile = cred "ha-secret";
    deskSecretFile = cred "desk-token";
    # The untrusted turns (Sophon's ask_hermes, the HA route) go straight
    # to the lean `voice` agent (./voice_agent.py); the gateway only adds
    # the pre-step (Thai numbers, language, time, the last turns). The
    # weather cache sits at HA's home (coordinates via the voice-agent HA
    # user's token) and is the agent's MCP tool.
    weather = {
      haUrl = "http://cm-pi.d:8123";
      haTokenFile = cred "ha-mcp-token";
    };
    # /v1/ask for ../voice-sophon: its own runtime directory, socket 0660
    # group voice-ask (the bridge's user is the only other member).
    inherit (cfg) askSocket;
    askSocketGroup = "voice-ask";
    mcpTokens = {
      voice = cred "mcp-voice";
      infra = cred "mcp-infra";
    };
    listen = {
      ha = [
        [
          somYgg
          cfg.haPort
        ]
      ];
      web = [
        [
          somYgg
          cfg.webPort
        ]
      ];
      desk = [
        [
          somYgg
          cfg.deskPort
        ]
      ];
      mcp = [
        [
          "127.0.0.1"
          cfg.mcpPort
        ]
        [
          vethHost
          cfg.mcpPort
        ]
      ];
    };
  };
  hex = n: ''
    openssl rand -hex ${toString n} | tr -d '\n' > "$out"/key
  '';
  keyGen = n: {
    files.key = { };
    runtimeInputs = [
      pkgs.openssl
      pkgs.coreutils
    ];
    script = hex n;
  };
in
{
  imports = [
    ./shared-vars.nix
    ./desk-token.nix
  ];

  options.hyper.voiceGateway = {
    enable = lib.mkEnableOption "the Voice PE -> hermes router";
    publicHost = lib.mkOption {
      type = lib.types.str;
      default = "voice.davhau.com";
      description = "The unlock app's public name (edi's nginx -> webPort here).";
    };
    ntfyHost = lib.mkOption {
      type = lib.types.str;
      default = "ntfy.davhau.com";
    };
    satelliteDevices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = "HA device ids that may unlock (trusted mode binds to the one that asked).";
    };
    satelliteNames = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Spoken/shown names of the satellites (device id -> name) in the unlock prompts.";
    };
    deskMachines = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "amy" ];
      description = "Machines whose desk bar may read the open unlock codes (./desk.nix; their ygg addresses).";
    };
    satelliteEntity = lib.mkOption {
      type = lib.types.str;
      description = "assist_satellite entity for announcements.";
    };
    idleMinutes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Trusted mode ends after this long without a request from the bound satellite.";
    };
    voiceModel = lib.mkOption {
      type = lib.types.nullOr (lib.types.attrsOf lib.types.str);
      # null: the voice agent's own model, p0's Qwen (thinking off there).
      default = null;
      example = {
        provider = "anthropic";
        model = "claude-sonnet-5-5";
      };
      description = "Model the voice agent answers with, per request (null: the agent's own model, p0's Qwen).";
    };
    replyTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 40;
      description = "Seconds a turn waits for the agent; later replies are delivered afterwards (HA route: announced on the satellite; /v1/ask: ntfy push). ../voice-sophon's askTimeout is derived from it.";
    };
    askSocket = lib.mkOption {
      type = lib.types.str;
      default = "/run/voice-gateway-ask/ask.sock";
      readOnly = true;
      description = "POST /v1/ask (the untrusted path) for ../voice-sophon; 0660 group voice-ask.";
    };
    haPort = lib.mkOption {
      type = lib.types.port;
      default = 8651;
    };
    webPort = lib.mkOption {
      type = lib.types.port;
      default = 8652;
    };
    mcpPort = lib.mkOption {
      type = lib.types.port;
      default = 8653;
    };
    deskPort = lib.mkOption {
      type = lib.types.port;
      default = 8654;
    };
  };

  config = lib.mkIf cfg.enable {
    clan.core.vars.generators = {
      voice-api-key = keyGen 32 // {
        files.key.restartUnits = [ "hermes-agent-voice.service" ];
      };
      voice-infra-api-key = keyGen 32 // {
        files.key.restartUnits = [ "container@infra-space.service" ];
      };
      voice-mcp-voice = keyGen 32 // {
        files.key.restartUnits = [ "hermes-agent-voice.service" ];
      };
      voice-mcp-infra = keyGen 32 // {
        files.key.restartUnits = [ "container@infra-space.service" ];
      };
      # Long-lived HA tokens of the non-admin HA users voice-gateway (the
      # announce) and voice-agent (the voice agent's MCP). Persisted
      # prompts: minted on cm-pi, stored with `clan vars set som <gen>/token`.
      voice-ha-announce-token = {
        prompts.token = {
          type = "hidden";
          persist = true;
          description = "HA long-lived token of the non-admin HA user voice-gateway (cm-pi), for assist_satellite.announce";
        };
        files.token.restartUnits = [ "voice-gateway.service" ];
      };
      voice-ha-mcp-token = {
        prompts.token = {
          type = "hidden";
          persist = true;
          description = "HA long-lived token of the non-admin HA user voice-agent (cm-pi), for the voice agent's MCP (and the gateway's weather home)";
        };
        files.token.restartUnits = [
          "hermes-agent-voice.service"
          "voice-gateway.service"
        ];
      };
      voice-gateway-ha.files.secret.restartUnits = [ "voice-gateway.service" ];
      voice-ntfy.files.publisher-token.restartUnits = [ "voice-gateway.service" ];
      voice-desk-token.files.token.restartUnits = [ "voice-gateway.service" ];
    };

    users.users.${user} = {
      isSystemUser = true;
      inherit uid;
      group = user;
    };
    users.groups.${user}.gid = uid;
    users.groups.voice-ask = { };

    # Voice Unlock (./android) next to the Hermes phone apps: signed with
    # the same clan key, https://hermes.davhau.com/apps/ (Obtainium).
    services.hyperhermes.androidApps.apps.voice-unlock =
      inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.voice-unlock-apk;

    systemd.services.voice-gateway = {
      description = "Voice PE -> hermes router (trusted mode, unlock)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        ExecStart = "${gateway}/bin/voice-gateway ${pkgs.writeText "voice-gateway.json" (builtins.toJSON settings)}";
        User = user;
        Group = user;
        # Someone waits for it: never swapped out (../../../machines/som/memory-priorities.nix, system.slice).
        MemoryMin = "128M";
        MemorySwapMax = 0;
        StateDirectory = "voice-gateway";
        StateDirectoryMode = "0700";
        # ask.sock (/v1/ask for ../voice-sophon): the socket is 0660 group
        # voice-ask (the gateway chowns it, hence the membership), the
        # directory only traversable.
        RuntimeDirectory = "voice-gateway-ask";
        RuntimeDirectoryMode = "0711";
        SupplementaryGroups = [ "voice-ask" ];
        UMask = "0077";
        Restart = "always";
        RestartSec = 5;
        LoadCredential = [
          "voice-api-key:${vars.voice-api-key.files.key.path}"
          "infra-api-key:${vars.voice-infra-api-key.files.key.path}"
          "mcp-voice:${vars.voice-mcp-voice.files.key.path}"
          "mcp-infra:${vars.voice-mcp-infra.files.key.path}"
          "ntfy-token:${vars.voice-ntfy.files.publisher-token.path}"
          "ha-token:${vars.voice-ha-announce-token.files.token.path}"
          "ha-mcp-token:${vars.voice-ha-mcp-token.files.token.path}"
          "ha-secret:${vars.voice-gateway-ha.files.secret.path}"
          "desk-token:${vars.voice-desk-token.files.token.path}"
          "oidc-secret:${config.hyper.oidc.clients.voice.secretFile}"
        ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        CapabilityBoundingSet = "";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
      };
    };

    # The voice agent's api_server (hermes' API_SERVER_* env, key as
    # secretEnv), behind core's owner-only forward; the MCP lock tool.
    services.hyperhermes.forwards.apiserver = {
      label = "API server";
      portFor = _: apiPort;
      backendBase = apiBackendBase;
      enabledFor = u: u == "voice";
    };
    # Home Assistant's MCP server is the voice agent's one LAN destination
    # (its uid is a noLan user: machines/som/hermes-agents-data.nix):
    # cm-pi.d, HA's port only.
    hyper.ztEuLanGuard.noLan.allow.voice = [
      {
        address = cmPiYgg;
        ports = [ 8123 ];
      }
    ];
    # The voice agent (./voice_agent.py, settings ./voice-agent.json): what
    # Sophon's ask_hermes and the HA route reach directly. A full hermes:
    # HA's MCP (the non-admin HA user voice-agent: exposed entities and
    # scripts incl. aircon_set), the gateway's MCP (weather, trusted-mode
    # lock), web, memory, session_search, cron (to Dave's phone), skills
    # (read; written only by the nightly curator on Claude Opus), a
    # sandboxed terminal and files, todo. The voice-guard plugin
    # (./hermes-plugin, ./guard.py, ./policy.py) vetoes unsafe calls in code.
    services.hyperhermes.agents.voice = {
      residentMemory = 1024; # peaks: 525M in RAM, 441M in swap beside it
      # The gateway's MCP server on loopback (settings.mcp_servers below).
      localEndpoints.voice-gateway-mcp = {
        port = cfg.mcpPort;
        owner = user;
      };
      environment = {
        API_SERVER_HOST = "127.0.0.1";
        API_SERVER_PORT = toString (apiBackendBase + voiceUid);
        API_SERVER_MODEL_NAME = "voice";
        # Cron delivery (reminders, scheduled answers): hermes' ntfy platform
        # sends to the gateway's relay on the MCP listener (/ntfy/<topic>),
        # which pushes to Dave's phone with its own ntfy token, fixed title
        # and a rate limit. The Voice PE on Sophon has no announce path.
        NTFY_SERVER_URL = "http://127.0.0.1:${toString cfg.mcpPort}/ntfy";
        NTFY_TOPIC = "voice";
      };
      secretEnv = {
        API_SERVER_KEY = vars.voice-api-key.files.key.path;
        VOICE_MCP_TOKEN = vars.voice-mcp-voice.files.key.path;
        HA_TOKEN = vars.voice-ha-mcp-token.files.token.path;
        # hermes' ntfy sender authenticates to the gateway's relay with the
        # agent's MCP token (the relay pushes to Dave's phone).
        NTFY_TOKEN = vars.voice-mcp-voice.files.key.path;
      };
      # Its terminal and every tool shell run confined (hyperhermes
      # toolSandbox): no state dir (.env, state.db, memories, skills),
      # no credentials, no unix sockets, TCP only to 53/80/443 (so not
      # HA's 8123 nor the gateway's MCP port), the secrets unset.
      toolSandbox.enable = true;
      skillDirs = [ "${voiceSkills}/share/skills" ];
      cronJobs.voice-curator = {
        prompt = "Run the voice-curator skill: curate the voice agent's memory and skills from the last day's voice sessions.";
        schedule = "30 3 * * *";
        inherit (curatorModel) provider model reasoningEffort;
        skills = [ "voice-curator" ];
        toolsets = [
          "memory"
          "skills"
          "session_search"
        ];
      };
      settings = lib.recursiveUpdate voiceAgentSettings {
        mcp_servers = {
          voice-gateway = {
            url = "http://127.0.0.1:${toString cfg.mcpPort}/mcp";
            headers.Authorization = "Bearer \${VOICE_MCP_TOKEN}";
          };
          home-assistant = {
            url = "http://cm-pi.d:8123/api/mcp";
            headers.Authorization = "Bearer \${HA_TOKEN}";
          };
        };
      };
    };
    # Hermes discovers user plugins only under $HERMES_HOME/plugins: the
    # voice-guard link is renewed before every start (as web-local-extract's).
    systemd.services.hermes-agent-voice = {
      preStart = lib.mkAfter ''
        ln -sfn ${voiceGuardPlugin} ${hlib.stateDir "voice"}/.hermes/plugins/voice-guard
      '';
      # The guards exist only while the plugin loads: a hermes bump that
      # breaks it fails the unit (./guard_check.py) instead of leaving an
      # agent with HA tools and no veto; job-doctor and the failed-unit
      # alert see it, and the gateway's turns then fail ("agent
      # unreachable") rather than run unguarded.
      serviceConfig.ExecStartPost = [
        "${pkgs.coreutils}/bin/timeout 60 ${pkgs.coreutils}/bin/env HERMES_HOME=${hlib.stateDir "voice"}/.hermes ${config.services.hyperhermes.package.hermesVenv}/bin/python3 -P ${./guard_check.py}"
      ];
    };
    systemd.services.hermes-firewall.script = lib.mkAfter ''
      iptables -w -I ${hlib.chain} 1 -p tcp --dport ${toString apiPort} -m owner --uid-owner ${user} -j RETURN
    '';

    # The infra agent's api_server and MCP token (../infra-space/voice-api.nix).
    hyper.infraSpace.credentials = {
      voice-api-key = vars.voice-infra-api-key.files.key.path;
      voice-mcp-token = vars.voice-mcp-infra.files.key.path;
    };
    hyper.infraSpace.guestModules = [
      {
        imports = [ ../infra-space/voice-api.nix ];
        infraSpace.voiceApi = {
          enable = true;
          listenAddress = infraGuest;
          port = voiceApiPort;
          mcpUrl = "http://${vethHost}:${toString cfg.mcpPort}/mcp";
        };
      }
    ];
    hyper.infraSpace.toGuestPortsFor.${user} = [ { port = voiceApiPort; } ];

    networking.firewall.extraInputRules = ''
      iifname "ygg" ip6 saddr ${cmPiYgg} tcp dport ${toString cfg.haPort} accept
      iifname "ygg" ip6 saddr ${ediYgg} tcp dport ${toString cfg.webPort} accept
      ${lib.concatMapStrings (a: ''
        iifname "ygg" ip6 saddr ${a} tcp dport ${toString cfg.deskPort} accept
      '') deskYgg}'';
    networking.firewall.interfaces."ve-infra-space".allowedTCPPorts = [ cfg.mcpPort ];

    # Local users other than root never open the ygg listeners (they would
    # arrive through lo, which the input rules above do not cover).
    networking.nftables.tables.voice-gateway = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          ${
            (import ../loopback-gate.nix { inherit lib; }).rootOnlyRule {
              address = somYgg;
              portList = [
                cfg.haPort
                cfg.webPort
                cfg.deskPort
              ];
            }
          }
        }
      '';
    };
  };
}
