/*
  voice-sophon (som): Sophon-Realtime v2 as ears, mouth and turn-taking for
  the voice setup, with ONE tool, ask_hermes, answered by the voice
  gateway's untrusted path (../voice-gateway: the lean hermes `voice`
  agent, directly). Architecture, numbers and how to put a Voice PE
  on it: ../../../docs/voice-sophon-v2.md.

    client --ws /v1/realtime, bearer token--> ./bridge.py
      (unix socket /run/voice-sophon/bridge.sock)
      --ws over /run/voice-sophon-forward/sophon.sock--> ssh -L -->
      Sophon's Live gateway (the gi-infra repo's inference guest, :30013,
      no auth, firewalled there)
      ask_hermes --> /run/voice-gateway-ask/ask.sock --> gateway.py

  Unix sockets only (the bridge has no network at all), so no local user
  can squat a port while a service is down and pose as Sophon or as the
  bridge:
    - the forward's socket: directory 0750 root:voice-sophon;
    - the bridge's socket: directory 0700 voice-sophon (root reaches it;
      the test page goes through `ssh -L` to the socket);
    - the ask socket: 0660 group voice-ask (../voice-gateway).
  The bridge has its own user (voice-sophon), apart from voice-gateway's
  credentials (the trusted side). It owns the session's instructions and
  tools; client events are allowlisted (./bridge.py). Trusted mode and
  unlocking stay with the HA route: /v1/ask is the untrusted path only.

  Forward: root's existing key to the inference guest (the only access
  there today), forwarding only (-N), host key pinned, no ssh_config (root's
  shares a ControlMaster mux, which would take the forward and end the
  unit). A forward-only key restricted on the guest is the follow-up.

  Tokens: clan var voice-sophon-token/token (owner voice-sophon) for the
  unix socket, voice-sophon-device-token/token for the device listener
  (the Voice PE firmware's `va_token`, written by
  locations/common/esphome/esphome-secrets.sh): a token read off the
  device opens nothing else. Clients send it as an Authorization Bearer
  header or the WebSocket subprotocol `bearer.<token>`.
  deviceListener.acceptBridgeToken keeps the bridge token valid on the
  listener too, for firmware flashed before the split; off once the device
  is re-flashed.

  askTimeout = the gateway's replyTimeout + 5 s: the gateway answers
  "still working" itself at replyTimeout (and pushes the late reply to
  Dave's phone), so the bridge never reports "not reachable" for a request
  that may still be carried out.

  Device listener (deviceListener): a second instance of the bridge,
  voice-sophon-device, speaks the va_client firmware's protocol
  (./device.py) on ws://<address>:<port>/v1/device, plain ws (LAN only,
  one allowed source, token required): nftables accepts the port on the
  LAN interface only from allowedSources, the unit's IPAddressAllow
  admits only them too, everything else is dropped. The listener gets a
  static secondary IPv4 on the LAN bridge (som's own one is DHCP), so the
  firmware's URL does not move; the listener binds to it and 127.0.0.1
  only. One wake = one conversation (one Sophon session, follow-ups
  without a wake word, barge-in) with the person who woke it: speech far
  under their level is room talk and never answered, and the conversation
  ends conversationIdle after the last answer: ./device.py's header.
  Interruptions: Sophon's own turn-taking (full duplex). The mic goes to
  it while it speaks, with its own voice removed (./aec.py, against the
  reply audio we sent); echoMode 0 brings back the local barge-in
  detector as a fallback.
  Optional, off: only the waker's voice reaches Sophon (./speaker.py: a local CAM++
  speaker embedding, sherpa-onnx on the CPU, enrolled per conversation;
  speakerGate = 1 turns it on; it fails open).
  deviceListener.tuning: the echo remover's, barge-in fallback's, noise gate's and speaker gate's values;
  /var/lib/voice-sophon/tuning.json (not secret, root-written, optional)
  overrides them at each conversation start, so they can be calibrated on
  the live device without a deploy; bake the result in here.

  Pebble watch (watch): a third instance, voice-sophon-watch (./watch.py on
  top of ./device.py), on the unix socket of voice-sophon-watch.socket. Only
  watch.clientUser (../pebble-link's daemon, which has checked the phone's
  key) may open it. No network, no token, the same untrusted path.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.voiceSophon;
  user = "voice-sophon";
  uid = 1224; # ../vault-ids.nix ladder
  python = pkgs.python3.withPackages (ps: [
    ps.aiohttp
    ps.numpy
    ps.pysilero-vad # the listener's speech gate (device.py NoiseGate)
    ps.sherpa-onnx # the speaker embedding (speaker.py: only the waker's speech goes to Sophon)
  ]);
  # CAM++ speaker embedding (3D-Speaker, zh/en "advanced", 16 kHz, ONNX),
  # from sherpa-onnx's model release; local, CPU (./speaker.py)
  speakerModel = pkgs.fetchurl {
    url = "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx";
    hash = "sha256-U8qyC6jy6y9uLYnswY6I7zIiFpthtEGcvBNmZ0SkV0s=";
  };
  bridge = pkgs.runCommand "voice-sophon-bridge" { nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.aiohttp ps.numpy ps.pysilero-vad ps.sherpa-onnx ps.pytest ])) ]; } ''
    mkdir -p $out/bin $out/lib
    cp ${./bridge.py} $out/lib/bridge.py
    cp ${./device.py} $out/lib/device.py
    cp ${./speaker.py} $out/lib/speaker.py
    cp ${./aec.py} $out/lib/aec.py
    cp ${./loud.py} $out/lib/loud.py
    cp ${./watch.py} $out/lib/watch.py
    cp ${./watch_bench.py} $out/lib/watch_bench.py
    cp ${./test_page.html} $out/lib/test_page.html
    cp ${./bench_client.py} $out/lib/bench_client.py
    cp ${./device_bench.py} $out/lib/device_bench.py
    cp ${./bridge.py} bridge.py
    cp ${./device.py} device.py
    cp ${./speaker.py} speaker.py
    cp ${./aec.py} aec.py
    cp ${./loud.py} loud.py
    cp ${./watch.py} watch.py
    cp ${./watch_bench.py} watch_bench.py
    cp ${./simclock.py} simclock.py
    cp ${./test_watch.py} test_watch.py
    cp ${./test_aec.py} test_aec.py
    cp ${./test_bridge.py} test_bridge.py
    cp ${./test_device.py} test_device.py
    cp ${./test_gate.py} test_gate.py
    cp ${./test_speaker.py} test_speaker.py
    cp -r ${./testdata} testdata
    # The speech model's 4 threads spin while they wait for each other: on a busy host it hardly gets on.
    # It asks for 4 by itself, so OMP_NUM_THREADS does not reach it.
    # With the limit alone numpy's OpenBLAS hangs in a matrix product.
    export OMP_THREAD_LIMIT=1 OMP_NUM_THREADS=1
    VOICE_SOPHON_SPEAKER_MODEL=${speakerModel} python -m pytest -q -p no:cacheprovider test_aec.py test_bridge.py test_device.py test_gate.py test_speaker.py
    VOICE_SOPHON_SPEEX=${speex} python -m pytest -q -p no:cacheprovider test_watch.py
    cat > $out/bin/voice-sophon-bridge <<EOF
    #!${pkgs.runtimeShell}
    exec ${python}/bin/python3 $out/lib/bridge.py "\$@"
    EOF
    cat > $out/bin/voice-sophon-bench <<EOF
    #!${pkgs.runtimeShell}
    exec ${python}/bin/python3 $out/lib/bench_client.py "\$@"
    EOF
    cat > $out/bin/voice-sophon-device-bench <<EOF
    #!${pkgs.runtimeShell}
    exec ${python}/bin/python3 $out/lib/device_bench.py "\$@"
    EOF
    chmod +x $out/bin/*
  '';
  speex = "${lib.getLib pkgs.speex}/lib/libspeex.so.1";
  fwdSocket = "/run/voice-sophon-forward/sophon.sock";
  settings = {
    # The host part is unused: the connection goes to upstreamSocket.
    upstream = "ws://sophon/v1/realtime";
    upstreamSocket = fwdSocket;
    inherit (config.hyper.voiceGateway) askSocket;
    tokenFile = config.clan.core.vars.generators.voice-sophon-token.files.token.path;
    socket = "/run/voice-sophon/bridge.sock";
    askTimeout = config.hyper.voiceGateway.replyTimeout + 5;
  };
  dl = cfg.deviceListener;
  deviceSettings = removeAttrs settings [ "socket" ] // dl.tuning // {
    device = true;
    tokenFile = config.clan.core.vars.generators.voice-sophon-device-token.files.token.path;
    legacyTokenFiles = lib.optional dl.acceptBridgeToken settings.tokenFile;
    conversationIdle = dl.conversationIdle;
    conversationMax = dl.conversationMax;
    tuningFile = "/var/lib/voice-sophon/tuning.json";
    # Each address explicitly (one socket per family: asyncio sets
    # IPV6_V6ONLY on a v6 socket, so a v6 wildcard alone refused the
    # device's IPv4 connection). Loopback for voice-sophon-device-bench.
    host = [
      (lib.head (lib.splitString "/" dl.address))
      "127.0.0.1"
    ]
    ++ lib.optional (dl.address6 != null) (lib.head (lib.splitString "/" dl.address6));
    inherit (dl) port;
  };
  watchSettings = removeAttrs settings [ "socket" "tokenFile" ] // dl.tuning // cfg.watch.tuning // {
    watch = true;
    inherit (dl) conversationIdle conversationMax;
    tuningFile = "/var/lib/voice-sophon/watch-tuning.json";
  };
  isV6 = a: lib.hasInfix ":" a;
  v4Sources = lib.filter (a: !isV6 a) dl.allowedSources;
  v6Sources = lib.filter isV6 dl.allowedSources;
  firewallRules =
    lib.optional (v4Sources != [ ]) ''iifname "${dl.interface}" ip saddr { ${lib.concatStringsSep ", " v4Sources} } tcp dport ${toString dl.port} accept''
    ++ lib.optional (v6Sources != [ ]) ''iifname "${dl.interface}" ip6 saddr { ${lib.concatStringsSep ", " v6Sources} } tcp dport ${toString dl.port} accept'';
  ipAllow = [ "localhost" ] ++ dl.allowedSources;
  probe = dl.enable && dl.deviceMac != null;
  hardening = {
    User = user;
    Group = user;
    UMask = "0077";
    Restart = "always";
    RestartSec = 5;
    # Someone waits for it: never swapped out (../../../machines/som/memory-priorities.nix, system.slice).
    MemoryMin = "256M";
    MemorySwapMax = 0;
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
    SystemCallArchitectures = "native";
    CapabilityBoundingSet = "";
  };
  knownHosts = pkgs.writeText "voice-sophon-known-hosts" "${cfg.sophonForward.host} ${cfg.sophonForward.hostKey}\n";
in
{
  imports = [ ../textfile-metrics.nix ]; # deviceMac's probe

  options.hyper.voiceSophon = {
    enable = lib.mkEnableOption "the Sophon-Realtime v2 bridge (ask_hermes -> the voice gateway)";
    sophonForward = {
      enable = lib.mkEnableOption "the ssh -L forward to Sophon's Live gateway on the inference guest";
      host = lib.mkOption {
        type = lib.types.str;
        default = "2405:9800:b901:94e3::feed:da7a";
        description = "The inference guest (gi-infra repository, its inference machine).";
      };
      hostKey = lib.mkOption {
        type = lib.types.str;
        default = (import ../../inference-host-keys.nix).${cfg.sophonForward.host};
        defaultText = lib.literalExpression "(import ../../inference-host-keys.nix).\${host}";
        description = "The guest's ssh host key (pinned; no trust on first use).";
      };
      identityFile = lib.mkOption {
        type = lib.types.str;
        default = "/root/.ssh/id_ed25519";
        description = "Key the guest admits (root's today).";
      };
      remotePort = lib.mkOption {
        type = lib.types.port;
        default = 30013;
      };
    };
    deviceListener = {
      enable = lib.mkEnableOption "the Voice PE (va_client firmware) listener on the LAN";
      interface = lib.mkOption {
        type = lib.types.str;
        example = "br0";
        description = "LAN interface the port is opened on (only for allowedSources).";
      };
      networkdUnit = lib.mkOption {
        type = lib.types.str;
        example = "40-br0";
        description = "systemd-networkd unit of that interface; gets the static address.";
      };
      address = lib.mkOption {
        type = lib.types.str;
        example = "192.168.8.20/24";
        description = "Static secondary IPv4 (with prefix) the firmware connects to; outside the DHCP pool. The listener binds to it (and 127.0.0.1) only.";
      };
      address6 = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "fd00:8::20/64";
        description = "Optional static IPv6 (with prefix) for the listener, added to the interface and bound too.";
      };
      conversationIdle = lib.mkOption {
        type = lib.types.ints.between 3 60;
        default = 10;
        description = "The follow-up window: seconds after a reply (once it has played) in which the user who woke the device can go on without a wake word (the device's follow_up_ms). Only a reply to that user opens it again; room talk (speech far under the waker's level, answers in another language) never does, so the conversation ends this long after the last answer.";
      };
      conversationMax = lib.mkOption {
        type = lib.types.ints.positive;
        default = 600;
        description = "A conversation (one Sophon session) ends after this many seconds whatever happens (safety net).";
      };
      tuning = lib.mkOption {
        type = lib.types.attrsOf lib.types.number;
        default = {
          # calibrated on the Voice PE in the living room (2026-12-12)
          bargeOnsetIgnore = 0.8;
          bargeMs = 250;
          bargeK = 2.0;
          bargeEnvMs = 300;
          bargePct = 95;
          bargeWait = 4.0;
          # speech gate (device.py NoiseGate): Silero P(speech) that opens it,
          # what is not speech goes up at gateTarget rms at most
          gateP = 0.3;
          gateTarget = 0.003;
          # near field: speech this many dB under the waker's level is room talk
          nearDb = 16;
          # full duplex: the mic goes to Sophon while it speaks, its own
          # voice taken out (./aec.py), Sophon decides interruptions;
          # 0 = the local barge-in detector above (fallback)
          echoMode = 1;
          echoLate = 0.25;
          # only the waker's voice goes to Sophon (./speaker.py); 0 = every voice
          # Off: on real microphones it took Dave for someone else and dropped
          # or cut his sentences (Dave, 2026-12-27: "let's go without it")
          speakerGate = 0;
          speakerThreshold = 0.35;
        };
        description = "Echo remover (echoMode, echoLate), barge-in fallback, noise gate, near-field (nearDb) and speaker gate (speakerGate, speakerThreshold) values (device.py TUNABLE keys); /var/lib/voice-sophon/tuning.json overrides them at run time.";
      };
      acceptBridgeToken = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Also accept voice-sophon-token (the bridge's) on the listener: firmware flashed before the device got its own token. Turn off after re-flashing.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 8790;
      };
      allowedSources = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = lib.optionals (dl.device != null) [
          dl.device.ipv4
          dl.device.ipv6Slaac
        ];
        defaultText = lib.literalExpression "[ device.ipv4 device.ipv6Slaac ]";
        description = "The device's addresses (IPv4 and IPv6); everything else is dropped.";
      };
      device = lib.mkOption {
        type = lib.types.nullOr (lib.types.attrsOf lib.types.str);
        default = null;
        example = lib.literalExpression ''(import <repo>/home-networks { inherit lib; }).homeDevice "voice-pe"'';
        description = "The device as its DHCP reservation gives it ({ ipv4; ipv6Slaac; mac; }, home-networks/default.nix homeDevice): the defaults of allowedSources and deviceMac.";
      };
      deviceMac = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = if dl.device != null then dl.device.mac else null;
        defaultText = lib.literalExpression "device.mac";
        example = "20:f8:3b:09:fc:ea";
        description = "The device's MAC. Set: a probe every minute (voice-pe-probe) writes whether the device is on the LAN (any address som's neighbour table has for this MAC answers ping) and whether it holds a connection to the listener, for the voice-pe-not-connected alert (../monitoring-alerts.nix).";
      };
    };
  };

  options.hyper.voiceSophon.watch = {
    enable = lib.mkEnableOption "conversations from a Pebble watch (../pebble-link)";
    clientUser = lib.mkOption {
      type = lib.types.str;
      default = "pebble-link";
      description = "The only user that may open the socket. It vouches for the phone (X-Device).";
    };
    socket = lib.mkOption {
      type = lib.types.str;
      default = "/run/voice-sophon-watch.sock";
      readOnly = true;
      description = "Where voice-sophon-watch listens.";
    };
    tuning = lib.mkOption {
      type = lib.types.attrsOf lib.types.number;
      default = {
        # an arm moves: the same voice varies more than in front of the Voice PE
        nearDb = 20;
        # the watch says exactly what it plays when (./watch.py), so the echo is looked for in a narrow window
        echoLate = 0.05;
        # the reply made louder and clearer for the watch's tiny speaker (./loud.py), at most this much (0..1),
        # from this much noise around it on (rms at the microphone; 0 = always)
        loud = 1;
        loudNoise = 0.004;
      };
      description = "Differences from deviceListener.tuning; /var/lib/voice-sophon/watch-tuning.json overrides both.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.hyper.voiceGateway.enable;
        message = "hyper.voiceSophon needs hyper.voiceGateway (its ask socket).";
      }
      {
        assertion = !dl.enable || config.networking.nftables.enable;
        message = "hyper.voiceSophon.deviceListener's firewall rule is nftables only.";
      }
      {
        assertion = !dl.enable || dl.allowedSources != [ ];
        message = "hyper.voiceSophon.deviceListener.allowedSources is empty.";
      }
      # Both fences admit exactly allowedSources (plus localhost for the
      # socket), whatever else merges into these options.
      {
        assertion =
          !dl.enable
          || config.systemd.services.voice-sophon-device.serviceConfig.IPAddressAllow == ipAllow
          && config.systemd.services.voice-sophon-device.serviceConfig.IPAddressDeny == "any";
        message = "voice-sophon-device: IPAddressAllow must be exactly localhost + deviceListener.allowedSources.";
      }
      {
        assertion =
          !dl.enable
          || (
            let
              rules = lib.filter (l: lib.hasInfix "dport ${toString dl.port} " l) (
                lib.splitString "\n" config.networking.firewall.extraInputRules
              );
            in
            rules == firewallRules
          );
        message = "networking.firewall.extraInputRules for port ${toString dl.port} must be exactly the deviceListener's (allowedSources).";
      }
    ];

    users.users.${user} = {
      isSystemUser = true;
      inherit uid;
      group = user;
      extraGroups = [ "voice-ask" ];
    };
    users.groups.${user}.gid = uid;

    clan.core.vars.generators.voice-sophon-token = {
      files.token = {
        owner = user;
        restartUnits = [ "voice-sophon.service" ] ++ lib.optional (dl.enable && dl.acceptBridgeToken) "voice-sophon-device.service";
      };
      runtimeInputs = [ pkgs.openssl pkgs.coreutils ];
      script = ''openssl rand -hex 32 | tr -d '\n' > "$out/token"'';
    };
    # The Voice PE's own token (va_token in its firmware).
    clan.core.vars.generators.voice-sophon-device-token = lib.mkIf dl.enable {
      files.token = {
        owner = user;
        restartUnits = [ "voice-sophon-device.service" ];
      };
      runtimeInputs = [ pkgs.openssl pkgs.coreutils ];
      script = ''openssl rand -hex 32 | tr -d '\n' > "$out/token"'';
    };

    systemd.services.voice-sophon = {
      description = "Sophon-Realtime v2 bridge (ask_hermes -> voice gateway)";
      wantedBy = [ "multi-user.target" ];
      after = [ "voice-gateway.service" ] ++ lib.optional cfg.sophonForward.enable "voice-sophon-forward.service";
      wants = [ "voice-gateway.service" ] ++ lib.optional cfg.sophonForward.enable "voice-sophon-forward.service";
      environment.PYTHONUNBUFFERED = "1";
      serviceConfig = hardening // {
        ExecStart = "${bridge}/bin/voice-sophon-bridge ${pkgs.writeText "voice-sophon.json" (builtins.toJSON settings)}";
        RuntimeDirectory = "voice-sophon";
        RuntimeDirectoryMode = "0700";
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
      };
    };

    # The Voice PE's listener: va_client protocol -> the same upstream,
    # tool and session rules (./device.py).
    systemd.services.voice-sophon-device = lib.mkIf dl.enable {
      description = "Sophon bridge, Voice PE (va_client) listener on the LAN";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network-online.target"
        "voice-gateway.service"
      ]
      ++ lib.optional cfg.sophonForward.enable "voice-sophon-forward.service";
      wants = [
        "network-online.target"
        "voice-gateway.service"
      ]
      ++ lib.optional cfg.sophonForward.enable "voice-sophon-forward.service";
      environment = {
        PYTHONUNBUFFERED = "1";
        VOICE_SOPHON_SPEAKER_MODEL = "${speakerModel}"; # ./speaker.py
        # The speech gate's model asks for 4 threads by itself and they spin while
        # they wait for each other; OMP_NUM_THREADS does not reach it. Never the
        # limit alone: numpy's OpenBLAS then hangs in a matrix product.
        OMP_NUM_THREADS = "1";
        OMP_THREAD_LIMIT = "1";
      };
      serviceConfig = hardening // {
        ExecStart = "${bridge}/bin/voice-sophon-bridge ${pkgs.writeText "voice-sophon-device.json" (builtins.toJSON deviceSettings)}";
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        # Second fence behind nftables: the socket admits only the device
        # (and som itself, for voice-sophon-device-bench on 127.0.0.1).
        IPAddressDeny = "any";
        IPAddressAllow = ipAllow;
        # tuning.json (root writes it; the listener only reads)
        StateDirectory = "voice-sophon";
        StateDirectoryMode = "0750";
      };
    };

    systemd.sockets.voice-sophon-watch = lib.mkIf cfg.watch.enable {
      description = "Conversations from the Pebble watch";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ cfg.watch.socket ];
      socketConfig = {
        SocketUser = cfg.watch.clientUser;
        SocketMode = "0600";
      };
    };
    systemd.services.voice-sophon-watch = lib.mkIf cfg.watch.enable {
      description = "Sophon bridge, Pebble watch";
      wantedBy = [ "multi-user.target" ]; # the models are loaded before the first conversation
      requires = [ "voice-sophon-watch.socket" ];
      after = [
        "voice-sophon-watch.socket"
        "voice-gateway.service"
      ]
      ++ lib.optional cfg.sophonForward.enable "voice-sophon-forward.service";
      wants = [ "voice-gateway.service" ] ++ lib.optional cfg.sophonForward.enable "voice-sophon-forward.service";
      environment = {
        PYTHONUNBUFFERED = "1";
        VOICE_SOPHON_SPEAKER_MODEL = "${speakerModel}";
        VOICE_SOPHON_SPEEX = speex;
        OMP_NUM_THREADS = "1"; # both, as voice-sophon-device
        OMP_THREAD_LIMIT = "1";
      };
      serviceConfig = hardening // {
        ExecStart = "${bridge}/bin/voice-sophon-bridge ${pkgs.writeText "voice-sophon-watch.json" (builtins.toJSON watchSettings)}";
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        MemoryMax = "1G"; # decodes what a watch sends
        SystemCallFilter = [ "@system-service" ];
        ProtectProc = "invisible";
        ProtectKernelLogs = true;
        StateDirectory = "voice-sophon";
        StateDirectoryMode = "0750";
      };
    };

    systemd.network.networks.${dl.networkdUnit}.address = lib.mkIf dl.enable (
      [ dl.address ] ++ lib.optional (dl.address6 != null) dl.address6
    );

    networking.firewall.extraInputRules = lib.mkIf dl.enable (lib.concatStringsSep "\n" firewallRules);

    # "On the LAN but not connected" (the red LED: the device has no bridge
    # connection; 2026-12-19 its DHCP lease moved off allowedSources). The
    # device's addresses come from som's neighbour table by MAC, not from
    # allowedSources, so a device that moved still counts as present (its
    # ARP for the listener's address puts it there). Each one is pinged, so
    # a stale entry of an unplugged device does not.
    users.users.voice-pe-probe = lib.mkIf probe {
      isSystemUser = true;
      group = "voice-pe-probe";
    };
    users.groups.voice-pe-probe = lib.mkIf probe { };
    hyper.textfileMetrics.voice-pe = lib.mkIf probe {
      directory = "/run/voice-pe-probe";
      unit = "voice-pe-probe";
      keep = "voice_pe_.*";
      service = {
        description = "Probe the Voice PE's LAN presence and bridge connection for Alloy";
        path = [
          pkgs.iproute2
          pkgs.iputils
          pkgs.gawk
          pkgs.coreutils
        ];
        serviceConfig = {
          # Not DynamicUser: Alloy must read the RuntimeDirectory.
          User = "voice-pe-probe";
          Group = "voice-pe-probe";
          RuntimeDirectoryMode = "0755";
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          CapabilityBoundingSet = "";
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_NETLINK"
            "AF_UNIX"
          ];
        };
        script = ''
          mac=${lib.escapeShellArg (lib.toLower dl.deviceMac)}
          dir=/run/voice-pe-probe
          present=0
          for a in $(ip neigh show dev ${dl.interface} | awk -v m="$mac" 'tolower($3) == m { print $1 }'); do
            if ping -c1 -W2 -q "$a" >/dev/null 2>&1; then present=1; break; fi
          done
          connected=$(ss -Htn state established '( sport = :${toString dl.port} )' \
            | awk '$4 !~ /^(127\.|\[::1\]|\[::ffff:127\.)/ { n++ } END { print n ? 1 : 0 }')
          {
            echo "# TYPE voice_pe_lan_present gauge"
            echo "voice_pe_lan_present $present"
            echo "# TYPE voice_pe_bridge_connected gauge"
            echo "voice_pe_bridge_connected $connected"
            echo "# TYPE voice_pe_probe_last_run_timestamp_seconds gauge"
            echo "voice_pe_probe_last_run_timestamp_seconds $(date +%s)"
          } > $dir/voice-pe.prom.tmp
          mv $dir/voice-pe.prom.tmp $dir/voice-pe.prom
        '';
      };
    };

    systemd.services.voice-sophon-forward = lib.mkIf cfg.sophonForward.enable {
      description = "ssh forward to Sophon-Realtime v2's Live gateway (inference guest)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        ExecStart = lib.concatStringsSep " " [
          "${pkgs.openssh}/bin/ssh -N -F none"
          "-o ControlMaster=no -o ControlPath=none"
          "-o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3"
          "-o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${knownHosts}"
          "-o IdentitiesOnly=yes -i ${cfg.sophonForward.identityFile}"
          "-o StreamLocalBindUnlink=yes -o StreamLocalBindMask=0117"
          "-L ${fwdSocket}:127.0.0.1:${toString cfg.sophonForward.remotePort}"
          "root@${cfg.sophonForward.host}"
        ];
        # Someone waits for it: never swapped out (../../../machines/som/memory-priorities.nix, system.slice).
        MemoryMin = "16M";
        MemorySwapMax = 0;
        # Root-owned, group voice-sophon: the bridge reaches the forward,
        # nobody else does (socket 0660 by StreamLocalBindMask).
        RuntimeDirectory = "voice-sophon-forward";
        RuntimeDirectoryMode = "0750";
        Group = user;
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
