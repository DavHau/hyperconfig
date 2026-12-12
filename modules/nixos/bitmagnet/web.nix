# bitmagnet's HTTP exposure and unit sandbox, shared by ./default.nix and
# ./test.nix (checks.x86_64-linux.bitmagnet), so the test exercises the
# exact rules som serves.
#
#   - settings: only the HTTP handlers the web UI, agents and Torznab use
#     (upstream's default ["*"] also serves /debug/pprof/*, /metrics and
#     POST /import); CORS limited to the LAN name (upstream: "*").
#   - nginx: a Host allowlist on `port` (anything else, DNS-rebinding
#     names included, is dropped with 444 by a default_server), the
#     disabled handlers refused at the front too, and /graphql only as GET
#     (bitmagnet 0.10 serves the playground page there; gqlgen only sits on
#     POST) or POST with Content-Type application/json: a cross-site page
#     can send multipart/form-data or text/plain without a CORS preflight
#     (gqlgen's MultipartForm transport would execute it), JSON needs one,
#     and that preflight (OPTIONS) is refused with 415, so the CORS origin
#     below is a second layer only (the web UI is same-origin).
#   - serviceConfig: hardening on top of nixpkgs' sandbox.
{ lib }:
{
  backend,
  port,
  # Host header values accepted (nginx matches server_name without port).
  hostNames,
  lanOrigin,
}:
{
  settings.http_server = {
    options = [
      "cors"
      "graphql"
      "health"
      "torznab"
      "webui"
    ];
    cors.allowed_origins = [ lanOrigin ];
  };

  serviceConfig = {
    NoNewPrivileges = true;
    CapabilityBoundingSet = "";
    AmbientCapabilities = "";
    SystemCallArchitectures = "native";
    SystemCallFilter = [
      "@system-service"
      "~@privileged"
    ];
    SystemCallErrorNumber = "EPERM";
    ProtectProc = "invisible";
    ProcSubset = "pid";
    UMask = "0077";
  };

  nginx = {
    # Method and media type of a /graphql request -> 0 (pass) or the
    # status to refuse it with.
    appendHttpConfig = ''
      map "$request_method:$content_type" $bitmagnet_graphql_refuse {
        default 415;
        "~^(GET|HEAD):" 0;
        "~*^POST:application/json\s*(;.*)?$" 0;
      }
    '';
    virtualHosts = {
      bitmagnet = {
        serverName = lib.head hostNames;
        serverAliases = lib.tail hostNames;
        listen = [
          {
            addr = "0.0.0.0";
            inherit port;
          }
          {
            addr = "[::]";
            inherit port;
          }
        ];
        locations = {
          "/" = {
            proxyPass = "http://${backend}";
            proxyWebsockets = true;
          };
          "~* ^/(debug|metrics|import)".return = "404";
          # GET /graphql is bitmagnet's playground page, never gqlgen, so a
          # browser websocket upgrade (always GET) can't reach the
          # Websocket transport (live: upgrades with any Origin get 200,
          # the page, not 101).
          "/graphql" = {
            proxyPass = "http://${backend}";
            proxyWebsockets = true;
            extraConfig = ''
              if ($bitmagnet_graphql_refuse) {
                return 415;
              }
            '';
          };
        };
      };
      # Any other Host (rebinding names, bare IPs not listed, none at all).
      bitmagnet-other-hosts = {
        default = true;
        serverName = "_";
        listen = [
          {
            addr = "0.0.0.0";
            inherit port;
          }
          {
            addr = "[::]";
            inherit port;
          }
        ];
        locations."/".return = "444";
      };
    };
  };
}
