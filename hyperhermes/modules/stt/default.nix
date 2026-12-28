# Shared speech-to-text for the agents (services.hyperhermes.stt): ONE
# faster-whisper model on the host's CPU behind an OpenAI-compatible
# `POST /v1/audio/transcriptions` on loopback (./stt-server.py), used by
# every agent through hermes' built-in `openai` STT provider with that
# base_url. Without it each agent's gateway loads its own model, and
# hermes' default one is Whisper `base` (weak on German, poor on Thai).
#
# Language: auto-detected, restricted to `languages` (Whisper's
# language-ID probabilities over those only; a clip then never comes out
# as a language nobody here speaks). A request's own language (an
# agent's stt.openai.language) wins.
#
# Isolation: the socket is systemd's (socket activation) and the service
# runs with PrivateNetwork, so it reaches nothing, not even loopback; it
# reads only its model from the store. Every agent may connect (the
# owner-match chain admits each agent's uid and root, everyone else gets a
# reset), which only lends transcription: requests carry no credential,
# and nothing is kept or logged but durations and languages. One agent
# can fill the queue for the others (429 beyond `queue`, slow uploads cut
# after 60 s, idle keep-alive connections after aiohttp's 75 s); a fair
# share needs per-uid accounting nobody asked for.
# Audio is decoded by FFmpeg (PyAV) in this one process, demuxers limited
# to voice-note containers and decoding stopped at `maxSeconds`: a decoder
# exploit would see the other agents' audio in flight, nothing else (no
# network, no state, no credentials).
#
# On demand: the service exits after `idleExit` seconds without a request
# (the model, ~2 GB, then sits in no process at all) and the socket, which
# systemd keeps, starts it again on the next connection; that request
# waits for the model load (measured on som: ready 2.7 s after the
# connection, a 4 s note 8.2 s instead of 5.5 s warm), far within the
# agents' client timeout below.
#
# If the server is down or refuses, hermes' gateway falls back to its own
# local model (gateway/run_inbound_transcription.py,
# transcribe_audio_local_fallback): `base` on CPU, as before.
#
# Not hyperconfig's wyoming-local-speech module (vit's voice assistant,
# same Whisper model): that is Wyoming for Home Assistant on OpenVINO and
# an Intel iGPU, with a 30 s window; this is HTTP for hermes on any CPU,
# for voice notes of any length.
#
# Runs on hermes' own venv (the package's hermesVenv, faster-whisper's
# wheel): its CTranslate2 wheel is ~2.5x faster on Zen 5 than nixpkgs'
# build (measured: 5.9 s vs 15.4 s for 51 s of English, 8 threads).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes.stt;
  core = config.services.hyperhermes;
  hlib = import ../../lib/core.nix { inherit lib; };
  models = import ./models.nix { inherit pkgs; };
  model = models.${cfg.model};
  baseUrl = "http://127.0.0.1:${toString cfg.port}/v1";
in
{
  # systemd (root) holds the socket every agent's stt dials.
  options.services.hyperhermes.agents = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        config.localEndpoints = lib.mkIf (cfg.enable && cfg.useForAgents) {
          stt = {
            inherit (cfg) port;
            owner = "root";
          };
        };
      }
    );
  };

  options.services.hyperhermes.stt = with lib; {
    enable = mkEnableOption "the agents' shared speech-to-text server";
    model = mkOption {
      type = types.enum (attrNames models);
      default = "large-v3-turbo";
      description = ''
        faster-whisper model (CTranslate2, int8 on the CPU), fetched
        into the store at a pinned revision (./models.nix).
      '';
    };
    languages = mkOption {
      type = types.listOf (types.strMatching "[a-z]{2,3}");
      default = [
        "en"
        "de"
        "th"
      ];
      description = ''
        Whisper language codes auto-detection chooses among; empty:
        Whisper's free detection over all ~100 languages.
      '';
    };
    port = mkOption {
      type = types.port;
      default = 8660;
      description = "Loopback port (127.0.0.1) of the OpenAI-compatible API.";
    };
    threads = mkOption {
      type = types.ints.positive;
      default = 8;
      description = "CPU threads per transcription.";
    };
    workers = mkOption {
      type = types.ints.positive;
      default = 2;
      description = "Transcriptions running at once (each with `threads` threads).";
    };
    queue = mkOption {
      type = types.ints.unsigned;
      default = 16;
      description = "Requests waiting beyond `workers`; more get HTTP 429.";
    };
    maxSeconds = mkOption {
      type = types.ints.positive;
      default = 900;
      description = ''
        Longest audio accepted, in seconds; longer gets HTTP 413 at once
        (while decoding) and hermes falls back to the agent's own local
        model. The agents' client timeout follows from it: at ~0.5x real
        time on a busy host, a longer note would outlast any sane
        timeout and keep a worker from everyone else.
      '';
    };
    idleExit = mkOption {
      type = types.ints.unsigned;
      default = 600;
      description = ''
        Seconds without a request (and without an open connection) after
        which the server exits; the socket starts it again on the next
        request, which waits for the model load. 0: stay up.
      '';
    };
    useForAgents = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Point every agent's stt (home and profiles) at this server:
        stt.provider openai with this base_url, the model's name. Managed
        keys: a dashboard pick of another provider does not persist.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    services.hyperhermes.settings.stt = lib.mkIf cfg.useForAgents {
      provider = "openai";
      openai = {
        base_url = baseUrl;
        model = cfg.model;
        # The first request after a start loads the model (~2-20 s), and a
        # long voice note takes ~0.5x its length on a busy host.
        timeout = cfg.maxSeconds * 6 / 10 + 60;
        # No retry: a timed-out request still runs on the server, a retry
        # would run it twice. A failure falls back to the local model.
        max_retries = 0;
      };
    };

    systemd.sockets.hermes-stt = {
      description = "Shared speech-to-text for the hermes agents (socket)";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "127.0.0.1:${toString cfg.port}" ];
      socketConfig.Backlog = 64;
    };

    systemd.services.hermes-stt = {
      description = "Shared speech-to-text for the hermes agents (faster-whisper ${cfg.model})";
      requires = [ "hermes-stt.socket" ];
      after = [ "hermes-stt.socket" ];
      serviceConfig = {
        ExecStart = lib.escapeShellArgs [
          "${core.package.hermesVenv}/bin/python3"
          "-P"
          "${./stt-server.py}"
          "--model-dir"
          "${model}"
          "--model-name"
          cfg.model
          "--languages"
          (lib.concatStringsSep "," cfg.languages)
          "--threads"
          (toString cfg.threads)
          "--workers"
          (toString cfg.workers)
          "--queue"
          (toString cfg.queue)
          "--max-seconds"
          (toString cfg.maxSeconds)
          # hermes splits uploads above 25 MB (tools/transcription_chunking.py).
          "--max-bytes"
          (toString (32 * 1024 * 1024))
          "--idle-exit"
          (toString cfg.idleExit)
        ];
        DynamicUser = true;
        # An idle exit is status 0: no restart, the socket waits.
        Restart = "on-failure";
        RestartSec = 5;
        # Below the agents: transcription waits rather than slowing them.
        Nice = 5;
        MemoryMax = "6G";
        PrivateNetwork = true;
        IPAddressDeny = "any";
        RestrictAddressFamilies = [ "AF_UNIX" ];
        PrivateDevices = true;
        PrivateUsers = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        # Not ProcSubset=pid: onnxruntime (the VAD) reads /proc/cpuinfo for
        # its CPU features.
        ProtectProc = "invisible";
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        LockPersonality = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
        # EPERM, not SIGSYS: a thread pool probing a filtered call
        # (OpenMP's affinity) falls back instead of dying.
        SystemCallErrorNumber = "EPERM";
        UMask = "0077";
        Environment = [
          "HF_HUB_OFFLINE=1"
          "HOME=/tmp"
        ];
        PrivateTmp = true;
      };
    };

    # Agents and root only, like the dashboards' ports (core's chain).
    systemd.services.hermes-firewall.script = lib.mkAfter (
      lib.concatMapStrings (agent: ''
        iptables -w -A ${hlib.chain} -p tcp --dport ${toString cfg.port} -m owner --uid-owner ${agent} -j RETURN
      '') (lib.attrNames core.agents)
      + ''
        iptables -w -A ${hlib.chain} -p tcp --dport ${toString cfg.port} -m owner --uid-owner 0 -j RETURN
        iptables -w -A ${hlib.chain} -p tcp --dport ${toString cfg.port} -j REJECT --reject-with tcp-reset
      ''
    );
  };
}
