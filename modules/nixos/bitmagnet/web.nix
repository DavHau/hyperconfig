# bitmagnet's HTTP exposure and unit sandbox, shared by ./default.nix and
# ./test.nix (checks.x86_64-linux.bitmagnet), so the test exercises the
# exact rules som serves. The virtual hosts around these locations (LAN
# Host allowlist with 444 for any other Host, the public pocket-id vhost)
# are ../lan-front's.
#
#   - settings: only the HTTP handlers the web UI, agents and Torznab use
#     (upstream's default ["*"] also serves /debug/pprof/*, /metrics and
#     POST /import); CORS limited to the LAN name (upstream: "*").
#   - locations: the disabled handlers refused at the front too, and
#     /graphql only as GET (bitmagnet 0.10 serves the playground page
#     there; gqlgen only sits on POST) or POST with Content-Type
#     application/json: a cross-site page can send multipart/form-data or
#     text/plain without a CORS preflight (gqlgen's MultipartForm transport
#     would execute it), JSON needs one, and that preflight (OPTIONS) is
#     refused with 415, so the CORS origin below is a second layer only
#     (the web UI is same-origin). The same on the LAN port and on the public vhost (where
#     these refusals, rewrite-phase `return`s, answer before the login).
#   - serviceConfig: hardening on top of nixpkgs' sandbox.
_:
{
  backend,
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

  # Method and media type of a /graphql request -> 0 (pass) or the status
  # to refuse it with.
  appendHttpConfig = ''
    map "$request_method:$content_type" $bitmagnet_graphql_refuse {
      default 415;
      "~^(GET|HEAD):" 0;
      "~*^POST:application/json\s*(;.*)?$" 0;
    }
  '';

  locations = {
    "/" = {
      proxyPass = "http://${backend}";
      proxyWebsockets = true;
    };
    "~* ^/(debug|metrics|import)".return = "404";
    # GET /graphql is bitmagnet's playground page, never gqlgen, so a
    # browser websocket upgrade (always GET) can't reach the Websocket
    # transport (live: upgrades with any Origin get 200, the page, not 101).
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
}
