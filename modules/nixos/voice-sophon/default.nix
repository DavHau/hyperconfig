/*
  voice-sophon (som): Sophon-Realtime v2 as ears, mouth and turn-taking for
  the voice setup, with ONE tool, ask_hermes, answered by the voice
  gateway's untrusted path (../voice-gateway: its fast path, else the
  hermes `voice` agent). Architecture, numbers and how to put a Voice PE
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

  Token: generated on first start into /var/lib/voice-sophon/token (0600
  voice-sophon); clients send it as `Authorization: Bearer` or the
  WebSocket subprotocol `bearer.<token>`. Not a clan var on purpose: it
  guards a socket only root reaches today; when a Voice PE connects
  (doc), make it one.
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
  ]);
  bridge = pkgs.runCommand "voice-sophon-bridge" { nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.aiohttp ps.pytest ])) ]; } ''
    mkdir -p $out/bin $out/lib
    cp ${./bridge.py} $out/lib/bridge.py
    cp ${./test_page.html} $out/lib/test_page.html
    cp ${./bench_client.py} $out/lib/bench_client.py
    cp ${./bridge.py} bridge.py
    cp ${./test_bridge.py} test_bridge.py
    python -m pytest -q -p no:cacheprovider test_bridge.py
    cat > $out/bin/voice-sophon-bridge <<EOF
    #!${pkgs.runtimeShell}
    exec ${python}/bin/python3 $out/lib/bridge.py "\$@"
    EOF
    cat > $out/bin/voice-sophon-bench <<EOF
    #!${pkgs.runtimeShell}
    exec ${python}/bin/python3 $out/lib/bench_client.py "\$@"
    EOF
    chmod +x $out/bin/*
  '';
  fwdSocket = "/run/voice-sophon-forward/sophon.sock";
  settings = {
    # The host part is unused: the connection goes to upstreamSocket.
    upstream = "ws://sophon/v1/realtime";
    upstreamSocket = fwdSocket;
    inherit (config.hyper.voiceGateway) askSocket;
    tokenFile = "/var/lib/voice-sophon/token";
    socket = "/run/voice-sophon/bridge.sock";
  };
  knownHosts = pkgs.writeText "voice-sophon-known-hosts" "${cfg.sophonForward.host} ${cfg.sophonForward.hostKey}\n";
in
{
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
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.hyper.voiceGateway.enable;
        message = "hyper.voiceSophon needs hyper.voiceGateway (its ask socket).";
      }
    ];

    users.users.${user} = {
      isSystemUser = true;
      inherit uid;
      group = user;
      extraGroups = [ "voice-ask" ];
    };
    users.groups.${user}.gid = uid;

    systemd.services.voice-sophon = {
      description = "Sophon-Realtime v2 bridge (ask_hermes -> voice gateway)";
      wantedBy = [ "multi-user.target" ];
      after = [ "voice-gateway.service" ] ++ lib.optional cfg.sophonForward.enable "voice-sophon-forward.service";
      wants = [ "voice-gateway.service" ] ++ lib.optional cfg.sophonForward.enable "voice-sophon-forward.service";
      environment.PYTHONUNBUFFERED = "1";
      serviceConfig = {
        ExecStartPre = pkgs.writeShellScript "voice-sophon-token" ''
          t=/var/lib/voice-sophon/token
          [ -s "$t" ] || ${pkgs.openssl}/bin/openssl rand -hex 32 | ${pkgs.coreutils}/bin/tr -d '\n' > "$t"
        '';
        ExecStart = "${bridge}/bin/voice-sophon-bridge ${pkgs.writeText "voice-sophon.json" (builtins.toJSON settings)}";
        User = user;
        Group = user;
        StateDirectory = "voice-sophon";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "voice-sophon";
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        Restart = "always";
        RestartSec = 5;
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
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
        RestrictAddressFamilies = [ "AF_UNIX" ];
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
