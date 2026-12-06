/*
  Screen relay: a remote desktop in the browser, for named sessions, on the
  hermes front door (https://<front door>/screen/<name>/), for the listed
  accounts only. Off unless a session is declared.

  Built for "let Dave see and drive a member's desktop for a while" (e.g. to
  unlock a password manager the member asked him to): the desktop runs a VNC
  server on its own loopback, an operator brings the stream here for the
  session's lifetime as a unix socket (`/run/screen-relay/<name>.vnc.sock`,
  e.g. a transient socat over an ssh chain, torn down with its own timer),
  and this module publishes noVNC for it. Nothing here dials anything.

  Why the front door and not a name below the agents' site: the front door
  is the deployment's own site (not agent-controlled, hyperhermes' sso
  module), already behind its oauth2-proxy and the Fetch Metadata gate, and
  its login cookie is host-only there; a new host would need a new OIDC
  callback and a second proxy for no gain.

  Auth, for the page AND the websocket (every location below):
    - an auth subrequest to the front door's oauth2-proxy (its root-held
      unix socket) with `allowed_emails=<accounts>`: oauth2-proxy compares
      the session's preferred_username (its email claim there) and answers
      401 without a session (nginx: 307 to the sign-in), 403 for any other
      account. Not an nginx `if` on the account: `if` runs before the
      access phase, where auth_request_set fills the variable.
    - no cookie or Authorization header reaches websockify.
  websockify runs as its own system user with AF_UNIX only (it can reach no
  network), socket-activated on a root-held socket only nginx may open
  (root:nginx 0660), and dials only the session's socket; /run/screen-relay
  is root's, so nobody else can create either socket. No recording, no
  traffic or connection logging: websockify's per-request log is switched
  off, only its start/exit lines reach the journal.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.screenRelay;
  sso = config.services.hyperhermes.sso;
  frontDoor = sso.frontDoor.host;
  oauth2Socket = "/run/oauth2-proxy.sock";
  novnc = "${pkgs.novnc}/share/webapps/novnc";
  dir = "/run/screen-relay";
  wsSocket = name: "${dir}/${name}.ws.sock";
  vncSocket = name: "${dir}/${name}.vnc.sock";
  # websockify 0.13's --inetd mode assumes a TCP peer: on the systemd unix
  # socket it indexes the empty peer address (log lines) and sets
  # TCP_NODELAY on it (EOPNOTSUPP), and with python 3.14's forkserver
  # default its handler process cannot inherit the socket. So: mark the
  # inherited listener as a unix one, fork, and silence the request log.
  websockify = pkgs.writers.writePython3 "screen-relay-websockify" {
    libraries = [ pkgs.python3Packages.websockify ];
    doCheck = false;
  } ''
    import multiprocessing

    import websockify.websockifyserver as w
    from websockify.websocketproxy import websockify_init

    w.WebSockifyRequestHandler.log_message = lambda self, *a, **k: None
    _init = w.WebSockifyServer.__init__


    def init(self, *a, **k):
        _init(self, *a, **k)
        if self.listen_fd is not None:
            self.unix_listen = "systemd-socket"


    if __name__ == "__main__":
        multiprocessing.set_start_method("fork")
        w.WebSockifyServer.__init__ = init
        websockify_init()
  '';
  prefix = name: "/screen/${name}/";
  authLoc = name: "/_screen_relay_auth_${name}";
  auth = name: ''
    auth_request ${authLoc name};
    error_page 401 = @redirectToAuth2ProxyLogin;
    proxy_set_header Cookie "";
    proxy_set_header Authorization "";
    add_header X-Frame-Options DENY always;
    add_header Content-Security-Policy "frame-ancestors 'none'" always;
    add_header X-Content-Type-Options nosniff always;
    add_header Cache-Control "no-store" always;
    add_header Referrer-Policy no-referrer always;
  '';
in
{
  options.hyper.screenRelay.sessions = lib.mkOption {
    default = { };
    description = "Browser remote-desktop sessions on the front door, by name (/screen/<name>/).";
    type = lib.types.attrsOf (
      lib.types.submodule {
        options.accounts = lib.mkOption {
          type = lib.types.nonEmptyListOf (lib.types.strMatching "[a-z0-9._-]+");
          description = "Accounts (preferred_username at the issuer) that may open the session.";
        };
      }
    );
  };

  config = lib.mkIf (cfg.sessions != { }) {
    assertions = [
      {
        assertion = sso.enable && frontDoor != null;
        message = "hyper.screenRelay needs the hermes front door (services.hyperhermes.sso.frontDoor.host).";
      }
      {
        assertion = lib.all (n: builtins.match "[a-z0-9-]+" n != null) (lib.attrNames cfg.sessions);
        message = "hyper.screenRelay.sessions: names must match [a-z0-9-]+.";
      }
    ];

    users.users.screen-relay = {
      isSystemUser = true;
      group = "screen-relay";
    };
    users.groups.screen-relay = { };

    systemd.tmpfiles.rules = [ "d ${dir} 0755 root root - -" ];

    systemd.sockets = lib.mapAttrs' (
      name: _:
      lib.nameValuePair "screen-relay-${name}" {
        description = "websockify socket of screen relay session ${name}";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ (wsSocket name) ];
        socketConfig = {
          SocketUser = "root";
          SocketGroup = config.services.nginx.group;
          SocketMode = "0660";
          TriggerLimitIntervalSec = 0;
        };
      }
    ) cfg.sessions;

    systemd.services = lib.mapAttrs' (
      name: _:
      lib.nameValuePair "screen-relay-${name}" {
        description = "websockify of screen relay session ${name}";
        requires = [ "screen-relay-${name}.socket" ];
        after = [ "screen-relay-${name}.socket" ];
        serviceConfig = {
          # --inetd: the listening socket from systemd on stdin. No
          # --record/--traffic/--verbose: nothing of the stream is logged.
          ExecStart = "${websockify} --inetd --heartbeat=30 --unix-target=${vncSocket name}";
          StandardInput = "socket";
          StandardOutput = "journal";
          StandardError = "journal";
          User = "screen-relay";
          Group = "screen-relay";
          Restart = "on-failure";
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectKernelLogs = true;
          ProtectControlGroups = true;
          ProtectClock = true;
          ProtectHostname = true;
          ProtectProc = "invisible";
          ProcSubset = "pid";
          RestrictAddressFamilies = [ "AF_UNIX" ];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          LockPersonality = true;
          CapabilityBoundingSet = "";
          SystemCallArchitectures = "native";
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
          ];
          UMask = "0077";
        };
      }
    ) cfg.sessions;

    services.nginx.virtualHosts.${frontDoor}.locations = lib.mkMerge (
      lib.mapAttrsToList (name: s: {
        "= ${authLoc name}" = {
          proxyPass = "http://unix:${oauth2Socket}:/oauth2/auth?allowed_emails=${lib.concatStringsSep "," s.accounts}";
          recommendedProxySettings = false;
          extraConfig = ''
            internal;
            auth_request off;
            proxy_pass_request_body off;
            proxy_set_header Content-Length "";
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_set_header X-Forwarded-Host $host;
            proxy_set_header X-Forwarded-Uri $request_uri;
            proxy_set_header X-Scheme $scheme;
          '';
        };
        "^~ ${prefix name}" = {
          alias = "${novnc}/";
          index = "vnc.html";
          extraConfig = auth name;
        };
        "= ${prefix name}websockify" = {
          proxyPass = "http://unix:${wsSocket name}:";
          recommendedProxySettings = false;
          extraConfig = auth name + ''
            proxy_http_version 1.1;
            proxy_set_header Host $host;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection "upgrade";
            proxy_buffering off;
            proxy_read_timeout 2h;
            proxy_send_timeout 2h;
          '';
        };
      }) cfg.sessions
    );
  };
}
